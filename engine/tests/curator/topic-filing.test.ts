import { describe, expect, it, vi } from "vitest";
import { runTick } from "../../src/curator/run.js";
import { fileBacklog, makeFiler } from "../../src/curator/topic-filing.js";
import { FILING_SYSTEM, PERSONAL_SKIP } from "../../src/curator/topics.js";
import { fakeStore, item } from "./fixtures.js";

const CATALOGUE = {
  topics: [
    { slug: "client-work", name: "Client Work", description: "Projects for clients.", personal: false, pages: 4, examples: ["Larkspur Mills"] },
    { slug: "personal", name: "Personal", description: "Family and hobbies.", personal: true, pages: 1, examples: [] },
  ],
  corrections: [{ kind: "move", page_title: "Pellbrook renewal", from: "Personal", to: "Client Work" }],
  curator_made: 0,
  cap: 15,
};

function answering(reply: unknown) {
  return { complete: vi.fn().mockResolvedValue({ text: JSON.stringify(reply), finish: "stop", inputTokens: 900, outputTokens: 40 }) };
}

function filingStore(over: Record<string, unknown> = {}) {
  return {
    topicCatalogue: vi.fn().mockResolvedValue(CATALOGUE),
    fileItem: vi.fn(async (_id: string, topics: readonly string[], personal: string) => ({ filed: true, topics: [...topics], personal })),
    ...over,
  } as never as Parameters<typeof makeFiler>[0] & { topicCatalogue: ReturnType<typeof vi.fn>; fileItem: ReturnType<typeof vi.fn> };
}

describe("filing a new item", () => {
  it("files an item with no rule topics and hands the curator its topics and personal answer", async () => {
    const store = filingStore();
    const model = answering({ personal: "mixed", reason: "client call with small talk", topics: ["client-work"], new_topic: null });
    const r = await makeFiler(store, model, "openai-gpt-oss-120b")(item({ topics: [] }));
    expect(store.fileItem).toHaveBeenCalledWith("item-1", ["client-work"], "mixed", null);
    expect(r.filed).toBe(true);
    expect(r.item.topics).toEqual(["client-work"]);
    expect(r.item.personal).toBe("mixed");
    const [system, user] = model.complete.mock.calls[0]! as [string, string];
    expect(system).toBe(FILING_SYSTEM);
    expect(user).toContain('The owner filed pages like "Pellbrook renewal" under Client Work, not Personal.');
    expect(r.usage["openai-gpt-oss-120b"]).toMatchObject({ input: 900, output: 40 });
  });

  it("never files an item a source rule filed, and never calls the model for it", async () => {
    const store = filingStore();
    const model = answering({});
    const r = await makeFiler(store, model, "m")(item({ topics: ["clients"] }));
    expect(r).toMatchObject({ filed: false, item: { topics: ["clients"] } });
    expect(model.complete).not.toHaveBeenCalled();
    expect(store.topicCatalogue).not.toHaveBeenCalled();
  });

  it("leaves the item unfiled (owner-only) when the reply is unusable or the model fails", async () => {
    const store = filingStore();
    const bad = { complete: vi.fn().mockResolvedValue({ text: "client work, I think", finish: "stop", inputTokens: 1, outputTokens: 1 }) };
    expect((await makeFiler(store, bad, "m")(item({ topics: [] }))).filed).toBe(false);
    const down = { complete: vi.fn().mockRejectedValue(new Error("model down")) };
    expect((await makeFiler(store, down, "m")(item({ topics: [] }))).item.topics).toEqual([]);
    expect(store.fileItem).not.toHaveBeenCalled();
  });

  it("skips filing on a database without the catalogue, and reads the catalogue once a run", async () => {
    const none = filingStore({ topicCatalogue: vi.fn().mockResolvedValue(null) });
    const model = answering({ personal: "none", topics: ["client-work"] });
    expect((await makeFiler(none, model, "m")(item({ topics: [] }))).filed).toBe(false);
    expect(model.complete).not.toHaveBeenCalled();
    const store = filingStore();
    const filer = makeFiler(store, model, "m");
    await filer(item({ id: "a", topics: [] }));
    await filer(item({ id: "b", topics: [] }));
    expect(store.topicCatalogue).toHaveBeenCalledTimes(1);
  });

  it("reports a private item filed under a shared topic as kept off its shared pages", async () => {
    const store = filingStore({ fileItem: vi.fn().mockResolvedValue({ filed: true, topics: ["client-work"], personal: "none", keptOffShared: true }) });
    const r = await makeFiler(store, answering({ personal: "none", topics: ["client-work"] }), "m")(item({ topics: [], metadata: { private: true } }));
    expect(r.keptOffShared).toBe(true);
  });

  it("passes a proposed new topic to the database, which decides whether to make it", async () => {
    const store = filingStore();
    const model = answering({ personal: "none", topics: [], new_topic: { name: "Supplier Contracts", description: "Deals with suppliers." } });
    await makeFiler(store, model, "m")(item({ topics: [] }));
    expect(store.fileItem).toHaveBeenCalledWith("item-1", [], "none", { name: "Supplier Contracts", description: "Deals with suppliers." });
  });
});

describe("filing existing pages", () => {
  const PAGES = [
    { id: "p1", drawer: "organisations", title: "Larkspur Mills", description: "", text: "A client." },
    { id: "p2", drawer: "people", title: "Family Reunion", description: "", text: "Cousins." },
    { id: "p3", drawer: "projects", title: "Mystery", description: "", text: "?" },
  ];

  function backlogStore(pages = PAGES, limit = 25) {
    let served = false;
    return {
      topicCatalogue: vi.fn().mockResolvedValue(CATALOGUE),
      backfillNext: vi.fn().mockResolvedValue({ id: "req-1", limit }),
      backfillPages: vi.fn(async () => (served ? [] : ((served = true), pages))),
      pageFile: vi.fn().mockResolvedValue(true),
      backfillFinish: vi.fn().mockResolvedValue(undefined),
    };
  }

  it("does nothing when the owner asked for nothing", async () => {
    const store = { ...backlogStore(), backfillNext: vi.fn().mockResolvedValue(null) };
    expect(await fileBacklog(store as never, answering({}), "m", () => false)).toBeNull();
    expect(store.backfillPages).not.toHaveBeenCalled();
  });

  it("files a batch: each page by its number, a page left out stays owner-only, and the request is finished", async () => {
    const store = backlogStore();
    const model = answering({ pages: [
      { n: 1, personal: "none", topics: ["client-work"] },
      { n: 2, personal: "whole", topics: ["client-work"] },
    ] });
    const r = await fileBacklog(store as never, model, "openai-gpt-oss-120b", () => false);
    expect(store.pageFile.mock.calls).toEqual([
      ["p1", ["client-work"], "none", null],
      ["p2", ["client-work"], "whole", null],
      ["p3", [], "none", null],
    ]);
    expect(store.backfillPages).toHaveBeenCalledWith(10);
    expect(store.backfillFinish).toHaveBeenCalledWith("req-1", 3, 3, true);
    expect(r?.filed).toBe(3);
  });

  it("stops when the run's time is up and keeps the request open", async () => {
    const store = backlogStore();
    await fileBacklog(store as never, answering({ pages: [] }), "m", () => true);
    expect(store.backfillPages).not.toHaveBeenCalled();
    expect(store.backfillFinish).toHaveBeenCalledWith("req-1", 0, 0, false);
  });

  it("closes the request with a reason when the model fails", async () => {
    const store = backlogStore();
    const down = { complete: vi.fn().mockRejectedValue(new Error("down")) };
    await fileBacklog(store as never, down, "m", () => false);
    expect(store.pageFile).not.toHaveBeenCalled();
    expect(store.backfillFinish).toHaveBeenCalledWith("req-1", 0, 0, true, expect.stringMatching(/stopped/));
  });
});

describe("runTick with automatic topics", () => {
  const WRITER = {
    updates: [],
    new_pages: [{ drawer: "projects", key: "project:oven-sensors", title: "Oven sensors", sections: [{ heading: "Summary", text: "Sensors on the ovens." }] }],
    notes: "",
  };

  function world(filing: unknown) {
    const f = fakeStore();
    f.store.consensus.mockResolvedValue({
      enabled: false, tiebreakModel: "deepseek-v4.1-flash", writerModel: "anthropic-claude-5.5-haiku", triage: false, triageModel: "openai-gpt-oss-120b",
    });
    f.store.claim.mockResolvedValueOnce([item({ topics: [], title: "Oven sensors", body: "We agreed to put sensors on the ovens. Also, my daughter starts school." })]);
    const extra = {
      topicCatalogue: vi.fn().mockResolvedValue(CATALOGUE),
      fileItem: vi.fn(async (_id: string, topics: readonly string[], personal: string) => ({ filed: true, topics: [...topics], personal })),
      backfillNext: vi.fn().mockResolvedValue(null),
    };
    Object.assign(f.store, extra);
    const filer = answering(filing);
    const writer = answering(WRITER);
    const makeModel = vi.fn((name: string) => (name === "openai-gpt-oss-120b" ? filer : writer));
    return { f, extra, filer, writer, makeModel };
  }

  it("files the item first: its new page carries the topic, and a mixed item's writer is told to skip personal parts", async () => {
    const w = world({ personal: "mixed", topics: ["client-work"], new_topic: null });
    const stats = await runTick("tick", { store: w.f.store, embed: vi.fn().mockResolvedValue(Array(384).fill(0.01)), makeModel: w.makeModel, now: () => new Date("2026-11-22T12:00:00Z") });
    expect(w.extra.fileItem).toHaveBeenCalledWith("item-1", ["client-work"], "mixed", null);
    expect(stats).toMatchObject({ topics_filed: 1 });
    expect(stats?.["private_kept_off_shared"]).toBeUndefined();
    const [, user] = w.writer.complete.mock.calls[0]! as [string, string];
    expect(user).toContain(PERSONAL_SKIP);
    const page = (w.f.saves[0]?.page ?? (w.f.reviews[0]?.["proposal"] as { page: Record<string, unknown> } | undefined)?.page)!;
    expect(page["topics"]).toEqual(["client-work"]);
    expect(stats?.["tokens_in:openai-gpt-oss-120b"]).toBe(900);
  });

  it("a business item's writer gets no skip block", async () => {
    const w = world({ personal: "none", topics: ["client-work"] });
    await runTick("tick", { store: w.f.store, embed: vi.fn().mockResolvedValue(Array(384).fill(0.01)), makeModel: w.makeModel, now: () => new Date() });
    const [, user] = w.writer.complete.mock.calls[0]! as [string, string];
    expect(user).not.toContain("PERSONAL PARTS");
  });
});

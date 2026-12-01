import { describe, expect, it, vi } from "vitest";
import { runTick } from "../../src/curator/run.js";
import { fileDueItems, makeFiler } from "../../src/curator/topic-filing.js";
import { FILING_SYSTEM, PERSONAL_SKIP, withPersonalSkip } from "../../src/curator/topics.js";
import { StoreError } from "../../src/curator/store.js";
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
    expect(r.item.autoFiled).toBe(true);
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

  it("leaves the item unfiled (owner-only) and puts it back for a retry when the reply is unusable or the model fails", async () => {
    const store = filingStore({ itemFileLater: vi.fn().mockResolvedValue(true) });
    const bad = { complete: vi.fn().mockResolvedValue({ text: "client work, I think", finish: "stop", inputTokens: 1, outputTokens: 1 }) };
    expect((await makeFiler(store, bad, "m")(item({ topics: [] }))).filed).toBe(false);
    const down = { complete: vi.fn().mockRejectedValue(new Error("model down")) };
    expect((await makeFiler(store, down, "m")(item({ topics: [] }))).item.topics).toEqual([]);
    expect(store.fileItem).not.toHaveBeenCalled();
    expect((store as unknown as { itemFileLater: ReturnType<typeof vi.fn> }).itemFileLater.mock.calls).toEqual([["item-1"], ["item-1"]]);
  });

  it("an item whose filing failed is written as unclear, so the writer leaves personal parts out", async () => {
    const store = filingStore({ itemFileLater: vi.fn().mockResolvedValue(true) });
    const bad = { complete: vi.fn().mockResolvedValue({ text: "no json here", finish: "stop", inputTokens: 1, outputTokens: 1 }) };
    const down = { complete: vi.fn().mockRejectedValue(new Error("model down")) };
    for (const model of [bad, down]) {
      const r = await makeFiler(store, model, "m")(item({ topics: [] }));
      expect(r.filed).toBe(false);
      expect(r.item.personal).toBe("unclear");
      expect(withPersonalSkip("PROMPT", r.item.personal)).toContain(PERSONAL_SKIP);
    }
  });

  it("retries the items whose filing is due, and puts a failed one back again", async () => {
    const store = filingStore({
      itemFileDue: vi.fn().mockResolvedValue([item({ id: "late-1", topics: [] }), item({ id: "late-2", topics: [] })]),
      itemFileLater: vi.fn().mockResolvedValue(true),
    });
    const model = { complete: vi.fn()
      .mockResolvedValueOnce({ text: JSON.stringify({ personal: "none", topics: ["client-work"] }), finish: "stop", inputTokens: 1, outputTokens: 1 })
      .mockRejectedValueOnce(new Error("down")) };
    const r = await fileDueItems(store as never, model, "m", () => false);
    expect(store.fileItem).toHaveBeenCalledWith("late-1", ["client-work"], "none", null);
    expect((store as unknown as { itemFileLater: ReturnType<typeof vi.fn> }).itemFileLater).toHaveBeenCalledWith("late-2");
    expect(r).toMatchObject({ filed: 1, retried: 2 });
  });

  it("a catalogue read that fails with a database error is a failed filing: unclear, and tried again later", async () => {
    const store = filingStore({ topicCatalogue: vi.fn().mockRejectedValue(new Error("connection reset")), itemFileLater: vi.fn().mockResolvedValue(true) });
    const model = answering({ personal: "none", topics: ["client-work"] });
    const r = await makeFiler(store, model, "m")(item({ topics: [] }));
    expect(r.filed).toBe(false);
    expect(r.item.personal).toBe("unclear");
    expect((store as unknown as { itemFileLater: ReturnType<typeof vi.fn> }).itemFileLater).toHaveBeenCalledWith("item-1");
    expect(model.complete).not.toHaveBeenCalled();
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

  it("records an unclear personal answer as unclear (its pages then stay personal) and tells the writer to skip personal parts", async () => {
    const store = filingStore({ fileItem: vi.fn().mockResolvedValue({ filed: false, topics: [], personal: null, unclear: true }) });
    const unclear = answering({ personal: "business", topics: ["client-work"] });
    const r = await makeFiler(store, unclear, "m")(item({ topics: [] }));
    expect(store.fileItem).toHaveBeenCalledWith("item-1", [], "unclear", null);
    expect(r.filed).toBe(false);
    expect(r.item.personal).toBe("unclear");
    expect(r.item.autoFiled).toBeUndefined();
    expect(withPersonalSkip("PROMPT", r.item.personal)).toContain(PERSONAL_SKIP);
  });

  it("files a career chat as personal", async () => {
    const store = filingStore();
    const career = answering({ personal: "whole", reason: "the owner's own job change", topics: ["personal"] });
    const r = await makeFiler(store, career, "m")(item({ topics: [], title: "Pat Example: leaving Acme Plumbing", body: "Pat talked about a new job offer." }));
    expect(store.fileItem).toHaveBeenCalledWith("item-1", ["personal"], "whole", null);
    expect(r.item.personal).toBe("whole");
  });

  it("never asks for a new topic by name: new topics come from pages that share a theme (0090)", async () => {
    const store = filingStore();
    const model = answering({ personal: "none", topics: [], new_topic: { name: "Supplier Contracts", description: "Deals with suppliers." } });
    await makeFiler(store, model, "m")(item({ topics: [] }));
    expect(store.fileItem).toHaveBeenCalledWith("item-1", [], "none", null);
  });
});

describe("runTick with automatic topics", () => {
  const WRITER = {
    updates: [],
    new_pages: [{ drawer: "projects", key: "project:oven-sensors", title: "Oven sensors", sections: [{ heading: "Summary", text: "Sensors on the ovens." }] }],
    notes: "",
  };

  // Fiction only: an Acme Plumbing meeting about two things, a client renewal and the job runner.
  const MEETING = "Acme Plumbing renewal call. We also agreed the job runner retries need a longer backoff. Also, my daughter starts school.";
  const MIXED_WRITER = {
    updates: [],
    new_pages: [
      { drawer: "projects", key: "project:acme-renewal", title: "Acme Plumbing renewal", sections: [{ heading: "Summary", text: "Renewal call held." }] },
      { drawer: "projects", key: "project:job-runner-retries", title: "Job runner retry settings", sections: [{ heading: "Summary", text: "Longer backoff." }] },
    ],
    notes: "",
  };

  function world(filing: unknown, writerReply: unknown = WRITER, body = "We agreed to put sensors on the ovens. Also, my daughter starts school.") {
    const f = fakeStore();
    f.store.consensus.mockResolvedValue({
      enabled: false, tiebreakModel: "deepseek-v4.1-flash", writerModel: "anthropic-claude-5.5-haiku", triage: false, triageModel: "openai-gpt-oss-120b",
    });
    f.store.claim.mockResolvedValueOnce([item({ topics: [], title: "Oven sensors", body })]);
    let due = true;
    const extra = {
      topicCatalogue: vi.fn().mockResolvedValue({ ...CATALOGUE, topics: [...CATALOGUE.topics,
        { slug: "infrastructure", name: "Infrastructure", description: "Servers and job runners.", personal: false, pages: 2, examples: [] }] }),
      fileItem: vi.fn(async (_id: string, topics: readonly string[], personal: string) => ({ filed: true, topics: [...topics], personal })),
      backfillNext: vi.fn().mockResolvedValue(null),
      // The automatic pass reads the untopiced pages this run saved, once.
      topicPages: vi.fn(async () => {
        if (!due) return [];
        due = false;
        return f.saves.filter((x) => (x.page["topics"] as string[]).length === 0)
          .map((x) => ({ id: `id-${String(x.page["key"])}`, drawer: "projects", title: String(x.page["title"]), description: "", text: "", private: false }));
      }),
      pageFile: vi.fn(async (_id: string, topics: readonly string[]) => topics.length > 0),
      topicGapClaim: vi.fn().mockResolvedValue(null),
    };
    Object.assign(f.store, extra);
    // The cheap model: the item filing reply, and pages filed by their own titles.
    const filer = {
      complete: vi.fn(async (_s: string, user: string) => {
        if (!user.includes("PAGE 1")) return { text: JSON.stringify(filing), finish: "stop", inputTokens: 900, outputTokens: 40 };
        const pages = [...user.matchAll(/PAGE (\d+)\nTitle: ([^\n]*)/g)].map((m) => ({
          n: Number(m[1]), personal: "none", topics: /job runner/i.test(m[2]!) ? ["infrastructure"] : /acme|oven/i.test(m[2]!) ? ["client-work"] : [],
        }));
        return { text: JSON.stringify({ pages }), finish: "stop", inputTokens: 500, outputTokens: 50 };
      }),
    };
    const writer = answering(writerReply);
    const makeModel = vi.fn((name: string) => (name === "openai-gpt-oss-120b" ? filer : writer));
    return { f, extra, filer, writer, makeModel };
  }

  it("files the item first; its new page waits untopiced and is filed by its own subject; a mixed item's writer skips personal parts", async () => {
    const w = world({ personal: "mixed", topics: ["client-work"], new_topic: null });
    const stats = await runTick("tick", { store: w.f.store, embed: vi.fn().mockResolvedValue(Array(384).fill(0.01)), makeModel: w.makeModel, now: () => new Date("2026-11-22T12:00:00Z") });
    expect(w.extra.fileItem).toHaveBeenCalledWith("item-1", ["client-work"], "mixed", null);
    expect(stats).toMatchObject({ topics_filed: 1, pages_filed: 1 });
    expect(stats?.["private_kept_off_shared"]).toBeUndefined();
    const [, user] = w.writer.complete.mock.calls[0]! as [string, string];
    expect(user).toContain(PERSONAL_SKIP);
    const page = (w.f.saves[0]?.page ?? (w.f.reviews[0]?.["proposal"] as { page: Record<string, unknown> } | undefined)?.page)!;
    expect(page).toMatchObject({ topics: [], topics_pending: true });
    expect(w.extra.pageFile).toHaveBeenCalledWith("id-project:oven-sensors", ["client-work"], "none");
    expect(stats?.["tokens_in:openai-gpt-oss-120b"]).toBe(1400);
  });

  it("a page about the job runner from a client meeting goes under Infrastructure, never the client topic", async () => {
    const w = world({ personal: "none", topics: ["client-work"] }, MIXED_WRITER, MEETING);
    await runTick("tick", { store: w.f.store, embed: vi.fn().mockResolvedValue(Array(384).fill(0.01)), makeModel: w.makeModel, now: () => new Date() });
    expect(w.f.saves.map((x) => x.page["topics"])).toEqual([[], []]);
    expect(w.extra.pageFile.mock.calls).toEqual([
      ["id-project:acme-renewal", ["client-work"], "none"],
      ["id-project:job-runner-retries", ["infrastructure"], "none"],
    ]);
  });

  it("on a database before 0090, a new page that waits untopiced is saved again with the item's topics", async () => {
    const w = world({ personal: "none", topics: ["client-work"] });
    const save = w.f.store.savePage.getMockImplementation()!;
    w.f.store.savePage.mockImplementation(async (itemId: string, p: Record<string, unknown>, hash: string | null) => {
      if (p["topics_pending"] === true) throw new StoreError("curator_page_save", "22023", "a page from this item must have exactly the item's topic");
      return save(itemId, p, hash);
    });
    Object.assign(w.f.store, { pendingPagesSupported: vi.fn().mockResolvedValue(false) });
    await runTick("tick", { store: w.f.store, embed: vi.fn().mockResolvedValue(Array(384).fill(0.01)), makeModel: w.makeModel, now: () => new Date() });
    expect(w.f.saves.map((x) => [x.page["topics"], x.page["topics_pending"]])).toEqual([[["client-work"], undefined]]);
    expect(w.f.reviews).toEqual([]);
  });

  it("on a 0090 database a refused untopiced page is not re-saved in the item's topics: it goes to the owner", async () => {
    const w = world({ personal: "none", topics: ["client-work"] });
    w.f.store.savePage.mockImplementation(async () => {
      throw new StoreError("curator_page_save", "22023", "a page from this item must have exactly the item's topic");
    });
    Object.assign(w.f.store, { pendingPagesSupported: vi.fn().mockResolvedValue(true) });
    await runTick("tick", { store: w.f.store, embed: vi.fn().mockResolvedValue(Array(384).fill(0.01)), makeModel: w.makeModel, now: () => new Date() });
    expect(w.f.store.savePage).toHaveBeenCalledTimes(1);
    expect(w.f.reviews).toHaveLength(1);
  });

  it("an item a source rule filed keeps writing its rule topics on new pages", async () => {
    const w = world({ personal: "none", topics: [] });
    w.f.store.claim.mockReset();
    w.f.store.claim.mockResolvedValueOnce([item({ topics: ["clients"], title: "Oven sensors", body: "Sensors." })]);
    await runTick("tick", { store: w.f.store, embed: vi.fn().mockResolvedValue(Array(384).fill(0.01)), makeModel: w.makeModel, now: () => new Date() });
    const page = (w.f.saves[0]?.page ?? (w.f.reviews[0]?.["proposal"] as { page: Record<string, unknown> } | undefined)?.page)!;
    expect(page["topics"]).toEqual(["clients"]);
    expect(page["topics_pending"]).toBeUndefined();
  });

  it("a business item's writer gets no skip block", async () => {
    const w = world({ personal: "none", topics: ["client-work"] });
    await runTick("tick", { store: w.f.store, embed: vi.fn().mockResolvedValue(Array(384).fill(0.01)), makeModel: w.makeModel, now: () => new Date() });
    const [, user] = w.writer.complete.mock.calls[0]! as [string, string];
    expect(user).not.toContain("PERSONAL PARTS");
  });
});

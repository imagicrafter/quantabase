import { describe, expect, it, vi } from "vitest";
import { MEMBERS_SUFFIX, buildMemberPrompt, fileMembers, parseMemberReply } from "../../src/curator/member-filer.js";
import { runTick } from "../../src/curator/run.js";
import { DEFAULT_TUNING } from "../../src/curator/tuning.js";
import type { MemberBundle } from "../../src/curator/store.js";
import { fakeStore } from "./fixtures.js";

// Fiction only: Ona and Bea each keep a topic called "Clients".
const ONA: MemberBundle = {
  person: "person-ona",
  topics: [
    { slug: "t-ona-clients", name: "Clients", description: "Ona's client work", pages: 3 },
    { slug: "t-ona-ideas", name: "Ideas", description: "", pages: 0 },
  ],
  pages: [
    { id: "p1", drawer: "organisations", title: "Acme Plumbing", description: "", text: "Renewal call with Acme." },
    { id: "p2", drawer: "projects", title: "Garden shed plan", description: "", text: "Ideas for a shed." },
  ],
};
const BEA: MemberBundle = {
  person: "person-bea",
  topics: [{ slug: "t-bea-clients", name: "Clients", description: "Bea's client work", pages: 1 }],
  pages: [{ id: "p3", drawer: "organisations", title: "Northwind Traders", description: "", text: "Contract notes." }],
};

function store(bundles: (MemberBundle | null)[]) {
  const queue = [...bundles];
  return {
    memberNext: vi.fn(async () => queue.shift() ?? null),
    memberFilePage: vi.fn(async (_id: string, topics: readonly string[]) => topics.length),
    memberRetryLater: vi.fn(async (ids: readonly string[]) => ids.length),
  };
}
const answer = (reply: unknown) => ({ complete: vi.fn().mockResolvedValue({ text: JSON.stringify(reply), finish: "stop", inputTokens: 1000, outputTokens: 60 }) });
const never = () => false;

describe("the member filer's prompt and reply", () => {
  it("shows the model only this person's topics and pages", () => {
    const p = buildMemberPrompt(ONA, "0123abcd");
    expect(p).toContain("t-ona-clients");
    expect(p).toContain("Acme Plumbing");
    expect(p).not.toContain("t-bea-clients");
    expect(p).not.toContain("Northwind");
    expect(p).toContain("shares nothing");
  });

  it("keeps known slugs only, at most two, lower case; pages left out have no entry", () => {
    const m = parseMemberReply(
      JSON.stringify({ pages: [{ n: 1, topics: ["T-ONA-CLIENTS", "t-bea-clients", "t-ona-ideas", "made-up"] }, { n: 2, topics: [] }] }),
      3, new Set(["t-ona-clients", "t-ona-ideas"]));
    expect(m.get(1)).toEqual(["t-ona-clients", "t-ona-ideas"]);
    expect(m.get(2)).toEqual([]);
    expect(m.has(3)).toBe(false);
    expect(parseMemberReply("not json", 2, new Set()).size).toBe(0);
  });
});

describe("fileMembers", () => {
  it("one call per person; each answer goes to the database with the page id only", async () => {
    const s = store([ONA, BEA]);
    const model = { complete: vi.fn()
      .mockResolvedValueOnce({ text: JSON.stringify({ pages: [{ n: 1, topics: ["t-ona-clients"] }, { n: 2, topics: [] }] }), finish: "stop", inputTokens: 900, outputTokens: 50 })
      .mockResolvedValueOnce({ text: JSON.stringify({ pages: [{ n: 1, topics: ["t-bea-clients"] }] }), finish: "stop", inputTokens: 700, outputTokens: 30 }) };
    const r = await fileMembers(s as never, model, "cheap", never);
    expect(model.complete).toHaveBeenCalledTimes(2);
    expect((model.complete.mock.calls[0] as string[])[1]).not.toContain("t-bea-clients");
    expect((model.complete.mock.calls[1] as string[])[1]).not.toContain("t-ona-clients");
    expect(s.memberFilePage.mock.calls).toEqual([["p1", ["t-ona-clients"]], ["p2", []], ["p3", ["t-bea-clients"]]]);
    expect(r).toMatchObject({ people: 2, filed: 2, looked: 3 });
    expect(s.memberRetryLater).not.toHaveBeenCalled();
  });

  it("no one waiting, or no topics: no call", async () => {
    const model = answer({});
    expect((await fileMembers(store([null]) as never, model, "cheap", never)).people).toBe(0);
    expect((await fileMembers(store([{ ...ONA, topics: [] }]) as never, model, "cheap", never)).people).toBe(0);
    expect(model.complete).not.toHaveBeenCalled();
  });

  it("asks for nothing once the run is over", async () => {
    const model = answer({});
    await fileMembers(store([ONA]) as never, model, "cheap", () => true);
    expect(model.complete).not.toHaveBeenCalled();
  });

  it("a slug the database does not keep is its business: a made-up or another person's slug never reaches it", async () => {
    const s = store([ONA]);
    const model = answer({ pages: [{ n: 1, topics: ["t-bea-clients", "made-up"] }, { n: 2, topics: ["t-ona-ideas"] }] });
    await fileMembers(s as never, model, "cheap", never);
    expect(s.memberFilePage.mock.calls).toEqual([["p1", []], ["p2", ["t-ona-ideas"]]]);
  });

  it("an unusable reply, a page left out and a failed call each put pages back for a retry", async () => {
    const s = store([ONA]);
    await fileMembers(s as never, { complete: vi.fn().mockResolvedValue({ text: "no", finish: "stop" }) }, "cheap", never);
    expect(s.memberRetryLater).toHaveBeenCalledWith(["p1", "p2"]);

    const s2 = store([ONA]);
    await fileMembers(s2 as never, answer({ pages: [{ n: 1, topics: [] }] }), "cheap", never);
    expect(s2.memberFilePage).toHaveBeenCalledWith("p1", []);
    expect(s2.memberRetryLater).toHaveBeenCalledWith(["p2"]);

    const s3 = store([ONA, BEA]);
    const failing = { complete: vi.fn().mockRejectedValueOnce(new Error("timeout")).mockResolvedValueOnce({ text: JSON.stringify({ pages: [{ n: 1, topics: ["t-bea-clients"] }] }), finish: "stop" }) };
    const r = await fileMembers(s3 as never, failing, "cheap", never);
    expect(s3.memberRetryLater).toHaveBeenCalledWith(["p1", "p2"]);
    expect(s3.memberFilePage).toHaveBeenCalledWith("p3", ["t-bea-clients"]);
    expect(r.people).toBe(2);
  });

  it("keeps its usage under its own Costs line, priced at the model's rate", async () => {
    const r = await fileMembers(store([ONA]) as never, answer({ pages: [{ n: 1, topics: [] }, { n: 2, topics: [] }] }), "openai-gpt-oss-120b", never);
    expect(Object.keys(r.usage)).toEqual([`openai-gpt-oss-120b${MEMBERS_SUFFIX}`]);
    expect(r.usage[`openai-gpt-oss-120b${MEMBERS_SUFFIX}`]).toMatchObject({ calls: 1, input: 1000, output: 60 });
  });

  it("caps the people looked at in one run", async () => {
    const s = store([ONA, BEA, ONA, BEA, ONA]);
    const model = answer({ pages: [{ n: 1, topics: [] }, { n: 2, topics: [] }] });
    const r = await fileMembers(s as never, model, "cheap", never, 3);
    expect(r.people).toBe(3);
  });
});

describe("inside a run", () => {
  function world(over: Record<string, unknown> = {}) {
    const f = fakeStore();
    f.store.consensus.mockResolvedValue({ enabled: false, tiebreakModel: "t", writerModel: "w", triage: false, triageModel: "openai-gpt-oss-120b" });
    const bundles = [ONA];
    const extra = {
      topicCatalogue: vi.fn().mockResolvedValue({ topics: [], corrections: [], curator_made: 0, cap: 15 }),
      backfillNext: vi.fn().mockResolvedValue(null),
      topicPages: vi.fn().mockResolvedValue([]),
      topicGapClaim: vi.fn().mockResolvedValue(null),
      memberNext: vi.fn(async () => bundles.shift() ?? null),
      memberFilePage: vi.fn(async (_id: string, topics: readonly string[]) => topics.length),
      memberRetryLater: vi.fn().mockResolvedValue(0),
      ...over,
    };
    Object.assign(f.store, extra);
    const cheap = answer({ pages: [{ n: 1, topics: ["t-ona-clients"] }, { n: 2, topics: [] }] });
    const makeModel = vi.fn(() => cheap);
    return { f, extra, cheap, makeModel };
  }
  const now = () => new Date("2026-12-20T12:00:00Z");

  it("files a member's new pages after the owner's step and records its own cost line", async () => {
    const w = world();
    const stats = await runTick("tick", { store: w.f.store, embed: vi.fn(), makeModel: w.makeModel, now });
    expect(w.extra.memberFilePage).toHaveBeenCalledWith("p1", ["t-ona-clients"]);
    expect(stats).toMatchObject({ member_pages_looked: 2, member_pages_filed: 1 });
    expect(stats?.[`tokens_in:openai-gpt-oss-120b${MEMBERS_SUFFIX}`]).toBe(1000);
  });

  it("a paused curator (budget) makes no member call", async () => {
    const w = world();
    const store = { ...w.f.store, pipeline: vi.fn().mockResolvedValue({ ...DEFAULT_TUNING, paused: true, pausedReason: "budget" }) };
    await runTick("tick", { store, embed: vi.fn(), makeModel: w.makeModel, now });
    expect(w.extra.memberNext).not.toHaveBeenCalled();
    expect(w.makeModel).not.toHaveBeenCalled();
  });

  it("a database before 0116 (the member functions answer nothing) leaves the run working", async () => {
    const w = world({ memberNext: vi.fn().mockResolvedValue(null) });
    const stats = await runTick("tick", { store: w.f.store, embed: vi.fn(), makeModel: w.makeModel, now });
    expect(w.cheap.complete).not.toHaveBeenCalled();
    expect(stats?.["member_pages_looked"]).toBeUndefined();
  });

  it("a store without the member methods at all leaves the run working", async () => {
    const f = fakeStore();
    f.store.consensus.mockResolvedValue({ enabled: false, tiebreakModel: "t", writerModel: "w", triage: false, triageModel: "openai-gpt-oss-120b" });
    Object.assign(f.store, {
      topicCatalogue: vi.fn().mockResolvedValue({ topics: [], corrections: [], curator_made: 0, cap: 15 }),
      backfillNext: vi.fn().mockResolvedValue(null), topicPages: vi.fn().mockResolvedValue([]), topicGapClaim: vi.fn().mockResolvedValue(null),
    });
    delete (f.store as Record<string, unknown>)["memberNext"];
    await expect(runTick("tick", { store: f.store, embed: vi.fn(), makeModel: vi.fn(() => answer({})), now })).resolves.toBeDefined();
  });
});

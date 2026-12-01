import { describe, expect, it, vi } from "vitest";
import type { TopicPage } from "../../src/curator/store.js";
import { fileDuePages, fileRequest, gapPass, type TopicStore } from "../../src/curator/topic-refile.js";
import { TAXONOMY_SYSTEM } from "../../src/curator/topic-taxonomy.js";

// Fiction only: Acme Plumbing, Pat Example and invented pages.
const CATALOGUE = {
  topics: [
    { slug: "client-crm", name: "Client CRM", description: "Acme Plumbing and other clients: deals, renewals, contacts.", personal: false, pages: 5, kept: true, weight: 3.8 },
    { slug: "personal", name: "Personal", description: "Family and hobbies.", personal: true, pages: 1 },
  ],
  corrections: [], curator_made: 0, cap: 15, min_pages: 3,
};

const pg = (id: string, title: string, over: Partial<TopicPage> = {}): TopicPage =>
  ({ id, drawer: "concepts", title, description: "", text: `${title}.`, private: false, hash: `h-${id}`, ...over });

const reply = (o: unknown) => ({ text: JSON.stringify(o), finish: "stop" as const, inputTokens: 1000, outputTokens: 200 });

/**
 * A stand-in for the cheap model that files by each page's OWN title, the
 * way the prompt asks: client pages under the CRM topic, job-runner and
 * server pages under the Infrastructure theme (t1) when one is offered,
 * family pages as personal, anything else under nothing.
 */
function titleModel(themes: unknown[] = [{ name: "Infrastructure", description: "Servers and job runners." }]) {
  return {
    complete: vi.fn(async (system: string, user: string) => {
      if (system === TAXONOMY_SYSTEM) return reply({ themes });
      const pages = [...user.matchAll(/PAGE (\d+)\nTitle: ([^\n]*)/g)].map((m) => {
        const [n, title] = [Number(m[1]), m[2]!.toLowerCase()];
        const infra = /job runner|server|backup/.test(title);
        const topics = /acme|renewal|client/.test(title) ? ["client-crm"] : infra && user.includes("- t1 |") ? ["t1"] : [];
        return { n, personal: /family|school/.test(title) ? "whole" : "none", topics };
      });
      return reply({ pages });
    }),
  };
}

function store(pages: TopicPage[], over: Partial<Record<keyof TopicStore, unknown>> = {}) {
  let served = false;
  return {
    topicCatalogue: vi.fn().mockResolvedValue(CATALOGUE),
    backfillNext: vi.fn().mockResolvedValue({ id: "req-1", limit: 100, dryRun: false, plan: null }),
    backfillFinish: vi.fn().mockResolvedValue(undefined),
    topicPages: vi.fn(async () => (served ? [] : ((served = true), pages))),
    topicCorpus: vi.fn().mockResolvedValue(pages.map((p) => ({ title: p.title, drawer: p.drawer, text: p.text }))),
    topicCreate: vi.fn(async (_n: string, _d: string, ids: readonly string[]) => ({ status: "created", slug: "infrastructure", filed: ids.length })),
    topicGapClaim: vi.fn().mockResolvedValue(null),
    pageRetryLater: vi.fn(async (ids: readonly string[]) => ids.length),
    pageFile: vi.fn(async (_id: string, topics: readonly string[], personal: string) => topics.length > 0 || personal === "whole"),
    ...over,
  };
}

const ASK = (model: ReturnType<typeof titleModel>) => ({ model, name: "openai-gpt-oss-120b" });

const PAGES = [
  pg("a", "Acme Plumbing renewal"),
  pg("b", "Job runner retry settings"),
  pg("c", "Backup server rotation"),
  pg("d", "Job runner queue limits"),
  pg("e", "Family reunion"),
  pg("f", "Kiln glaze notes"),
];

describe("the owner's filing request", () => {
  it("proposes themes, files each page by its own subject, and makes a topic only for a theme enough pages chose", async () => {
    const s = store(PAGES);
    const model = titleModel();
    const r = await fileRequest(s as never, ASK(model), () => false);
    expect(model.complete.mock.calls[0]![0]).toBe(TAXONOMY_SYSTEM);
    expect(s.pageFile.mock.calls).toEqual([
      ["a", ["client-crm"], "none"],
      ["e", [], "whole"],
      ["f", [], "none"],
    ]);
    expect(s.topicCreate).toHaveBeenCalledWith("Infrastructure", "Servers and job runners.", ["b", "c", "d"]);
    expect(r).toMatchObject({ filed: 5, made: 1, dryRun: false });
    expect(s.backfillFinish).toHaveBeenCalledWith("req-1", 5, 6, true, undefined, { themes: [{ name: "Infrastructure", description: "Servers and job runners." }] });
  });

  it("never files a job-runner page under the client topic (the wrong-filing class)", async () => {
    const s = store(PAGES);
    await fileRequest(s as never, ASK(titleModel()), () => false);
    const crm = s.pageFile.mock.calls.filter((c) => (c[1] as string[]).includes("client-crm")).map((c) => c[0]);
    expect(crm).toEqual(["a"]);
  });

  it("leaves a theme too few pages chose unfiled, to be tried again later", async () => {
    const s = store([pg("a", "Acme Plumbing renewal"), pg("b", "Job runner retry settings")]);
    await fileRequest(s as never, ASK(titleModel()), () => false);
    expect(s.topicCreate).not.toHaveBeenCalled();
    expect(s.pageFile).toHaveBeenCalledWith("b", [], "none");
  });

  it("a private page is filed under existing topics only, never counted for a new one", async () => {
    const s = store([pg("p", "Job runner private quote", { private: true }), pg("b", "Job runner one"), pg("c", "Job runner two")]);
    await fileRequest(s as never, ASK(titleModel()), () => false);
    expect(s.topicCreate).not.toHaveBeenCalled();
    expect(s.pageFile).toHaveBeenCalledWith("p", [], "none");
  });

  it("a dry run reads and plans, and writes nothing", async () => {
    const s = store(PAGES, { backfillNext: vi.fn().mockResolvedValue({ id: "req-2", limit: 100, dryRun: true, plan: null }) });
    const r = await fileRequest(s as never, ASK(titleModel()), () => false);
    expect(s.pageFile).not.toHaveBeenCalled();
    expect(s.topicCreate).not.toHaveBeenCalled();
    expect(r).toMatchObject({ filed: 0, dryRun: true });
    const plan = s.backfillFinish.mock.calls[0]![5] as Record<string, unknown>;
    expect(s.backfillFinish.mock.calls[0]!.slice(0, 4)).toEqual(["req-2", 0, 6, true]);
    expect(plan).toMatchObject({
      dry_run: true, partial: false, pages_read: 6, personal: 1, unfit: 1, min_pages: 3,
      to_topics: [{ slug: "client-crm", name: "Client CRM", pages: 1 }],
      themes: [{ name: "Infrastructure", pages: 3, would_create: true }],
    });
    expect(plan["assignments"]).toContainEqual({ title: "Job runner retry settings", topics: ["Infrastructure (new)"] });
    expect(plan["assignments"]).toContainEqual({ title: "Family reunion", topics: ["(personal)"] });
    expect(plan["usd"]).toBeGreaterThan(0);
  });

  it("a live run after a dry run follows the dry run's decisions and re-decides only new or changed pages", async () => {
    const dryRunId = "req-dry";
    const decisions = {
      a: { personal: "none", topics: ["client-crm"], themes: [], hash: "h-a" },
      b: { personal: "none", topics: [], themes: ["t1"], hash: "h-b" },
      c: { personal: "none", topics: [], themes: ["t1"], hash: "h-c" },
      d: { personal: "none", topics: [], themes: ["t1"], hash: "h-d" },
      e: { personal: "whole", topics: [], themes: [], hash: "h-e" },
      f: { personal: "none", topics: ["gone-topic"], themes: [], hash: "h-f" },
      // R3: changed since the dry run (its hash differs): decided again.
      h: { personal: "none", topics: ["client-crm"], themes: [], hash: "h-old" },
    };
    const s = store([...PAGES, pg("g", "Acme Plumbing new contact"), pg("h", "Backup server notes")], { backfillNext: vi.fn().mockResolvedValue({
      id: "req-4", limit: 100, dryRun: false,
      plan: { from_dry_run: dryRunId, themes: [{ name: "Infrastructure", description: "Servers and job runners." }], decisions },
    }) });
    const model = titleModel();
    await fileRequest(s as never, ASK(model), () => false);
    expect(model.complete).toHaveBeenCalledTimes(1);
    const [, user] = model.complete.mock.calls[0]! as [string, string];
    expect([...user.matchAll(/Title: ([^\n]*)/g)].map((m) => m[1])).toEqual(["Kiln glaze notes", "Acme Plumbing new contact", "Backup server notes"]);
    expect(s.topicCreate).toHaveBeenCalledWith("Infrastructure", "Servers and job runners.", ["b", "c", "d", "h"]);
    expect(s.pageFile).not.toHaveBeenCalledWith("h", ["client-crm"], "none");
    expect(s.pageFile).toHaveBeenCalledWith("a", ["client-crm"], "none");
    expect(s.pageFile).toHaveBeenCalledWith("g", ["client-crm"], "none");
    const plan = s.backfillFinish.mock.calls[0]![5] as Record<string, unknown>;
    expect(plan).toMatchObject({ from_dry_run: dryRunId, reused: 5, redecided: 3 });
  });

  it("a dry run keeps every page's decision, so the live run can follow it", async () => {
    const s = store(PAGES, { backfillNext: vi.fn().mockResolvedValue({ id: "req-2", limit: 100, dryRun: true, plan: null }) });
    await fileRequest(s as never, ASK(titleModel()), () => false);
    const plan = s.backfillFinish.mock.calls[0]![5] as { decisions: Record<string, unknown> };
    expect(Object.keys(plan.decisions)).toEqual(["a", "b", "c", "d", "e", "f"]);
    expect(plan.decisions["b"]).toEqual({ personal: "none", topics: [], themes: ["t1"], hash: "h-b" });
  });

  it("a resumed request reuses its themes instead of asking again", async () => {
    const s = store(PAGES, { backfillNext: vi.fn().mockResolvedValue({ id: "req-3", limit: 100, dryRun: false, plan: { themes: [{ name: "Infrastructure", description: "x" }] } }) });
    const model = titleModel();
    await fileRequest(s as never, ASK(model), () => false);
    expect(model.complete.mock.calls.every((c) => c[0] !== TAXONOMY_SYSTEM)).toBe(true);
    expect(s.topicCreate).toHaveBeenCalledWith("Infrastructure", "x", ["b", "c", "d"]);
  });

  it("stops when the run's time is up and keeps the request open; closes it with a reason when the model fails", async () => {
    const s = store(PAGES);
    await fileRequest(s as never, ASK(titleModel()), () => true);
    expect(s.topicPages).not.toHaveBeenCalled();
    expect(s.backfillFinish.mock.calls[0]!.slice(0, 4)).toEqual(["req-1", 0, 0, false]);
    const t = store(PAGES);
    await fileRequest(t as never, { model: { complete: vi.fn().mockRejectedValue(new Error("down")) }, name: "m" }, () => false);
    expect(t.pageFile).not.toHaveBeenCalled();
    expect(t.backfillFinish).toHaveBeenCalledWith("req-1", 0, 0, true, expect.stringMatching(/stopped/));
  });

  it("does nothing when the owner asked for nothing", async () => {
    const s = store(PAGES, { backfillNext: vi.fn().mockResolvedValue(null) });
    expect(await fileRequest(s as never, ASK(titleModel()), () => false)).toBeNull();
  });
});

describe("the automatic pass", () => {
  it("makes no call when no page is due", async () => {
    const s = store([]);
    const model = titleModel();
    expect(await fileDuePages(s as never, ASK(model), () => false)).toMatchObject({ filed: 0, unfit: 0 });
    expect(model.complete).not.toHaveBeenCalled();
    expect(s.topicPages).toHaveBeenCalledWith(25, "due", null);
  });

  it("files due pages against the existing topics only; a page that fits none is tried again later", async () => {
    const s = store([pg("a", "Acme Plumbing renewal"), pg("b", "Job runner retry settings")]);
    const r = await fileDuePages(s as never, ASK(titleModel()), () => false);
    expect(s.pageFile.mock.calls).toEqual([["a", ["client-crm"], "none"], ["b", [], "none"]]);
    expect(r).toMatchObject({ filed: 1, unfit: 1 });
    expect(s.topicCreate).not.toHaveBeenCalled();
  });

  it("a model call that fails puts its pages back for a retry, so they never block the pages after them", async () => {
    const s = store([pg("a", "Acme Plumbing renewal"), pg("b", "Job runner")]);
    const down = { complete: vi.fn().mockRejectedValue(new Error("502 from the model")) };
    await expect(fileDuePages(s as never, { model: down, name: "m" }, () => false)).rejects.toThrow("502");
    expect(s.pageRetryLater).toHaveBeenCalledWith(["a", "b"]);
    expect(s.pageFile).not.toHaveBeenCalled();
  });

  it("an unreadable reply files nothing under a topic: every page waits for its retry", async () => {
    const s = store([pg("a", "Acme Plumbing renewal")]);
    await fileDuePages(s as never, { model: { complete: vi.fn().mockResolvedValue(reply("hmm")) }, name: "m" }, () => false);
    expect(s.pageFile.mock.calls).toEqual([["a", [], "none"]]);
  });
});

describe("the gap pass", () => {
  it("is skipped when not due, and groups unfit pages into a new topic when it is", async () => {
    expect(await gapPass(store([]) as never, ASK(titleModel()))).toBeNull();
    const gap = [pg("x", "Kiln wiring"), pg("y", "Kiln shelves"), pg("z", "Kiln vents"), pg("w", "Tea")];
    const s = store([], { topicGapClaim: vi.fn().mockResolvedValue({ min: 3, pages: gap }) });
    const model = { complete: vi.fn().mockResolvedValue(reply({ groups: [{ name: "Kiln Care", description: "Kilns.", pages: [1, 2, 3] }] })) };
    const r = await gapPass(s as never, { model, name: "m" });
    expect(s.topicCreate).toHaveBeenCalledWith("Kiln Care", "Kilns.", ["x", "y", "z"]);
    expect(r).toMatchObject({ made: 1, filed: 3 });
  });

  it("never files a group into a topic it is only LIKE (it may be shared); the same name is fine", async () => {
    const gap = [pg("x", "Lead list"), pg("y", "Lead import"), pg("z", "Lead scoring")];
    const s = store([], { topicGapClaim: vi.fn().mockResolvedValue({ min: 3, pages: gap }) });
    const model = { complete: vi.fn().mockResolvedValue(reply({ groups: [
      { name: "CRM", description: "", pages: [1, 2, 3] },
    ] })) };
    await gapPass(s as never, { model, name: "m" });
    expect(s.topicCreate).not.toHaveBeenCalled();
    const t = store([], { topicGapClaim: vi.fn().mockResolvedValue({ min: 3, pages: gap }) });
    const same = { complete: vi.fn().mockResolvedValue(reply({ groups: [{ name: "client crm", description: "", pages: [1, 2, 3] }] })) };
    await gapPass(t as never, { model: same, name: "m" });
    expect(t.topicCreate).toHaveBeenCalledWith("client crm", "", ["x", "y", "z"]);
  });

  it("never makes a topic for a group the model marks personal", async () => {
    const gap = [pg("x", "Gran's visit"), pg("y", "Gran's birthday"), pg("z", "Gran's garden")];
    const s = store([], { topicGapClaim: vi.fn().mockResolvedValue({ min: 3, pages: gap }) });
    const model = { complete: vi.fn().mockResolvedValue(reply({ groups: [{ name: "Gran", description: "", personal: true, pages: [1, 2, 3] }] })) };
    await gapPass(s as never, { model, name: "m" });
    expect(s.topicCreate).not.toHaveBeenCalled();
    expect(model.complete.mock.calls[0]![1]).toContain('"personal": true|false');
  });
});

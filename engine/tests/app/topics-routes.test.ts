import { expectNoRetiredWords } from "./words.js";
import { describe, expect, it, vi } from "vitest";
import { Hono } from "hono";
import { admin } from "../../src/app/settings-routes.js";
import { addTopicRoutes } from "../../src/app/topics-routes.js";
import type { TopicsStore } from "../../src/app/topics-store.js";
import { ASSERT, OWNER, PAGE_ID, client, createScreens, csrfIn } from "./fakes.js";

const CATALOGUE = {
  topics: [
    { slug: "client-work", name: "Client <Work>", description: "Projects for clients.", personal: false, created_by: "curator", pages: 4, private_pages: 1, sensitive: true, shared_with: [] },
    { slug: "team", name: "Team", description: "Shared with the team.", personal: false, created_by: "owner", pages: 2, sensitive: true, shared_with: ["Rita Fenn"] },
    { slug: "open", name: "Open", description: "Every admin sees it.", personal: false, created_by: "owner", pages: 0, sensitive: false, shared_with: [] },
    { slug: "personal", name: "Personal", description: "Family.", personal: true, created_by: "owner", pages: 1, sensitive: true, shared_with: [] },
  ],
  unfiled: 410, personal_pages: 1, private_kept_off: 3, curator_made: 1, cap: 15, triage_model: "openai-gpt-oss-120b", backfill: null,
};

function world() {
  const screens = createScreens();
  const topics = {
    catalogue: vi.fn().mockResolvedValue(CATALOGUE),
    pages: vi.fn().mockResolvedValue([{ id: PAGE_ID, title: "Larkspur Mills", drawer: "organisations", topics: ["client-work"], private: true }]),
    move: vi.fn().mockResolvedValue(true),
    rename: vi.fn().mockResolvedValue(undefined),
    merge: vi.fn(async (_e: string, _f: string, _i: string, code?: string) => (code
      ? { status: "applied" as const, summary: "Merged: 4 pages moved." }
      : { status: "confirmation_required" as const, preview: "Merge the topic \"Client <Work>\" into \"Team\". 4 pages move; 1 of them are private.", confirm_code: "a".repeat(32), expires_at: "", next_step: "" })),
    clearPrivate: vi.fn().mockResolvedValue(true),
    remove: vi.fn().mockResolvedValue(4),
    setPersonal: vi.fn().mockResolvedValue(undefined),
    backfill: vi.fn().mockResolvedValue("req-1"),
    stuckItems: vi.fn().mockResolvedValue([{ id: PAGE_ID, title: "Quarterly <review>", source: "gmail", tries: 8, received_at: "2026-11-20T09:00:00Z" }]),
    retryItems: vi.fn().mockResolvedValue(1),
  } satisfies Record<keyof TopicsStore, unknown>;
  const routes = new Hono();
  addTopicRoutes(routes, (h) => admin(() => screens.deps, h), topics);
  const app = new Hono();
  app.route("/setup", routes);
  return { ...screens, topics, http: client(app) };
}

describe("the Topics screen", () => {
  it("is for administrators only (the database then lets only the owner through)", async () => {
    const w = world();
    expect((await w.http.get("/setup/topics")).status).toBe(401);
    expect((await w.http.get("/setup/topics", ASSERT.reader)).status).toBe(403);
    expect(w.topics.catalogue).not.toHaveBeenCalled();
  });

  it("lists each topic with what belongs there, page count, who it is shared with and who made it, escaped", async () => {
    const w = world();
    const html = await (await w.http.get("/setup/topics", ASSERT.owner)).text();
    expect(html).toContain("Client &lt;Work&gt;");
    expect(html).toContain("Projects for clients.");
    expect(html).toContain("<td>only you</td>");
    expect(html).toContain("Rita Fenn");
    expect(html).toContain("<td>every administrator</td>");
    expect(html).toContain("1 private");
    expect(html).toContain("<td>curator</td>");
    expect(html).toContain("Pages filed as personal");
    expect(html).toContain("410 pages have no topic yet");
    expect(html).toContain("3 private items could not update shared pages; change the source rule to non-private to let them.");
    expect(html).not.toMatch(/<script/i);
    expect(w.topics.catalogue).toHaveBeenCalledWith(OWNER);
  });

  it("lists a topic's pages with a move form, and moves one (a correction the curator learns from)", async () => {
    const w = world();
    const html = await (await w.http.get("/setup/topics/pages?topic=client-work", ASSERT.owner)).text();
    expect(html).toContain("Larkspur Mills");
    expect(html).toContain("Team (shared)");
    expect(html).toContain("Open (shared)");
    expect(html).toContain("private: only you see it");
    expect(html).toContain("Merge into");
    const csrf = csrfIn(html);
    const res = await w.http.post("/setup/topics/move", { csrf, page_id: PAGE_ID, from: "client-work", to: "team" }, ASSERT.owner);
    expect(res.status).toBe(200);
    expect(w.topics.move).toHaveBeenCalledWith(OWNER, PAGE_ID, "client-work", "team");
    await w.http.post("/setup/topics/move", { csrf, page_id: PAGE_ID, from: "client-work", to: "" }, ASSERT.owner);
    expect(w.topics.move).toHaveBeenLastCalledWith(OWNER, PAGE_ID, "client-work", null);
  });

  it("refuses bad input and a post without the form token", async () => {
    const w = world();
    const csrf = csrfIn(await (await w.http.get("/setup/topics", ASSERT.owner)).text());
    expect((await w.http.post("/setup/topics/move", { csrf, page_id: "nope", to: "team" }, ASSERT.owner)).status).toBe(400);
    expect((await w.http.post("/setup/topics/rename", { csrf, topic: "team", name: "" }, ASSERT.owner)).status).toBe(400);
    expect((await w.http.post("/setup/topics/delete", { csrf, topic: "team" }, ASSERT.owner)).status).toBe(400);
    expect((await w.http.post("/setup/topics/move", { page_id: PAGE_ID, to: "team" }, ASSERT.owner)).status).toBe(403);
    expect((await w.http.get("/setup/topics/pages?topic=Bad Topic", ASSERT.owner)).status).toBe(404);
    expect(w.topics.move).not.toHaveBeenCalled();
    expect(w.topics.remove).not.toHaveBeenCalled();
  });

  it("renames, merges, deletes (with the box ticked) and marks a topic personal", async () => {
    const w = world();
    const csrf = csrfIn(await (await w.http.get("/setup/topics", ASSERT.owner)).text());
    await w.http.post("/setup/topics/rename", { csrf, topic: "team", name: "Team Work", description: "Ours." }, ASSERT.owner);
    expect(w.topics.rename).toHaveBeenCalledWith(OWNER, "team", "Team Work", "Ours.");
    const preview = await (await w.http.post("/setup/topics/merge", { csrf, topic: "client-work", into: "team" }, ASSERT.owner)).text();
    expect(preview).toContain("1 of them are private");
    expect(preview).toContain("Client &lt;Work&gt;");
    expect(w.topics.merge).toHaveBeenCalledWith(OWNER, "client-work", "team", undefined);
    const merged = await w.http.post("/setup/topics/merge", { csrf: csrfIn(preview), topic: "client-work", into: "team", confirm_code: "a".repeat(32) }, ASSERT.owner);
    expect(await merged.text()).toContain("4 pages moved");
    expect(w.topics.merge).toHaveBeenLastCalledWith(OWNER, "client-work", "team", "a".repeat(32));
    expect((await w.http.post("/setup/topics/merge", { csrf, topic: "client-work", into: "team", confirm_code: "zz" }, ASSERT.owner)).status).toBe(400);
    const del = await w.http.post("/setup/topics/delete", { csrf, topic: "client-work", confirm: "yes" }, ASSERT.owner);
    expect(await del.text()).toMatch(/will not make it again/);
    await w.http.post("/setup/topics/personal", { csrf, topic: "team", personal: "yes" }, ASSERT.owner);
    expect(w.topics.setPersonal).toHaveBeenCalledWith(OWNER, "team", true);
  });

  it("shows the cost of filing existing pages first, and asks the curator only after the explicit yes", async () => {
    const w = world();
    const csrf = csrfIn(await (await w.http.get("/setup/topics", ASSERT.owner)).text());
    const preview = await w.http.post("/setup/topics/backfill", { csrf, limit: "50" }, ASSERT.owner);
    const html = await preview.text();
    expect(html).toContain("File 50 pages?");
    expect(html).toMatch(/3 calls/);
    expect(html).toContain("Dry run first (changes nothing)");
    expect(html).toMatch(/Cost: <strong>about \$0\.\d{4}<\/strong>/);
    expect(html).toContain("Only the pages' topics change");
    expect(w.topics.backfill).not.toHaveBeenCalled();
    const yes = await w.http.post("/setup/topics/backfill", { csrf: csrfIn(html), limit: "50", confirm: "yes" }, ASSERT.owner);
    expect(yes.status).toBe(200);
    expect(w.topics.backfill).toHaveBeenCalledWith(OWNER, 50, false);
    expect((await w.http.post("/setup/topics/backfill", { csrf, limit: "5000" }, ASSERT.owner)).status).toBe(400);
  });

  it("asks for a dry run that changes nothing, and shows its plan once done (0090)", async () => {
    const w = world();
    const csrf = csrfIn(await (await w.http.get("/setup/topics", ASSERT.owner)).text());
    const dry = await w.http.post("/setup/topics/backfill", { csrf, limit: "400", confirm: "dry" }, ASSERT.owner);
    expect(await dry.text()).toContain("dry run over up to 400 pages");
    expect(w.topics.backfill).toHaveBeenCalledWith(OWNER, 400, true);
    w.topics.catalogue.mockResolvedValue({ ...CATALOGUE, unfit: 7, min_pages: 3, backfill: {
      requested_at: "2026-11-29T10:00:00Z", finished_at: "2026-11-29T10:05:00Z", dry_run: true, plan: {
        pages_read: 395, partial: false, personal: 4, unfit: 21, usd: 0.0312, min_pages: 3,
        to_topics: [{ slug: "client-work", name: "Client Work", pages: 40 }],
        themes: [{ name: "Infrastructure", description: "Servers and job runners.", pages: 60, would_create: true },
                 { name: "Tea", description: "Tea.", pages: 2, would_create: false }],
        assignments: [{ title: "Job runner retry settings", topics: ["Infrastructure (new)"] }],
      } } });
    const html = await (await w.http.get("/setup/topics", ASSERT.owner)).text();
    expect(html).toContain("Dry run: 395 pages read.");
    expect(html).toContain("21 would fit nothing yet");
    expect(html).toContain("<td>Infrastructure</td>");
    expect(html).toContain("would be made");
    expect(html).toContain("too few pages");
    expect(html).toContain("Job runner retry settings: Infrastructure (new)");
    expect(html).toContain("7 pages fit no topic yet");
    w.topics.catalogue.mockResolvedValue({ ...CATALOGUE, backfill: {
      requested_at: "2026-11-29T11:00:00Z", finished_at: "2026-11-29T11:05:00Z", dry_run: false, filed: 380,
      plan: { from_dry_run: "req-dry", reused: 390, redecided: 5, themes: [] } } });
    const live = await (await w.http.get("/setup/topics", ASSERT.owner)).text();
    expect(live).toContain("390 pages followed the dry run's plan; 5 were decided again (new or changed since).");
  });

  it("shows items waiting to be sorted and the ones stuck after 8 tries, with a way to try them again", async () => {
    const w = world();
    w.topics.catalogue.mockResolvedValue({ ...CATALOGUE, items_waiting: 3, items_stuck: 1 });
    const html = await (await w.http.get("/setup/topics", ASSERT.owner)).text();
    expect(html).toContain("3 items waiting to be sorted; 1 stuck after 8 tries.");
    expect(html).toContain('href="/setup/topics/stuck"');
    const quiet = await (await world().http.get("/setup/topics", ASSERT.owner)).text();
    expect(quiet).not.toContain("waiting to be sorted");
    const list = await (await w.http.get("/setup/topics/stuck", ASSERT.owner)).text();
    expect(list).toContain("Quarterly &lt;review&gt;");
    expect(list).toContain("Try again");
    expect(list).toContain("Try all again");
    const one = await w.http.post("/setup/topics/retry", { csrf: csrfIn(list), item_id: PAGE_ID }, ASSERT.owner);
    expect(one.status).toBe(200);
    expect(w.topics.retryItems).toHaveBeenCalledWith(OWNER, PAGE_ID);
    await w.http.post("/setup/topics/retry", { csrf: csrfIn(list), all: "yes" }, ASSERT.owner);
    expect(w.topics.retryItems).toHaveBeenCalledWith(OWNER, null);
    expect((await w.http.post("/setup/topics/retry", { csrf: csrfIn(list), item_id: "x" }, ASSERT.owner)).status).toBe(400);
  });

  it("lets the owner make a private page follow its topics, by an explicit click", async () => {
    const w = world();
    const html = await (await w.http.get("/setup/topics/pages?topic=client-work", ASSERT.owner)).text();
    expect(html).toContain("Let its topics share it");
    const res = await w.http.post("/setup/topics/private", { csrf: csrfIn(html), page_id: PAGE_ID }, ASSERT.owner);
    expect(res.status).toBe(200);
    expect(w.topics.clearPrivate).toHaveBeenCalledWith(OWNER, PAGE_ID);
    expect((await w.http.post("/setup/topics/private", { csrf: csrfIn(html), page_id: "x" }, ASSERT.owner)).status).toBe(400);
  });
});

describe("no retired words on Topics", () => {
  it("the list, a topic's pages and the stuck list read in plain words (a team topic's own short name is shown there)", async () => {
    for (const url of ["/setup/topics", "/setup/topics/pages?topic=client-work", "/setup/topics/stuck"]) {
      const res = await world().http.get(url, ASSERT.owner);
      expect(res.status, url).toBe(200);
      expectNoRetiredWords(await res.text(), url);
    }
  });
});

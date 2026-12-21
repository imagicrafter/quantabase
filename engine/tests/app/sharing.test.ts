import { shown } from "../shown.js";
import { expectNoRetiredWords } from "./words.js";
import { describe, it, expect } from "vitest";
import { Hono } from "hono";
import { makeOwnerRoutes } from "../../src/app/owner-routes.js";
import { AppMissingFunctionError, type Row } from "../../src/app/store.js";
import { sharingAvailable } from "../../src/app/sharing-support.js";
import { loadTopicNames, topicName } from "../../src/app/topic-names.js";
import { detailsHtml } from "../../src/app/page-view.js";
import { targetOptions } from "../../src/app/sources-view.js";
import { viewerMayOpen } from "../../src/app/viewer-gate.js";
import { ASSERT, READER, client, createScreens, csrfIn } from "./fakes.js";

const VIC = "viewer@example.com";
const VIEWER = "assert.viewer";
const BEA = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const SLUG = "t-0123456789ab";
const HELD = "t-ba9876543210";

const MINE: Row = {
  can_manage: true,
  topics: [
    { topic: SLUG, name: "Clients <b>", description: "Acme work", pages: 3, not_shared: 1, shared_with: [{ id: BEA, name: "Bea <Two>" }] },
  ],
};
const HELD_TOPICS: Row[] = [{ topic: HELD, name: "Ops", owner_name: "Ona Owner", owner_handle: "ona", pages: 2 }];
const PEOPLE: Row[] = [
  { id: BEA, name: "Bea <Two>", email: "bea@example.com", kind: "Member" },
  { id: "dddddddd-dddd-4ddd-8ddd-dddddddddddd", name: "Dan Four", email: "dan@example.com", kind: "Member" },
];

type Over = { readonly old?: boolean; readonly changed?: boolean; readonly canManage?: boolean };

function world(over: Over = {}) {
  const base = createScreens();
  const calls: { fn: string; args: unknown[] }[] = [];
  const rec = (fn: string, ...args: unknown[]) => { calls.push({ fn, args }); };
  const missing = (fn: string) => async (): Promise<never> => { throw new AppMissingFunctionError(fn); };
  const mine: Row = over.canManage === false ? { can_manage: false, topics: [] } : MINE;
  const sharing = over.old
    ? { topicNames: missing("app_topic_names"), myTopics: missing("app_my_topics"), sharedTopics: missing("app_shared_topics") }
    : {
        topicNames: async () => ({ [SLUG]: "Clients <b>", [HELD]: "Ops (Ona Owner)" }),
        myTopics: async () => mine,
        sharedTopics: async () => HELD_TOPICS,
        sharingPeople: async () => PEOPLE,
        addMyTopic: async (...a: unknown[]) => { rec("add", ...a); return { topic: SLUG }; },
        renameMyTopic: async (...a: unknown[]) => { rec("rename", ...a); return {}; },
        removeMyTopicPreview: async () => ({ topic: SLUG, name: "Clients <b>", shares: 1, pages: 3, items: 2, rules: 1 }),
        removeMyTopic: async (...a: unknown[]) => { rec("remove", ...a); return { shares: 1 }; },
        notSharedPages: async () => ({ total: 1, rows: [{ id: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee", title: "Mail <x>", drawer: "notes", updated_at: "2026-12-01T00:00:00Z", reason: "private mail" }] }),
        shareTopicPreview: async (...a: unknown[]) => {
          rec("preview", ...a);
          return { person: { id: BEA, name: "Bea <Two>", kind: "Member" }, already: false, readable_total: 2, blocked_total: 1, rows: [{ id: "ffffffff-ffff-4fff-8fff-ffffffffffff", title: "Plan", drawer: "notes", updated_at: "2026-12-01T00:00:00Z" }] };
        },
        shareTopic: async (...a: unknown[]) => { rec("share", ...a); return over.changed ? { changed: true, readable_total: 5 } : { shared: true }; },
        shareTopicSearch: async () => ({ total: 1, rows: [] }),
        stopTopicShare: async (...a: unknown[]) => { rec("stop", ...a); return {}; },
        leaveSharedTopic: async (...a: unknown[]) => { rec("leave", ...a); return {}; },
      };
  const store = {
    ...base.fake.store,
    whoami: async (email: string) =>
      email === VIC ? { role: "viewer", pending_reviews: 0, flagged: 0, pages: 0 } : base.fake.store.whoami(email),
    knowledgeTree: (email: string) => base.fake.store.knowledgeTree(email === VIC ? READER : email),
    ...sharing,
  } as typeof base.deps.store;
  const deps = {
    ...base.deps,
    store,
    guard: { ...base.deps.guard, verify: async (a: string, aud: string, team: string) => (a === VIEWER ? { email: VIC } : base.deps.guard.verify(a, aud, team)) },
  } as typeof base.deps;
  const app = new Hono();
  app.route("/app", makeOwnerRoutes(() => deps));
  return { calls, deps, http: client(app) };
}

const text = (r: Response) => r.text();

async function token(w: ReturnType<typeof world>, who: string): Promise<string> {
  return csrfIn(await text(await w.http.get("/app/sharing", who)));
}

describe("Sharing screen", () => {
  it("shows my topics with names, who has them, and Shared with me; escapes every name", async () => {
    const html = await text(await world().http.get("/app/sharing", ASSERT.reader));
    expect(shown(html)).toContain("Your pages are yours. You share a topic with people. Until you do, only you see it.");
    expect(html).not.toContain("Clients <b>");
    expect(html).toContain("Clients &lt;b&gt;");
    expect(html).toContain("Bea &lt;Two&gt;");
    expect(shown(html)).toContain("3 pages");
    expect(shown(html)).toContain("1 page in this topic is not shared");
    expect(shown(html)).toContain("Ops");
    expect(shown(html)).toContain("from Ona Owner");
    expect(html).not.toContain(SLUG.replace("t-", "t-") + "</");
  });

  it("is in the menu when the database has it, and gone (no error) on an old database", async () => {
    const yes = await text(await world().http.get("/app/sharing", ASSERT.reader));
    expect(yes).toContain('href="/app/sharing"');
    const old = world({ old: true });
    const page = await old.http.get("/app/knowledge", ASSERT.reader);
    expect(page.status).toBe(200);
    expect(await text(page)).not.toContain('href="/app/sharing"');
    const direct = await old.http.get("/app/sharing", ASSERT.reader);
    expect(direct.status).toBe(503);
    expect(shown(await text(direct))).toContain("Database update needed");
  });

  it("gives a Viewer only the lower part, and lets a Viewer leave but nothing else", async () => {
    const w = world({ canManage: false });
    const html = await text(await w.http.get("/app/sharing", VIEWER));
    expect(shown(html)).toContain("Shared with me");
    expect(shown(html)).not.toContain("New topic");
    expect(viewerMayOpen("GET", "/app/sharing")).toBe(true);
    expect(viewerMayOpen("POST", "/app/sharing/leave")).toBe(true);
    expect(viewerMayOpen("POST", "/app/sharing/new")).toBe(false);
    expect(viewerMayOpen("POST", `/app/sharing/${SLUG}/share`)).toBe(false);
    expect((await w.http.post("/app/sharing/new", { csrf: "x", name: "Nope" }, VIEWER)).status).toBe(403);
  });

  it("shares in two steps: the list first, nothing shared until the confirm, with the count the owner saw", async () => {
    const w = world();
    const picker = await text(await w.http.get(`/app/sharing/${SLUG}/share`, ASSERT.reader));
    expect(picker).toContain("dddddddd-dddd-4ddd-8ddd-dddddddddddd");
    expect(picker).not.toContain(`value="${BEA}"`);
    const preview = await text(await w.http.get(`/app/sharing/${SLUG}/share?person=${BEA}`, ASSERT.reader));
    expect(preview).toContain("will be able to read <strong>2</strong> of your pages");
    expect(preview).toContain("Search as Bea &lt;Two&gt;");
    expect(w.calls.some((c) => c.fn === "share")).toBe(false);
    const res = await w.http.post(`/app/sharing/${SLUG}/share`, { csrf: csrfIn(preview), person: BEA, confirm: "2" }, ASSERT.reader);
    expect(res.status).toBe(303);
    expect(w.calls.find((c) => c.fn === "share")?.args.slice(1)).toEqual([SLUG, BEA, 2]);
  });

  it("shows the list again and shares nothing when the database says it changed", async () => {
    const w = world({ changed: true });
    const t = await token(w, ASSERT.reader);
    const res = await w.http.post(`/app/sharing/${SLUG}/share`, { csrf: t, person: BEA, confirm: "2" }, ASSERT.reader);
    expect(res.status).toBe(200);
    expect(shown(await text(res))).toContain("changed since you looked");
  });

  it("refuses a form without the page's token, and a topic that is not mine looks the same as a made-up one", async () => {
    const w = world();
    expect((await w.http.post(`/app/sharing/${SLUG}/share`, { csrf: "bad", person: BEA, confirm: "2" }, ASSERT.reader)).status).toBe(403);
    expect((await w.http.get(`/app/sharing/${HELD}/share`, ASSERT.reader)).status).toBe(404);
    expect((await w.http.get("/app/sharing/t-000000000000/share", ASSERT.reader)).status).toBe(404);
    expect((await w.http.get("/app/sharing/NOT%20A%20SLUG/rename", ASSERT.reader)).status).toBe(404);
    expect(w.calls.length).toBe(0);
  });

  it("makes, renames, stops and removes (remove asks first)", async () => {
    const w = world();
    const t = await token(w, ASSERT.reader);
    expect((await w.http.post("/app/sharing/new", { csrf: t, name: "Acme", description: "d" }, ASSERT.reader)).status).toBe(303);
    expect((await w.http.post(`/app/sharing/${SLUG}/rename`, { csrf: t, name: "New", description: "" }, ASSERT.reader)).status).toBe(303);
    expect((await w.http.post(`/app/sharing/${SLUG}/stop`, { csrf: t, person: BEA }, ASSERT.reader)).status).toBe(303);
    const ask = await text(await w.http.get(`/app/sharing/${SLUG}/remove`, ASSERT.reader));
    expect(shown(ask)).toContain("Sharing stops for 1 person");
    expect(shown(ask)).toContain("1 source rule names this topic and will stop filing.");
    expect((await w.http.post(`/app/sharing/${SLUG}/remove`, { csrf: t }, ASSERT.reader)).status).toBe(400);
    expect((await w.http.post(`/app/sharing/${SLUG}/remove`, { csrf: t, confirm: "yes" }, ASSERT.reader)).status).toBe(303);
    expect(w.calls.map((c) => c.fn)).toEqual(["add", "rename", "stop", "remove"]);
  });

  it("leaves a topic someone shared, after a confirm page", async () => {
    const w = world();
    const ask = await text(await w.http.get(`/app/sharing/leave?topic=${HELD}`, ASSERT.reader));
    expect(shown(ask)).toContain('Leave "Ops"?');
    const res = await w.http.post("/app/sharing/leave", { csrf: csrfIn(ask), topic: HELD }, ASSERT.reader);
    expect(res.status).toBe(303);
    expect(w.calls.find((c) => c.fn === "leave")?.args[1]).toBe(HELD);
    expect((await w.http.get(`/app/sharing/leave?topic=${SLUG}`, ASSERT.reader)).status).toBe(404);
  });
});

describe("topic names", () => {
  it("shows the name where there is one and the slug otherwise", () => {
    expect(topicName({ a: "Alpha" }, "a")).toBe("Alpha");
    expect(topicName({ a: "Alpha" }, "b")).toBe("b");
    expect(topicName(undefined, "b")).toBe("b");
  });

  it("is empty on an old database or a failing one, never an error", async () => {
    expect(await loadTopicNames({}, "x@example.com")).toEqual({});
    expect(await loadTopicNames({ topicNames: async () => { throw new Error("down"); } }, "x@example.com")).toEqual({});
  });

  it("remembers a yes, and asks again after a no only once the wait is over", async () => {
    let n = 0;
    const store = { topicNames: async () => { n += 1; throw new AppMissingFunctionError("app_topic_names"); } };
    const t0 = 1_000_000;
    expect(await sharingAvailable(store, "x@example.com", t0)).toBe(false);
    expect(await sharingAvailable(store, "x@example.com", t0 + 1000)).toBe(false);
    expect(n).toBe(1);
    expect(await sharingAvailable(store, "x@example.com", t0 + 61_000)).toBe(false);
    expect(n).toBe(2);
  });

  it("shows names, not slugs, in the rule picker and on a page's Topics chips (and escapes them)", () => {
    const names = { [SLUG]: "Clients <b>" };
    const opts = targetOptions([SLUG, "team"], `topic:${SLUG}`, names);
    expect(opts).toContain(`<option value="topic:${SLUG}" selected>Clients &lt;b&gt;</option>`);
    expect(opts).toContain('<option value="topic:team">team</option>');
    const details = detailsHtml({ id: "p", title: "T", drawer: "notes", topics: [SLUG, "team"] }, undefined, undefined, names);
    expect(details).toContain("Clients &lt;b&gt;");
    expect(details).not.toContain(`>${SLUG}<`);
  });
});

describe("no retired words or slugs on the sharing screens", () => {
  it("renders every Sharing screen as an Engine owner, a Member and a Viewer", async () => {
    const urls = ["/app", "/app/knowledge", "/app/sharing", `/app/sharing/${SLUG}/share`, `/app/sharing/${SLUG}/rename`, `/app/sharing/${SLUG}/remove`, `/app/sharing/${SLUG}/not-shared`, `/app/sharing/leave?topic=${HELD}`];
    for (const [who, label] of [[ASSERT.owner, "owner"], [ASSERT.reader, "member"]] as const) {
      for (const url of urls) {
        const res = await world().http.get(url, who as never);
        expect(res.status, `${label} ${url}`).toBe(200);
        expectNoRetiredWords(await res.text(), `${label} ${url}`);
      }
    }
    // A Viewer: only the lower part of Sharing and Leave (the real database gives a Viewer no topics of their own).
    const vw = world({ canManage: false });
    for (const url of ["/app", "/app/sharing", `/app/sharing/leave?topic=${HELD}`]) {
      const res = await vw.http.get(url, VIEWER as never);
      expect(res.status, `viewer ${url}`).toBe(200);
      expectNoRetiredWords(await res.text(), `viewer ${url}`);
    }
  });
});

import { shown } from "../shown.js";
import { expectNoRetiredWords } from "./words.js";
import { describe, it, expect } from "vitest";
import { Hono } from "hono";
import { makeOwnerRoutes } from "../../src/app/owner-routes.js";
import { makeSettingsRoutes } from "../../src/app/settings-routes.js";
import { AppMissingFunctionError, type Row, type SharedQuery } from "../../src/app/store.js";
import { ASSERT, OTHER_PAGE_ID, PAGE_ID, READER, client, createScreens } from "./fakes.js";

const VIC = "viewer@example.com";
const VIEWER = "assert.viewer";
const SHARED_ID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const FRIEND_ID = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const GONE_ID = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";

const TREE: Row = {
  people: [
    { handle: "ona", name: "Ona Owner", pages: 14, newest: "2026-12-01T00:00:00Z", topics: [{ topic: "clients", name: "Clients", pages: 14 }] },
    { handle: "dan", name: "Dan <Other>", pages: 2, newest: "2026-11-01T00:00:00Z", topics: [{ topic: "ops", name: "Ops", pages: 2 }] },
  ],
};

const SHARED_PAGE: Row = {
  id: SHARED_ID, key: "acme-shared.com", drawer: "organisations", template: "organisation", title: "Shared <Acme>",
  description: "A shared client", fields: { role: "client" }, body: "See [[friend.com]] and [[secret.com]] and [[mine.com]].",
  status: "current", reviewed: "2026-12-03T00:00:00Z", updated_at: "2026-12-01T00:00:00Z", owner_handle: "ona", owner_name: "Ona Owner",
  topics: ["clients"], related: ["friend.com", "secret.com"],
};

const LINKS: Row[] = [
  { key: "friend.com", id: FRIEND_ID, title: "Friend", drawer: "organisations", own: false, shared: true },
  { key: "mine.com", id: PAGE_ID, title: "Mine", drawer: "organisations", own: true, shared: false },
];

type Over = {
  readonly tree?: Row | (() => Promise<Row>);
  readonly omit?: boolean;
};

/** The usual screens plus a Member and a Viewer who share the same shared pages. */
function world(over: Over = {}) {
  const base = createScreens();
  const calls: { fn: string; args: unknown[] }[] = [];
  const rec = (fn: string, ...args: unknown[]) => calls.push({ fn, args });
  const asMember = (email: string) => (email === VIC ? READER : email);
  const tree = async (): Promise<Row> => (typeof over.tree === "function" ? over.tree() : over.tree ?? TREE);
  const shared = over.omit
    ? {}
    : {
        sharedTree: async (email: string) => {
          rec("sharedTree", email);
          return tree();
        },
        sharedPages: async (email: string, q: SharedQuery) => {
          rec("sharedPages", email, q);
          const rows = [{ id: SHARED_ID, title: "Shared <Acme>", description: "A shared client", drawer: "organisations", owner_handle: "ona", owner_name: "Ona Owner", topics: ["clients"], updated_at: "2026-12-01T00:00:00Z" }];
          return { total: q.limit < 11 && q.query ? 25 : 1, rows };
        },
        sharedPage: async (email: string, id: string) => {
          rec("sharedPage", email, id);
          return id === SHARED_ID ? SHARED_PAGE : null;
        },
        sharedLinks: async (email: string, keys: readonly string[]) => {
          rec("sharedLinks", email, keys);
          return LINKS.filter((l) => keys.includes(String(l["key"])));
        },
      };
  const store = {
    ...base.fake.store,
    whoami: async (email: string) =>
      email === VIC ? { role: "viewer", pending_reviews: 0, flagged: 0, pages: 0 } : base.fake.store.whoami(email),
    knowledgeTree: (email: string) => base.fake.store.knowledgeTree(asMember(email)),
    pageView: (email: string, id: string) => base.fake.store.pageView(asMember(email), id),
    pageLinks: (email: string, id: string) => base.fake.store.pageLinks(asMember(email), id),
    history: (email: string, id: string) => base.fake.store.history(asMember(email), id),
    shareState: (email: string, id: string) => base.fake.store.shareState(asMember(email), id),
    pages: (email: string, q: string | null) => base.fake.store.pages(asMember(email), q),
    ...shared,
  } as typeof base.deps.store;
  const deps = {
    ...base.deps,
    store,
    guard: {
      ...base.deps.guard,
      verify: async (assertion: string, audience: string, team: string) =>
        assertion === VIEWER ? { email: VIC } : base.deps.guard.verify(assertion, audience, team),
    },
  } as typeof base.deps;
  const app = new Hono();
  app.route("/app", makeOwnerRoutes(() => deps));
  app.route("/setup", makeSettingsRoutes(() => deps));
  return { ...base, deps, calls, http: client(app) };
}

const text = async (res: Response) => res.text();

describe("Shared with me: the Reading room front page", () => {
  it("shows one line per person, newest first, with the topics and the count", async () => {
    const w = world();
    const html = await text(await w.http.get("/app/knowledge", ASSERT.reader));
    expect(shown(html)).toContain("Shared with me");
    expect(shown(html)).toContain("Ona Owner");
    expect(shown(html)).toMatch(/Ona Owner<\/a> <span class="hint">Clients · 14 pages/);
    expect(html).toContain('href="/app/shared?owner=ona"');
    expect(html.indexOf("Ona Owner")).toBeLessThan(html.indexOf("Dan &lt;Other&gt;"));
    expect(html).not.toContain("Dan <Other>");
  });

  it("shows nothing for a Member when nothing is shared, and one plain line for a Viewer", async () => {
    const w = world({ tree: { people: [] } });
    const member = await text(await w.http.get("/app/knowledge", ASSERT.reader));
    expect(shown(member)).not.toContain("Shared with me");
    expect(shown(member)).not.toContain("Pages shared with you appear here.");
    const viewer = await text(await w.http.get("/app/knowledge", VIEWER));
    expect(shown(viewer)).toContain("Pages shared with you appear here.");
    expect(shown(viewer)).not.toContain("Shared with me");
  });

  it("works on an old database: no part, no error (a function missing, or no function at all)", async () => {
    const old = world({ tree: async () => { throw new AppMissingFunctionError("app_shared_tree"); } });
    const a = await old.http.get("/app/knowledge", ASSERT.reader);
    expect(a.status).toBe(200);
    expect(shown(await text(a))).not.toContain("Shared with me");
    const none = world({ omit: true });
    expect((await none.http.get("/app/knowledge", ASSERT.reader)).status).toBe(200);
    expect((await none.http.get("/app/knowledge", VIEWER)).status).toBe(200);
    const list = await none.http.get("/app/shared", ASSERT.reader);
    expect(list.status).toBe(503);
    expect(await text(list)).toContain("Database update needed");
  });

  it("makes no shared call on a page screen, and none on the front page's search when nothing is shared", async () => {
    const w = world({ tree: { people: [] } });
    await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader);
    expect(w.calls.some((c) => c.fn.startsWith("shared"))).toBe(false);
    await w.http.get("/app/knowledge?q=acme", ASSERT.reader);
    expect(w.calls.map((c) => c.fn)).toEqual(["sharedTree"]);
  });

  it("puts a Shared with me group under the person's own results, with one extra call, when something is shared", async () => {
    const w = world();
    const html = await text(await w.http.get("/app/knowledge?q=acme", ASSERT.reader));
    const own = html.indexOf("Acme &lt;Corp&gt;");
    const group = html.indexOf("Shared with me");
    expect(own).toBeGreaterThan(-1);
    expect(group).toBeGreaterThan(own);
    expect(html).toContain(`href="/app/shared/${SHARED_ID}"`);
    expect(html).toContain("Shared by Ona Owner");
    expect(html).toContain('href="/app/shared?q=acme"');
    expect(shown(html)).toContain("See all 25 shared matches");
    expect(w.calls.filter((c) => c.fn === "sharedPages")).toHaveLength(1);
    expect((w.calls.find((c) => c.fn === "sharedPages")?.args[1] as SharedQuery).query).toBe("acme");
  });
});

describe("Shared with me: the list", () => {
  it("lists the pages with the owner and topic, escaped, and passes the filters to the store", async () => {
    const w = world();
    const res = await w.http.get("/app/shared?owner=ona&topic=clients&q=acme&sort=title&p=2", ASSERT.reader);
    expect(res.status).toBe(200);
    const html = await text(res);
    expect(html).toContain(`href="/app/shared/${SHARED_ID}"`);
    expect(html).toContain("Shared &lt;Acme&gt;");
    expect(html).not.toContain("Shared <Acme>");
    expect(html).toContain("Ona Owner");
    const q = w.calls.find((c) => c.fn === "sharedPages")?.args[1] as SharedQuery;
    expect(q).toEqual({ owner: "ona", topic: "clients", query: "acme", sort: "title", offset: 50, limit: 50 });
    expect(shown(html)).toContain("Everyone");
    expect(shown(html)).toContain("All topics");
  });

  it("ignores a bad filter value instead of passing it on", async () => {
    const w = world();
    await w.http.get("/app/shared?owner=%27%3B%20drop&topic=A%20B&sort=evil&p=-3", ASSERT.reader);
    const q = w.calls.find((c) => c.fn === "sharedPages")?.args[1] as SharedQuery;
    expect(q).toEqual({ owner: null, topic: null, query: null, sort: "updated", offset: 0, limit: 50 });
  });

  it("says Nothing matches for an empty search and the plain line for an empty list", async () => {
    const w = world();
    w.deps.store.sharedPages = async () => ({ total: 0, rows: [] });
    expect(shown(await text(await w.http.get("/app/shared?q=zzz", ASSERT.reader)))).toContain("Nothing matches.");
    expect(shown(await text(await w.http.get("/app/shared", ASSERT.reader)))).toContain("Pages shared with you appear here.");
  });
});

describe("Shared with me: one shared page", () => {
  it("reads like a page, says who shared it and where, and has no buttons, sources or history", async () => {
    const w = world();
    const res = await w.http.get(`/app/shared/${SHARED_ID}`, ASSERT.reader);
    expect(res.status).toBe(200);
    const html = await text(res);
    expect(shown(html)).toContain("Shared by Ona Owner in clients.");
    expect(shown(html)).toContain("A shared client");
    expect(shown(html)).toContain("Checked 3 Dec 2026.");
    expect(html).toContain("Shared &lt;Acme&gt;");
    const main = html.slice(html.indexOf("Back to Shared with me"));
    for (const banned of ["/edit", "/pin", "/reviewed", "/share\"", "/history", "Mark as", "More</summary>", "Sources", "Details", "<form"]) {
      expect(main, banned).not.toContain(banned);
    }
  });

  it("links a key the person can read, and shows the rest as plain text with no link", async () => {
    const w = world();
    const html = await text(await w.http.get(`/app/shared/${SHARED_ID}`, ASSERT.reader));
    expect(html).toContain(`<a class="wikilink" href="/app/shared/${FRIEND_ID}">friend.com</a>`);
    expect(html).toContain(`<a class="wikilink" href="/app/pages/${PAGE_ID}">mine.com</a>`);
    expect(html).toContain("secret.com");
    expect(html).not.toMatch(/href="[^"]*secret/);
    expect(html).not.toContain("/app/open?key=");
    // ... in the Related list too
    expect(html).toContain(`<a class="chip link" href="/app/shared/${FRIEND_ID}">friend.com</a>`);
    expect(html).toContain('<span class="chip">secret.com</span>');
    // One database call for all the keys.
    const link = w.calls.filter((c) => c.fn === "sharedLinks");
    expect(link).toHaveLength(1);
    expect([...(link[0]?.args[1] as string[])].sort()).toEqual(["friend.com", "mine.com", "secret.com"]);
  });

  it("gives the same answer for a page that does not exist and one the person may not read", async () => {
    const w = world();
    const missing = await w.http.get(`/app/shared/${GONE_ID}`, ASSERT.reader);
    const other = await w.http.get(`/app/shared/${OTHER_PAGE_ID}`, ASSERT.reader);
    const bad = await w.http.get("/app/shared/not-an-id", ASSERT.reader);
    expect([missing.status, other.status, bad.status]).toEqual([404, 404, 404]);
    const bodies = await Promise.all([missing, other, bad].map(text));
    expect(new Set(bodies).size).toBe(1);
    expect(bodies[0]).toContain("There is no such page.");
  });
});

describe("Shared with me: a Viewer", () => {
  it("opens the list and a shared page, and nothing in them writes", async () => {
    const w = world();
    expect((await w.http.get("/app/shared", VIEWER)).status).toBe(200);
    const page = await w.http.get(`/app/shared/${SHARED_ID}`, VIEWER);
    expect(page.status).toBe(200);
    expect(await text(page)).not.toContain("<form");
    const home = await text(await w.http.get("/app", VIEWER));
    expect(shown(home)).toContain("Shared with me");
    expect(shown(home)).not.toContain("Pages shared with you appear here.");
  });

  it("is refused any write to those addresses", async () => {
    const w = world();
    for (const path of ["/app/shared", `/app/shared/${SHARED_ID}`]) {
      const res = await w.http.post(path, { x: "1" }, VIEWER);
      expect([403, 404, 405], path).toContain(res.status);
      expect(w.calls.filter((c) => c.fn === "sharedPage")).toHaveLength(0);
    }
  });
});

describe("no retired words or slugs on Shared with me", () => {
  it("the front page, the list and a shared page, for a Member and a Viewer", async () => {
    for (const [who, label] of [[ASSERT.reader, "member"], [VIEWER, "viewer"]] as const) {
      for (const url of ["/app/knowledge", "/app/shared", "/app"]) {
        const res = await world().http.get(url, who as never);
        expect(res.status, `${label} ${url}`).toBe(200);
        expectNoRetiredWords(await res.text(), `${label} ${url}`);
      }
    }
  });
});

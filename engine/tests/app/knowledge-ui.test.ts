import { shown } from "../shown.js";
import { expectNoRetiredWords } from "./words.js";
import { describe, it, expect } from "vitest";
import { Hono } from "hono";
import { makeOwnerRoutes } from "../../src/app/owner-routes.js";
import { advancedHtml, makeIndexingRoutes } from "../../src/app/indexing-routes.js";
import { makePipelineRoutes } from "../../src/app/pipeline-routes.js";
import { makeSettingsRoutes } from "../../src/app/settings-routes.js";
import { checkedState, editedProperties, lastChangeHtml, pageViewHtml } from "../../src/app/page-view.js";
import { listColumns } from "../../src/app/knowledge-routes.js";
import { fillChrome, roleLabel } from "../../src/app/chrome.js";
import { appLayout } from "../../src/app/html.js";
import { entitySchema } from "../../src/entities/templates.js";
import { AppMissingFunctionError } from "../../src/app/store.js";
import { ASSERT, H64, OWNER, PAGE_ID, READER, client, createScreens, csrfIn } from "./fakes.js";

function world() {
  const screens = createScreens();
  screens.fake.state.templates = ["consulting"];
  const app = new Hono();
  app.route("/app", makeOwnerRoutes(() => screens.deps));
  app.route("/setup", makeSettingsRoutes(() => screens.deps));
  app.route("/setup", makeIndexingRoutes(() => screens.deps));
  app.route("/setup", makePipelineRoutes(() => screens.deps));
  return { ...screens, http: client(app) };
}

const clean = (html: string) => {
  expect(html).not.toMatch(/<script/i);
  expect(html).not.toMatch(/\sstyle=/i);
  expect(html).not.toMatch(/\son[a-z]+=/i);
  expect(html).not.toContain("<!--kbe:");
};
const drawers = entitySchema(["consulting"]).drawers;
const orgs = drawers.find((d) => d.id === "organisations");

describe("the menu: signed-in person and the Knowledge tree", () => {
  it("shows the email and role bottom left, and the drawer tree with counts and pinned (no Recent list)", async () => {
    const w = world();
    w.fake.state.pinned = true;
    const html = await (await w.http.get("/app", ASSERT.reader)).text();
    expect(shown(html)).toMatch(/class="sidebar-user".*reader@example\.com.*role-reader">member</s);
    expect(html).toMatch(/<details class="tree-root" open><summary>/);
    expect(html).toMatch(/href="\/app\/knowledge\/people">.*People<\/span><span class="count">1234</s);
    expect(html).toContain('href="/app/knowledge/deals"');
    expect(html).toMatch(/<summary>Pinned<\/summary>/);
    expect(html).not.toContain("<summary>Recent</summary>");
    expect(html).not.toContain("/setup/pipeline");
    clean(html);
  });

  it("an administrator also gets Pipeline and Costs", async () => {
    const w = world();
    const html = await (await w.http.get("/app", ASSERT.owner)).text();
    expect(html).toContain('href="/setup/pipeline"');
    expect(html).toContain('href="/setup/ledger"');
    expect(html).toMatch(/role-owner/);
  });

  it("roles read owner / administrator / viewer / reader (a retired reviewer is a reader)", () => {
    expect(roleLabel({ role: "administrator", is_owner: true })).toBe("owner");
    expect(roleLabel({ role: "administrator" })).toBe("administrator");
    expect(roleLabel({ role: "reviewer" })).toBe("reader");
    expect(roleLabel({ role: "viewer" })).toBe("viewer");
    expect(roleLabel(null)).toBe("reader");
  });

  it("without a chrome the markers vanish and the plain Knowledge link stays", () => {
    const html = fillChrome(appLayout("app", "/app", "x", ""), undefined);
    expect(html).toContain('href="/app/knowledge"');
    expect(html).not.toContain("<!--kbe:");
  });

  it("an email in the menu cannot inject a replacement pattern", () => {
    const html = fillChrome(appLayout("app", "/app", "x", ""), { email: "a$&b@example.com", role: "reader", isAdmin: false });
    expect(shown(html)).toContain("a$&amp;b@example.com");
  });
});

describe("the Knowledge screens", () => {
  it("the front page without a search: search box, Pinned, Recently changed, then shelves with empty ones last", async () => {
    const w = world();
    w.fake.state.pinned = true;
    const html = await (await w.http.get("/app/knowledge", ASSERT.reader)).text();
    expect(html).toContain('action="/app/knowledge"');
    expect(html).toContain('placeholder="Search all your pages"');
    expect(html).toMatch(/<h2>Pinned<\/h2>[\s\S]*Acme &lt;Corp&gt;/);
    expect(html).toMatch(/<h2>Recently changed<\/h2>[\s\S]*\/app\/pages\/[0-9a-f-]{36}[^>]*>[\s\S]*?Acme &lt;Corp&gt;/);
    expect(html.indexOf("Ask your Claude")).toBeLessThan(html.indexOf("<h2>Pinned</h2>"));
    expect(html.indexOf("<h2>Pinned</h2>")).toBeLessThan(html.indexOf("<h2>Recently changed</h2>"));
    expect(html.indexOf("<h2>Recently changed</h2>")).toBeLessThan(html.indexOf("<h2>Shelves</h2>"));
    const tiles = html.slice(html.indexOf("<h2>Shelves</h2>"));
    expect(tiles.indexOf('/app/knowledge/people"')).toBeLessThan(tiles.indexOf('/app/knowledge/deals"'));
    expect(tiles).toMatch(/class="folder empty" href="\/app\/knowledge\/deals"/);
    expect(tiles).not.toMatch(/class="folder empty" href="\/app\/knowledge\/people"/);
    clean(html);
  });

  it("the front page hides Pinned when nothing is pinned, and lists at most 10 recent pages", async () => {
    const w = world();
    const html = await (await w.http.get("/app/knowledge", ASSERT.reader)).text();
    expect(html).not.toContain("<h2>Pinned</h2>");
    const many = Array.from({ length: 14 }, (_, i) => ({ id: `00000000-0000-4000-8000-${String(i).padStart(12, "0")}`, title: `Page ${i}`, drawer: "people" }));
    w.deps.store.knowledgeTree = async () => ({ counts: { people: 14 }, recent: many, pinned: [] });
    const long = await (await w.http.get("/app/knowledge", ASSERT.reader)).text();
    expect((long.match(/>Page \d+</g) ?? []).length).toBe(10);
  });

  it("a search shows only its results: shelf label and day, no key, escaped; links carry back", async () => {
    const w = world();
    const html = await (await w.http.get("/app/knowledge?q=acme", ASSERT.reader)).text();
    expect(w.fake.calls.find((c) => c.fn === "pages")?.args[1]).toBe("acme");
    expect(html).toContain("1 page matches");
    expect(html).toContain("Acme &lt;Corp&gt;");
    expect(html).toContain("A client");
    expect(shown(html)).toContain("Organisations");
    expect(html).toContain("19 Nov 2026");
    expect(shown(html)).not.toContain("acme.com");
    expect(html).toContain(`href="/app/pages/${PAGE_ID}?back=${encodeURIComponent("/app/knowledge?q=acme")}"`);
    expect(html).toContain('href="/app/knowledge">Show all shelves');
    expect(html).not.toContain("<h2>Recently changed</h2>");
    expect(html).not.toContain("<h2>Shelves</h2>");
    clean(html);
  });

  it("a result shows its description and day in the Engine time zone; an older database sends no description", async () => {
    const w = world();
    w.deps.timeZone = "America/Chicago";
    const row = { id: PAGE_ID, key: "acme.com", drawer: "organisations", title: "Acme", status: "current", updated_at: "2026-11-19T02:00:00Z" };
    w.deps.store.pages = async () => [{ ...row, description: "Supplier of <lanterns>" }];
    const html = await (await w.http.get("/app/knowledge?q=lanterns", ASSERT.reader)).text();
    expect(html).toContain('<p class="hint">Supplier of &lt;lanterns&gt;</p>');
    expect(html).toContain("18 Nov 2026");
    w.deps.store.pages = async () => [row];
    const old = await (await w.http.get("/app/knowledge?q=lanterns", ASSERT.reader)).text();
    expect(old).toContain("1 page matches");
    expect(old).not.toMatch(/<p class="hint">[^<]*<\/p><span/);
  });

  it("a search with no match says so, and escapes what was typed", async () => {
    const w = world();
    w.deps.store.pages = async () => [];
    const html = await (await w.http.get("/app/knowledge?q=zzz%3Cb%3E", ASSERT.reader)).text();
    expect(html).toContain("Nothing matches. Try fewer words.");
    expect(html).toContain("zzz&lt;b&gt;");
    expect(html).not.toContain("zzz<b>");
  });

  it("a shelf has its own search and a link to search all shelves", async () => {
    const w = world();
    const html = await (await w.http.get("/app/knowledge/organisations", ASSERT.reader)).text();
    expect(html).toContain('placeholder="Search Organisations"');
    expect(html).toContain('<a href="/app/knowledge">Search all shelves</a>');
  });

  it("home: folders with counts from the tree, and the ask-Claude line", async () => {
    const w = world();
    const html = await (await w.http.get("/app/knowledge", ASSERT.reader)).text();
    expect(html).toContain("Ask your Claude to add or change knowledge; use this to check and correct it.");
    expect(html).toContain("1235 pages on");
    expect(html).toContain("<h1>Reading room</h1>");
    expect(html).not.toContain("drawers");
    expect(w.fake.calls.some((c) => c.fn === "pages")).toBe(false);
    clean(html);
  });

  it("a shelf: paged, sorted list with shelf columns, search and topic chips", async () => {
    const w = world();
    const html = await (await w.http.get("/app/knowledge/organisations?p=2&size=25&sort=title&dir=asc&topic=clients&q=acme", ASSERT.reader)).text();
    const call = w.fake.calls.find((c) => c.fn === "drawerPages");
    expect(call?.args[1]).toMatchObject({ drawer: "organisations", query: "acme", topic: "clients", sort: "title", desc: false, limit: 25, offset: 25 });
    expect(html).toContain("120 pages");
    expect(html).toMatch(/<th>Role<\/th>/);
    expect(html).not.toContain("stale");
    expect(html).not.toMatch(/<th>[^<]*<a[^>]*>Key/);
    expect(html).toContain("Search this shelf");
    expect(html).toMatch(/rel="prev"/);
    expect(html).toMatch(/rel="next"/);
    expect(html).toMatch(/<strong aria-current="page">2<\/strong>/);
    expect(html).toContain('class="chip link on"');
    expect(html).not.toMatch(/New page|Create/);
    clean(html);
  });

  it("a page not updated in 90 days is listed like any other, with no badge, and nothing is called", async () => {
    const w = world();
    const html = await (await w.http.get("/app/knowledge/organisations", ASSERT.reader)).text();
    expect(html).not.toContain("stale");
    expect(html).not.toContain("summary pending");
    expect(html).toContain("Acme &lt;Corp&gt;");
    // Reading a drawer with a stale page makes no write, flag, review or re-index.
    const writes = w.fake.calls.filter((c) => !["whoami", "drawerPages", "knowledgeTree"].includes(c.fn));
    expect(writes).toEqual([]);
  });

  it("bad paging and sort values fall back to safe defaults", async () => {
    const w = world();
    await w.http.get("/app/knowledge/organisations?p=-4&size=9999&sort=evil&topic=Bad%20Topic", ASSERT.reader);
    expect(w.fake.calls.find((c) => c.fn === "drawerPages")?.args[1]).toMatchObject({ sort: "updated", desc: true, limit: 50, offset: 0, topic: null });
  });

  it("a shelf row links to the page alone, with the shelf address as back", async () => {
    const w = world();
    const html = await (await w.http.get("/app/knowledge/organisations?q=acme&sort=title&dir=asc", ASSERT.reader)).text();
    const back = encodeURIComponent("/app/knowledge/organisations?q=acme&sort=title");
    expect(html).toContain(`href="/app/pages/${PAGE_ID}?back=${back}"`);
    expect(html).not.toContain("page-table\"><thead><tr><th>Key");
  });

  it("an old ?page= link redirects to the page alone, and mode=edit to the edit page", async () => {
    const w = world();
    const res = await w.http.get(`/app/knowledge/organisations?q=acme&page=${PAGE_ID}&list=closed`, ASSERT.reader);
    expect(res.status).toBe(302);
    expect(res.headers.get("location")).toBe(`/app/pages/${PAGE_ID}?back=${encodeURIComponent("/app/knowledge/organisations?q=acme")}`);
    const edit = await w.http.get(`/app/knowledge/organisations?page=${PAGE_ID}&mode=edit`, ASSERT.reader);
    expect(edit.status).toBe(302);
    expect(edit.headers.get("location")).toBe(`/app/pages/${PAGE_ID}/edit`);
  });

  it("the shelf screen has no panes, no Collapse link, and no page fetches; list=closed changes nothing", async () => {
    const w = world();
    const html = await (await w.http.get("/app/knowledge/organisations?list=closed&view=closed", ASSERT.reader)).text();
    expect(html).not.toMatch(/pane|Collapse|Expand|Open alone|Preview/);
    expect(html).toContain('class="page-table"');
    const plain = await (await world().http.get("/app/knowledge/organisations", ASSERT.reader)).text();
    expect(html).toBe(plain.replace(/value="[^"]*csrf[^"]*"/g, ""));
    expect(w.fake.calls.some((c) => ["pageView", "pageLinks", "history", "shareState"].includes(c.fn))).toBe(false);
  });

  it("an unknown drawer with no pages is 404, a bad id is 404", async () => {
    const w = world();
    expect((await w.http.get("/app/knowledge/nonsense", ASSERT.reader)).status).toBe(404);
    expect((await w.http.get("/app/knowledge/Bad!", ASSERT.reader)).status).toBe(404);
  });
});

describe("last change", () => {
  it("the page says when it last changed, by whom, from which item, with a link to the history", async () => {
    const w = world();
    w.fake.state.page = { ...w.fake.state.page, generated: { by: "curator", model: "m", at: "2026-11-18T10:00:00Z" }, sources: [{ item: "i1", source: "gmail", source_id: "t-9", version: 2 }] };
    const html = await (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text();
    expect(shown(html)).toMatch(/Last change/);
    expect(shown(html)).toMatch(/by Reader/);
    expect(shown(html)).toMatch(/gmail t-9 \(version 2\)/);
    expect(html).toContain(`href="/app/pages/${PAGE_ID}/history"`);
  });

  it("links straight to the diff of the version before the current one", () => {
    const out = lastChangeHtml(
      { id: PAGE_ID, updated_at: "2026-11-20T10:00:00Z", sources: [] },
      [
        { id: "h-now", saved_by: "Curator", saved_at: "2026-11-20T10:00:00Z" },
        { id: "h-before", saved_by: "Ann", saved_at: "2026-11-19T10:00:00Z" },
      ],
    );
    expect(out).toContain('href="/app/history/h-before"');
    expect(out).toContain("by Curator");
  });
});

/** What a person reads: the page with tags, attribute values and the head dropped. */
const visibleText = (html: string): string =>
  html.replace(/<(script|style|head)[\s\S]*?<\/\1>/gi, " ").replace(/<[^>]*>/g, " ").replace(/\s+/g, " ");

describe("plain words on screen", () => {
  const banned = [/\benum\b/, /\bdue_date\b/, /\bnext_date\b/, /\bdrawers?\b/i, /\bKnowledge\b/, /\bfolders?\b/i];
  const noJargon = (html: string) => {
    const text = visibleText(html);
    for (const word of banned) expect(text).not.toMatch(word);
    expect(html).not.toContain(">enum<");
  };

  it("the reading room home, a shelf list and a page show no raw field names or type words", async () => {
    const w = world();
    w.fake.state.page = { ...w.fake.state.page, fields: { role: "client", last_contact: "2026-11-01" } };
    for (const path of ["/app/knowledge", "/app/knowledge/organisations", `/app/knowledge/organisations?page=${PAGE_ID}`, `/app/pages/${PAGE_ID}`, `/app/pages/${PAGE_ID}/edit`]) {
      const html = await (await w.http.get(path, ASSERT.reader)).text();
      noJargon(html.replace(/Ask your Claude to add or change knowledge; use this to check and correct it\./, ""));
    }
  });

  it("an unknown shelf says shelf", async () => {
    const w = world();
    const html = await (await w.http.get("/app/knowledge/nope", ASSERT.reader)).text();
    expect(html).toContain("There is no such shelf.");
  });

  it("the page view shows none for an empty value and drops the kind words", async () => {
    const w = world();
    w.fake.state.page = { ...w.fake.state.page, description: "" };
    const html = await (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text();
    expect(html).not.toContain("prop-kind");
    expect(html).not.toContain(">empty<");
    expect(html).toContain('<span class="hint">none</span>');
  });

  it("the edit form keeps the hints and drops the kind words", async () => {
    const w = world();
    const html = await (await w.http.get(`/app/pages/${PAGE_ID}/edit`, ASSERT.reader)).text();
    expect(html).toContain("comma separated");
    expect(html).toContain("page keys, comma separated");
    expect(html).toContain("Other names");
    expect(html).not.toContain("Aliases");
    expect(html).not.toMatch(/prop-kind">(text|date|enum|key|number|email|url)</);
  });
});

describe("one page: page first", () => {
  const pageHtml = async (w: ReturnType<typeof world>, query = "") => (await w.http.get(`/app/pages/${PAGE_ID}${query}`, ASSERT.reader)).text();

  it("the text comes before Details, and Details is closed", async () => {
    const w = world();
    w.fake.state.page = { ...w.fake.state.page, body: "Body text here", fields: { role: "client" } };
    const html = await pageHtml(w);
    expect(html.indexOf("Body text here")).toBeGreaterThan(0);
    expect(html.indexOf("Body text here")).toBeLessThan(html.indexOf("Details</summary>"));
    expect(html).toMatch(/<details class="card properties"><summary>[^<]*(<svg[\s\S]*?<\/svg>)?\s*Details<\/summary>/);
    expect(html.indexOf('class="links-panel"') > html.indexOf("Body text here") || html.indexOf("links-panel") > html.indexOf("Body text here")).toBe(true);
  });

  it("the facts strip holds only fields with a value, under their plain labels", async () => {
    const w = world();
    w.fake.state.page = { ...w.fake.state.page, fields: { role: "client", last_contact: "" } };
    const html = await pageHtml(w);
    const facts = /<dl class="facts">([\s\S]*?)<\/dl>/.exec(html)?.[1] ?? "";
    expect(facts).toContain("Role");
    expect(facts).toContain("client");
    expect(facts).not.toContain("Last contact");
    w.fake.state.page = { ...w.fake.state.page, fields: {} };
    expect(await pageHtml(w)).not.toContain('class="facts"');
  });

  it("the text, links, who reads it and Details share one reading column", () => {
    const actions = { pinForm: "", reviewForm: "", reindexForm: "" };
    const html = pageViewHtml({ id: PAGE_ID, title: "T", body: "Body", drawer: "organisations" }, orgs, { out: [], in: [] }, actions, { back: "/app/knowledge/organisations", share: '<section class="card share">Who reads this</section>' });
    const open = html.indexOf('<div class="page-read">');
    expect(html.indexOf('class="page-actions"')).toBeLessThan(open);
    for (const part of ['class="card markdown"', "links-panel", "Who reads this", 'class="card properties"']) expect(html.indexOf(part)).toBeGreaterThan(open);
    expect(html.endsWith("</details></div>")).toBe(true);
    expect(html.match(/page-read/g)?.length).toBe(1);
  });

  it("the description is one lead line", async () => {
    const w = world();
    w.fake.state.page = { ...w.fake.state.page, description: "A short line" };
    expect(await pageHtml(w)).toContain('<p class="lead">A short line</p>');
  });

  it("Back goes where back says; another site or // falls back to the shelf", async () => {
    const w = world();
    const good = encodeURIComponent("/app/knowledge/organisations?q=acme&p=2");
    expect(await pageHtml(w, `?back=${good}`)).toContain('href="/app/knowledge/organisations?q=acme&amp;p=2"');
    for (const bad of ["https://evil.example/x", "//evil.example/x"]) {
      const html = await pageHtml(w, `?back=${encodeURIComponent(bad)}`);
      expect(html).not.toContain("evil.example");
      expect(html).toContain('href="/app/knowledge/organisations"');
    }
    expect(await pageHtml(w)).toMatch(/← Back to /);
  });

  it("the shelf is marked current in the sidebar while a page is open", async () => {
    const w = world();
    const html = await pageHtml(w);
    expect(html).toMatch(/<a class="tree-link active" href="\/app\/knowledge\/organisations" aria-current="page">/);
  });

  it("an administrator finds Re-index and Repair inside More; a reader finds neither", async () => {
    const w = world();
    const reader = await pageHtml(w);
    expect(reader).not.toContain("/setup/indexing/reindex");
    expect(reader).not.toContain("/setup/repair");
    expect(reader).toMatch(/<details class="more"><summary>More<\/summary>[\s\S]*History/);
    w.deps.store.whoami = async () => ({ role: "administrator", is_owner: true });
    const admin = await pageHtml(w);
    const more = /<details class="more">([\s\S]*?)<\/details>/.exec(admin)?.[1] ?? "";
    expect(more).toContain("/setup/indexing/reindex");
    expect(more).toContain("/setup/repair");
  });
});

describe("a project page, new and old", () => {
  const project = (fields: Record<string, unknown>) => ({ drawer: "projects", key: "project:harbour", title: "Harbour rollout", description: "", fields, status: "current", reviewed: null });
  const open = async (w: ReturnType<typeof world>, fields: Record<string, unknown>, path = `/app/pages/${PAGE_ID}`) => {
    w.fake.state.page = { ...w.fake.state.page, ...project(fields) };
    return (await w.http.get(path, ASSERT.reader)).text();
  };

  it("shows Stage, Next step and Follow up on, and never two rows called status", async () => {
    const w = world();
    const html = await open(w, { status: "active", next_step: "Book the crew", next_date: "2026-12-10" });
    const facts = /<dl class="facts">([\s\S]*?)<\/dl>/.exec(html)?.[1] ?? "";
    expect(facts).toMatch(/<dt>Stage<\/dt><dd>[^<]*<span[^>]*>active</);
    expect(facts).toContain("<dt>Next step</dt>");
    expect(facts).toContain("<dt>Follow up on</dt><dd><time datetime=\"2026-12-10\">10 Dec 2026</time></dd>");
    expect(visibleText(html)).not.toMatch(/\bstatus\b/i);
  });

  it("an old page with start_date and due_date still opens, with both values under Details", async () => {
    const w = world();
    const html = await open(w, { status: "active", start_date: "2026-09-01", due_date: "2026-12-01", next_step: "x" });
    const details = /<details class="card properties">[\s\S]*?<\/details>/.exec(html)?.[0] ?? "";
    expect(details).toContain("prop-name\">Start date<");
    expect(details).toContain("2026-09-01");
    expect(details).toContain("prop-name\">Due date<");
    expect(details).toContain("2026-12-01");
    const facts = /<dl class="facts">([\s\S]*?)<\/dl>/.exec(html)?.[1] ?? "";
    expect(facts).not.toContain("Start date");
  });

  it("saving the edit form keeps the stored dates", async () => {
    const w = world();
    const edit = await open(w, { status: "active", start_date: "2026-09-01", due_date: "2026-12-01" }, `/app/pages/${PAGE_ID}/edit`);
    expect(edit).toContain(">Stage</label>");
    expect(edit).toContain(">Follow up on</label>");
    expect(edit).not.toContain("start_date");
    const csrf = csrfIn(edit);
    const res = await w.http.post(`/app/pages/${PAGE_ID}`, { csrf, expected_hash: H64("a"), props: "1", title: "Harbour rollout", description: "d", aliases: "", tags: "", related: "", f_status: "done", f_next_date: "2026-12-20", body: "x" }, ASSERT.reader);
    expect(res.status).toBe(200);
    const saved = w.fake.calls.find((c) => c.fn === "savePage")?.args[1] as Record<string, unknown>;
    expect(saved["fields"]).toEqual({ status: "done", next_date: "2026-12-20", start_date: "2026-09-01", due_date: "2026-12-01" });
  });
});

describe("Checked, not status", () => {
  const pageHtml = async (w: ReturnType<typeof world>, over: Record<string, unknown> = {}) => {
    w.fake.state.page = { ...w.fake.state.page, ...over };
    return (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text();
  };
  const CHECKED = { status: "current", reviewed: "2026-12-03T10:00:00Z", updated_at: "2026-12-02T09:00:00Z" };

  it("checkedState: checked, changed since, or unchecked", () => {
    expect(checkedState(CHECKED)).toBe("checked");
    expect(checkedState({ ...CHECKED, updated_at: "2026-12-03T10:00:00Z" })).toBe("checked");
    expect(checkedState({ ...CHECKED, updated_at: "2026-12-04T09:00:00Z" })).toBe("changed");
    expect(checkedState({ ...CHECKED, status: "unreviewed" })).toBe("unchecked");
    expect(checkedState({ ...CHECKED, status: "draft" })).toBe("unchecked");
    expect(checkedState({ ...CHECKED, reviewed: null })).toBe("unchecked");
    expect(checkedState({})).toBe("unchecked");
  });

  it("the three trust lines, above the Last change line", async () => {
    const w = world();
    const checked = await pageHtml(w, CHECKED);
    expect(checked).toContain('<p class="trust">Checked 3 Dec 2026.</p>');
    expect(checked.indexOf('class="trust')).toBeLessThan(checked.indexOf('class="hint last-change"'));
    expect(await pageHtml(w, { ...CHECKED, updated_at: "2026-12-05T09:00:00Z" })).toContain('<p class="trust warn">Checked 3 Dec 2026, changed since.</p>');
    expect(await pageHtml(w, { status: "unreviewed", reviewed: null })).toContain('<p class="trust">Not checked yet.</p>');
  });

  it("Mark as checked shows when unchecked or changed, not when checked", async () => {
    const w = world();
    expect(await pageHtml(w, CHECKED)).not.toContain("Mark as checked");
    expect(await pageHtml(w, { ...CHECKED, updated_at: "2026-12-05T09:00:00Z" })).toContain("Mark as checked");
    const un = await pageHtml(w, { status: "draft", reviewed: null });
    expect(un).toContain("Mark as checked");
    expect(un).toContain(`action="/app/pages/${PAGE_ID}/reviewed"`);
    expect(un).not.toContain("Mark reviewed");
  });

  it("Details has one Checked row and no Page status or Reviewed", async () => {
    const w = world();
    const html = await pageHtml(w, CHECKED);
    const details = /<details class="card properties">[\s\S]*?<\/details>/.exec(html)?.[0] ?? "";
    expect(details.match(/prop-name">Checked</g)?.length).toBe(1);
    expect(details).toContain("3 Dec 2026");
    expect(details).not.toContain("Page status");
    expect(details).not.toContain("Reviewed");
    expect(await pageHtml(w, { status: "draft", reviewed: null })).toMatch(/prop-name">Checked<[\s\S]*?not yet/);
  });

  it("no screen word draft, unreviewed or current for a page", async () => {
    const w = world();
    const html = await pageHtml(w, { status: "unreviewed", reviewed: null });
    expect(visibleText(html)).not.toMatch(/\b(draft|unreviewed|current)\b/);
    const edit = await (await w.http.get(`/app/pages/${PAGE_ID}/edit`, ASSERT.reader)).text();
    expect(edit).not.toContain('name="status"');
    expect(visibleText(edit)).not.toMatch(/\b(draft|unreviewed)\b/);
  });

  it("a save without a status keeps the page's status, and does not mark it checked", async () => {
    const w = world();
    w.fake.state.page = { ...w.fake.state.page, status: "unreviewed" };
    const csrf = csrfIn(await (await w.http.get(`/app/pages/${PAGE_ID}/edit`, ASSERT.reader)).text());
    const res = await w.http.post(`/app/pages/${PAGE_ID}`, { csrf, expected_hash: H64("a"), props: "1", title: "Acme", description: "d", aliases: "", tags: "", related: "", body: "x" }, ASSERT.reader);
    expect(res.status).toBe(200);
    expect((w.fake.calls.find((c) => c.fn === "savePage")?.args[1] as Record<string, unknown>)["status"]).toBe("unreviewed");
    expect(editedProperties({ key: "a", status: "draft", fields: {} }, {}, orgs)).toMatchObject({ status: "draft" });
  });

  it("the shelf has a Not checked yet chip: off by default, on with checked=no, the store gets the filter", async () => {
    const w = world();
    const off = await (await w.http.get("/app/knowledge/organisations", ASSERT.reader)).text();
    expect(off).toContain('<a class="chip link" href="/app/knowledge/organisations?checked=no">Not checked yet</a>');
    expect(w.fake.calls.find((c) => c.fn === "drawerPages")?.args[1]).toMatchObject({ unchecked: false });
    const w2 = world();
    const on = await (await w2.http.get("/app/knowledge/organisations?checked=no&topic=clients&size=25&p=2", ASSERT.reader)).text();
    expect(on).toContain('<a class="chip link on" href="/app/knowledge/organisations?topic=clients&amp;size=25">Not checked yet</a>');
    expect(w2.fake.calls.find((c) => c.fn === "drawerPages")?.args[1]).toMatchObject({ unchecked: true, topic: "clients" });
    expect(on).toContain("checked=no&amp;size=25&amp;p=3");
  });

  it("on a database without 0102 the filter shows the unfiltered list and one plain line, still 200", async () => {
    const w = world();
    const real = w.deps.store.drawerPages;
    w.deps.store.drawerPages = async (email, q) => (q.unchecked ? Promise.reject(new AppMissingFunctionError("app_drawer_pages")) : real(email, q));
    const res = await w.http.get("/app/knowledge/organisations?checked=no", ASSERT.reader);
    expect(res.status).toBe(200);
    const html = await res.text();
    expect(html).toContain("This filter needs a database update. Ask an administrator to open Settings &gt; Database.");
    expect(html).toContain("Acme &lt;Corp&gt;");
    const plain = await (await w.http.get("/app/knowledge/organisations", ASSERT.reader)).text();
    expect(plain).not.toContain("needs a database update");
  });

  it("search, sort and topic links keep checked=no", async () => {
    const w = world();
    const html = await (await w.http.get("/app/knowledge/organisations?checked=no&topic=clients", ASSERT.reader)).text();
    expect(html).toContain('name="checked" value="no"');
    expect(html).toMatch(/href="\/app\/knowledge\/organisations\?topic=clients&amp;checked=no&amp;sort=title/);
    expect(html).toMatch(/class="chip link" href="\/app\/knowledge\/organisations\?checked=no">All topics/);
  });
});

describe("one page", () => {
  it("shows properties typed, the body rendered, and links", async () => {
    const w = world();
    w.fake.state.page = { ...w.fake.state.page, body: "## Notes\n- see [[pat@acme.com]]\n<script>x</script>", fields: { role: "client", last_contact: "2026-11-01" } };
    const html = await (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text();
    expect(html).toContain('<a class="wikilink" href="/app/open?key=pat%40acme.com">');
    expect(html).toContain("&lt;script&gt;");
    expect(html).toMatch(/<time datetime="2026-11-01">1 Nov 2026<\/time>/);
    expect(html).toContain("summary pending");
    expect(html).toContain("Last contact");
    expect(html).toContain("Other names");
    expect(html).toContain(">Shelf<");
    expect(html).not.toContain("Page status");
    expect(html).toContain('action="/app/pages/' + PAGE_ID + '/pin"');
    expect(html).not.toContain("/setup/indexing/reindex");
    expect(html).not.toContain("/setup/repair");
    clean(html);
  });

  it("an administrator gets Re-index on their page", async () => {
    const w = world();
    // The owner reads the reader's page in this fake only through its own; use the reader's role switch.
    w.deps.store.whoami = async () => ({ role: "administrator", is_owner: true });
    const html = await (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text();
    expect(html).toContain('action="/setup/indexing/reindex"');
    expect(html).toContain(`href="/setup/repair?page=${PAGE_ID}`);
    expect(html).toMatch(/role-owner">owner/);
  });

  it("follows a [[link]] by key to the page", async () => {
    const w = world();
    const res = await w.http.get("/app/open?key=ACME.com", ASSERT.reader);
    expect(res.status).toBe(302);
    expect(res.headers.get("location")).toBe(`/app/pages/${PAGE_ID}`);
    expect((await w.http.get("/app/open?key=nobody.com", ASSERT.reader)).status).toBe(404);
  });

  it("pins and marks reviewed with the form token, and only returns into the app", async () => {
    const w = world();
    const csrf = csrfIn(await (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text());
    const res = await w.http.post(`/app/pages/${PAGE_ID}/pin`, { csrf, pin: "yes", back: "https://evil.example/" }, ASSERT.reader);
    expect(res.status).toBe(303);
    expect(res.headers.get("location")).toBe(`/app/pages/${PAGE_ID}`);
    expect(w.fake.state.pinned).toBe(true);
    const r2 = await w.http.post(`/app/pages/${PAGE_ID}/reviewed`, { csrf, back: "/app/knowledge/organisations" }, ASSERT.reader);
    expect(r2.headers.get("location")).toBe("/app/knowledge/organisations");
    expect((await w.http.post(`/app/pages/${PAGE_ID}/pin`, { pin: "yes" }, ASSERT.reader)).status).toBe(403);
  });

  it("shows who reads the page: one line and Put this page in a topic, owner-only, with the form token (0093)", async () => {
    const w = world();
    const html = await (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text();
    expect(html).toContain("Who reads this");
    expect(html).toContain("In clients, not shared: a source is not in this topic.");
    expect(html).toContain(`action="/app/pages/${PAGE_ID}/put"`);
    expect(html).toContain("Put this page in a topic");
    clean(html);
    const csrf = csrfIn(html);
    // No token: refused, nothing tagged.
    expect((await w.http.post(`/app/pages/${PAGE_ID}/share`, { topic: "clients" }, ASSERT.reader)).status).toBe(403);
    // A bad topic never reaches the database.
    expect((await w.http.post(`/app/pages/${PAGE_ID}/share`, { csrf, topic: "Bad Topic!" }, ASSERT.reader)).status).toBe(400);
    // The database's refusal is shown plainly.
    const no = await w.http.post(`/app/pages/${PAGE_ID}/share`, { csrf, topic: "other" }, ASSERT.reader);
    expect(no.status).toBe(400);
    expect(await no.text()).toContain("not filed under that topic");
    expect(w.fake.state.sharedVia).toEqual([]);
  });

  it("Putting a page in a team topic first lists every other page it shares (title and drawer), and shares only on the yes", async () => {
    const w = world();
    const csrf = csrfIn(await (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text());
    const confirm = await w.http.post(`/app/pages/${PAGE_ID}/share`, { csrf, topic: "clients", back: "https://evil.example/" }, ASSERT.reader);
    expect(confirm.status).toBe(200);
    const page = await confirm.text();
    expect(page).toContain("adds clients to the page's 2 source items");
    expect(page).toContain("This page becomes shared with clients too:");
    expect(page).toContain('href="/app/pages/00000000-0000-4000-8000-0000000000e1"');
    expect(page).toContain("Side &lt;Corp&gt;");
    expect(page).toContain('<span class="hint">organisations</span>');
    expect(page).toContain('name="confirm" value="yes"');
    expect(page).toContain(`name="back" value="/app/pages/${PAGE_ID}"`);
    clean(page);
    expect(w.fake.state.sharedVia).toEqual([]);
    // The list changed since: shown again, not shared.
    const stale = await w.http.post(`/app/pages/${PAGE_ID}/share`, { csrf, topic: "clients", confirm: "yes", expected: "" }, ASSERT.reader);
    expect(await stale.text()).toContain("changed since you looked");
    expect(w.fake.state.sharedVia).toEqual([]);
    // Share, with the list the owner saw.
    const res = await w.http.post(`/app/pages/${PAGE_ID}/share`,
      { csrf, topic: "clients", confirm: "yes", expected: "00000000-0000-4000-8000-0000000000e1", back: "/app/knowledge/organisations" }, ASSERT.reader);
    expect(res.status).toBe(303);
    expect(res.headers.get("location")).toBe("/app/knowledge/organisations");
    expect(w.fake.state.sharedVia).toEqual(["clients"]);
  });

  it("the confirm page says so when no other page becomes shared", async () => {
    const w = world();
    w.fake.state.sharePages = [];
    const csrf = csrfIn(await (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text());
    const page = await (await w.http.post(`/app/pages/${PAGE_ID}/share`, { csrf, topic: "clients" }, ASSERT.reader)).text();
    expect(page).toContain("No other page becomes shared.");
  });

  it("lists the page's sources with Remove source, and confirms who would gain access first", async () => {
    const w = world();
    const html = await (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text();
    expect(html).toContain("Sources (1)");
    expect(html).toContain("thread-&lt;1&gt;");
    expect(html).toContain(`action="/app/pages/${PAGE_ID}/unlink"`);
    clean(html);
    const csrf = csrfIn(html);
    const item = "00000000-0000-4000-8000-0000000000f1";
    // No token, or not a source id: refused.
    expect((await w.http.post(`/app/pages/${PAGE_ID}/unlink`, { item }, ASSERT.reader)).status).toBe(403);
    expect((await w.http.post(`/app/pages/${PAGE_ID}/unlink`, { csrf, item: "nope" }, ASSERT.reader)).status).toBe(400);
    // First the confirm page: the topics and the people who would gain access.
    const confirm = await (await w.http.post(`/app/pages/${PAGE_ID}/unlink`, { csrf, item }, ASSERT.reader)).text();
    expect(confirm).toContain("shared with <span class=\"chip\">clients</span>");
    expect(confirm).toContain("Rita &lt;Fenn&gt;");
    expect(confirm).toContain('name="expected" value="clients"');
    clean(confirm);
    expect(w.fake.state.unlinked).toEqual([]);
    // A stale confirm (it saw no gain): shown again, nothing removed.
    const stale = await (await w.http.post(`/app/pages/${PAGE_ID}/unlink`, { csrf, item, confirm: "yes", expected: "" }, ASSERT.reader)).text();
    expect(stale).toContain("changed since you looked");
    expect(w.fake.state.unlinked).toEqual([]);
    const res = await w.http.post(`/app/pages/${PAGE_ID}/unlink`, { csrf, item, confirm: "yes", expected: "clients" }, ASSERT.reader);
    expect(res.status).toBe(303);
    expect(res.headers.get("location")).toBe(`/app/pages/${PAGE_ID}`);
    expect(w.fake.state.unlinked).toEqual([item]);
  });

  it("accepts every topic slug the catalogue allows (its one rule, no length cap)", async () => {
    const w = world();
    const long = `t${"-x".repeat(40)}`; // 81 characters: the old 63-character pattern refused it
    const csrf = csrfIn(await (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text());
    const share = await (await w.http.post(`/app/pages/${PAGE_ID}/share`, { csrf, topic: long }, ASSERT.reader)).text();
    expect(share).not.toContain("That is not a topic.");
    expect(w.fake.calls.some((c) => c.fn === "sharePreview" && c.args[2] === long)).toBe(true);
    w.fake.state.unlinkGains = [long];
    const res = await w.http.post(`/app/pages/${PAGE_ID}/unlink`,
      { csrf, item: "00000000-0000-4000-8000-0000000000f1", confirm: "yes", expected: long }, ASSERT.reader);
    expect(res.status).toBe(303);
    expect(w.fake.state.unlinked).toEqual(["00000000-0000-4000-8000-0000000000f1"]);
  });

  it("a removal that opens nothing says so", async () => {
    const w = world();
    w.fake.state.unlinkGains = [];
    const csrf = csrfIn(await (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text());
    const page = await (await w.http.post(`/app/pages/${PAGE_ID}/unlink`, { csrf, item: "00000000-0000-4000-8000-0000000000f1" }, ASSERT.reader)).text();
    expect(page).toContain("No one new can read this page after it.");
  });

  it("shows who opened a topic for the page, and when", async () => {
    const w = world();
    w.fake.state.share = { share_topics: ["clients"], only_you: [], can_share: [], items: 2, private: false,
      via_tag: [{ topic: "clients", at: "2026-11-30T15:00:00Z", by_owner: true }] };
    const html = await (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text();
    expect(html).toMatch(/clients was opened for this page by you on [^<]*2026/);
  });

  it("a page shared by its tags says so and offers nothing to put; a private page says why", async () => {
    const w = world();
    w.fake.state.share = { share_topics: ["clients"], only_you: [], can_share: [], items: 1, private: false };
    const html = await (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text();
    expect(html).toContain("Shared in clients.");
    expect(html).not.toContain("not shared");
    expect(html).not.toContain("Put this page in a topic");
    w.fake.state.share = { share_topics: [], only_you: ["clients"], can_share: [], items: 1, private: true };
    const priv = await (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text();
    expect(priv).toContain("Private page: only you.");
    expect(priv).not.toContain("Put this page in a topic");
    w.fake.state.share = { share_topics: [], only_you: ["clients"], can_share: [], items: 1, private: false, personal: true };
    const pers = await (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text();
    expect(pers).toContain("Personal: only you.");
    expect(pers).not.toContain("Put this page in a topic");
  });

  it("the page screen shows who reads it, and keeps the person on the page after a form", async () => {
    const w = world();
    const html = await (await w.http.get(`/app/pages/${PAGE_ID}?back=${encodeURIComponent("/app/knowledge/organisations?q=a")}`, ASSERT.reader)).text();
    expect(html).toContain("Who reads this");
    expect(html).toContain(`name="back" value="/app/pages/${PAGE_ID}?back=`);
  });

  it("saves properties checked against the drawer schema, through the hash-checked write", async () => {
    const w = world();
    const csrf = csrfIn(await (await w.http.get(`/app/pages/${PAGE_ID}/edit`, ASSERT.reader)).text());
    const form = { csrf, expected_hash: H64("a"), props: "1", title: "Acme", description: "d", status: "current", aliases: "Acme Inc", tags: "vip, north", related: "Pat@acme.com", f_role: "client", f_last_contact: "2026-11-20", body: "x" };
    const res = await w.http.post(`/app/pages/${PAGE_ID}`, form, ASSERT.reader);
    expect(res.status).toBe(200);
    const saved = w.fake.calls.find((c) => c.fn === "savePage")?.args[1] as Record<string, unknown>;
    expect(saved).toMatchObject({ key: "acme.com", status: "current", tags: ["vip", "north"], related: ["pat@acme.com"], aliases: ["Acme Inc"], fields: { role: "client", last_contact: "2026-11-20" } });
    expect(saved).not.toHaveProperty("stage");
    // The fields the person changed are marked as hand-set, so the curator asks before overwriting them.
    const marks = (saved["verified"] as Array<Record<string, unknown>>).filter((v) => v["by"] === "person").map((v) => [v["field"], v["value"]]);
    expect(marks).toEqual(expect.arrayContaining([["role", "client"], ["last_contact", "2026-11-20"]]));
    const bad = await w.http.post(`/app/pages/${PAGE_ID}`, { ...form, f_role: "emperor" }, ASSERT.reader);
    expect(bad.status).toBe(400);
    expect(await bad.text()).toMatch(/must be one of/);
  });

  it("property checks", () => {
    const cur = { key: "acme.com", status: "unreviewed", fields: { custom: 1 } };
    expect(editedProperties(cur, { status: "gone" }, orgs)).toMatch(/status is not allowed/);
    expect(editedProperties(cur, { related: "acme.com" }, orgs)).toMatch(/itself/);
    expect(editedProperties(cur, { tags: "has space" }, orgs)).toMatch(/not a valid/);
    expect(editedProperties(cur, { f_next_date: "2026-02-30" }, orgs)).toMatch(/date/);
    expect(editedProperties(cur, {}, orgs)).toMatchObject({ fields: { custom: 1 } });
    expect(editedProperties(cur, {}, undefined)).toMatchObject({ fields: { custom: 1 } });
  });

  it("list columns come from the drawer's list views", () => {
    expect(listColumns(drawers.find((d) => d.id === "deals"))).toEqual(["stage", "next_date", "value"]);
  });
});

describe("Indexing (administrators)", () => {
  it("lists uncertain decisions with the item and the three proposals", async () => {
    const w = world();
    const html = await (await w.http.get("/setup/pipeline", ASSERT.owner)).text();
    expect(html).toContain("Uncertain decisions");
    expect(html).toContain("Mail from &lt;Acme&gt;");
    // The three proposals side by side, one column per run.
    for (const h of ["Run 1", "Run 2", "Tiebreak"]) expect(html).toContain(`<th>${h}</th>`);
    expect(html).toContain("<td><code>&quot;lead&quot;</code></td><td><code>&quot;proposal&quot;</code></td><td><code>&quot;won&quot;</code></td>");
    expect(html).toContain("deepseek-v4.1-flash");
  });

  it("puts the numbers, failed items and the re-run under a collapsed Details for experts, with plain labels", async () => {
    const w = world();
    const html = await (await w.http.get("/setup/pipeline", ASSERT.owner)).text();
    const experts = /<details class="experts"><summary>Details for experts<\/summary>(.*?)<\/details>/s.exec(html)?.[1] ?? "";
    for (const t of ["1,500", "Pages waiting for a short summary", "Items that failed", "openai-gpt-oss-120b", "gte-small", "Re-run pending summaries", "Is the timer firing?"]) {
      expect(experts).toContain(t);
    }
    expect(html).not.toMatch(/<details[^>]* open/);
    clean(html);
  });

  it("drops the old Settings card: no curator off switch, no duplicate model key link", async () => {
    const html = await (await world().http.get("/setup/pipeline", ASSERT.owner)).text();
    expect(html).not.toContain("Turn the curator off");
    expect(html).not.toContain("Turn the curator on");
    expect(html).not.toContain("Change the model key");
    expect(html).not.toContain('action="/setup/timer"');
  });

  it("shows Uncertain decisions only when consensus is on, under a collapsed Advanced section", async () => {
    // The fake Engine has consensus on: the card sits in Advanced, last on the page, collapsed.
    const html = await (await world().http.get("/setup/pipeline", ASSERT.owner)).text();
    expect(html).toMatch(/<details class="experts"><summary>Advanced<\/summary>.*Uncertain decisions/s);
    expect(html.indexOf("<summary>Advanced</summary>")).toBeGreaterThan(html.indexOf("<summary>Details for experts</summary>"));
    const cur = { model: "openai-gpt-oss-120b", tiebreak_model: "deepseek-v4.1-flash", consensus: true };
    expect(advancedHtml(cur, { uncertain: [] })).toContain("Uncertain decisions");
    // Off (the default since 0069), or not reported: no card at all.
    expect(advancedHtml({ ...cur, consensus: undefined }, {})).toBe("");
    expect(advancedHtml({ ...cur, consensus: false }, {})).toBe("");
  });

  it("refuses a reader", async () => {
    const w = world();
    expect((await w.http.get("/setup/pipeline", ASSERT.reader)).status).toBe(403);
  });

  it("re-runs summaries and re-indexes a page with the form token only", async () => {
    const w = world();
    const csrf = csrfIn(await (await w.http.get("/setup/pipeline", ASSERT.owner)).text());
    // the first form on the page is the curator switch (scope timer); find the indexing one
    const html = await (await w.http.get("/setup/pipeline", ASSERT.owner)).text();
    const tokens = [...html.matchAll(/name="csrf" value="([^"]+)"/g)].map((m) => m[1] ?? "");
    const idx = tokens[tokens.length - 1] ?? csrf;
    expect((await w.http.post("/setup/indexing/rerun", { csrf: idx }, ASSERT.owner)).status).toBe(200);
    expect(w.fake.calls.some((c) => c.fn === "rerunSummaries")).toBe(true);
    expect((await w.http.post("/setup/indexing/reindex", { csrf: idx, page: PAGE_ID }, ASSERT.owner)).status).toBe(200);
    expect((await w.http.post("/setup/indexing/reindex", { csrf: idx, page: "x" }, ASSERT.owner)).status).toBe(400);
    expect((await w.http.post("/setup/indexing/rerun", {}, ASSERT.owner)).status).toBe(403);
    expect(OWNER).not.toBe(READER);
  });
});

describe("Indexing: failed items", () => {
  it("lists each failed item with its last error, escaped", async () => {
    const html = await (await world().http.get("/setup/pipeline", ASSERT.owner)).text();
    expect(html).toContain("<h2>Items that failed</h2>");
    expect(html).toContain("Pilot &lt;SOW&gt;");
    expect(html).toContain("<td>the page has changed since it was read; read it again</td>");
    clean(html);
  });
});

describe("a broken timer (the last cron run failed)", () => {
  const brokenJobs = [
    { name: "kbe-curator-tick", schedule: "0 * * * *", active: true, last_start: "2026-11-21T07:00:00Z", last_status: "failed", last_message: "ERROR:  function public.curator_tick_poke() does not exist\nLINE 1: select ..." },
    { name: "kbe-curator-wake", schedule: "* * * * *", active: true, last_start: "2026-11-21T07:01:00Z", last_status: "succeeded" },
  ];
  const screensWithCard = ["/setup/timer", "/setup/pipeline", "/setup/health"];

  it.each(screensWithCard)("%s shows a red one-line banner with the reason", async (path) => {
    const w = world();
    w.fake.state.curatorHealth = { ...w.fake.state.curatorHealth, jobs: brokenJobs };
    const html = await (await w.http.get(path, ASSERT.owner)).text();
    expect(html).toContain('<div class="card errors" role="alert"><p>Timer is broken: Hourly safety tick failed: ERROR:  function public.curator_tick_poke() does not exist</p></div>');
    // Health carries the banner only; Timer and Indexing also turn the card red.
    if (path !== "/setup/health") expect(html).toContain("Is the timer firing? No: the last run failed");
    clean(html);
  });

  it.each(screensWithCard)("%s shows no banner while the jobs succeed", async (path) => {
    const html = await (await world().http.get(path, ASSERT.owner)).text();
    expect(html).not.toContain("Timer is broken");
  });
});

describe("no retired words or slugs on Home, the Reading room and a page", () => {
  it("as an Engine owner and a Member", async () => {
    for (const [who, label] of [[ASSERT.owner, "owner"], [ASSERT.reader, "member"]] as const) {
      for (const url of ["/app", "/app/knowledge", "/app/knowledge/organisations", `/app/pages/${PAGE_ID}`]) {
        const res = await world().http.get(url, who as never);
        if (res.status !== 200) continue; // the owner has no such page in this fake
        expectNoRetiredWords(await res.text(), `${label} ${url}`);
      }
    }
  });
});

import { shown } from "../shown.js";
import { expectNoRetiredWords, visibleText } from "./words.js";
import { describe, it, expect } from "vitest";
import { Hono } from "hono";
import { makeSettingsRoutes } from "../../src/app/settings-routes.js";
import { adminSharingAvailable } from "../../src/app/admin-sharing-support.js";
import { changeSentence } from "../../src/app/who-sees-view.js";
import { signInLine } from "../../src/app/people-view.js";
import { AppMissingFunctionError, type Row } from "../../src/app/store.js";
import { ACCESS, ASSERT, client, createScreens, csrfIn } from "./fakes.js";

const ANN = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const BEA = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const DAN = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
const OWN = "t-0123456789ab";

const person = (id: string, name: string, email: string): Row => ({ id, name, email, kind: "person" });
const PEOPLE = [person(ANN, "Ann Admin", "ann@example.com"), person(BEA, "Bea Bell", "bea@example.com"), person(DAN, "Dan <Dole>", "dan@example.com")];

const TEAM: Row = {
  kind: "team", total: 2, people_total: 3, people: PEOPLE,
  topics: [
    { slug: "clients", label: "Clients", sensitive: false, holders_total: 2, holders: [
      { id: ANN, name: "Ann Admin", email: "ann@example.com", kind: "person", active: true, via: "administrator", owner: false },
      { id: BEA, name: "Bea Bell", email: "bea@example.com", kind: "person", active: true, via: "grant", owner: false },
      { id: "99999999-9999-4999-8999-999999999999", name: "Off Person", email: "off@example.com", kind: "person", active: false, via: "grant", owner: false },
    ] },
    { slug: "vault", label: "Vault", sensitive: true, holders_total: 0, holders: [] },
  ],
};
const OWNS: Row = {
  kind: "person", total: 1, people_total: 3, people: [],
  topics: [{ slug: OWN, label: null, sensitive: null, owner_id: BEA, owner_name: "Ona <Owner>", holders_total: 2, holders: [
    { id: BEA, name: "Ona <Owner>", email: "ona@example.com", kind: "person", active: true, via: "grant", owner: true, since: "2026-12-03T14:02:00Z" },
    { id: DAN, name: "Dan <Dole>", email: "dan@example.com", kind: "person", active: true, via: "grant", owner: false, since: "2026-12-04T09:00:00Z" },
  ] }],
};
const CHANGES: Row = {
  total: 4,
  rows: [
    { id: 4, at: "2026-12-03T14:02:00Z", kind: "stop", actor_name: "Ann Admin", actor_admin: true, person_name: "Bea Bell", topic_kind: "team", topic: "clients", topic_label: "Clients", topic_owner: null, reason: null, backfilled: false },
    { id: 3, at: "2026-12-03T13:00:00Z", kind: "share", actor_name: "Ona <Owner>", actor_admin: false, person_name: "Dan <Dole>", topic_kind: "person", topic: null, topic_label: null, topic_owner: "Ona <Owner>", reason: null, backfilled: false },
    { id: 2, at: "2026-12-02T10:00:00Z", kind: "stop", actor_name: null, actor_admin: false, person_name: "Bea Bell", topic_kind: "person", topic: null, topic_label: null, topic_owner: null, reason: "person removed", backfilled: false },
    { id: 1, at: "2026-12-01T00:00:00Z", kind: "share", actor_name: null, actor_admin: false, person_name: "Bea Bell", topic_kind: "team", topic: "clients", topic_label: "Clients", topic_owner: null, reason: "before the log began", backfilled: true },
  ],
};
const OVERVIEW: Row = {
  total: 3, agents: 2,
  rows: [
    { id: ANN, name: "Ann Admin", email: "owner@example.com", role: "administrator", active: true, connected: true, topics_read: 3 },
    { id: BEA, name: "Bea <Bell>", email: "bea@example.com", role: "reader", active: true, connected: false, topics_read: 1 },
    { id: DAN, name: "Dan Dole", email: "dan@example.com", role: "viewer", active: false, connected: true, topics_read: 0 },
  ],
};

type Over = { readonly old?: boolean; readonly level?: string; readonly team?: Row; readonly byGrant?: boolean };

function world(over: Over = {}) {
  const base = createScreens();
  const calls: { fn: string; args: unknown[] }[] = [];
  const rec = (fn: string, ...a: unknown[]) => { calls.push({ fn, args: a }); };
  const fresh = over.old
    ? {}
    : {
        sharingMatrix: async (email: string, kind: string, topic: string | null, limit: number, offset: number) => {
          rec("matrix", email, kind, topic, limit, offset);
          const src = kind === "team" ? (over.team ?? TEAM) : OWNS;
          if (topic === null) return src;
          return { ...src, topics: (src["topics"] as Row[]).filter((t) => t["slug"] === topic) };
        },
        sharingPerson: async (email: string, id: string) => {
          rec("person", email, id);
          return { person: { id, name: "Bea Bell", email: "bea@example.com", role: "reader", kind: "person", active: true }, topics: [
            { slug: "clients", kind: "team", label: "Clients", sensitive: false, own: false, via: "grant" },
            { slug: "vault", kind: "team", label: "Vault", sensitive: true, own: false, via: "administrator" },
            { slug: OWN, kind: "person", label: null, owner_name: "Ona <Owner>", own: false, via: "grant", since: "2026-12-04T09:00:00Z" },
            { slug: "t-aaaaaaaaaaaa", kind: "person", label: null, owner_name: "Bea Bell", own: true, via: "grant" },
          ] };
        },
        sharingSeeAs: async (email: string, id: string, q: string) => {
          rec("seeAs", email, id, q);
          return { total: 1, rows: [{ id: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee", title: "Plan <one>", drawer: "notes" }] };
        },
        sharingChanges: async () => CHANGES,
        ...(over.byGrant ? { adminReadsByGrant: async () => true } : {}),
        peopleOverview: async (email: string, limit: number, offset: number) => { rec("overview", email, limit, offset); return OVERVIEW; },
      };
  const store = { ...base.deps.store, ...fresh } as typeof base.deps.store;
  const deps = {
    ...base.deps,
    store,
    mode: async () => ({ kind: "ready", access: { ...ACCESS, ...(over.level ? { level: over.level } : {}) }, setupOpen: false }),
  } as typeof base.deps;
  const app = new Hono();
  app.route("/setup", makeSettingsRoutes(() => deps));
  return { ...base, deps, calls, http: client(app) };
}

const text = (r: Response) => r.text();

describe("Who sees what", () => {
  it("is for administrators only", async () => {
    const w = world();
    expect((await w.http.get("/setup/sharing")).status).toBe(401);
    expect((await w.http.get("/setup/sharing", ASSERT.reader)).status).toBe(403);
    expect((await w.http.get("/setup/sharing", ASSERT.stranger)).status).toBe(403);
  });

  it("draws a table for a small team: reads, reads (administrator), Stop only on grants, Share on the empty cells", async () => {
    const html = await text(await world().http.get("/setup/sharing", ASSERT.owner));
    expect(html).not.toMatch(/<script/i);
    expect(html).toContain("<table>");
    expect(html).toContain("reads (administrator)");
    // Bea's grant has Stop; Ann's administrator rule has none; empty cells have Share
    // Bea's team grant, Off Person's grant (folded part) and Dan's share of a person's topic; Ann (administrator rule) and the owner have none
    expect(html.match(/name="action" value="revoke"/g)?.length).toBe(3);
    expect(shown(html)).toContain('name="email" value="bea@example.com"');
    expect(html.match(/name="action" value="grant"/g)?.length).toBeGreaterThanOrEqual(4);
    expect(html).toContain('name="from" value="sharing"');
    // a cell holds no checkbox: the second yes for a restricted topic is asked on the confirm step; the word "sensitive" is not on the screen
    expect(html).not.toContain('name="sensitive_ack"');
    expect(html).not.toContain('type="checkbox"');
    expect(html).toContain('<span class="badge">Restricted</span>');
    expect(html).toContain("Restricted: administrators do not read this one by default");
    expect(html).not.toMatch(/sensitive:|>sensitive</i);
    // topics are named by label, never by slug
    expect(html).not.toContain("Clients (clients)");
    expect(html).not.toContain("(clients)");
    expect(html).not.toContain("(vault)");
    // names are escaped
    expect(html).toContain("Dan &lt;Dole&gt;");
    expect(html).not.toContain("Dan <Dole>");
    // switched-off people sit in a folded part
    expect(html).toContain("<details><summary>Switched-off people who still hold a topic (1)");
    // Stop works for a switched-off holder: it is in the folded part
    const folded = html.slice(html.indexOf("<details><summary>Switched-off"));
    expect(folded).toContain('name="action" value="revoke"');
    expect(shown(folded)).toContain('name="email" value="off@example.com"');
  });

  it("shows a topic that belongs to a person by owner and holders only, no name, no slug, owner has no Stop", async () => {
    const html = await text(await world().http.get("/setup/sharing", ASSERT.owner));
    expect(html).toContain("A topic of Ona &lt;Owner&gt;");
    expect(html).toContain("shared with Dan &lt;Dole&gt;");
    expect(html).toContain("since 3 Dec 2026");
    expect(html.replace(/value="[^"]*"/g, "")).not.toContain(OWN);
    // one Stop for Dan on that topic (and the one for Bea above); none for the owner
    expect(shown(html)).not.toContain('name="email" value="ona@example.com"');
    expect(shown(html)).toContain('name="email" value="dan@example.com"');
  });

  it("turns into one line per topic for a large team", async () => {
    const holders = Array.from({ length: 5 }, (_, i) => ({ id: `0000000${i}-0000-4000-8000-000000000000`, name: `Person ${i}`, email: `p${i}@example.com`, kind: "person", active: true, via: "grant", owner: false }));
    const team: Row = { ...TEAM, people_total: 20, people: [], topics: [{ slug: "clients", label: "Clients", sensitive: false, holders_total: 9, holders }] };
    const html = await text(await world({ team }).http.get("/setup/sharing", ASSERT.owner));
    expect(html).not.toContain("<table>");
    expect(shown(html)).toContain("Person 0, Person 1, Person 2");
    expect(html).toContain("+6 more");
    expect(html).toContain('href="/setup/sharing?topic=clients"');
    expect(html).toContain("more than 6 people or 12 topics");
  });

  it("0115: on a database where administrators read by grant, Restricted only means a second yes", async () => {
    const html = await text(await world({ byGrant: true }).http.get("/setup/sharing", ASSERT.owner));
    expect(html).toContain("Restricted: needs a second yes to share");
    expect(html).not.toContain("administrators do not read this one by default");
    expect(html).not.toContain("Yes, give this restricted topic");
    expect(html).not.toMatch(/sensitive:|>sensitive</i);
    // and the old words stay on a database from before 0115 (the other tests run there)
    const old = await text(await world().http.get("/setup/sharing", ASSERT.owner));
    expect(old).toContain("Restricted: administrators do not read this one by default");
    expect(old).not.toContain("needs a second yes to share");
  });

  it("0115: the grant kept for an administrator reads as a plain sentence", () => {
    const row = { kind: "share", reason: "kept when administrators began to read by grant", person_name: "Ann Admin", topic_kind: "team", topic: "clients", topic_label: "Clients", at: "2026-12-21T09:00:00Z", backfilled: false };
    expect(changeSentence(row)).toBe("Ann Admin kept reading Clients, as administrators began to read by sharing, 21 Dec 2026, 09:00.");
  });

  it("shows a slug only in a title, and only when two team topics share a label", async () => {
    const dup = (slug: string): Row => ({ slug, label: "Deals", sensitive: false, holders_total: 0, holders: [] });
    const team: Row = { ...TEAM, topics: [dup("deals-a"), dup("deals-b"), TEAM["topics"] ? (TEAM["topics"] as Row[])[0]! : dup("x")] };
    const html = await text(await world({ team }).http.get("/setup/sharing", ASSERT.owner));
    expect(html).toContain('<span title="deals-a">Deals</span>');
    expect(html).toContain('<span title="deals-b">Deals</span>');
    expect(html).not.toContain('title="clients"');
    expect(html).not.toContain("(deals-a)");
  });

  it("opens one topic with its holders and a Share by email, and one person with the see-as limit", async () => {
    const w = world();
    const topic = await text(await w.http.get("/setup/sharing?topic=clients", ASSERT.owner));
    expect(topic).toContain("Give it to (email)");
    expect(shown(topic)).toContain('name="email" value="off@example.com"');
    expect(topic).not.toContain("(clients)");
    expect(topic).toContain('name="topic" value="clients"');
    const p = await text(await w.http.get(`/setup/sharing?person=${BEA}&q=plan`, ASSERT.owner));
    expect(p).toContain("Shows only pages you can open yourself too");
    expect(p).toContain("Plan &lt;one&gt;");
    expect(p).toContain("finds 1 page you can also read");
    expect(p).toContain("A topic of Ona &lt;Owner&gt;");
    expect(p).toContain("Their own topic");
    expect(p.replace(/value="[^"]*"/g, "")).not.toContain(OWN);
    expect(w.calls.some((c) => c.fn === "seeAs" && c.args[2] === "plan")).toBe(true);
    expect((await w.http.get("/setup/sharing?person=nope", ASSERT.owner)).status).toBe(404);
    expect((await w.http.get("/setup/sharing?topic=BAD%20SLUG", ASSERT.owner)).status).toBe(404);
  });

  it("writes the changes as plain sentences, never an own-topic slug", async () => {
    const html = shown(await text(await world().http.get("/setup/sharing", ASSERT.owner)));
    expect(html).toContain("An administrator, Ann Admin, stopped Bea Bell reading Clients, 3 Dec 2026, 14:02.");
    expect(html).toContain("Ona &lt;Owner&gt; shared a topic of their own with Dan &lt;Dole&gt;, 3 Dec 2026, 13:00.");
    expect(html).toContain("Removing a person stopped Bea Bell reading a member's topic (since removed), 2 Dec 2026, 10:00.");
    expect(html).toContain("Before the log began, Bea Bell already held Clients.");
    expect(changeSentence({ kind: "page_in", actor_name: "Eve", topic_kind: "team", topic: "x", at: "2026-12-03T14:02:00Z" })).toBe("Eve put a page into x, 3 Dec 2026, 14:02.");
  });

  it("Stop on a person's topic: the two steps keep its slug out of every sentence, and go back to this screen", async () => {
    const w = world();
    const csrf = csrfIn(await text(await w.http.get("/setup/sharing", ASSERT.owner)));
    const fields = { csrf, action: "revoke", email: "dan@example.com", topic: OWN, from: "sharing" };
    const preview = await text(await w.http.post("/setup/people/change", fields, ASSERT.owner));
    expect(preview).toContain("Stop Dan &lt;Dole&gt; reading a topic of Ona &lt;Owner&gt;.");
    expect(preview).not.toContain(`>${OWN}<`);
    expect(preview).not.toContain("Add reader@example.com");
    expect(preview).toContain('href="/setup/sharing">No, go back');
    expect(preview).toContain('name="from" value="sharing"');
    const applied = await w.http.post("/setup/people/change", { ...fields, csrf: csrfIn(preview), confirm_code: "f".repeat(32) }, ASSERT.owner);
    expect(applied.status).toBe(200);
    expect(shown(await text(applied))).toContain("no longer reads a topic of Ona &lt;Owner&gt;");
    // the same flow for a team topic keeps the database's own words
    const team = await text(await w.http.post("/setup/people/change", { csrf, action: "revoke", email: "bea@example.com", topic: "clients", from: "sharing" }, ASSERT.owner));
    expect(shown(team)).toContain("Add reader@example.com as a reader.");
  });

  it("an old database: no item in the menu, the page asks for the update, People is the old screen", async () => {
    const w = world({ old: true });
    const health = await text(await w.http.get("/setup/health", ASSERT.owner));
    expect(health).not.toContain("/setup/sharing");
    expect(health).toContain("<span>People and topics</span>");
    const res = await w.http.get("/setup/sharing", ASSERT.owner);
    expect(res.status).toBe(503);
    expect(shown(await text(res))).toContain("Database update needed");
    const old = await text(await w.http.get("/setup/people", ASSERT.owner));
    expect(old).toContain("Give or take a topic");
  });

  it("has the item in the menu on a new database, and People is only People", async () => {
    const w = world();
    const health = await text(await w.http.get("/setup/health", ASSERT.owner));
    expect(health).toContain('href="/setup/sharing"');
    expect(health).toContain("<span>Who sees what</span>");
    expect(health).toContain("<span>People</span>");
  });
});

describe("People, only people", () => {
  it("lists people with kind, state, connected, reads N, source rules, and no topic forms", async () => {
    const html = await text(await world().http.get("/setup/people", ASSERT.owner));
    expect(html).not.toMatch(/<script/i);
    expect(html).toContain("Bea &lt;Bell&gt;");
    expect(html).toContain("Administrator");
    expect(html).toContain("Viewer");
    expect(html).toContain("Connected to Claude");
    expect(html).toContain("Has not connected Claude yet");
    expect(html).toContain("Switched off");
    expect(html).toContain(`href="/setup/sharing?person=${BEA}">reads 1 topic<`);
    expect(html).toContain("reads 3 topics");
    expect(html).toContain("Source rules");
    expect(html).toContain("2 agents have their own screen");
    expect(html).toContain('href="/setup/agents"');
    expect(html).not.toContain("Give or take a topic");
    expect(html).not.toContain("Make a topic");
    expect(html).not.toContain("Last signed in");
    // Add person, change kind and your own names stay
    expect(html).toContain("Add a person");
    expect(html).toContain("Change a person's kind");
    expect(html).toContain("Your name");
    // switch on / off per person (not for yourself)
    expect(html).toContain('name="action" value="deactivate"');
    expect(html).toContain('name="action" value="reactivate"');
    // one per active person who is not you, and the old "Remove a person" form
    expect(html.match(/name="action" value="deactivate"/g)?.length).toBe(2);
  });

  it("prints the sign-in line by level, and none when the level was not recorded", async () => {
    const people = shown(await text(await world({ level: "people" }).http.get("/setup/people", ASSERT.owner)));
    expect(people).toContain("Add bea@example.com to the Cloudflare rule so they can sign in.");
    expect(people).toContain('<a href="/setup">Sign-in settings</a>');
    const domain = shown(await text(await world({ level: "domain" }).http.get("/setup/people", ASSERT.owner)));
    expect(domain).toContain("Can sign in now.");
    const none = shown(await text(await world().http.get("/setup/people", ASSERT.owner)));
    expect(none).not.toContain("Cloudflare rule");
    expect(none).not.toContain("Can sign in now.");
    expect(signInLine("people", "x@example.com")).toContain("x@example.com");
    expect(signInLine("owner", "x@example.com")).toContain("limited to the owner");
    expect(signInLine(undefined, "x@example.com")).toBe("");
  });

  it("switches a person on through the existing two steps", async () => {
    const w = world();
    const csrf = csrfIn(await text(await w.http.get("/setup/people", ASSERT.owner)));
    const res = await w.http.post("/setup/people/change", { csrf, action: "reactivate", email: "dan@example.com" }, ASSERT.owner);
    expect(res.status).toBe(200);
    expect(w.fake.calls.find((c) => c.fn === "twoStep")?.args[1]).toMatchObject({ fn: "admin_person_reactivate", args: { p_person_email: "dan@example.com" } });
  });

  it("keeps the old address for making a topic, and the grant form still works from the old place", async () => {
    const w = world();
    const csrf = csrfIn(await text(await w.http.get("/setup/people", ASSERT.owner)));
    const res = await w.http.post("/setup/people/change", { csrf, action: "grant", email: "bea@example.com", topic: "deals" }, ASSERT.owner);
    expect(res.status).toBe(200);
    expect(await text(res)).toContain('href="/setup/people">No, go back');
    const make = await w.http.post("/setup/people/topic", { csrf, topic: "deals", label: "Deals" }, ASSERT.owner);
    expect(make.status).toBe(200);
  });
});

describe("After Add person: what was done and what comes next", () => {
  const add = async (w: ReturnType<typeof world>, role: string) => {
    const csrf = csrfIn(await text(await w.http.get("/setup/people", ASSERT.owner)));
    const form = { csrf, action: "add", email: "bea@example.com", display_name: "Bea Bell", role };
    const preview = await text(await w.http.post("/setup/people/change", form, ASSERT.owner));
    const code = /name="confirm_code" value="([0-9a-f]{32})"/.exec(preview)?.[1] ?? "";
    return { preview, applied: shown(await text(await w.http.post("/setup/people/change", { ...form, confirm_code: code }, ASSERT.owner))) };
  };

  it("says what was added and lists the next steps for the people level", async () => {
    const { applied } = await add(world({ level: "people" }), "reader");
    expect(applied).toContain("Added Bea Bell as a Member.");
    expect(applied).toMatch(/<ol><li>Add bea@example.com to your Cloudflare rule so Bea can sign in\. <a href="\/setup">Sign-in settings<\/a><\/li><li>Tell Bea the address of this Engine\.<\/li><li>Share topics with Bea on <a href="\/setup\/sharing">Who sees what<\/a>\.<\/li><\/ol>/);
  });

  it("the domain level: step one is that Bea can sign in now", async () => {
    const { applied } = await add(world({ level: "domain" }), "reader");
    expect(applied).toContain("<li>Bea can sign in now.</li>");
    expect(applied).not.toContain("Cloudflare rule");
  });

  it("a level that was not recorded: no sign-in step", async () => {
    const { applied } = await add(world(), "reader");
    expect(applied).toContain("Added Bea Bell as a Member.");
    expect(applied.match(/<li>/g)?.length).toBe(2);
    expect(applied).not.toContain("sign in");
  });

  it("a Viewer: the sharing step says a Viewer reads only what is shared; an Administrator is named as one", async () => {
    const viewer = (await add(world({ level: "people" }), "viewer")).applied;
    expect(viewer).toContain("Added Bea Bell as a Viewer.");
    expect(viewer).toContain("A Viewer reads only what is shared with them.");
    expect((await add(world({ level: "people" }), "administrator")).applied).toContain("Added Bea Bell as an Administrator.");
  });

  it("each preview says in one sentence what the person will and will not be able to do (the Who sees what words)", async () => {
    const w = world();
    const member = (await add(w, "reader")).preview;
    expect(member).toContain("Afterwards Bea Bell writes their own pages and adds sources, and reads nothing of yours until you share topics with them.");
    expect((await add(w, "viewer")).preview).toContain("only reads what is shared with them, and writes or adds nothing");
    const csrf = csrfIn(await text(await w.http.get("/setup/people", ASSERT.owner)));
    const off = await text(await w.http.post("/setup/people/change", { csrf, action: "deactivate", email: "dan@example.com" }, ASSERT.owner));
    expect(off).toContain("cannot sign in or read anything. Their pages stay theirs.");
    const kind = await text(await w.http.post("/setup/people/change", { csrf, action: "role", email: "dan@example.com", role: "viewer" }, ASSERT.owner));
    expect(kind).toContain("only reads what is shared with them");
    for (const html of [member, off, kind]) expect(visibleText(html)).not.toMatch(/\b(grant|sensitive)\b/i);
  });
});

describe("the availability probe", () => {
  it("remembers a yes; asks again after a no only once the wait is over", async () => {
    let n = 0;
    const store = { peopleOverview: async () => { n += 1; throw new AppMissingFunctionError("app_people_overview"); } };
    expect(await adminSharingAvailable(store, "x@example.com", 1_000_000)).toBe(false);
    expect(await adminSharingAvailable(store, "x@example.com", 1_001_000)).toBe(false);
    expect(n).toBe(1);
    expect(await adminSharingAvailable(store, "x@example.com", 1_061_000)).toBe(false);
    expect(n).toBe(2);
    expect(await adminSharingAvailable({}, "x@example.com")).toBe(false);
    const ok = { peopleOverview: async () => ({}) };
    expect(await adminSharingAvailable(ok, "x@example.com")).toBe(true);
    expect(await adminSharingAvailable(ok, "x@example.com")).toBe(true);
  });
});

describe("no retired words or slugs on Who sees what and People", () => {
  it("the table, the list, a topic, a person, and People at each level (a database that reads by sharing)", async () => {
    const urls = ["/setup/sharing", "/setup/sharing?view=list", "/setup/sharing?topic=clients", `/setup/sharing?person=${ANN}`, "/setup/people"];
    for (const level of [undefined, "people", "domain", "owner"] as const) {
      for (const url of urls) {
        const w = world({ byGrant: true, ...(level ? { level } : {}) });
        const res = await w.http.get(url, ASSERT.owner);
        expect(res.status, `${level} ${url}`).toBe(200);
        expectNoRetiredWords(await res.text(), `${level ?? "unrecorded"} ${url}`);
      }
    }
  });
});

describe("no retired words on Agents", () => {
  it("the Agents screen, with an agent that holds a topic", async () => {
    const w = world();
    const agents = {
      list: async () => [{ handle: "scribe", name: "Scribe", clientTail: "abc123", active: true, addedAt: null, addedBy: null, lastUsedAt: null, topics: ["clients"] }],
      setActive: async () => ({ changed: true }),
      add: async () => ({ status: "applied", summary: "" }),
    } as never;
    const app = new Hono();
    app.route("/setup", makeSettingsRoutes(() => w.deps, agents));
    const res = await client(app).get("/setup/agents", ASSERT.owner);
    expect(res.status).toBe(200);
    expectNoRetiredWords(await res.text(), "agents");
  });
});

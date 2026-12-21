import { describe, it, expect } from "vitest";
import { Hono } from "hono";
import { makeOwnerRoutes } from "../../src/app/owner-routes.js";
import { shareHtml, shareLines, shareStateOf, type ShareState } from "../../src/app/share-view.js";
import type { Row } from "../../src/app/store.js";
import { ASSERT, PAGE_ID, READER, client, createScreens, csrfIn } from "./fakes.js";
import { visibleText } from "./words.js";

const OWN = "t-0123456789ab";
const OWN2 = "t-ba9876543210";
const NAMES = { [OWN]: "Clients", [OWN2]: "Leads", ops: "Ops" };

const state = (over: Row): ShareState =>
  shareStateOf({ share_topics: [], only_you: [], can_share: [], items: 2, private: false, personal: false, own: [], pick_own: [], can_move_team: false, via_tag: [], sources: [], ...over }) as ShareState;
const line = (over: Row): string => shareLines(state(over), NAMES).join(" | ");
const bea = { id: "b", name: "Bea Bell" };
const dan = { id: "d", name: "Dan <Four>" };

describe("the one true line on a page's Who reads this block", () => {
  it("only you, private, personal", () => {
    expect(line({})).toBe("Only you.");
    expect(line({ private: true, only_you: ["ops"] })).toBe("Private page: only you.");
    expect(line({ personal: true, share_topics: ["ops"] })).toBe("Personal: only you.");
  });

  it("an own topic by its name and the people; a team topic by its label and no names", () => {
    expect(line({ share_topics: [OWN], own: [{ topic: OWN, name: "Clients", state: "shared", readers: [bea, dan] }] })).toBe("Shared in Clients with Bea Bell and Dan &lt;Four&gt;.");
    expect(line({ share_topics: [OWN], own: [{ topic: OWN, name: "Clients", state: "shared", readers: [bea] }] })).toBe("Shared in Clients with Bea Bell.");
    expect(line({ share_topics: [OWN], own: [{ topic: OWN, name: "Clients", state: "shared", readers: [] }] })).toBe("Shared in Clients with nobody yet.");
    expect(line({ share_topics: ["ops"] })).toBe("Shared in Ops.");
  });

  it("more than three people: a count linking to the list", () => {
    const five = ["a", "b", "c", "d", "e"].map((n) => ({ id: n, name: n }));
    expect(line({ share_topics: [OWN], own: [{ topic: OWN, name: "Clients", state: "shared", readers: five }] })).toBe('Shared in Clients with <a href="/app/sharing">5 people</a>.');
  });

  it("waiting for a yes, and not shared because a source is not in the topic", () => {
    expect(line({ own: [{ topic: OWN, name: "Clients", state: "waiting", readers: [] }] })).toBe("In Clients, waiting for your yes.");
    expect(line({ own: [{ topic: OWN, name: "Clients", state: "not_shared", readers: [] }] })).toBe("In Clients, not shared: a source is not in this topic.");
    expect(line({ only_you: ["ops"] })).toBe("In Ops, not shared: a source is not in this topic.");
  });

  it("names a topic by its label, and never shows a slug", () => {
    const html = shareHtml(state({ share_topics: [OWN2], only_you: ["ops"], own: [{ topic: OWN, name: "Clients", state: "waiting", readers: [] }] }), PAGE_ID, "tok", "/back", NAMES);
    expect(visibleText(html)).not.toMatch(/\bt-[0-9a-f]{12}\b/);
  });
});

describe("the two actions", () => {
  const html = (over: Row) => shareHtml(state(over), PAGE_ID, "tok", "/app/pages/x", NAMES);

  it("a waiting page gets a yes button; the pick list holds own topics and the team topics the page is filed in", () => {
    const h = html({ own: [{ topic: OWN, name: "Clients", state: "waiting", readers: [] }], pick_own: [{ topic: OWN2, name: "Leads" }], can_share: ["ops"] });
    expect(h).toContain("Yes, share this page in Clients");
    expect(h).toContain(`<option value="${OWN2}">Leads</option>`);
    expect(h).toContain('<option value="ops">Ops</option>');
    expect(h).toContain("Put this page in a topic");
    expect(h).toContain(`action="/app/pages/${PAGE_ID}/put"`);
  });

  it("take out: each own topic the page is in; a team topic only for the Engine owner", () => {
    const own = [{ topic: OWN, name: "Clients", state: "shared", readers: [bea] }];
    const member = html({ share_topics: [OWN, "ops"], own });
    expect(member).toContain("Take this page out of Clients");
    expect(member).not.toContain("Take this page out of Ops");
    expect(member).toContain("Taking a page out of one of your topics keeps that topic on its sources");
    expect(html({ share_topics: [OWN, "ops"], own, can_move_team: true })).toContain("Take this page out of Ops");
  });

  it("a private or Personal page is offered nothing to put", () => {
    expect(html({ private: true, pick_own: [{ topic: OWN2, name: "Leads" }], can_share: ["ops"] })).not.toContain("Put this page in a topic");
    expect(html({ personal: true, pick_own: [{ topic: OWN2, name: "Leads" }] })).not.toContain("Put this page in a topic");
  });

  it("an empty state gives nothing to press", () => {
    expect(html({})).not.toContain("<form");
  });
});

function world() {
  const base = createScreens();
  const calls: { fn: string; args: unknown[] }[] = [];
  const rec = (fn: string, ...args: unknown[]) => { calls.push({ fn, args }); };
  base.fake.state.share = { share_topics: ["ops"], only_you: [], can_share: [], items: 2, private: false, personal: false, own: [{ topic: OWN, name: "Clients", state: "waiting", readers: [] }], pick_own: [{ topic: OWN2, name: "Leads" }], can_move_team: true, via_tag: [], sources: [] };
  const mine: Row = { can_manage: true, topics: [{ topic: OWN, name: "Clients", pages: 1, not_shared: 1, shared_with: [] }, { topic: OWN2, name: "Leads", pages: 0, not_shared: 0, shared_with: [] }] };
  const own = {
    myTopics: async () => mine,
    sharedTopics: async () => [],
    topicNames: async () => NAMES,
    topicPagesPreview: async (...a: unknown[]) => { rec("preview", ...a); return { who: ["Bea Bell"], ok: [{ id: PAGE_ID, title: "Acme", drawer: "organisations" }], blocked: [], already: 0, others: [] }; },
    pageTopicOut: async (...a: unknown[]) => { rec("out", ...a); return { out: true }; },
    pageTopicLeave: async (...a: unknown[]) => { rec("leave", ...a); return true; },
  };
  const VIC = "viewer@example.com";
  const store = {
    ...base.deps.store, ...own,
    whoami: async (email: string) => (email === VIC ? { role: "viewer", pending_reviews: 0, flagged: 0, pages: 0 } : base.deps.store.whoami(email)),
    pageView: (email: string, id: string) => base.deps.store.pageView(email === VIC ? READER : email, id),
    shareState: (email: string, id: string) => base.deps.store.shareState(email === VIC ? READER : email, id),
  } as typeof base.deps.store;
  const deps = {
    ...base.deps, store,
    guard: { ...base.deps.guard, verify: async (a: string, aud: string, team: string) => (a === "assert.viewer" ? { email: VIC } : base.deps.guard.verify(a, aud, team)) },
  } as typeof base.deps;
  const app = new Hono();
  app.route("/app", makeOwnerRoutes(() => deps));
  return { calls, http: client(app) };
}
const csrfOf = async (w: ReturnType<typeof world>) => csrfIn(await (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text());

describe("the page screen's actions", () => {
  it("shows the block to the owner, with the yes button, and never to a Viewer", async () => {
    const w = world();
    const html = await (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text();
    expect(visibleText(html)).toContain("In Clients, waiting for your yes.");
    expect(visibleText(html)).toContain("Shared in Ops.");
    expect(html).toContain("Yes, share this page in Clients");
    const viewer = await (await w.http.get(`/app/pages/${PAGE_ID}`, "assert.viewer" as never)).text();
    expect(viewer).not.toContain("Who reads this");
    expect(viewer).not.toContain("Yes, share this page in Clients");
  });

  it("a page that is not the caller's has no block (the database answers nothing)", async () => {
    const w = world();
    const other = await w.http.get(`/app/pages/99999999-9999-4999-8999-999999999999`, ASSERT.reader);
    expect(await other.text()).not.toContain("Who reads this");
  });

  it("an own topic goes to the same review the Find screen uses, with the page ticked", async () => {
    const w = world();
    const csrf = await csrfOf(w);
    const res = await w.http.post(`/app/pages/${PAGE_ID}/put`, { csrf, topic: OWN }, ASSERT.reader);
    expect(res.status).toBe(200);
    expect(w.calls.find((c) => c.fn === "preview")?.args.slice(1)).toEqual([OWN, [PAGE_ID]]);
    expect(visibleText(await res.text())).toContain("Acme");
  });

  it("a team topic goes to the confirm page", async () => {
    const w = world();
    const csrf = await csrfOf(w);
    const res = await w.http.post(`/app/pages/${PAGE_ID}/put`, { csrf, topic: "clients" }, ASSERT.reader);
    expect(res.status).toBe(200);
    expect(visibleText(await res.text())).toContain("Put this page in");
  });

  it("taking out asks first, then calls the database; an own topic and a team topic take different functions", async () => {
    const w = world();
    const csrf = await csrfOf(w);
    const ask = await (await w.http.post(`/app/pages/${PAGE_ID}/out`, { csrf, topic: OWN }, ASSERT.reader)).text();
    expect(visibleText(ask)).toContain("Its sources keep the topic, so other pages built from them are not affected unless they have their own yes.");
    expect(w.calls.some((c) => c.fn === "out")).toBe(false);
    const done = await w.http.post(`/app/pages/${PAGE_ID}/out`, { csrf, topic: OWN, confirm: "yes" }, ASSERT.reader);
    expect(done.status).toBe(303);
    expect(w.calls.find((c) => c.fn === "out")?.args.slice(1)).toEqual([PAGE_ID, OWN]);
    await w.http.post(`/app/pages/${PAGE_ID}/out`, { csrf, topic: "ops", confirm: "yes" }, ASSERT.reader);
    expect(w.calls.find((c) => c.fn === "leave")?.args.slice(1)).toEqual([PAGE_ID, "ops"]);
  });

  it("refuses a form without the page's token and a bad topic", async () => {
    const w = world();
    expect((await w.http.post(`/app/pages/${PAGE_ID}/out`, { topic: OWN }, ASSERT.reader)).status).toBe(403);
    const csrf = await csrfOf(w);
    expect((await w.http.post(`/app/pages/${PAGE_ID}/put`, { csrf, topic: "Bad Topic!" }, ASSERT.reader)).status).toBe(400);
    expect(w.calls.some((c) => c.fn === "out" || c.fn === "leave")).toBe(false);
  });
});

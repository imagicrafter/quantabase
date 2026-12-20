import { shown } from "../shown.js";
import { describe, it, expect } from "vitest";
import { Hono } from "hono";
import { makeOwnerRoutes } from "../../src/app/owner-routes.js";
import type { Row } from "../../src/app/store.js";
import { ASSERT, OWNER, READER, client, createScreens } from "./fakes.js";

// The fake clock (fakes.ts now) is 2027-01-15.
const ID = (n: number) => `00000000-0000-4000-8000-${String(n).padStart(12, "0")}`;
const page = (n: number, drawer: string, title: string, fields: Row): Row => ({
  id: ID(n), drawer, key: `${drawer}:${n}`, title, description: null, topics: ["clients"],
  status: "current", updated_at: "2027-01-01T00:00:00Z", fields,
});

const PEOPLE: Row[] = [
  page(1, "people", "Wren <Ashby>", { next_date: "2027-01-10", last_contact: "2026-12-01" }),
  page(2, "people", "Tamsin Vale", { next_date: "2027-01-19", last_contact: "2027-01-12" }),
  page(3, "people", "Orrin Pike", { last_contact: "2026-10-01" }),
  page(4, "people", "Lysa Crane", { next_date: "2027-03-01" }),
];
const DEALS: Row[] = [
  page(11, "deals", "Moss Harbour audit", { stage: "proposal", value: 12000, next_date: "2027-01-20" }),
  page(12, "deals", "Fenwick rollout", { stage: "lead", value: 3000, next_date: "2027-01-05" }),
  page(13, "deals", "Quill renewal", { stage: "won", value: 8000 }),
  page(14, "deals", "Bramble pilot", { stage: "lost", value: 500 }),
];

function world(rows: Row[] = [...PEOPLE, ...DEALS], timeZone?: string) {
  const screens = createScreens(timeZone ? { timeZone } : {});
  screens.fake.state.templates = ["consulting"];
  screens.fake.state.entityRows = rows;
  const app = new Hono();
  app.route("/app", makeOwnerRoutes(() => screens.deps));
  return { ...screens, http: client(app) };
}

const get = async (w: ReturnType<typeof world>, path: string, who: string = ASSERT.reader) => {
  const res = await w.http.get(path, who);
  return { status: res.status, html: await res.text() };
};
const order = (html: string, names: string[]) => names.map((n) => html.indexOf(n));
const increasing = (xs: number[]) => xs.every((x, i) => x >= 0 && (i === 0 || x > xs[i - 1]!));

describe("drawer list views", () => {
  it("the drawer screen shows its template's list views as tabs", async () => {
    const w = world();
    const people = (await get(w, "/app/knowledge/people")).html;
    expect(people).toMatch(/<nav class="tabs view-tabs"[^>]*>.*All pages.*Recent contact.*Follow up/s);
    expect(people).toContain('href="/app/knowledge/people?lv=follow_up"');
    const deals = (await get(w, "/app/knowledge/deals")).html;
    expect(deals).toContain('href="/app/knowledge/deals?lv=pipeline"');
    expect(deals).toContain(">Pipeline<");
    // The plain list does not read the view rows.
    expect(w.fake.calls.some((c) => c.fn === "entityRows")).toBe(false);
  });

  it("follow up: only dated pages, oldest first, overdue flagged, escaped", async () => {
    const w = world();
    const { html } = await get(w, "/app/knowledge/people?lv=follow_up");
    expect(w.fake.calls.find((c) => c.fn === "entityRows")?.args).toEqual([READER, ["people"], { hasField: "next_date" }]);
    expect(html).toMatch(/aria-current="page"[^>]*>Follow up|>Follow up<\/a>/);
    expect(html).toContain("Wren &lt;Ashby&gt;");
    expect(html).not.toContain("Wren <Ashby>");
    expect(html).not.toContain("Orrin Pike");
    expect(increasing(order(html, ["Wren &lt;Ashby&gt;", "Tamsin Vale", "Lysa Crane"]))).toBe(true);
    expect(html).toMatch(/<tr class="overdue">.*Wren &lt;Ashby&gt;.*<span class="badge warn">overdue<\/span>/s);
    expect((html.match(/>overdue</g) ?? []).length).toBe(1);
    expect(html).toContain(`href="/app/pages/${ID(1)}?back=${encodeURIComponent("/app/knowledge/people?lv=follow_up").replace(/&/g, "&amp;")}"`);
    expect(shown(html)).toContain("3 pages");
  });

  it("recent contact: newest first, pages without a date last", async () => {
    const { html } = await get(world(), "/app/knowledge/people?lv=recent_contact");
    expect(increasing(order(html, ["Tamsin Vale", "Wren &lt;Ashby&gt;", "Orrin Pike", "Lysa Crane"]))).toBe(true);
  });

  it("pipeline: grouped by stage in order, value and next date shown, won and lost collapsed at the end", async () => {
    const { html } = await get(world(), "/app/knowledge/deals?lv=pipeline");
    expect(increasing(order(html, [">Lead<", ">Proposal<", ">Won<", ">Lost<"]))).toBe(true);
    expect(html).not.toContain(">Qualified<");
    expect(html).toMatch(/<th>Value<\/th>/);
    expect(html).toMatch(/<th>Follow up on<\/th>/);
    expect(html).toContain("12000");
    expect(html).toMatch(/<details class="view-group" open><summary>.*Lead/s);
    expect(html).toMatch(/<details class="view-group"><summary><span>Won<\/span>/);
    expect(html).toMatch(/<details class="view-group"><summary><span>Lost<\/span>/);
    // An open deal whose next date has passed is flagged.
    expect(html).toMatch(/<tr class="overdue">.*Fenwick rollout/s);
  });

  it("an unknown view falls back to the plain list", async () => {
    const w = world();
    const { status, html } = await get(w, "/app/knowledge/people?lv=%3Cscript%3E");
    expect(status).toBe(200);
    expect(html).not.toMatch(/<script/i);
    expect(w.fake.calls.some((c) => c.fn === "drawerPages")).toBe(true);
    expect(w.fake.calls.some((c) => c.fn === "entityRows")).toBe(false);
  });

  it("a view that cannot be read says so and does not fail the page", async () => {
    const w = world();
    w.fake.state.entityRowsFail = true;
    const { status, html } = await get(w, "/app/knowledge/people?lv=follow_up");
    expect(status).toBe(200);
    expect(html).toContain("This view could not be read just now.");
  });

  it("access: only the signed-in person's own pages; another person sees none, a stranger is refused", async () => {
    const w = world();
    const other = await get(w, "/app/knowledge/people?lv=follow_up", ASSERT.owner);
    expect(w.fake.calls.find((c) => c.fn === "entityRows")?.args[0]).toBe(OWNER);
    expect(other.html).not.toContain("Tamsin Vale");
    expect(other.html).toContain("Nothing to show in this view.");
    const stranger = await get(w, "/app/knowledge/people?lv=follow_up", ASSERT.stranger);
    expect(stranger.status).toBe(403);
    expect(stranger.html).not.toContain("Tamsin Vale");
  });
});

describe("projects: by stage", () => {
  const PROJECTS: Row[] = [
    page(31, "projects", "Cedar fit-out", { status: "active", next_date: "2027-02-01", next_step: "Order doors" }),
    page(32, "projects", "Alder survey", { status: "proposed" }),
    page(33, "projects", "Birch handover", { next_step: "Sign off" }),
    page(34, "projects", "Elm closeout", { status: "done" }),
  ];

  it("the tab, the column labels and the empty group read in plain words", async () => {
    const w = world([...PROJECTS]);
    const shelf = (await get(w, "/app/knowledge/projects")).html;
    expect(shelf).toContain('href="/app/knowledge/projects?lv=by_stage"');
    expect(shelf).toContain(">By stage<");
    const { html } = await get(w, "/app/knowledge/projects?lv=by_stage");
    expect(html).toMatch(/<th>Follow up on<\/th>/);
    expect(html).toContain("<summary><span>No stage set</span>");
    expect(html).toMatch(/<details class="view-group"><summary><span>No stage set<\/span>/);
    expect(html).toMatch(/<details class="view-group" open><summary><span>Active<\/span>/);
    // The group with no stage comes last among the open groups.
    expect(increasing(order(html, [">Proposed<", ">Active<", ">Done<", "No stage set"]))).toBe(true);
    expect(html).not.toContain("due_date");
  });
});

describe("the Follow up card on To do", () => {
  it("lists people, organisation and deal pages due within 7 days, soonest first, overdue flagged", async () => {
    const w = world();
    const { html } = await get(w, "/app/todo");
    const call = w.fake.calls.find((c) => c.fn === "entityRows");
    expect(call?.args[0]).toBe(READER);
    expect(call?.args[1]).toEqual(expect.arrayContaining(["people", "organisations", "deals"]));
    expect(html).toMatch(/<h2>Follow up <span class="count">4<\/span><\/h2>/);
    expect(increasing(order(html, ["Fenwick rollout", "Wren &lt;Ashby&gt;", "Tamsin Vale", "Moss Harbour audit"]))).toBe(true);
    expect(html).not.toContain("Lysa Crane");
    expect(html).toContain(`href="/app/pages/${ID(12)}"`);
    expect((html.match(/>overdue</g) ?? []).length).toBe(2);
  });

  it("also lists projects with a follow-up date (it picks every shelf that has that field)", async () => {
    const w = world([...PEOPLE, ...DEALS, page(21, "projects", "Harbour rollout", { status: "active", next_date: "2027-01-12", next_step: "Book the crew" })]);
    const { html } = await get(w, "/app/todo");
    expect(w.fake.calls.find((c) => c.fn === "entityRows")?.args[1]).toEqual(expect.arrayContaining(["projects"]));
    expect(html).toContain("Harbour rollout");
    expect(html).toContain("Book the crew");
    expect(html).toContain(`href="/app/pages/${ID(21)}"`);
  });

  it("shows at most 10", async () => {
    const many = Array.from({ length: 14 }, (_, i) => page(100 + i, "people", `Person ${String(i).padStart(2, "0")}`, { next_date: "2027-01-16" }));
    const { html } = await get(world(many), "/app/todo");
    expect(html).toMatch(/<h2>Follow up <span class="count">14<\/span>/);
    expect((html.match(/Person \d\d/g) ?? []).length).toBe(10);
  });

  it("a card that cannot be read says so; the page still renders", async () => {
    const w = world();
    w.fake.state.entityRowsFail = true;
    const { status, html } = await get(w, "/app/todo");
    expect(status).toBe(200);
    expect(html).toMatch(/Follow up<\/h2><p class="hint">This list could not be read just now/);
  });
});

describe("round 2: dates, the row cap and the time zone", () => {
  it("follow up asks the database only for pages with the date (so the most overdue are never cut); pipeline asks for all", async () => {
    const w = world();
    await get(w, "/app/knowledge/deals?lv=pipeline");
    expect(w.fake.calls.find((c) => c.fn === "entityRows")?.args[2]).toEqual({});
    await get(w, "/app/todo");
    expect(w.fake.calls.filter((c) => c.fn === "entityRows")[1]?.args[2]).toEqual({ hasField: "next_date" });
  });

  it("says when the list was cut at the row cap, on a view and on the card", async () => {
    const w = world();
    w.fake.state.entityTruncated = true;
    const view = (await get(w, "/app/knowledge/people?lv=follow_up")).html;
    expect(view).toContain("This list was cut at 2000 pages");
    const todo = (await get(w, "/app/todo")).html;
    expect(todo).toContain("This list was cut at 2000 pages");
  });

  it("a next date that will not parse is shown as-is, last, never overdue and never on the card", async () => {
    const odd = page(5, "people", "Juniper Holt", { next_date: "12/05/2026" });
    const w = world([...PEOPLE, odd]);
    const view = (await get(w, "/app/knowledge/people?lv=follow_up")).html;
    expect(view).toContain("12/05/2026");
    expect(increasing(order(view, ["Lysa Crane", "Juniper Holt"]))).toBe(true);
    expect(view).not.toMatch(/<tr class="overdue">(?:(?!<\/tr>).)*Juniper Holt/s);
    const todo = (await get(w, "/app/todo")).html;
    expect(todo).not.toContain("Juniper Holt");
  });

  it("today is the Engine's time zone: 08:00 UTC on the 15th is still the 14th in Honolulu", async () => {
    const due14 = page(6, "people", "Calder Moss", { next_date: "2027-01-14" });
    const utc = (await get(world([due14]), "/app/knowledge/people?lv=follow_up")).html;
    expect(utc).toMatch(/<tr class="overdue">.*Calder Moss/s);
    const hnl = (await get(world([due14], "Pacific/Honolulu"), "/app/knowledge/people?lv=follow_up")).html;
    expect(hnl).toContain("Calder Moss");
    expect(hnl).not.toContain(">overdue<");
  });
});

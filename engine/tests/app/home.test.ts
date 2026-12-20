import { describe, it, expect } from "vitest";
import { Hono } from "hono";
import { makeOwnerRoutes } from "../../src/app/owner-routes.js";
import type { Row } from "../../src/app/store.js";
import { uniquePairs, headlineHtml } from "../../src/app/todo-routes.js";
import { ASSERT, client, createScreens } from "./fakes.js";

const OK_BACKUP: Row = { repo: "acme/backup", branch: "main", enabled: true, has_token: true, last_status: "done", last_finished_at: "2027-01-14T03:00:00Z" };

// The fake clock (fakes.ts now) is 2027-01-15. Synthetic data only.
const ID = (n: number) => `00000000-0000-4000-8000-${String(n).padStart(12, "0")}`;
const page = (n: number, drawer: string, title: string, fields: Row): Row => ({
  id: ID(n), drawer, key: `${drawer}:${n}`, title, description: null, topics: ["clients"],
  status: "current", updated_at: "2027-01-01T00:00:00Z", fields,
});

function world(patch: (store: Record<string, unknown>) => void = () => undefined, rows: Row[] = []) {
  const screens = createScreens();
  screens.fake.state.templates = ["consulting"];
  screens.fake.state.entityRows = rows;
  const deps = screens.deps as { store: Record<string, unknown> };
  deps.store = { ...screens.fake.store };
  patch(deps.store);
  const app = new Hono();
  app.route("/app", makeOwnerRoutes(() => screens.deps));
  return { ...screens, http: client(app) };
}
const get = async (w: ReturnType<typeof world>, path: string, who: string = ASSERT.reader) => {
  const res = await w.http.get(path, who);
  return { status: res.status, html: await res.text() };
};
const main = (html: string) => html.slice(html.indexOf('<main class="content">'));
const increasing = (xs: number[]) => xs.every((x, i) => x >= 0 && (i === 0 || x > xs[i - 1]!));

describe("Home", () => {
  it("is titled Home, drops 'Signed in as', and runs top to bottom: search, Needs you, Follow up, Recently changed", async () => {
    const w = world(undefined, [page(1, "people", "Wren Ashby", { next_date: "2027-01-10" })]);
    const { status, html } = await get(w, "/app");
    expect(status).toBe(200);
    expect(html).toContain("<title>Home");
    expect(html).toContain("<h1>Home</h1>");
    expect(html).not.toContain("Signed in as");
    const body = main(html);
    expect(body).toContain('<form method="get" action="/app/knowledge" class="search-row">');
    expect(increasing([
      body.indexOf('class="search-row"'), body.indexOf("<h2>Needs you</h2>"), body.indexOf("<h2>Follow up this week"), body.indexOf("<h2>Recently changed</h2>"),
    ])).toBe(true);
    expect(body).toContain("Wren Ashby");
    expect(body).not.toContain("Your library is empty");
  });

  it("Needs you: counts with links to the screens that decide", async () => {
    const { html } = await get(world(), "/app");
    expect(html).toMatch(/<a href="\/app\/reviews">Changes to approve<\/a> <span class="count">1<\/span>/);
    expect(html).toMatch(/<a href="\/app\/flagged">Held mail<\/a> <span class="count">1<\/span>/);
    expect(html).not.toContain("Nothing needs you.");
  });

  it("Needs you: with none of either, it says so; and an empty library gets the one quiet line", async () => {
    const w = world();
    w.fake.state.backup = { ...w.fake.state.backup, ...OK_BACKUP };
    const { html } = await get(w, "/app", ASSERT.owner);
    expect(html).toContain("<p>Nothing needs you.</p>");
    expect(html).toContain("Your library is empty. Ask your Claude to tell it about a client, a decision or how you do a job, or connect a source.");
    expect(html).toContain('href="/app/sources"');
  });

  it("Recently changed is the Reading room's own list", async () => {
    const home = (await get(world(), "/app")).html;
    const room = (await get(world(), "/app/knowledge")).html;
    const card = (h: string) => /<section class="card"><h2>Recently changed<\/h2>.*?<\/section>/s.exec(h)?.[0] ?? "";
    expect(card(home)).toContain("Acme &lt;Corp&gt;");
    expect(card(home).replace(/\?back=[^"]*/g, "")).toBe(card(room).replace(/\?back=[^"]*/g, ""));
  });

  it("a card that cannot be read says so and the page still opens", async () => {
    const w = world((s) => {
      s["reviews"] = async () => { throw new Error("db down"); };
      s["flagged"] = async () => { throw new Error("db down"); };
      s["entityRows"] = async () => { throw new Error("db down"); };
      s["knowledgeTree"] = async () => { throw new Error("db down"); };
    }, [page(1, "people", "Wren Ashby", { next_date: "2027-01-10" })]);
    const { status, html } = await get(w, "/app");
    expect(status).toBe(200);
    expect(html).toContain("Changes to approve: this list could not be read just now.");
    expect(html).toContain("Held mail: this list could not be read just now.");
    expect(html).not.toContain("Nothing needs you.");
    expect(html).toMatch(/<h2>Follow up this week<\/h2><p class="hint">This list could not be read just now/);
    expect(html).toMatch(/<h2>Recently changed<\/h2><p class="hint">This list could not be read just now/);
    expect(html).not.toContain("Your library is empty");
  });
});

describe("To do", () => {
  const A = ID(101);
  const B = ID(102);
  const pair = (id: string, a: string, b: string): Row => ({ id, drawer: "concepts", reason: "similar", score: 0.9, a: { id: a, title: `Page ${a.slice(-3)}` }, b: { id: b, title: `Page ${b.slice(-3)}` } });

  it("lists Follow up, Changes to approve, Held mail, Tickets, then Look-alike pages", async () => {
    const w = world((s) => { s["tickets"] = async () => [{ ref: "QB-0001", step: "author", kind: "curator_failed", title: "It failed", status: "open", opened_at: "2027-01-01T00:00:00Z" }]; }, [page(1, "people", "Wren Ashby", { next_date: "2027-01-10" })]);
    const { html } = await get(w, "/app/todo", ASSERT.owner);
    // The owner has no reviews or held mail in the fake: the headings still keep their order.
    expect(increasing(["<h2>Follow up", "<h2>Changes to approve", "<h2>Held mail", "<h2>Tickets", "<h2>Look-alike pages"].map((h) => html.indexOf(h)))).toBe(true);
  });

  it("shows each pair once, whichever way round the two ids are named", async () => {
    const w = world((s) => { s["duplicates"] = async () => [pair(ID(1), A, B), pair(ID(2), B, A), pair(ID(3), A, B)]; });
    const { html } = await get(w, "/app/todo");
    expect(html).toContain('<h2>Look-alike pages <span class="count">1</span></h2>');
    expect(html.match(/Page \d+ and Page \d+/g)?.length).toBe(1);
  });

  it("uniquePairs keeps different pairs, and the first of a repeated one", () => {
    const C = ID(103);
    const rows = [pair("r1", A, B), pair("r2", B, A), pair("r3", A, C), pair("r4", B, C)];
    expect(uniquePairs(rows).map((r) => r["id"])).toEqual(["r1", "r3", "r4"]);
  });

  it("the headline counts follow-ups, changes, held mail and tickets, and names look-alikes apart", async () => {
    // READER: 1 change + 1 held mail + 1 follow-up = 3 things; 2 distinct pairs.
    const w = world((s) => { s["duplicates"] = async () => [pair("x", A, B), pair("y", B, A), pair("z", A, ID(103))]; }, [page(1, "people", "Wren Ashby", { next_date: "2027-01-10" })]);
    const { html } = await get(w, "/app/todo");
    expect(html).toContain("<strong>3 things need you. 2 pairs of pages may be the same.</strong>");
  });

  it("the headline in each case", () => {
    expect(headlineHtml(0, 0)).toBe("Nothing is waiting for you.");
    expect(headlineHtml(1, 0)).toBe("1 thing needs you.");
    expect(headlineHtml(7, 12)).toBe("7 things need you. 12 pairs of pages may be the same.");
    expect(headlineHtml(0, 1)).toBe("Nothing needs you. 1 pair of pages may be the same.");
  });

  it("with nothing at all it says nothing is waiting", async () => {
    const { html } = await get(world(), "/app/todo", ASSERT.owner);
    expect(html).toContain("<strong>Nothing is waiting for you.</strong>");
  });

  it("the menu has no To do count: it would need a database call on every page", async () => {
    const w = world();
    const { html } = await get(w, "/app");
    expect(html).toMatch(/<span>To do<\/span>/);
    expect(html).not.toMatch(/To do \(\d+\)/);
  });
});

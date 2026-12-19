import { beforeEach, describe, expect, it } from "vitest";
import { Hono } from "hono";
import { admin } from "../../src/app/settings-routes.js";
import { addLayoutRoutes } from "../../src/app/layouts-routes.js";
import { AppMissingFunctionError } from "../../src/app/store.js";
import { drawerIcon } from "../../src/app/icons.js";
import { layoutService, type LayoutRpc } from "../../src/entities/layout-service.js";
import { _setLayoutForTests, getLayout } from "../../src/entities/layout-store.js";
import { ASSERT, client, createScreens, csrfIn } from "../app/fakes.js";
import { fakeLayoutDb } from "./fake-db.js";

/** The Layouts screen against an in-memory layout database. Fiction only. */

function world(opts: Parameters<typeof fakeLayoutDb>[0] = {}, rpcOver?: LayoutRpc) {
  const db = fakeLayoutDb(opts);
  _setLayoutForTests({
    reader: async () => ({ templates: [], version: db.latest()?.version ?? 0, overlay: (db.latest()?.layout ?? {}) as never, houseStyle: "", supported: true }),
  });
  const screens = createScreens();
  const routes = new Hono();
  addLayoutRoutes(routes, (h) => admin(() => screens.deps, h), () => layoutService(rpcOver ?? db.rpc));
  const app = new Hono();
  app.route("/setup", routes);
  return { ...screens, db, http: client(app) };
}

const OWNER = ASSERT.owner;
const RISKS = { op: "add-shelf", id: "risks", label: "Risks", icon: "flag", when: "Something that could go wrong.", sections: "Summary\nMitigation" };

async function token(w: ReturnType<typeof world>): Promise<string> {
  return csrfIn(await (await w.http.get("/setup/layouts/new", OWNER)).text());
}

/** Add the Risks shelf the way a person does: preview, then Apply. */
async function addRisks(w: ReturnType<typeof world>) {
  const csrf = await token(w);
  const preview = await (await w.http.post("/setup/layouts/change", { csrf, ...RISKS }, OWNER)).text();
  const hiddenOf = (n: string) => new RegExp(`name="${n}" value="([^"]*)"`).exec(preview)?.[1] ?? "";
  const layout = hiddenOf("layout").replace(/&quot;/g, '"').replace(/&amp;/g, "&");
  return { preview, apply: () => w.http.post("/setup/layouts/apply", { csrf: csrfIn(preview), layout, expected: hiddenOf("expected"), note: "first shelf" }, OWNER) };
}

beforeEach(() => _setLayoutForTests());

describe("who may open it", () => {
  it("needs a signed-in administrator; others get the usual refusal", async () => {
    const w = world();
    expect((await w.http.get("/setup/layouts")).status).toBe(401);
    expect((await w.http.get("/setup/layouts", ASSERT.reader)).status).toBe(403);
    expect((await w.http.post("/setup/layouts/change", { op: "reset" }, ASSERT.reader)).status).toBe(403);
    expect(w.db.calls).toEqual([]);
  });

  it("an administrator who is not the owner sees the shelves and no buttons, and cannot post a change", async () => {
    const w = world({ owner: false });
    const html = await (await w.http.get("/setup/layouts", OWNER)).text();
    expect(html).toContain("Only the Engine owner can change the layout");
    expect(html).toContain("Projects");
    expect(html).not.toContain("<button");
    expect(html).not.toContain("Add a shelf");
    const shelf = await (await w.http.get("/setup/layouts/shelf?id=projects", OWNER)).text();
    expect(shelf).not.toContain("<button");
    expect((await w.http.get("/setup/layouts/new", OWNER)).status).toBe(403);
    const res = await w.http.post("/setup/layouts/change", { csrf: csrfIn(html) || "x", ...RISKS }, OWNER);
    expect(res.status).toBe(403);
    expect(w.db.versions).toEqual([]);
  });
});

describe("the list", () => {
  it("shows every shelf by name, with no ids or script, and the owner's buttons", async () => {
    const w = world();
    const html = await (await w.http.get("/setup/layouts", OWNER)).text();
    for (const name of ["People", "Projects", "Meetings"]) expect(html).toContain(name);
    expect(html).toContain("Add a shelf");
    expect(html).toContain("History");
    expect(html).not.toMatch(/<script|style=/i);
    expect(html).not.toContain("Back to the shipped layout");
  });
});

describe("adding a shelf, preview then apply", () => {
  it("shows the change in plain words first and stores nothing until Apply", async () => {
    const w = world();
    const { preview, apply } = await addRisks(w);
    expect(preview).toContain("New shelf: Risks");
    expect(preview).toContain("Apply these changes");
    expect(w.db.versions).toEqual([]);
    const done = await apply();
    expect(done.status).toBe(200);
    expect(w.db.versions).toHaveLength(1);
    expect(w.db.versions[0]?.note).toBe("first shelf");
  });

  it("the very next page shows the new shelf (the cache is dropped), icon included", async () => {
    const w = world();
    expect((await getLayout()).schema.drawers.some((d) => d.id === "risks")).toBe(false);
    await (await addRisks(w)).apply();
    const layout = await getLayout();
    expect(layout.schema.drawers.some((d) => d.id === "risks")).toBe(true);
    expect(drawerIcon("risks")).toBe("flag");
    expect(await (await w.http.get("/setup/layouts", OWNER)).text()).toContain("Risks");
  });

  it("a refusal is shown as written, one per line, with what was typed kept", async () => {
    const w = world();
    const csrf = await token(w);
    const res = await w.http.post("/setup/layouts/change", { csrf, ...RISKS, id: "pages", label: "My <odd> shelf" }, OWNER);
    expect(res.status).toBe(400);
    const html = await res.text();
    expect(html).toContain("Not saved. Nothing was changed.");
    expect(html).toContain('value="pages"');
    expect(html).toContain("Something that could go wrong.");
    expect(html).toContain("Mitigation");
    const refusal = await (await w.http.post("/setup/layouts/change", { csrf, ...RISKS, id: "pages" }, OWNER)).text();
    expect(refusal).toContain("a word the app uses in its addresses");
    expect(refusal).toMatch(/<li>[^<]*a word the app uses[^<]*<\/li>/);
    expect(w.db.versions).toEqual([]);
  });

  it("a stale version shows the reload message, not an error page, and stores nothing", async () => {
    const w = world();
    const { apply } = await addRisks(w);
    w.db.versions.push({ version: 1, layout: {}, house_style: "", note: "", by: "x", at: "2026-12-18T10:00:00Z" });
    const res = await apply();
    expect(res.status).toBe(400);
    expect(await res.text()).toContain("The layout changed since you opened it. Reload and try again.");
    expect(w.db.versions).toHaveLength(1);
  });

  it("Apply re-checks what it carries: a hand-made body with a bad shelf is refused", async () => {
    const w = world();
    const csrf = await token(w);
    const bad = JSON.stringify({ shelves: [{ id: "people", label: "X", fields: [], sections: ["S"], list_views: [] }] });
    const res = await w.http.post("/setup/layouts/apply", { csrf, layout: bad, expected: "0" }, OWNER);
    expect(res.status).toBe(400);
    expect(await res.text()).toContain("already a shelf or a key prefix");
    expect((await w.http.post("/setup/layouts/apply", { csrf, layout: "{nope", expected: "0" }, OWNER)).status).toBe(400);
    expect((await w.http.post("/setup/layouts/apply", { layout: bad, expected: "0" }, OWNER)).status).toBe(403);
    expect(w.db.versions).toEqual([]);
  });
});

describe("one shelf", () => {
  it("shows fields, sections and lists with names people read, and previews a new field", async () => {
    const w = world();
    const html = await (await w.http.get("/setup/layouts/shelf?id=projects", OWNER)).text();
    for (const text of ["Stage", "Follow up on", "Summary", "Deliverables", "By stage", "Add a field", "Add a section"]) expect(html).toContain(text);
    expect(html).not.toMatch(/<script|style=/i);
    const csrf = csrfIn(html);
    const preview = await (await w.http.post("/setup/layouts/change", { csrf, op: "add-field", shelf: "projects", label: "Budget", kind: "number" }, OWNER)).text();
    expect(preview).toContain("Projects: new field Budget");
    const hid = await (await w.http.post("/setup/layouts/change", { csrf, op: "hide-section", shelf: "projects", name: "Scope" }, OWNER)).text();
    expect(hid).toContain("Projects: Scope hidden from new writing");
    expect(w.db.versions).toEqual([]);
  });

  it("a refused field keeps what was typed in that form and says why", async () => {
    const w = world();
    const csrf = await token(w);
    const res = await w.http.post("/setup/layouts/change", { csrf, op: "add-field", shelf: "projects", label: "Status", kind: "text" }, OWNER);
    expect(res.status).toBe(400);
    const html = await res.text();
    expect(html).toContain("already exists");
    expect(html).toContain('value="Status"');
  });

  it("an unknown shelf is a plain 404", async () => {
    const w = world();
    expect((await w.http.get("/setup/layouts/shelf?id=nope", OWNER)).status).toBe(404);
    expect((await w.http.get("/setup/layouts/shelf?id=Bad Id", OWNER)).status).toBe(404);
  });

  it("a shelf with a fixed shape offers only its names", async () => {
    const w = world();
    const html = await (await w.http.get("/setup/layouts/shelf?id=meetings", OWNER)).text();
    expect(html).toContain("page shape is fixed");
    expect(html).not.toContain("Add a field");
    expect(html).not.toContain("Add a section");
  });
});

describe("history, restore and the way back", () => {
  it("lists versions, previews a restore, and a restore is a new version", async () => {
    const w = world();
    await (await addRisks(w)).apply();
    const csrf = await token(w);
    const gone = await (await w.http.post("/setup/layouts/change", { csrf, op: "reset" }, OWNER)).text();
    expect(gone).toContain("Shelf removed: Risks");
    const body = /name="layout" value="([^"]*)"/.exec(gone)?.[1] ?? "{}";
    await w.http.post("/setup/layouts/apply", { csrf: csrfIn(gone), layout: body, expected: "1" }, OWNER);
    expect(w.db.versions).toHaveLength(2);
    const hist = await (await w.http.get("/setup/layouts/history", OWNER)).text();
    expect(hist).toContain("first shelf");
    expect(hist).toContain("/setup/layouts/restore?version=1");
    const look = await (await w.http.get("/setup/layouts/restore?version=1", OWNER)).text();
    expect(look).toContain("New shelf: Risks");
    const done = await w.http.post("/setup/layouts/restore", { csrf: csrfIn(look), version: "1", expected: "2" }, OWNER);
    expect(done.status).toBe(200);
    expect(w.db.versions).toHaveLength(3);
    expect(w.db.versions[2]?.note).toBe("restored from version 1");
  });

  it("going back to shipped is refused while a shelf holds pages, with the reason", async () => {
    const w = world({ usage: { drawers: { risks: 2 } } });
    await (await addRisks(w)).apply();
    const res = await w.http.post("/setup/layouts/change", { csrf: await token(w), op: "reset" }, OWNER);
    expect(res.status).toBe(400);
    expect(await res.text()).toContain("The shelf &quot;Risks&quot; holds 2 pages and cannot be removed.");
    expect(w.db.versions).toHaveLength(1);
  });

  it("a bad version number is a plain 404", async () => {
    const w = world();
    expect((await w.http.get("/setup/layouts/restore?version=abc", OWNER)).status).toBe(404);
  });
});

describe("before the database update", () => {
  it("says an update is needed and nothing else breaks", async () => {
    const w = world({}, async () => { throw new AppMissingFunctionError("app_layout_get"); });
    const res = await w.http.get("/setup/layouts", OWNER);
    expect(res.status).toBe(503);
    expect(await res.text()).toMatch(/update/i);
  });
});

describe("a screen a person with no training can read", () => {
  it("the shelf page is titled with the shelf's name, with a trail back at the top", async () => {
    const w = world();
    const html = await (await w.http.get("/setup/layouts/shelf?id=projects", OWNER)).text();
    expect(html).toContain("<title>Projects");
    expect(html).toMatch(/<p class="trail"><a href="\/setup\/layouts">Layouts<\/a> &gt; Projects<\/p>/);
  });

  it("each name box is labelled by its field in plain words, with the kind as a small hint", async () => {
    const w = world();
    const html = await (await w.http.get("/setup/layouts/shelf?id=projects", OWNER)).text();
    expect(html).toMatch(/<label for="labels-field\.organisation">Organisation <span class="hint">Link to another page<\/span><\/label>/);
    expect(html).toMatch(/<label for="labels-field\.next_date">Next date /);
    expect(html).not.toMatch(/Field: /);
    expect(html).not.toContain(">Key<");
  });

  it("fields the Engine reads show no Hide button, only 'always shown'; others get a small quiet one", async () => {
    const w = world();
    const html = await (await w.http.get("/setup/layouts/shelf?id=projects", OWNER)).text();
    const row = (name: string) => new RegExp(`<tr><td>${name}</td>.*?</tr>`).exec(html)?.[0] ?? "";
    for (const locked of ["Stage", "Next step", "Follow up on", "Organisation"]) {
      expect(row(locked)).toContain("always shown");
      expect(row(locked)).not.toContain("<button");
    }
    const sections = /<h2>Sections<\/h2>.*?<\/table>/s.exec(html)?.[0] ?? "";
    expect(/<tr><td>Timeline<\/td>.*?<\/tr>/.exec(sections)?.[0]).toContain("always shown");
    expect(/<tr><td>Scope<\/td>.*?<\/tr>/.exec(sections)?.[0]).toContain('class="quiet"');
  });

  it("row actions are quiet and side by side; only a form's main action is solid", async () => {
    const w = world();
    const html = await (await w.http.get("/setup/layouts/shelf?id=projects", OWNER)).text();
    const scopes = html.match(/<tr><td>Scope<\/td>.*?<\/tr>/)?.[0] ?? "";
    expect((scopes.match(/<div class="row-actions">/g) ?? []).length).toBe(1);
    expect((scopes.match(/class="quiet"/g) ?? []).length).toBe(3);
    expect(scopes).not.toMatch(/<button type="submit">/);
    expect(html).toMatch(/<button type="submit">Save the name<\/button>/);
  });

  it("the add forms are closed until needed, and open again when their last try was refused", async () => {
    const w = world();
    const html = await (await w.http.get("/setup/layouts/shelf?id=projects", OWNER)).text();
    for (const t of ["Add a field", "Add a section", "Add a list"]) expect(html).toContain(`<details class="add"><summary>${t}</summary>`);
    expect(html).toContain("A list is a tab on the shelf");
    expect(html).toContain("Group the pages by this field");
    const refused = await (await w.http.post("/setup/layouts/change", { csrf: csrfIn(html), op: "add-field", shelf: "projects", label: "Status", kind: "text" }, OWNER)).text();
    expect(refused).toContain('<details class="add" open><summary>Add a field</summary>');
    expect(html).toMatch(/<input type="text" id="add-field-label"/);
  });

  it("saving the names form untouched changes nothing", async () => {
    const w = world();
    const html = await (await w.http.get("/setup/layouts/shelf?id=projects", OWNER)).text();
    const fields: Record<string, string> = { csrf: csrfIn(html), op: "labels", shelf: "projects" };
    for (const m of html.matchAll(/name="((?:field|view)\.[a-z_]+)" value="([^"]*)"/g)) fields[m[1] as string] = m[2] as string;
    const res = await (await w.http.post("/setup/layouts/change", fields, OWNER)).text();
    expect(res).toContain("Nothing changes.");
  });
});

describe("the list page", () => {
  it("says 1 field, no fields, 3 fields", async () => {
    const w = world();
    await (await addRisks(w)).apply();
    await w.http.post("/setup/layouts/change", { csrf: await token(w), op: "add-field", shelf: "risks", label: "Impact", kind: "text" }, OWNER);
    const html = await (await w.http.get("/setup/layouts", OWNER)).text();
    expect(html).toContain("no fields, 2 sections");
    expect(html).not.toMatch(/\b1 fields|\b0 fields/);
    expect(html).toMatch(/\d+ fields, \d+ sections/);
  });

  it("Add a shelf and History sit on their own line above the table; Start again is its own quiet warning card at the bottom", async () => {
    const w = world();
    await (await addRisks(w)).apply();
    const html = await (await w.http.get("/setup/layouts", OWNER)).text();
    const line = html.indexOf('class="actions-line"');
    expect(line).toBeGreaterThan(0);
    expect(line).toBeLessThan(html.indexOf("<table"));
    const again = html.slice(html.indexOf("<h2>Start again</h2>"));
    expect(again).toContain('class="quiet warn"');
    expect(again).not.toMatch(/<button type="submit">/);
    expect(again).not.toContain("Add a shelf");
  });
});

describe("Add a shelf", () => {
  it("asks the name first, then the id with what it is for, in plain inputs, and says fields come later", async () => {
    const w = world();
    const html = await (await w.http.get("/setup/layouts/new", OWNER)).text();
    expect(html.indexOf('id="label"')).toBeLessThan(html.indexOf('id="id"'));
    expect(html).toContain("It cannot be changed later");
    expect(html).toContain("Used inside the keys");
    expect(html).toContain("You add fields after the shelf is made.");
    expect(html).toMatch(/<input type="text" id="id"/);
    expect(html).toMatch(/<input type="text" id="label"/);
  });
});

describe("the house style note", () => {
  it("is its own card on the list page: a plain box for the owner, the note alone for others", async () => {
    const w = world();
    const html = await (await w.http.get("/setup/layouts", OWNER)).text();
    expect(html).toContain("<h2>House style</h2>");
    expect(html).toContain("Up to 600 characters");
    expect(html).toContain("never change who sees what");
    expect(html).toMatch(/<textarea id="house_style" name="house_style"/);
    const ro = world({ owner: false });
    ro.db.versions.push({ version: 1, layout: {}, house_style: "Short sentences.", note: "", by: "x", at: "2026-12-18T10:00:00Z" });
    const seen = await (await ro.http.get("/setup/layouts", OWNER)).text();
    expect(seen).toContain("Short sentences.");
    expect(seen).not.toContain("<textarea");
  });

  it("previews, then applies; the layout stays as it was and history says what it was", async () => {
    const w = world();
    const csrf = await token(w);
    const preview = await (await w.http.post("/setup/layouts/change", { csrf, op: "house-style", house_style: "Short sentences.\n  Plain words." }, OWNER)).text();
    expect(preview).toContain("New house style note");
    expect(preview).toContain("Short sentences. Plain words.");
    expect(w.db.versions).toEqual([]);
    const style = /name="house_style" value="([^"]*)"/.exec(preview)?.[1] ?? "";
    const done = await w.http.post("/setup/layouts/apply", { csrf: csrfIn(preview), layout: "{}", expected: "0", house_style: style }, OWNER);
    expect(done.status).toBe(200);
    expect(w.db.versions[0]).toMatchObject({ house_style: "Short sentences. Plain words.", note: "house style note" });
  });

  it("a note that is too long or has markup is refused with the reason, and what was typed stays", async () => {
    const w = world();
    const csrf = await token(w);
    const res = await w.http.post("/setup/layouts/change", { csrf, op: "house-style", house_style: `<b>${"x".repeat(700)}` }, OWNER);
    expect(res.status).toBe(400);
    const html = await res.text();
    expect(html).toContain("The house style is over 600 characters.");
    expect(html).toContain("The house style is plain words");
    expect(html).toContain("&lt;b&gt;xxx");
    expect(w.db.versions).toEqual([]);
  });

  it("an unchanged note says nothing changes; an empty one removes the note", async () => {
    const w = world();
    const csrf = await token(w);
    expect(await (await w.http.post("/setup/layouts/change", { csrf, op: "house-style", house_style: "" }, OWNER)).text()).toContain("Nothing changes.");
    w.db.versions.push({ version: 1, layout: {}, house_style: "Old note.", note: "", by: "x", at: "2026-12-18T10:00:00Z" });
    expect(await (await w.http.post("/setup/layouts/change", { csrf, op: "house-style", house_style: "" }, OWNER)).text()).toContain("House style note removed");
  });

  it("a non-owner cannot post a note", async () => {
    const w = world({ owner: false });
    expect((await w.http.post("/setup/layouts/change", { csrf: "x", op: "house-style", house_style: "Hi" }, OWNER)).status).toBe(403);
    expect(w.db.versions).toEqual([]);
  });
});

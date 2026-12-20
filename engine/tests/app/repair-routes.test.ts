import { describe, expect, it, vi } from "vitest";
import { Hono } from "hono";
import { admin } from "../../src/app/settings-routes.js";
import { addRepairRoutes } from "../../src/app/repair-routes.js";
import type { RepairStore } from "../../src/app/repair-store.js";
import { ASSERT, ITEM_ID, OWNER, PAGE_ID, RULE_ID, ACCOUNT_ID, client, createScreens, csrfIn } from "./fakes.js";

const CODE = "a".repeat(32);

const twoStep = (summary: string, preview: string) =>
  vi.fn(async (...args: unknown[]) => (typeof args[args.length - 1] === "string" && /^[0-9a-f]{32}$/.test(String(args[args.length - 1]))
    ? { status: "applied" as const, summary }
    : { status: "confirmation_required" as const, preview, confirm_code: CODE, expires_at: "", next_step: "" }));

function world() {
  const screens = createScreens();
  const repair = {
    rules: vi.fn().mockResolvedValue([
      { id: RULE_ID, drawer: "projects", rule: "Never <stack> bullets", origin: "rebuild", held: false, created_at: "2026-12-05T10:00:00Z" },
      { id: PAGE_ID, drawer: null, rule: "Short roles", origin: "owner", held: true, created_at: "2026-12-06T10:00:00Z" },
    ]),
    addRule: twoStep("Saved the rule.", "Remember this rule for projects pages."),
    deleteRule: twoStep("Rule deleted.", "Forget this rule."),
    deletePage: twoStep("Page deleted.", "Delete the page <Acme>."),
    restorePage: twoStep("Page restored.", "Bring back the page."),
    rebuildItem: twoStep("Rebuilt.", "Undo 3 lines on 2 pages."),
    refetchMeeting: vi.fn(async (...args: unknown[]) => (args[5]
      ? { status: "applied" as const, summary: "Reset.", fetch_started: true }
      : { status: "confirmation_required" as const, preview: "Reset meeting mtg-7.", confirm_code: CODE, expires_at: "", next_step: "" })),
    leftOut: vi.fn().mockResolvedValue({
      item: { id: ITEM_ID, title: "Weekly <sync>", outcome: "applied", reason: "" },
      left_out: ["a line about <b>pricing</b>"], repaired: ["fixed a key"], uncertain: [],
    }),
  } satisfies Record<keyof RepairStore, unknown>;
  const routes = new Hono();
  addRepairRoutes(routes, (h) => admin(() => screens.deps, h), repair);
  const app = new Hono();
  app.route("/setup", routes);
  return { ...screens, repair, http: client(app) };
}

async function token(w: ReturnType<typeof world>): Promise<string> {
  return csrfIn(await (await w.http.get("/setup/repair", ASSERT.owner)).text());
}

describe("the Repair screen", () => {
  it("is for administrators only", async () => {
    const w = world();
    expect((await w.http.get("/setup/repair")).status).toBe(401);
    expect((await w.http.get("/setup/repair", ASSERT.reader)).status).toBe(403);
    expect(w.repair.rules).not.toHaveBeenCalled();
  });

  it("lists the page rules, escaped, each with a delete button, and the repair forms", async () => {
    const w = world();
    const html = await (await w.http.get("/setup/repair", ASSERT.owner)).text();
    expect(html).toContain("Never &lt;stack&gt; bullets");
    expect(html).toContain("projects pages");
    expect(html).toContain("all pages");
    expect(html).toContain("waits for your first yes");
    expect(html).toContain('action="/setup/repair/rule/delete"');
    expect(html).toContain('action="/setup/repair/rule/add"');
    expect(html).toContain('action="/setup/repair/item"');
    expect(html).toContain('action="/setup/repair/meeting"');
    expect(html).toContain('action="/setup/repair/page/delete"');
    expect(html).toContain('action="/setup/repair/page/restore"');
    expect(html).toContain("What was wrong?");
    expect(html).not.toMatch(/<script/i);
    expect(w.repair.rules).toHaveBeenCalledWith(OWNER);
  });

  it("fills the forms from a page's Repair link", async () => {
    const w = world();
    const html = await (await w.http.get(`/setup/repair?page=${PAGE_ID}&item=${ITEM_ID}`, ASSERT.owner)).text();
    expect(html).toContain(`value="${PAGE_ID}"`);
    expect(html).toContain(`value="${ITEM_ID}"`);
    expect(html).toContain(`/setup/repair/left-out?item=${ITEM_ID}`);
  });

  it("rebuilds an item: preview first with what was wrong, then the yes", async () => {
    const w = world();
    const csrf = await token(w);
    const form = { csrf, item_id: ITEM_ID, reason: "Bullets stacked", rule_scope: "projects" };
    const preview = await w.http.post("/setup/repair/item", form, ASSERT.owner);
    const html = await preview.text();
    expect(preview.status).toBe(200);
    expect(html).toContain("Undo 3 lines on 2 pages.");
    expect(html).toContain(`value="${CODE}"`);
    expect(html).toContain('value="Bullets stacked"');
    expect(w.repair.rebuildItem).toHaveBeenCalledWith(OWNER, ITEM_ID, "Bullets stacked", "projects", undefined);
    const done = await w.http.post("/setup/repair/item", { ...form, confirm_code: CODE }, ASSERT.owner);
    expect(await done.text()).toContain("Rebuilt.");
    expect(w.repair.rebuildItem).toHaveBeenLastCalledWith(OWNER, ITEM_ID, "Bullets stacked", "projects", CODE);
  });

  it("takes an id from a pasted link", async () => {
    const w = world();
    const csrf = await token(w);
    await w.http.post("/setup/repair/page/delete", { csrf, page_id: `https://engine.example.com/app/pages/${PAGE_ID}` }, ASSERT.owner);
    expect(w.repair.deletePage).toHaveBeenCalledWith(OWNER, PAGE_ID, undefined);
  });

  it.each([
    [{ item_id: "nope", reason: "Bullets stacked", rule_scope: "all" }],
    [{ item_id: ITEM_ID, reason: "ab", rule_scope: "all" }],
    [{ item_id: ITEM_ID, reason: "Bullets stacked", rule_scope: "Not A Drawer" }],
    [{ item_id: ITEM_ID, reason: "Bullets stacked", rule_scope: "all", confirm_code: "yes" }],
  ])("refuses a rebuild with %j before any database call", async (bad) => {
    const w = world();
    const csrf = await token(w);
    const res = await w.http.post("/setup/repair/item", { csrf, ...bad }, ASSERT.owner);
    expect(res.status).toBe(400);
    expect(w.repair.rebuildItem).not.toHaveBeenCalled();
  });

  it("fetches a meeting again, and says the fetch started", async () => {
    const w = world();
    const csrf = await token(w);
    const form = { csrf, meeting_id: "mtg-7", account_id: "", reason: "Transcript half done", rule_scope: "none" };
    await w.http.post("/setup/repair/meeting", form, ASSERT.owner);
    expect(w.repair.refetchMeeting).toHaveBeenCalledWith(OWNER, "mtg-7", null, "Transcript half done", "none", undefined);
    const done = await w.http.post("/setup/repair/meeting", { ...form, account_id: ACCOUNT_ID, confirm_code: CODE }, ASSERT.owner);
    expect(await done.text()).toMatch(/fetch.*started/i);
    expect(w.repair.refetchMeeting).toHaveBeenLastCalledWith(OWNER, "mtg-7", ACCOUNT_ID, "Transcript half done", "none", CODE);
  });

  it("deletes a page with a preview, then offers to bring it back", async () => {
    const w = world();
    const csrf = await token(w);
    const html = await (await w.http.post("/setup/repair/page/delete", { csrf, page_id: PAGE_ID }, ASSERT.owner)).text();
    expect(html).toContain("Delete the page &lt;Acme&gt;.");
    const done = await (await w.http.post("/setup/repair/page/delete", { csrf, page_id: PAGE_ID, confirm_code: CODE }, ASSERT.owner)).text();
    expect(done).toContain("Page deleted.");
    expect(done).toContain('action="/setup/repair/page/restore"');
  });

  it("adds a rule (never with scope none) and deletes one", async () => {
    const w = world();
    const csrf = await token(w);
    expect((await w.http.post("/setup/repair/rule/add", { csrf, rule: "Short roles", rule_scope: "none" }, ASSERT.owner)).status).toBe(400);
    expect(w.repair.addRule).not.toHaveBeenCalled();
    await w.http.post("/setup/repair/rule/add", { csrf, rule: "Short roles", rule_scope: "all", confirm_code: CODE }, ASSERT.owner);
    expect(w.repair.addRule).toHaveBeenCalledWith(OWNER, "Short roles", "all", CODE);
    await w.http.post("/setup/repair/rule/delete", { csrf, rule_id: RULE_ID }, ASSERT.owner);
    expect(w.repair.deleteRule).toHaveBeenCalledWith(OWNER, RULE_ID, undefined);
  });

  it("refuses a post without the form token", async () => {
    const w = world();
    const res = await w.http.post("/setup/repair/page/delete", { page_id: PAGE_ID }, ASSERT.owner);
    expect(res.status).toBeGreaterThanOrEqual(400);
    expect(w.repair.deletePage).not.toHaveBeenCalled();
  });

  it("shows why the curator left parts of an item out, escaped", async () => {
    const w = world();
    const html = await (await w.http.get(`/setup/repair/left-out?item=${ITEM_ID}`, ASSERT.owner)).text();
    expect(html).toContain("Weekly &lt;sync&gt;");
    expect(html).toContain("a line about &lt;b&gt;pricing&lt;/b&gt;");
    expect(html).toContain("fixed a key");
    expect(w.repair.leftOut).toHaveBeenCalledWith(OWNER, ITEM_ID);
    expect((await w.http.get("/setup/repair/left-out?item=bad", ASSERT.owner)).status).toBe(400);
  });
});

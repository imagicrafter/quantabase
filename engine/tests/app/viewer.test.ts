import { shown } from "../shown.js";
import { describe, it, expect } from "vitest";
import { Hono } from "hono";
import { makeOwnerRoutes } from "../../src/app/owner-routes.js";
import { makeSettingsRoutes } from "../../src/app/settings-routes.js";
import { McpAppError } from "../../src/mcp/errors.js";
import { ACCOUNT_ID, ASSERT, DUP_ID, HIST_ID, PAGE_ID, READER, REVIEW_ID, client, createScreens, csrfIn } from "./fakes.js";

const VIC = "viewer@example.com";
const VIEWER = "assert.viewer";

type TwoStep = (email: string, spec: unknown) => Promise<unknown>;

/** The usual screens, plus one signed-in Viewer (their role only; the store is the fake's). */
function world(over: { readonly twoStep?: TwoStep } = {}) {
  const base = createScreens();
  const store = {
    ...base.fake.store,
    whoami: async (email: string) =>
      email === VIC ? { role: "viewer", pending_reviews: 0, flagged: 0, pages: 0 } : base.fake.store.whoami(email),
    // The page the fake holds for the Member is, in these tests, shared with the Viewer.
    pageView: (email: string, id: string) => base.fake.store.pageView(email === VIC ? READER : email, id),
    knowledgeTree: (email: string) => base.fake.store.knowledgeTree(email === VIC ? READER : email),
    pageLinks: (email: string, id: string) => base.fake.store.pageLinks(email === VIC ? READER : email, id),
    history: (email: string, id: string) => base.fake.store.history(email === VIC ? READER : email, id),
    shareState: (email: string, id: string) => base.fake.store.shareState(email === VIC ? READER : email, id),
    ...(over.twoStep ? { twoStep: over.twoStep } : {}),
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
  return { ...base, deps, http: client(app) };
}

describe("a Viewer in the app", () => {
  it("sees Home, the Reading room, a page and the Guide, with the badge and one plain line", async () => {
    const w = world();
    for (const path of ["/app", "/app/knowledge", "/app/guide", `/app/pages/${PAGE_ID}`]) {
      expect((await w.http.get(path, VIEWER)).status, path).toBe(200);
    }
    const home = await (await w.http.get("/app", VIEWER)).text();
    expect(shown(home)).toMatch(/class="sidebar-user".*viewer@example\.com.*role-viewer">viewer</s);
    expect(shown(home)).toContain("Pages shared with you appear here.");
    expect(home).not.toContain("Needs you");
    const room = await (await w.http.get("/app/knowledge", VIEWER)).text();
    expect(shown(room)).toContain("Pages shared with you appear here.");
  });

  it("has no Sources and no To do in the menu, and a page with no Edit, Pin, Mark as checked or Share", async () => {
    const w = world();
    const home = await (await w.http.get("/app", VIEWER)).text();
    expect(shown(home)).toContain("Reading room");
    expect(home).not.toContain('href="/app/sources"');
    expect(home).not.toContain('href="/app/todo"');
    const page = await (await w.http.get(`/app/pages/${PAGE_ID}`, VIEWER)).text();
    expect(page).not.toMatch(/\/edit\?/);
    expect(page).not.toContain("/pin");
    expect(page).not.toContain("/reviewed");
    expect(page).not.toContain("/share");
    expect(page).not.toContain("/history");
    expect(page).toContain("Last change");
    // A Member sees the buttons on the same page.
    const member = await (await w.http.get(`/app/pages/${PAGE_ID}`, ASSERT.reader)).text();
    expect(member).toMatch(/\/edit\?/);
    expect(member).toContain("/pin");
  });

  it("is refused every other screen with the standard words, before the store is asked anything", async () => {
    const w = world();
    const refused = [
      "/app/sources", `/app/sources/${ACCOUNT_ID}`, "/app/todo", "/app/reviews", `/app/reviews/${REVIEW_ID}`, "/app/flagged",
      "/app/duplicates", `/app/pages/${PAGE_ID}/edit`, `/app/pages/${PAGE_ID}/history`, `/app/history/${HIST_ID}`, "/app/tickets/T-1",
    ];
    for (const path of refused) {
      const res = await w.http.get(path, VIEWER);
      expect(res.status, path).toBe(403);
      expect(await res.text(), path).toContain("A viewer can read only.");
    }
    expect(w.fake.calls.every((c) => c.fn === "whoami")).toBe(true);
  });

  it("is refused every write address, and nothing is written", async () => {
    const w = world();
    const writes = [
      `/app/pages/${PAGE_ID}`, `/app/pages/${PAGE_ID}/pin`, `/app/pages/${PAGE_ID}/reviewed`, `/app/pages/${PAGE_ID}/share`,
      `/app/pages/${PAGE_ID}/unlink`, `/app/history/${HIST_ID}/restore`, `/app/reviews/${REVIEW_ID}/decide`,
      `/app/flagged/${REVIEW_ID}/release`, `/app/flagged/${REVIEW_ID}/discard`, "/app/sources/add", `/app/sources/${ACCOUNT_ID}/rules`,
      `/app/sources/${ACCOUNT_ID}/suggested`, `/app/sources/${ACCOUNT_ID}/recheck`, `/app/sources/${ACCOUNT_ID}/backfill`,
      `/app/sources/${ACCOUNT_ID}/sample`, "/app/sources/fireflies/connect", `/app/sources/${ACCOUNT_ID}/fireflies/disconnect`,
      `/app/duplicates/${DUP_ID}/merge`, `/app/duplicates/${DUP_ID}/dismiss`, "/app/tickets/T-1/note", "/app/tickets/T-1/close",
    ];
    for (const path of writes) {
      const res = await w.http.post(path, { csrf: "x" }, VIEWER);
      expect(res.status, path).toBe(403);
      expect(await res.text(), path).toContain("A viewer can read only.");
    }
    expect(w.fake.calls.every((c) => c.fn === "whoami")).toBe(true);
  });

  it("a Member is not refused those screens (the gate is the Viewer's alone)", async () => {
    const w = world();
    expect((await w.http.get("/app/sources", ASSERT.reader)).status).toBe(200);
    expect((await w.http.get("/app/todo", ASSERT.reader)).status).toBe(200);
  });
});

describe("the People screen: Administrator, Member, Viewer", () => {
  it("offers the three kinds by those names, never reviewer or reader, and a control to change a kind", async () => {
    const w = world();
    const html = await (await w.http.get("/setup/people", ASSERT.owner)).text();
    const words = shown(html);
    expect(words).toContain("Member");
    expect(words).toContain("Viewer");
    expect(words).toContain("Administrator");
    expect(words).toContain("Change a person's kind");
    expect(html).not.toMatch(/<option value="reviewer"/);
    expect(words).not.toMatch(/\breviewer\b/i);
    expect(html).toMatch(/<option value="viewer">Viewer</);
    expect(html).toMatch(/<option value="reader">Member</);
  });

  it("previews a kind change through admin_role_change, then asks for the explicit yes", async () => {
    const seen: unknown[] = [];
    const w = world({
      twoStep: async (_email, spec) => {
        seen.push(spec);
        return { status: "confirmation_required", preview: "Change Mem to a Viewer. 1 pages stay theirs.", confirm_code: "0123456789abcdef0123456789abcdef", expires_at: "x", next_step: "y" };
      },
    });
    const page = await (await w.http.get("/setup/people", ASSERT.owner)).text();
    const res = await w.http.post("/setup/people/change", { csrf: csrfIn(page), action: "role", email: "mem@example.com", role: "viewer" }, ASSERT.owner);
    expect(res.status).toBe(200);
    expect(seen).toEqual([{ fn: "admin_role_change", args: { p_person_email: "mem@example.com", p_role: "viewer", p_admin_ack: false } }]);
    const html = await res.text();
    expect(html).toContain("1 pages stay theirs.");
    expect(html).toContain("Yes, make this change");
  });

  it("an old database (no 0110) says a database update is needed, for a kind change and for adding a Viewer", async () => {
    const old = world({
      twoStep: async (_e, spec) => {
        const fn = (spec as { fn: string }).fn;
        throw fn === "admin_role_change"
          ? new McpAppError("internal_error", "The admin request failed")
          : new McpAppError("invalid_argument", "role must be reader, reviewer or administrator");
      },
    });
    const page = await (await old.http.get("/setup/people", ASSERT.owner)).text();
    const csrf = csrfIn(page);
    const change = await old.http.post("/setup/people/change", { csrf, action: "role", email: "mem@example.com", role: "viewer" }, ASSERT.owner);
    expect(change.status).toBe(503);
    expect(await change.text()).toMatch(/Database update needed/);
    const add = await old.http.post("/setup/people/change", { csrf, action: "add", email: "n@example.com", display_name: "N", role: "viewer" }, ASSERT.owner);
    expect(add.status).toBe(503);
    expect(await add.text()).toMatch(/Database update needed/);
  });
});

import { beforeEach, describe, expect, it, vi } from "vitest";
import { Hono } from "hono";

/**
 * The off switch, end to end through the real code: the Agents screen's switch
 * (the real routes and store) and /mcp's real authentication (requireAuth,
 * agentContext, lookupAgent), over one in-memory table that answers the same
 * database functions 0101 and 0109 define. A switched-off agent's very next
 * /mcp call is refused with no content; switching it on brings the same
 * topics back. Fiction only.
 */

type Agent = { handle: string; name: string; sub: string; active: boolean; topics: string[]; lastUsed: string | null };
const CLIENT = "0123456789abcdef0123456789abcdef.access";
const table: { agents: Agent[]; lastUsedWrites: number } = { agents: [], lastUsedWrites: 0 };

function answer(fn: string, args: Record<string, unknown>): { data: unknown; error: null } {
  if (fn === "agent_for_client_id") {
    const a = table.agents.find((x) => x.sub === `cfst:${String(args["p_client_id"])}` && x.active);
    if (a && a.lastUsed === null) { a.lastUsed = "2026-12-19T10:00:00Z"; table.lastUsedWrites += 1; }
    return { data: a ? [{ sub: a.sub, email: `${a.handle}@agent.invalid` }] : [], error: null };
  }
  if (fn === "app_agent_set_active") {
    const a = table.agents.find((x) => x.handle === args["p_handle"]);
    const changed = !!a && a.active !== args["p_active"];
    if (a) a.active = args["p_active"] === true;
    return { data: { handle: a?.handle, active: args["p_active"], changed }, error: null };
  }
  if (fn === "app_agents_list") {
    return { data: table.agents.map((a) => ({ handle: a.handle, name: a.name, client_tail: "abcdef", active: a.active, added_at: null, added_by: "Ona Owner", last_used_at: a.lastUsed, topics: a.topics })), error: null };
  }
  return { data: null, error: null };
}

vi.mock("../../src/db.js", () => ({
  db: () => ({ rpc: (fn: string, args: Record<string, unknown>) => {
      const run = () => Promise.resolve(answer(fn, args));
      return { abortSignal: run, then: (ok: (v: unknown) => unknown, bad?: (e: unknown) => unknown) => run().then(ok, bad) };
    } }),
}));
vi.mock("../../src/config/settings.js", () => ({
  currentAccess: async () => ({ resourceUrl: "https://engine.example.com/mcp", aud: "a", teamDomain: "https://acme.cloudflareaccess.com" }),
}));
vi.mock("../../src/auth/access/verify-access-assertion.js", () => ({
  verifyMcpAssertion: async () => ({ kind: "service", clientId: CLIENT }),
}));

const { requireAuth } = await import("../../src/auth/middleware.js");
const { addAgentRoutes } = await import("../../src/app/agents-routes.js");
const { liveAgentStore } = await import("../../src/app/agents-store.js");
const { admin } = await import("../../src/app/settings-routes.js");
const { ASSERT, client, createScreens, csrfIn } = await import("../app/fakes.js");

const SECRET = "ZZ-SECRET-PAGE-CONTENT";
function world() {
  const mcp = new Hono();
  mcp.use("/mcp", requireAuth);
  mcp.post("/mcp", (c) => c.json({ content: SECRET, topics: table.agents[0]!.topics }));
  const screens = createScreens();
  const routes = new Hono();
  addAgentRoutes(routes, (h) => admin(() => screens.deps, h), liveAgentStore);
  const ui = new Hono();
  ui.route("/setup", routes);
  const call = () => mcp.request("/mcp", { method: "POST", headers: { host: "engine.example.com", "Cf-Access-Jwt-Assertion": "service-token-assertion", "content-type": "application/json" }, body: "{}" });
  return { call, http: client(ui) };
}

beforeEach(() => {
  table.agents = [{ handle: "craft", name: "Craft agent", sub: `cfst:${CLIENT}`, active: true, topics: ["Acme clients", "Northwind operations"], lastUsed: null }];
  table.lastUsedWrites = 0;
});

describe("the off switch", () => {
  it("a switched-off agent's very next /mcp call is refused with no content; switching on brings back exactly its topics", async () => {
    const w = world();
    const before = await w.call();
    expect(before.status).toBe(200);
    expect(await before.json()).toMatchObject({ content: SECRET });

    const page = await (await w.http.get("/setup/agents", ASSERT.owner)).text();
    const off = await w.http.post("/setup/agents/switch", { csrf: csrfIn(page), handle: "craft", to: "off" }, ASSERT.owner);
    expect(await off.text()).toContain("It is off. Its next call is refused.");

    const refused = await w.call();
    expect(refused.status).toBe(401);
    expect(refused.headers.get("WWW-Authenticate")).toMatch(/Bearer/);
    const body = await refused.text();
    expect(body).not.toContain(SECRET);
    expect(body).not.toContain("Acme clients");
    expect(table.agents[0]!.topics).toEqual(["Acme clients", "Northwind operations"]); // kept, not used

    const again = await w.http.get("/setup/agents", ASSERT.owner);
    const on = await w.http.post("/setup/agents/switch", { csrf: csrfIn(await again.text()), handle: "craft", to: "on" }, ASSERT.owner);
    expect(await on.text()).toContain("It is on again, with the topics it had.");
    const back = await w.call();
    expect(back.status).toBe(200);
    expect(await back.json()).toEqual({ content: SECRET, topics: ["Acme clients", "Northwind operations"] });
  });

  it("an unknown agent and a switched-off one get the same refusal", async () => {
    const w = world();
    table.agents[0]!.active = false;
    const off = await w.call();
    table.agents = [];
    const unknown = await w.call();
    expect([off.status, unknown.status]).toEqual([401, 401]);
    expect(await off.text()).toBe(await unknown.text());
  });
});

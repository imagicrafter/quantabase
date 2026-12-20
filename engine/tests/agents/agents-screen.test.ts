import { describe, expect, it } from "vitest";
import { Hono } from "hono";
import { admin } from "../../src/app/settings-routes.js";
import { addAgentRoutes } from "../../src/app/agents-routes.js";
import { parseAgents, type AgentRow, type AgentStore } from "../../src/app/agents-store.js";
import { AppMissingFunctionError } from "../../src/app/store.js";
import { ASSERT, client, createScreens, csrfIn } from "../app/fakes.js";

/** The Agents screen against an in-memory store. Fiction only. */

const NOW = 1_800_000_000_000; // the fake clock of createScreens
const ago = (days: number): string => new Date(NOW - days * 86_400_000).toISOString();
const OWNER = ASSERT.owner;

function agent(over: Partial<AgentRow> = {}): AgentRow {
  return { handle: "craft", name: "Craft agent", clientTail: "abcdef", active: true, addedAt: ago(200), addedBy: "Ona Owner",
    lastUsedAt: ago(2), topics: ["Acme clients", "Northwind operations"], ...over };
}

function world(initial: AgentRow[] = [agent()], opts: { missing?: boolean } = {}) {
  const rows = [...initial];
  const calls: string[] = [];
  const store: AgentStore = {
    list: async () => {
      if (opts.missing) throw new AppMissingFunctionError("app_agents_list");
      return rows.map((r) => ({ ...r }));
    },
    setActive: async (_e, handle, active) => {
      calls.push(`${handle}:${active}`);
      const i = rows.findIndex((r) => r.handle === handle);
      const changed = i >= 0 && rows[i]!.active !== active;
      if (changed) rows[i] = { ...rows[i]!, active };
      return { changed };
    },
    add: async (_e, handle, name, clientId, code) => {
      calls.push(`add:${handle}:${code ? "apply" : "preview"}`);
      if (!code) return { status: "confirmation_required", preview: `Add the agent login "${handle}" (${name}) for the service token ${clientId}.`, confirm_code: "a".repeat(32), expires_at: "", next_step: "" };
      rows.push(agent({ handle, name, clientTail: clientId.slice(-13, -7), lastUsedAt: null, addedAt: new Date(NOW).toISOString(), topics: [] }));
      return { status: "applied", summary: "done" };
    },
  };
  const screens = createScreens();
  const routes = new Hono();
  addAgentRoutes(routes, (h) => admin(() => screens.deps, h), store);
  const app = new Hono();
  app.route("/setup", routes);
  return { rows, calls, http: client(app) };
}

const token = async (w: ReturnType<typeof world>) => csrfIn(await (await w.http.get("/setup/agents", OWNER)).text());

describe("who may open it", () => {
  it("administrators only: others get the usual refusal and nothing is called", async () => {
    const w = world();
    expect((await w.http.get("/setup/agents")).status).toBe(401);
    expect((await w.http.get("/setup/agents", ASSERT.reader)).status).toBe(403);
    expect((await w.http.post("/setup/agents/switch", { handle: "craft", to: "off" }, ASSERT.reader)).status).toBe(403);
    expect((await w.http.post("/setup/agents/add", { handle: "x" }, ASSERT.reader)).status).toBe(403);
    expect(w.calls).toEqual([]);
  });

  it("a post without the page's token is refused", async () => {
    const w = world();
    expect((await w.http.post("/setup/agents/switch", { handle: "craft", to: "off" }, OWNER)).status).toBe(403);
    expect(w.calls).toEqual([]);
  });

  it("before the database update it shows the update banner, not an error", async () => {
    const w = world([], { missing: true });
    const res = await w.http.get("/setup/agents", OWNER);
    expect(res.status).toBe(503);
    expect(await res.text()).toContain("Database update needed");
  });
});

describe("the list", () => {
  it("shows name, handle, topics, last used, who answers, state and one quiet button", async () => {
    const html = await (await world().http.get("/setup/agents", OWNER)).text();
    expect(html).toContain("Craft agent");
    expect(html).toContain("craft");
    expect(html).toContain("Acme clients, Northwind operations");
    expect(html).toContain("Ona Owner");
    expect(html).toContain(">On<");
    expect(html).toMatch(/<button type="submit" class="quiet warn">Switch off<\/button>/);
    expect(html).toContain("Answers for it");
    expect(html).toContain("never deleted");
    expect(html).toMatch(/\d{1,2} \w{3} 2027/); // "3 Dec 2026" style date
    expect(html).not.toContain("not used for 90 days");
  });

  it("shows only the last 6 characters of the client id, never a subject or the whole id", async () => {
    const html = await (await world([agent({ clientTail: "abcdef" })]).http.get("/setup/agents", OWNER)).text();
    expect(html).toContain("token ends abcdef");
    expect(html).not.toMatch(/cfst:|\.access"|0123456789abcdef/);
    // the list is parsed defensively: a longer value from the database is cut to 6
    expect(parseAgents([{ handle: "craft", client_tail: "0123456789abcdef", active: true }])[0]?.clientTail).toBe("abcdef");
  });

  it("an agent never used shows 'never', and 'nothing yet' when it has no topics", async () => {
    const html = await (await world([agent({ lastUsedAt: null, topics: [] })]).http.get("/setup/agents", OWNER)).text();
    expect(html).toContain("never");
    expect(html).toContain("nothing yet");
  });

  it("an agent not used for 90 days shows a quiet hint; a switched-off one does not", async () => {
    const old = await (await world([agent({ lastUsedAt: ago(120) })]).http.get("/setup/agents", OWNER)).text();
    expect(old).toContain("not used for 90 days");
    const unused = await (await world([agent({ lastUsedAt: null, addedAt: ago(100) })]).http.get("/setup/agents", OWNER)).text();
    expect(unused).toContain("not used for 90 days");
    const off = await (await world([agent({ lastUsedAt: ago(120), active: false })]).http.get("/setup/agents", OWNER)).text();
    expect(off).not.toContain("not used for 90 days");
    expect(off).toContain(">Off<");
    expect(off).toContain("Switch on");
  });

  it("escapes what a person typed, and has no script and no inline style", async () => {
    const html = await (await world([agent({ name: "<b>Evil</b>", addedBy: "<i>x</i>", topics: ["<u>t</u>"] })]).http.get("/setup/agents", OWNER)).text();
    expect(html).not.toMatch(/<b>Evil|<i>x<\/i>|<u>t<\/u>/);
    expect(html).toContain("&lt;b&gt;Evil");
    expect(html).not.toMatch(/<script|style=/);
  });

  it("with no agents it says what one is and offers to add one", async () => {
    const html = await (await world([]).http.get("/setup/agents", OWNER)).text();
    expect(html).toContain("An agent is a piece of software");
    expect(html).toContain("No agents yet");
    expect(html).toContain("Add an agent");
    expect(html).not.toContain("<table");
  });

  it("explains the setup steps in plain words and links to People and topics", async () => {
    const html = await (await world([]).http.get("/setup/agents", OWNER)).text();
    expect(html).toContain("service token");
    expect(html).toContain('href="/setup/people"');
    expect(html).toContain("agent.invalid");
  });
});

describe("switching off and on", () => {
  it("one click switches it off and says so; again switches it on; each is one call", async () => {
    const w = world();
    const csrf = await token(w);
    const off = await (await w.http.post("/setup/agents/switch", { csrf, handle: "craft", to: "off" }, OWNER)).text();
    expect(off).toContain("It is off. Its next call is refused.");
    expect(off).toContain("Switch on");
    expect(w.rows[0]!.active).toBe(false);
    const on = await (await w.http.post("/setup/agents/switch", { csrf, handle: "craft", to: "on" }, OWNER)).text();
    expect(on).toContain("It is on again, with the topics it had.");
    expect(w.rows[0]!.active).toBe(true);
    expect(w.rows[0]!.topics).toEqual(["Acme clients", "Northwind operations"]);
    expect(w.calls).toEqual(["craft:false", "craft:true"]);
  });

  it("an agent already in that state is said so, not changed twice", async () => {
    const w = world([agent({ active: false })]);
    const html = await (await w.http.post("/setup/agents/switch", { csrf: await token(w), handle: "craft", to: "off" }, OWNER)).text();
    expect(html).toContain("it was already off");
  });

  it("refuses a handle or a direction that makes no sense", async () => {
    const w = world();
    const csrf = await token(w);
    expect((await w.http.post("/setup/agents/switch", { csrf, handle: "Craft; drop", to: "off" }, OWNER)).status).toBe(400);
    expect((await w.http.post("/setup/agents/switch", { csrf, handle: "craft", to: "delete" }, OWNER)).status).toBe(400);
    expect(w.calls).toEqual([]);
  });

  it("there is no delete anywhere", async () => {
    const html = await (await world().http.get("/setup/agents", OWNER)).text();
    expect(html).not.toMatch(/Delete this|Remove this|>Delete<|>Remove</);
    expect(html).not.toContain("/setup/agents/delete");
  });
});

describe("adding an agent", () => {
  const FORM = { name: "Build agent", handle: "builder", client_id: "ABCDEF0123456789abcdef.access" };

  it("shows a preview first, then adds exactly that, with a plain confirmation", async () => {
    const w = world([]);
    const csrf = await token(w);
    const preview = await (await w.http.post("/setup/agents/add", { csrf, ...FORM }, OWNER)).text();
    expect(preview).toContain("Check this agent");
    expect(preview).toContain("builder");
    expect(w.rows).toHaveLength(0);
    const done = await (await w.http.post("/setup/agents/add", { csrf: csrfIn(preview), ...FORM, confirm_code: "a".repeat(32) }, OWNER)).text();
    expect(done).toContain("Added Build agent");
    expect(w.rows.map((r) => r.handle)).toEqual(["builder"]);
    expect(done).toContain("nothing yet");
    expect(w.calls).toEqual(["add:builder:preview", "add:builder:apply"]);
  });

  it("refuses a bad handle, a name that is empty and a client id that is a secret, and keeps what was typed", async () => {
    const w = world([]);
    const csrf = await token(w);
    const res = await w.http.post("/setup/agents/add", { csrf, name: "", handle: "Bad Handle", client_id: "supersecretvalue" }, OWNER);
    expect(res.status).toBe(400);
    const html = await res.text();
    expect(html).toContain("A name is 1 to 120 characters.");
    expect(html).toContain("A handle is 2 to 40");
    expect(html).toContain("That is not a client id");
    expect(html).toContain('value="Bad Handle"');
    expect(w.calls).toEqual([]);
  });

  it("a malformed confirmation code is refused", async () => {
    const w = world([]);
    const res = await w.http.post("/setup/agents/add", { csrf: await token(w), ...FORM, confirm_code: "nope" }, OWNER);
    expect(res.status).toBe(400);
    expect(w.calls).toEqual([]);
  });
});

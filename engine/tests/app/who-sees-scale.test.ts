import { shown } from "../shown.js";
import { describe, expect, it } from "vitest";
import { Hono } from "hono";
import { makeSettingsRoutes } from "../../src/app/settings-routes.js";
import { McpAppError } from "../../src/mcp/errors.js";
import type { AgentRow, AgentStore } from "../../src/app/agents-store.js";
import type { Row } from "../../src/app/store.js";
import { ASSERT, client, createScreens, csrfIn } from "./fakes.js";
import { expectNoRetiredWords, visibleText } from "./words.js";

/**
 * Who sees what, fit for a team of many (S10): a small team gets a light table (no checkbox, no sentence in a cell, no agent
 * column, no Share for a Personal topic); a big one gets one line per topic; a topic's page and a person's page can be searched
 * by name and paged; a restricted topic's second yes is asked on the confirm step.
 */

const uuid = (i: number): string => `${String(i).padStart(8, "0")}-0000-4000-8000-000000000000`;
const people = (n: number): Row[] => Array.from({ length: n }, (_, i) => ({ id: uuid(i + 1), name: `Person ${i + 1}`, email: `p${i + 1}@example.com`, kind: "person" }));
const holder = (p: Row, via = "grant"): Row => ({ id: p["id"], name: p["name"], email: p["email"], kind: "person", active: true, via, owner: false });

function team(nPeople: number, nTopics: number, withPersonal = false): Row {
  const ps = people(nPeople);
  const topics: Row[] = Array.from({ length: nTopics }, (_, i) => ({
    slug: `topic-${i + 1}`, label: `Topic ${i + 1}`, sensitive: i === 1, personal: false,
    holders_total: Math.min(2, ps.length), holders: ps.slice(0, 2).map((p) => holder(p)),
  }));
  if (withPersonal) topics.push({ slug: "personal", label: "Personal", sensitive: true, personal: true, holders_total: 1, holders: [{ ...holder(ps[0]!, "engine owner") }] });
  return {
    kind: "team", total: topics.length, personal_total: withPersonal ? 1 : 0, people_total: nPeople, agents_total: 2,
    people: nPeople <= 6 ? ps : [], topics,
  };
}

function world(t: Row, over: { twoStep?: (spec: { fn: string; args: Record<string, unknown>; confirmCode?: string }) => unknown } = {}) {
  const base = createScreens();
  const calls: { fn: string; args: unknown[] }[] = [];
  const store = {
    ...base.deps.store,
    sharingMatrix: async (email: string, kind: string, topic: string | null, limit: number, offset: number, q?: string) => {
      calls.push({ fn: "matrix", args: [email, kind, topic, limit, offset, q] });
      if (kind !== "team") return { kind, total: 0, people_total: 0, people: [], topics: [] };
      if (topic === null) return { ...t, topics: (t["topics"] as Row[]).slice(offset, offset + limit) };
      const one = (t["topics"] as Row[]).find((x) => x["slug"] === topic);
      if (!one) return { ...t, topics: [] };
      const all = (one["holders"] as Row[]).filter((h) => !q || String(h["name"]).toLowerCase().includes(q.toLowerCase()));
      return { ...t, topics: [{ ...one, holders_total: all.length, holders: all.slice(offset, offset + limit) }] };
    },
    sharingPerson: async () => ({
      person: { id: uuid(1), name: "Person 1", email: "p1@example.com", role: "reader", kind: "person", active: true },
      topics: Array.from({ length: 40 }, (_, i) => ({ slug: `topic-${i + 1}`, kind: "team", label: `Topic ${i + 1}`, sensitive: false, own: false, via: "grant" })),
    }),
    sharingSeeAs: async () => ({ total: 0, rows: [] }),
    sharingChanges: async () => ({ total: 0, rows: [] }),
    adminReadsByGrant: async () => true,
    peopleOverview: async () => ({ total: 0, agents: 0, rows: [] }),
    ...(over.twoStep ? { twoStep: async (_e: string, spec: never) => over.twoStep!(spec) } : {}),
  } as unknown as typeof base.deps.store;
  const deps = { ...base.deps, store } as typeof base.deps;
  const agents: AgentRow[] = [{
    handle: "craft", name: "Craft agent", clientTail: "abc123", active: true, addedAt: "2026-12-01T00:00:00Z", addedBy: "Ann Admin", lastUsedAt: null,
    topics: ["Topic 1"], email: "craft@agent.invalid", teamTopics: [{ slug: "topic-1", label: "Topic 1", sensitive: false }], memberTopics: 2,
  }];
  const agentStore: AgentStore = { list: async () => agents, setActive: async () => ({ changed: true }), add: async () => { throw new Error("not used"); } };
  const app = new Hono();
  app.route("/setup", makeSettingsRoutes(() => deps, agentStore));
  return { http: client(app), calls };
}

const get = async (w: ReturnType<typeof world>, path: string): Promise<string> => (await w.http.get(path, ASSERT.owner)).text();

describe("Who sees what, a small team (3 people, 4 topics, one Personal)", () => {
  it("is a light table: no checkbox, no sentence in a cell, no agent column, no Share for the Personal topic", async () => {
    const html = await get(world(team(3, 4, true)), "/setup/sharing");
    expect(html).toContain("<table>");
    expect(html).not.toContain('type="checkbox"');
    expect(html).not.toContain('name="sensitive_ack"');
    const cells = [...html.matchAll(/<td>([\s\S]*?)<\/td>/g)].map((m) => m[1]!);
    expect(cells.length).toBe(12);
    for (const c of cells) {
      // one word and a small link, or one small Share
      expect(shown(c).replace(/<[^>]*>/g, "").replace(/\s+/g, " ").trim()).toMatch(/^(reads( \(Engine owner\))?( · Stop)?|Share)$/);
      expect(c).not.toContain("<label");
      expect(c).not.toContain('class="secondary"');
    }
    // columns are people; agents are a line under the table
    expect(html.match(/<th><a href="[^"]*person=/g)?.length).toBe(3);
    expect(html).toContain('Agents read topics too: see <a href="/setup/agents">Agents</a>.');
    // the Personal topic is a short line, not a row, and has no Share
    expect(html).toContain("Personal topics are never shared: Personal.");
    expect([...html.matchAll(/<th scope="row">([\s\S]*?)<\/th>/g)].map((m) => m[1]!).join(" ")).not.toContain("Personal");
    expect(html).not.toContain('value="personal"');
    // Restricted: a short pill, and the meaning once, above the table
    expect(html).toContain('<span class="badge">Restricted</span>');
    expect(html.indexOf("Restricted: needs a second yes to share")).toBeLessThan(html.indexOf("<table>"));
    expectNoRetiredWords(visibleText(html), "who sees what");
  });
});

describe("the menu on a current database", () => {
  it("has Who sees what, and People keeps its short name", async () => {
    const html = await get(world(team(3, 4)), "/setup/sharing");
    expect(html).toContain('href="/setup/sharing"');
    expect(shown(html)).toContain("<span>Who sees what</span>");
    expect(shown(html)).not.toContain("<span>People and topics</span>");
  });
});

describe("Who sees what, a big team (30 people, 40 topics)", () => {
  it("shows one line per topic, not a table", async () => {
    const w = world(team(30, 40));
    const html = await get(w, "/setup/sharing");
    expect(html).not.toContain("<table>");
    expect(html).not.toContain('type="checkbox"');
    // a plain table: Topic (with the pill) | People | first three names and open
    expect(html).toContain('<table class="topic-list">');
    expect(html).toContain("<th>Topic</th><th>People</th>");
    expect(html).toContain("2 people");
    expect(shown(html)).toContain("Person 1, Person 2");
    expect(html).toMatch(/<th scope="row"><a href="[^"]*topic=topic-2">Topic 2<\/a> <span class="badge">Restricted<\/span><\/th>/);
    expect(html).toContain(">open</a>");
    expect(shown(html)).toContain("Find a topic by name");
    expect(html).toContain("more than 6 people or 12 topics");
    expect(html).toContain('Agents read topics too: see <a href="/setup/agents">Agents</a>.');
  });

  it("finds a topic by name in the list, and pages 40 topics 25 a page", async () => {
    const w = world(team(30, 40));
    const first = await get(w, "/setup/sharing");
    expect(first.match(/<tr><th scope="row">/g)?.length).toBe(25);
    expect(first).toContain("Page 1 of 2");
    const found = await get(w, "/setup/sharing?find=topic%2013");
    expect(found).toContain("Topic 13");
    expect(found).not.toContain(">Topic 14<");
    expect(found).toContain('value="topic 13"');
  });

  it("uses the list when there are few people but many topics", async () => {
    const html = await get(world(team(3, 20)), "/setup/sharing");
    expect(html).not.toContain("<table>");
  });

  it("finds a person on a topic page by name, and keeps the search while paging", async () => {
    const w = world(team(30, 3));
    const html = await get(w, "/setup/sharing?topic=topic-1&q=person%202");
    expect(shown(html)).toContain("Find a person by name");
    expect(html).toContain('name="q"');
    expect(shown(html)).toContain("Person 2");
    expect(shown(html)).not.toContain("Person 1<");
    expect(w.calls.some((c) => c.fn === "matrix" && c.args[5] === "person 2")).toBe(true);
    expect(html).not.toContain('type="checkbox"');
  });

  it("finds a topic on a person's page by name, and pages it", async () => {
    const w = world(team(30, 3));
    const all = await get(w, "/setup/sharing?person=" + uuid(1));
    expect(shown(all)).toContain("Find a topic by name");
    expect(all).toContain("Page 1 of 2");
    expect(all).toContain("Topic 25");
    expect(all).not.toContain("Topic 26<");
    const second = await get(w, "/setup/sharing?person=" + uuid(1) + "&p=2");
    expect(second).toContain("Topic 26");
    const found = await get(w, "/setup/sharing?person=" + uuid(1) + "&t=topic%2013");
    expect(found).toContain("Topic 13");
    expect(found).not.toContain("Topic 14<");
  });
});

describe("a restricted topic's second yes is on the confirm step", () => {
  const twoStep = (spec: { fn: string; args: Record<string, unknown>; confirmCode?: string }) => {
    if (spec.fn === "admin_grant" && spec.args["p_sensitive_ack"] !== true) {
      throw new McpAppError("forbidden", "this topic is Restricted; sharing it needs the explicit sensitive acknowledgement");
    }
    return { status: "preview", preview: 'Grant the topic "Topic 2" to Bea.', confirm_code: "c".repeat(32), expires_at: "2026-12-21T10:00:00Z" };
  };

  it("shows the preview with one checkbox naming the person, and the apply carries the yes", async () => {
    const w = world(team(3, 4), { twoStep });
    const csrf = csrfIn(await get(w, "/setup/sharing"));
    const res = await w.http.post("/setup/people/change", { csrf, action: "grant", email: "p1@example.com", topic: "topic-2", from: "sharing", person_name: "Bea <Bell>" }, ASSERT.owner);
    expect(res.status).toBe(200);
    const html = await res.text();
    expect(html).toContain('name="sensitive_ack"');
    expect(shown(html)).toContain("Yes, share this restricted topic with Bea &lt;Bell&gt;");
    expect(html).toContain('name="confirm_code"');
    expect(html).toMatch(/name="sensitive_ack" value="yes" required/);
    // the preview is wrapped text in the normal font, one sentence a line, not a monospace line
    expect(html).toContain('<p class="preview">');
    expect(html).not.toContain("<pre>");
  });

  it("asks nothing extra for an ordinary topic", async () => {
    const plain = (spec: { fn: string }) => ({ status: "preview", preview: "x", confirm_code: "c".repeat(32), expires_at: "2026-12-21T10:00:00Z", fn: spec.fn });
    const w = world(team(3, 4), { twoStep: plain });
    const csrf = csrfIn(await get(w, "/setup/sharing"));
    const html = await (await w.http.post("/setup/people/change", { csrf, action: "grant", email: "p1@example.com", topic: "topic-1", from: "sharing" }, ASSERT.owner)).text();
    expect(html).not.toContain('name="sensitive_ack"');
  });
});

describe("the Agents screen: what each agent reads, with the same light rows", () => {
  it("shows each topic with a small Stop, the member topics only as a count, and one Share", async () => {
    const w = world(team(3, 4));
    const html = await get(w, "/setup/agents");
    expect(html).toContain("Topic 1");
    expect(shown(html)).toContain('name="email" value="craft@agent.invalid"');
    expect(html).toContain('name="action" value="revoke"');
    expect(html).toContain('name="from" value="agents"');
    expect(shown(html)).toContain("2 topics of members");
    expect(html).toContain('name="action" value="grant"');
    expect(html).not.toContain('type="checkbox"');
    // a topic it already reads is not offered again; the Personal topic is never offered
    expect(html).not.toMatch(/<option value="topic-1"/);
    expect(html).toMatch(/<option value="topic-2"/);
  });
});

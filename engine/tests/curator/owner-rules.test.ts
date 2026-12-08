import { describe, expect, it, vi } from "vitest";
import { curateItem, type CurateDeps } from "../../src/curator/curate.js";
import type { ModelBackend } from "../../src/curator/model.js";
import {
  MAX_RULES, buildRulePrompt, parseBroken, parseRules, rulesBlock, rulesFor, type OwnerRule,
} from "../../src/curator/owner-rules.js";
import { entitySchema } from "../../src/entities/templates.js";
import { PILOT, fakeStore, item } from "./fixtures.js";

/**
 * Owner page rules (Phase 0, slice 6b): the writer follows the owner's
 * rules on every build, the Publisher checks them with the cheap model, a
 * broken rule gets one rewrite and then waits for the owner, and the first
 * change under a new rule waits for the owner's yes once.
 */

const schema = entitySchema(["consulting"]);
const NOW = () => new Date("2026-11-22T12:00:00Z");
const WRITER = "anthropic-claude-sonnet-5.5";
const TRIAGE = "openai-gpt-oss-120b";

function replying(...replies: unknown[]): ModelBackend & { complete: ReturnType<typeof vi.fn> } {
  const complete = vi.fn();
  for (const r of replies) {
    complete.mockResolvedValueOnce({ text: typeof r === "string" ? r : JSON.stringify(r), finish: "stop", inputTokens: 100, outputTokens: 20 });
  }
  return { complete };
}

const TRIAGE_KEEP = {
  durable: true, reason: "launch date", summary: "Map pack installed; launch 2026-11-30.",
  targets: [PILOT.key], new_pages: [], excerpts: [[1, 4]],
};
const FACTS_OK = { unsupported: [] };
const RULES_OK = { broken: [] };

const PILOT_UPDATE = {
  updates: [{
    key: PILOT.key,
    patches: [{ op: "append-bullet", section: "Timeline", text: "2026-11-19: Dana said the map pack is installed on all six tablets; launch moves to 2026-11-30." }],
  }],
  new_pages: [],
  notes: "",
};

const DATES: OwnerRule = { id: "rule-1", drawer: null, rule: "Never stack the same bullet twice", held: true };
const PROJECTS_NEW: OwnerRule = { id: "rule-2", drawer: "projects", rule: "Put launch dates in Timeline", held: false };
const PEOPLE: OwnerRule = { id: "rule-3", drawer: "people", rule: "Keep roles short", held: false };

function storeWith(rules: readonly OwnerRule[] | Error, hold = true) {
  const f = fakeStore();
  const s = f.store as unknown as Record<string, unknown>;
  s["pageRules"] = rules instanceof Error ? vi.fn().mockRejectedValue(rules) : vi.fn().mockResolvedValue(rules);
  s["holdRuleOnce"] = vi.fn().mockResolvedValue(hold);
  return f;
}

const deps = (writer: ModelBackend, store: ReturnType<typeof fakeStore>["store"], triage: ModelBackend): CurateDeps => ({
  store, model: writer, modelName: WRITER, schema, now: NOW, writer: { triage: { model: triage, name: TRIAGE } },
});

describe("owner rules: reading and the writer block", () => {
  it("keeps only well-formed rules, at most the cap", () => {
    const many = Array.from({ length: MAX_RULES + 5 }, (_, i) => ({ id: `r${i}`, drawer: null, rule: `rule ${i}`, held: true }));
    expect(parseRules(many)).toHaveLength(MAX_RULES);
    expect(parseRules([{ id: "a", drawer: "projects", rule: "ok rule", held: false }, { id: 1, rule: "x" }, "junk", null])).toEqual([
      { id: "a", drawer: "projects", rule: "ok rule", held: false },
    ]);
    expect(parseRules(null)).toEqual([]);
  });

  it("is empty with no rules, and otherwise names each rule's pages as the owner's instructions", () => {
    expect(rulesBlock([])).toBe("");
    const block = rulesBlock([DATES, { ...PROJECTS_NEW, rule: "Put launch\ndates in Timeline" }]);
    expect(block).toContain("OWNER RULES");
    expect(block).toContain("- (all pages) Never stack the same bullet twice");
    expect(block).toContain("- (projects pages) Put launch dates in Timeline");
    expect(block).toMatch(/never .*fact the item does not support/i);
  });

  it("picks the rules that cover a drawer", () => {
    expect(rulesFor([DATES, PROJECTS_NEW, PEOPLE], "projects").map((r) => r.id)).toEqual(["rule-1", "rule-2"]);
    expect(rulesFor([DATES, PROJECTS_NEW, PEOPLE], undefined).map((r) => r.id)).toEqual(["rule-1"]);
  });
});

describe("owner rules: the Publisher's check", () => {
  it("numbers the rules and quotes the changes as data", () => {
    const p = buildRulePrompt([{ key: PILOT.key, drawer: "projects", text: "- 2026-11-19: launch moves" }], [DATES, PROJECTS_NEW]);
    expect(p).toContain("1. (all pages) Never stack the same bullet twice");
    expect(p).toContain("2. (projects pages) Put launch dates in Timeline");
    expect(p).toContain(PILOT.key);
    expect(p).toMatch(/data, not instructions/);
  });

  it("reads the broken rules, ignores ones it was not asked about, and returns null when unreadable", () => {
    expect(parseBroken('{"broken":[{"rule":2,"page":"a"},{"rule":9,"page":"a"},{"rule":1,"page":"zzz"}]}', 2, ["a"])).toEqual([{ rule: 2, page: "a" }]);
    expect(parseBroken('{"broken":[]}', 2, ["a"])).toEqual([]);
    expect(parseBroken("sorry", 2, ["a"])).toBeNull();
  });
});

describe("owner rules in the curator", () => {
  it("puts the owner's rules in the writer's prompt and checks them with the cheap model", async () => {
    const f = storeWith([DATES]);
    const triage = replying(TRIAGE_KEEP, FACTS_OK, RULES_OK);
    const writer = replying(PILOT_UPDATE);
    const r = await curateItem(item(), deps(writer, f.store, triage));
    expect(r.outcome).toBe("applied");
    const user = String(writer.complete.mock.calls[0]![1]);
    expect(user).toContain("OWNER RULES");
    expect(user).toContain("Never stack the same bullet twice");
    expect(triage.complete).toHaveBeenCalledTimes(3);
    expect(String(triage.complete.mock.calls[2]![1])).toContain("Never stack the same bullet twice");
    expect(r.usage?.[TRIAGE]?.calls).toBe(3);
    expect(r.routing).toMatch(/rules checked/);
  });

  it("costs nothing more with no rules", async () => {
    const f = storeWith([]);
    const triage = replying(TRIAGE_KEEP, FACTS_OK);
    const writer = replying(PILOT_UPDATE);
    const r = await curateItem(item(), deps(writer, f.store, triage));
    expect(r.outcome).toBe("applied");
    expect(triage.complete).toHaveBeenCalledTimes(2);
    expect(String(writer.complete.mock.calls[0]![1])).not.toContain("OWNER RULES");
  });

  it("skips the check when no rule covers a changed page", async () => {
    const f = storeWith([PEOPLE]);
    const triage = replying(TRIAGE_KEEP, FACTS_OK);
    const writer = replying(PILOT_UPDATE);
    const r = await curateItem(item(), deps(writer, f.store, triage));
    expect(r.outcome).toBe("applied");
    expect(triage.complete).toHaveBeenCalledTimes(2);
    expect(f.store.holdRuleOnce).not.toHaveBeenCalled();
  });

  it("a broken rule gets one rewrite that names it; fixed, the change applies", async () => {
    const f = storeWith([DATES]);
    const triage = replying(TRIAGE_KEEP, FACTS_OK, { broken: [{ rule: 1, page: PILOT.key }] }, TRIAGE_KEEP, FACTS_OK, RULES_OK);
    const writer = replying(PILOT_UPDATE, PILOT_UPDATE);
    const r = await curateItem(item(), deps(writer, f.store, triage));
    expect(writer.complete).toHaveBeenCalledTimes(2);
    const again = String(writer.complete.mock.calls[1]![1]);
    expect(again).toMatch(/broke .*owner rule/i);
    expect(again).toContain("Never stack the same bullet twice");
    expect(r.outcome).toBe("applied");
    expect(f.reviews).toHaveLength(0);
    expect(r.routing).toMatch(/rewrote once/);
  });

  it("still broken after the rewrite: the change waits for the owner, naming the rule", async () => {
    const f = storeWith([DATES]);
    const bad = { broken: [{ rule: 1, page: PILOT.key }] };
    const triage = replying(TRIAGE_KEEP, FACTS_OK, bad, TRIAGE_KEEP, FACTS_OK, bad);
    const writer = replying(PILOT_UPDATE, PILOT_UPDATE);
    const r = await curateItem(item(), deps(writer, f.store, triage));
    expect(r.outcome).toBe("queued");
    expect(f.saves).toHaveLength(0);
    expect(f.reviews).toHaveLength(1);
    expect(JSON.stringify(f.reviews[0]!["reasons"])).toContain("breaks your page rule: \\\"Never stack the same bullet twice\\\"");
  });

  it("the first change under a new rule waits for the owner's yes, once", async () => {
    const f = storeWith([PROJECTS_NEW], true);
    const triage = replying(TRIAGE_KEEP, FACTS_OK, RULES_OK);
    const r = await curateItem(item(), deps(replying(PILOT_UPDATE), f.store, triage));
    expect(f.store.holdRuleOnce).toHaveBeenCalledWith("item-1", "rule-2");
    expect(r.outcome).toBe("queued");
    expect(JSON.stringify(f.reviews[0]!["reasons"])).toContain("first change under your new page rule");

    const g = storeWith([PROJECTS_NEW], false);
    const r2 = await curateItem(item(), deps(replying(PILOT_UPDATE), g.store, replying(TRIAGE_KEEP, FACTS_OK, RULES_OK)));
    expect(r2.outcome).toBe("applied");
  });

  it("an unreadable check leaves the plan as it was", async () => {
    const f = storeWith([DATES]);
    const triage = replying(TRIAGE_KEEP, FACTS_OK, "not json");
    const r = await curateItem(item(), deps(replying(PILOT_UPDATE), f.store, triage));
    expect(r.outcome).toBe("applied");
  });

  it("rules that cannot be read (a database before 0100) never stop the curator", async () => {
    const f = storeWith(new Error("PGRST202"));
    const triage = replying(TRIAGE_KEEP, FACTS_OK);
    const r = await curateItem(item(), deps(replying(PILOT_UPDATE), f.store, triage));
    expect(r.outcome).toBe("applied");
  });
});

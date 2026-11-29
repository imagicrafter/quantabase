import { describe, expect, it, vi } from "vitest";
import type { Patch } from "../../src/entities/sections.js";
import { entitySchema } from "../../src/entities/templates.js";
import { hasDateInHeading, narrativeGuard } from "../../src/curator/narrative.js";
import { checkReply, eventsRule } from "../../src/curator/output.js";
import { buildPrompt, writerSystem } from "../../src/curator/prompt.js";
import { buildTriagePrompt } from "../../src/curator/triage.js";
import { rulesOf } from "../../src/curator/quality.js";
import { curateItem, type CurateDeps } from "../../src/curator/curate.js";
import { runTick } from "../../src/curator/run.js";
import { withUpdateLine } from "../../src/curator/apply.js";
import type { ModelBackend } from "../../src/curator/model.js";
import { fakeStore, item, page } from "./fixtures.js";

/**
 * Narrative pages and durable facts only (fiction: a made-up seed company,
 * made-up people, example.com).
 */

const schema = entitySchema(["consulting"]);
const rule = eventsRule(schema);

const OPENING =
  "Larkspur Seeds is a family-run seed wholesaler in Ashby that supplies garden centres across three counties. " +
  "It was founded in 1998 by Mara Quill, who still sets the buying plan each winter.";
const WORK =
  "The engagement began in March 2026 with a review of the order desk, where most orders still arrived by fax. " +
  "The team replaced the fax line with a web order form and trained the two desk clerks to use it.";
const LATER =
  "By the autumn the form handled most repeat orders, and the clerks spent their time on new accounts instead.";

const LARKSPUR = page({
  key: "larkspur.example.com",
  drawer: "organisations",
  title: "Larkspur Seeds",
  body:
    `# Larkspur Seeds\n\n## Summary\n${OPENING}\n\n## Work together\n${WORK}\n\n${LATER}\n\n` +
    "## Timeline\n- 2026-03-02: kickoff at the Ashby warehouse.\n",
});

const reasonOf = (r: { readonly dropped: readonly string[] }) => r.dropped.join(" | ");

describe("narrative guard", () => {
  it("rejects a new section whose heading carries a date", () => {
    const p: Patch = { op: "new-section-after", after: "Work together", heading: "Order Desk Routes (2026-01-05)", text: "The desk now routes orders by county." };
    const r = narrativeGuard(LARKSPUR.body, [p], rule);
    expect(r.patches).toEqual([]);
    expect(reasonOf(r)).toMatch(/date in its heading/);
  });

  it("rejects a new section whose body is mostly YYYY-MM-DD: lines", () => {
    const p: Patch = {
      op: "new-section-after", after: "Work together", heading: "Order desk changes",
      text: "2026-01-05: Pia Holm added county codes to the form. In reply, Mara Quill said thanks.\n2026-01-06: Pia Holm sent the guide.",
    };
    const r = narrativeGuard(LARKSPUR.body, [p], rule);
    expect(r.patches).toEqual([]);
    expect(reasonOf(r)).toMatch(/dated entries/);
  });

  it("rejects an edit that rewrites most of an untouched narrative section", () => {
    const patches: Patch[] = [
      { op: "replace-line", section: "Work together", old: WORK, new: "Larkspur hired us to modernise ordering, which was a big success for everyone involved in the project." },
      { op: "replace-line", section: "Work together", old: LATER, new: "Orders are now digital." },
    ];
    const r = narrativeGuard(LARKSPUR.body, patches, rule);
    expect(r.patches).toEqual([]);
    expect(r.dropped).toHaveLength(2);
    expect(reasonOf(r)).toMatch(/rewrites/);
  });

  it("accepts an edit that changes one sentence in place", () => {
    const edited = LATER.replace("By the autumn the form handled most repeat orders", "By the autumn the form handled most repeat orders, and in November 2026 the team linked it to the stock system");
    const p: Patch = { op: "replace-line", section: "Work together", old: LATER, new: edited };
    const r = narrativeGuard(LARKSPUR.body, [p], rule);
    expect(r.patches).toEqual([p]);
    expect(r.dropped).toEqual([]);
  });

  it("accepts a prose paragraph and a dated line in the page's own Timeline", () => {
    const patches: Patch[] = [
      { op: "append-paragraph", section: "Work together", text: "In November 2026 the team linked the order form to the stock system, so clerks no longer re-key orders." },
      { op: "append-bullet", section: "Timeline", text: "2026-11-19: Mara Quill approved the stock-system link." },
      { op: "new-section-after", after: "Work together", heading: "Pricing", text: "Larkspur pays a fixed 1,200 a month for support." },
    ];
    expect(narrativeGuard(LARKSPUR.body, patches, rule)).toEqual({ patches, dropped: [], judged: [] });
  });

  it("rejects a dated-entry paragraph appended to a prose section", () => {
    const p: Patch = { op: "append-paragraph", section: "Work together", text: "2026-11-22: Pia Holm linked the form to stock. In reply, Mara Quill said thanks." };
    const r = narrativeGuard(LARKSPUR.body, [p], rule);
    expect(r.patches).toEqual([]);
    expect(reasonOf(r)).toMatch(/dated entries/);
  });

  it("leaves a dated section out of a full reply and says why", () => {
    const reply = {
      updates: [{ key: LARKSPUR.key, patches: [{ op: "new-section-after", after: "Work together", heading: "Stock link (2026-11-22)", text: "2026-11-22: Pia Holm linked the form." }] }],
      new_pages: [],
    };
    const r = checkReply(JSON.stringify(reply), { shortlist: [LARKSPUR], schema, sourceText: "Pia Holm linked the form." });
    // Only content judgements left it empty: no change with the reason, not a refusal.
    expect(r.ok && r.plan.updates).toEqual([]);
    expect(r.ok && r.plan.notes).toMatch(/date in its heading/);
  });
});

describe("durability rules reach triage and the writer", () => {
  const RULE_TEXT = [
    "Not findable: not easily found by searching the one email, meeting or file it came from",
    "Who sent, forwarded, shared or emailed what to whom, and when (an activity log)",
    "Out-of-office and auto-replies",
    "Who is away, on holiday, out of office or unavailable, and when, even when it is said in a meeting",
    "Announcements of a step done, unless they record a lasting decision or rule",
  ];

  it.each(RULE_TEXT)("has %s in the triage, writer and consensus prompts", (text) => {
    expect(buildTriagePrompt(item(), [], schema)).toContain(text);
    expect(writerSystem(schema)).toContain(text);
    expect(buildPrompt(item(), [], schema)).toContain(text);
  });

  it("tells the writer to keep pages as narratives", () => {
    const w = writerSystem(schema);
    expect(w).toContain("Write like a wiki article");
    expect(w).toContain("Keep the page's existing structure, headings, voice and prose");
    expect(w).toContain("Never add a dated-entry section, a changelog or a bullet log");
    expect(w).toContain("Never rewrite, shorten or reorder text you are not changing");
    expect(w).not.toMatch(/Every added bullet or paragraph starts with the item's date/);
  });
});

describe("the Major updates list is off by default", () => {
  it('reads updates_heading "" as off but keeps the title and events rules', () => {
    const shape = rulesOf(schema).pageShape;
    expect(shape?.updatesHeading).toBe("");
    expect(shape?.titleMax).toBe(60);
    expect(shape?.eventsSections).toEqual(["Key Interactions", "Timeline"]);
  });

  it("does not ask for an update_line", () => {
    expect(writerSystem(schema)).not.toContain("update_line");
    expect(writerSystem(schema)).toContain("at most 60 characters");
  });

  it("still asks for an update_line when a template turns the list back on", () => {
    const rules = rulesOf(schema);
    const on = { ...schema, rules: { ...rules, pageShape: { ...rules.pageShape!, updatesHeading: "Major updates" } } };
    expect(writerSystem(on)).toContain('"update_line"');
    expect(writerSystem(on)).toContain('under "Major updates"');
  });

  it("withUpdateLine with an empty heading changes nothing", () => {
    expect(withUpdateLine(LARKSPUR.body, { heading: "", max: 5, date: "2026-11-22", text: "x" })).toBe(LARKSPUR.body);
  });

  it("an old Major updates section is never a patch target", () => {
    const old = page({ ...LARKSPUR, body: LARKSPUR.body.replace("## Summary", "## Major updates\n- 2026-11-01: old line.\n\n## Summary") });
    const r = checkReply(JSON.stringify({
      updates: [{ key: old.key, patches: [{ op: "append-bullet", section: "Major updates", text: "2026-11-22: new line." }] }], new_pages: [],
    }), { shortlist: [old], schema, sourceText: "new line" });
    const body = r.ok ? r.plan.updates[0]?.patches : null;
    expect(JSON.stringify(body ?? [])).not.toContain('"section":"Major updates"');
  });

  it("saves a page with no updates list even when the model sends an update_line, and leaves an old list alone", async () => {
    const old = page({ ...LARKSPUR, body: LARKSPUR.body.replace("## Summary", "## Major updates\n- 2026-11-01: old line.\n\n## Summary") });
    const f = fakeStore();
    f.store.candidates.mockResolvedValue([old]);
    const reply = {
      updates: [{
        key: old.key,
        patches: [{ op: "append-paragraph", section: "Work together", text: "In November 2026 the team linked the order form to the stock system." }],
        update_line: "Order form linked to stock.",
      }],
      new_pages: [],
    };
    const writer: ModelBackend = { complete: vi.fn().mockResolvedValue({ text: JSON.stringify(reply), finish: "stop", inputTokens: 1, outputTokens: 1 }) };
    const deps: CurateDeps = { store: f.store, model: writer, modelName: "w", schema, now: () => new Date("2026-11-22T12:00:00Z"), writer: {} };
    const r = await curateItem(item({ body: "We linked the order form to the stock system." }), deps);
    expect(r.outcome).toBe("applied");
    const saved = String(f.saves[0]!.page["body"]);
    expect(saved).toContain("## Major updates\n- 2026-11-01: old line.\n\n## Summary");
    expect(saved).not.toContain("Order form linked to stock.");
    expect(saved).toContain("In November 2026 the team linked the order form");
  });
});

describe("review fixes (PR #78)", () => {
  const KI = page({
    key: "pat@harbor.example", drawer: "people", title: "Pat Rivera",
    body: "# Pat Rivera\n\n## Summary\nPat Rivera runs dispatch at Harbor Freight Lines and signs off each route change.\n\n## Key Interactions\n- 2026-11-01: kickoff.\n",
  });

  it("1: an undated patch moved into the events section by repair is still left out", () => {
    const r = checkReply(JSON.stringify({
      updates: [{ key: KI.key, patches: [
        { op: "append-bullet", section: "Key Interactions", text: "2026-11-19: Pat agreed the new route." },
        { op: "append-bullet", section: "Notes", text: "Pat emailed Lee Hart the SOW." },
      ] }], new_pages: [],
    }), { shortlist: [KI], schema, sourceText: "Pat agreed the new route. Pat emailed Lee Hart the SOW." });
    expect(r.ok).toBe(true);
    if (!r.ok) return;
    expect(JSON.stringify(r.plan.updates[0]!.patches)).not.toContain("Pat emailed Lee Hart");
    expect(r.plan.dropped?.join(" ")).toMatch(/starts with its date/);
  });

  it("2: a reply whose every patch the narrative check leaves out is no change, not a failure", () => {
    const r = checkReply(JSON.stringify({
      updates: [{ key: LARKSPUR.key, patches: [{ op: "new-section-after", after: "Work together", heading: "Stock link (2026-11-22)", text: "Linked." }] }],
      new_pages: [],
    }), { shortlist: [LARKSPUR], schema, sourceText: "Linked." });
    expect(r.ok).toBe(true);
    if (!r.ok) return;
    expect(r.plan.updates).toEqual([]);
    expect(r.plan.notes).toMatch(/date in its heading/);
  });

  it("2: real errors still refuse the reply", () => {
    const r = checkReply(JSON.stringify({ updates: [{ key: "project:not-shown", patches: [{ op: "append-paragraph", section: "Summary", text: "A fact." }] }], new_pages: [] }), { shortlist: [LARKSPUR], schema, sourceText: "x" });
    expect(r.ok).toBe(false);
  });

  it("2: the item ends as no change with the reason, after one model call", async () => {
    const f = fakeStore();
    f.store.candidates.mockResolvedValue([LARKSPUR]);
    const reply = { updates: [{ key: LARKSPUR.key, patches: [{ op: "new-section-after", after: "Work together", heading: "Stock link (2026-11-22)", text: "Linked." }] }], new_pages: [] };
    const complete = vi.fn().mockResolvedValue({ text: JSON.stringify(reply), finish: "stop", inputTokens: 1, outputTokens: 1 });
    const deps: CurateDeps = { store: f.store, model: { complete }, modelName: "w", schema, now: () => new Date("2026-11-22T12:00:00Z"), writer: {} };
    const r = await curateItem(item({ body: "Linked." }), deps);
    expect(r.outcome).toBe("no_change");
    expect(r.reason).toMatch(/date in its heading/);
    expect(complete).toHaveBeenCalledTimes(1);
    expect(f.done[0]).toMatchObject({ outcome: "no_change" });
  });

  it.each(["24/7 Support", "50/50 Revenue Split", "Windows 10/11 rollout", "Model 3/4", "2025-26 season"])("3: %s is not a dated heading", (h) => {
    expect(hasDateInHeading(h)).toBe(false);
  });

  it.each(["11/22/2026 Call", "Call 11/22/26", "Routes (2026-11-22)", "November 2026 review", "2026-11 plan"])("3: %s is a dated heading", (h) => {
    expect(hasDateInHeading(h)).toBe(true);
  });

  const OLD_LIST = page({ ...LARKSPUR, body: LARKSPUR.body.replace("## Summary", "## Major updates\n- 2026-11-01: Pia Holm linked the order form to the stock system for the desk.\n\n## Summary") });

  it("4: a replace-line in the old Major updates list is refused, with or without a section", () => {
    const old = "- 2026-11-01: Pia Holm linked the order form to the stock system for the desk.";
    const patches: Patch[] = [
      { op: "replace-line", section: "Major updates", old, new: "" },
      { op: "replace-line", old, new: "- 2026-11-01: linked." },
    ];
    const r = narrativeGuard(OLD_LIST.body, patches, rule);
    expect(r.patches).toEqual([]);
    expect(reasonOf(r)).toMatch(/Major updates/);
  });

  it("4: blanking a prose line is refused; blanking a short line is allowed", () => {
    const short = page({ ...LARKSPUR, body: LARKSPUR.body.replace("## Timeline", "## Notes\nAsk about seed trays.\n\n## Timeline") });
    const r = narrativeGuard(short.body, [
      { op: "replace-line", section: "Work together", old: LATER, new: "" },
      { op: "replace-line", section: "Notes", old: "Ask about seed trays.", new: "" },
    ], rule);
    expect(r.patches).toHaveLength(1);
    expect(reasonOf(r)).toMatch(/deletes/);
  });

  it("6: a whole-line correction that keeps the subject is accepted", () => {
    const p: Patch = {
      op: "replace-line", section: "Summary", old: OPENING,
      new: "Larkspur Seeds is a family-run seed wholesaler in Ashby that closed its garden-centre trade in November 2026 after Mara Quill sold the business.",
    };
    expect(narrativeGuard(LARKSPUR.body, [p], rule).patches).toEqual([p]);
  });

  it("6: two short corrections fit on a small page", () => {
    const small = "# Fenwick Tools\n\n## Summary\nFenwick Tools makes garden hand tools in Ashby for nine shops.\n\nIts buyer is Ola Brandt, who orders twice a year.\n";
    const patches: Patch[] = [
      { op: "replace-line", section: "Summary", old: "Fenwick Tools makes garden hand tools in Ashby for nine shops.", new: "Fenwick Tools makes garden hand tools in Ashby for twelve shops." },
      { op: "replace-line", section: "Summary", old: "Its buyer is Ola Brandt, who orders twice a year.", new: "Its buyer is Ola Brandt, who orders four times a year." },
    ];
    expect(narrativeGuard(small, patches, rule).patches).toEqual(patches);
  });
});

describe("re-review fixes (PR #78)", () => {
  const LISTED = page({
    ...LARKSPUR,
    body: LARKSPUR.body.replace("## Summary", "## Major updates\n- 2026-11-02: Kickoff held with the drivers.\n\n## Summary"),
  });

  it("1: a replace-line naming a section the page lacks cannot edit the Major updates list", () => {
    const p: Patch = { op: "replace-line", section: "Nonexistent", old: "- 2026-11-02: Kickoff held with the drivers.", new: "- x" };
    expect(narrativeGuard(LISTED.body, [p], rule).patches).toEqual([]);
    const r = checkReply(JSON.stringify({ updates: [{ key: LISTED.key, patches: [p] }], new_pages: [] }), { shortlist: [LISTED], schema, sourceText: "x" });
    const kept = r.ok ? r.plan.updates.flatMap((u) => u.patches) : [];
    expect(kept).toEqual([]);
  });

  it("2a: a rewrite the check refuses still refuses the reply (often a real correction)", () => {
    const r = checkReply(JSON.stringify({
      updates: [{ key: LARKSPUR.key, patches: [{ op: "replace-line", section: "Work together", old: LATER, new: "Orders are now digital." }] }], new_pages: [],
    }), { shortlist: [LARKSPUR], schema, sourceText: "Orders are now digital." });
    expect(r.ok).toBe(false);
  });

  it("2a: guard drops say whether they are content judgements", () => {
    const r = narrativeGuard(LARKSPUR.body, [
      { op: "new-section-after", after: "Work together", heading: "Stock link (2026-11-22)", text: "Linked." },
      { op: "replace-line", section: "Work together", old: LATER, new: "Orders are now digital." },
    ], rule);
    expect(r.dropped).toHaveLength(2);
    expect(r.judged).toEqual([r.dropped[0]]);
  });

  it("2b: a judged no change keeps its reason and is counted as narrative_dropped", async () => {
    const f = fakeStore();
    f.store.consensus.mockResolvedValue({ enabled: false, tiebreakModel: "t", writerModel: "anthropic-claude-5.5-haiku", triage: false });
    f.store.candidates.mockResolvedValue([LARKSPUR]);
    f.store.claim.mockResolvedValueOnce([item({ body: "Linked." })]);
    const reply = { updates: [{ key: LARKSPUR.key, patches: [{ op: "new-section-after", after: "Work together", heading: "Stock link (2026-11-22)", text: "Linked." }] }], new_pages: [] };
    const makeModel = vi.fn(() => ({ complete: vi.fn().mockResolvedValue({ text: JSON.stringify(reply), finish: "stop", inputTokens: 1, outputTokens: 1 }) }));
    const stats = await runTick("tick", { store: f.store, embed: vi.fn().mockResolvedValue([0.1]), makeModel, now: () => new Date("2026-11-22T12:00:00Z") });
    expect(stats).toMatchObject({ no_change: 1, narrative_dropped: 1 });
    expect(String(stats?.["last_narrative_reason"])).toMatch(/date in its heading/);
    expect(f.done[0]).toMatchObject({ outcome: "no_change" });
    expect(f.done[0]!.error).toMatch(/date in its heading/);
  });

  const PROBE_OLD = "The team chose the planner in the spring because the old tool could not show live traffic and the drivers lost an hour on each route.";

  it("3: a meaning-reversing rewrite that keeps only stopwords and the first words is refused", () => {
    const body = `# Harbor Routes\n\n## Summary\n${PROBE_OLD}\n`;
    const p: Patch = { op: "replace-line", section: "Summary", old: PROBE_OLD, new: "The team chose to stop the work and the drivers keep the old tool on each route." };
    expect(narrativeGuard(body, [p], rule).patches).toEqual([]);
  });

  it("3: a real correction that keeps the content words is accepted", () => {
    const body = `# Harbor Routes\n\n## Summary\n${PROBE_OLD}\n`;
    const p: Patch = {
      op: "replace-line", section: "Summary", old: PROBE_OLD,
      new: "The team chose the planner in the spring of 2026 because the old tool showed no live traffic, so the drivers lost two hours on each route.",
    };
    expect(narrativeGuard(body, [p], rule).patches).toEqual([p]);
  });
});

import { describe, expect, it, vi } from "vitest";
import { curateItem, type CurateDeps } from "../../src/curator/curate.js";
import { factLine } from "../../src/curator/activity.js";
import { danglingStart, withoutDanglingStart } from "../../src/curator/opening.js";
import { nearSubject, similarTitle } from "../../src/curator/decisions.js";
import { checkReply } from "../../src/curator/output.js";
import type { ModelBackend } from "../../src/curator/model.js";
import type { IndexRow } from "../../src/curator/page-index.js";
import { entitySchema } from "../../src/entities/templates.js";
import { fakeStore, item, page } from "./fixtures.js";

/** Fiction only: invented people (Pat, Ann, Lee), an invented client, example.com. */

const schema = entitySchema(["consulting"]);
const NOW = () => new Date("2026-11-24T12:00:00Z");

const PAT = page({
  key: "pat@acme.example", drawer: "people", title: "Pat Rivera",
  body: "# Pat Rivera\n\n## Summary\nPat leads operations at Acme Co.\n\n## Key Interactions\n- **2026-11-02:** Pat approved the Phase 3 plan.\n- **2026-11-10:** Pat set the review day to Friday.\n",
});
const ctx = { shortlist: [PAT], schema, sourceText: "scope" };
const bullet = (text: string) => JSON.stringify({ updates: [{ key: PAT.key, patches: [{ op: "append-bullet", section: "Key Interactions", text }] }], new_pages: [] });

describe("a dated line states the fact, not who emailed whom", () => {
  it("drops the leading '<Person> emailed <Person>' clause when the fact after it stands alone", () => {
    expect(factLine("**2026-11-23:** Ann emailed Pat (cc Lee) a scope breakdown: reports are in scope; the app is out of scope, offered at $500"))
      .toEqual({ text: "**2026-11-23:** Reports are in scope; the app is out of scope, offered at $500" });
    expect(factLine("2026-11-23 Ann sent Pat the plan. The pilot starts on 2026-12-01 at two depots.")).toEqual({ text: "2026-11-23 The pilot starts on 2026-12-01 at two depots." });
  });

  it("drops only a pure activity line between two people", () => {
    expect(factLine("2026-11-23: Ann emailed Pat the link.")).toEqual({ drop: true });
  });

  it("keeps durable facts and their subjects exactly as written", () => {
    for (const line of [
      "2026-11-20: Acme sent the signed contract.",
      "2026-11-20: Pat sent payment of $5,000 for invoice 1042.",
      "2026-11-20: Ann sent the Phase 3 proposal at $19,225.",
      "2026-11-20: Acme sent a counter-offer of $12,000 for Phase 2.",
      "2026-11-20: Acme shared that it will not renew in 2027.",
      "2026-11-20: Shared services agreement signed",
      "2026-11-20: Sent to production on 2026-11-19",
      "2026-11-20: The board shared its 2027 budget: capex is $4M",
      "2026-11-20: The Board shared its 2027 budget: capex is $4M",
      '2026-11-20: "We sent the trucks out early," Pat said.',
      "2026-11-20: Pat forwarded the county notice that the permit is revoked.",
      "2026-11-20: Acme Co. sent the signed SOW. Phase 4 starts 2027-01-05.",
      "2026-11-20: Pat replied: yes.",
      "2026-11-20: Pat told the team that the launch moves to May",
      "2026-11-20: Ann emailed Pat the signed proposal.",
      "2026-11-20: Ann emailed Pat a note: it will not renew.",
    ]) expect(factLine(line)).toBeNull();
  });

  it("repairs the line in a reply and keeps the page's list form", () => {
    const r = checkReply(bullet("**2026-11-23:** Ann emailed Pat (cc Lee) a scope breakdown: reports are in scope; the app is out of scope"), ctx);
    expect(r.ok && r.plan.updates[0]!.patches[0]).toMatchObject({ text: "**2026-11-23:** Reports are in scope; the app is out of scope" });
    expect(r.ok && r.plan.repaired?.join(" ")).toMatch(/sending clause was dropped/);
  });

  it("leaves out a line that is only the act of sending: no change, not a failure", () => {
    const r = checkReply(bullet("**2026-11-23:** Ann emailed Pat the deck."), ctx);
    expect(r).toMatchObject({ ok: true, plan: { updates: [], newPages: [], judged: true } });
  });

  it("repairs the dated list of a new page too, and keeps its facts", () => {
    const reply = JSON.stringify({
      updates: [], new_pages: [{
        drawer: "people", key: "lee@acme.example", title: "Lee Park", fields: {}, related: [],
        sections: [{ heading: "Summary", text: "Lee Park runs finance at Acme Co." }, { heading: "Timeline", text: "- 2026-11-23: Lee emailed Ann the link.\n- 2026-11-23: Lee sent the signed contract.\n- 2026-11-23: Lee approved the budget of $900." }],
      }],
    });
    const r = checkReply(reply, ctx);
    const timeline = r.ok ? r.plan.newPages[0]!.sections.find((s) => s.heading === "Timeline")?.text : "";
    expect(timeline).toBe("- 2026-11-23: Lee sent the signed contract.\n- 2026-11-23: Lee approved the budget of $900.");
  });
});

describe("a section never opens on a bare pronoun", () => {
  it("drops only 'They ...' or 'This/These + verb' openings with no number, $ or date", () => {
    expect(danglingStart("They also named a second reviewer.")).toBe("They");
    expect(danglingStart("This means reviews move to Friday.")).toBe("This");
    expect(withoutDanglingStart("They also named Lee. Acme Co reviews scope weekly.")).toBe("Acme Co reviews scope weekly.");
    for (const kept of [
      "This retainer covers three tiers.",
      "IT approved the change.",
      "- They agreed.",
      "It costs $500 a month. The client agreed in November.",
      "It costs $500 a month.",
      "This decision replaces the 2025 rule. More.",
      "She leads procurement at Acme Co. and signs every order.",
      "He joined Acme Co. in 2024 as COO. He reports to the board.",
      "Its first phase ends in March 2027.",
      "They signed on 2026-11-20. The retainer starts in December.",
    ]) {
      expect(danglingStart(kept)).toBeNull();
      expect(withoutDanglingStart(kept)).toBe(kept);
    }
  });

  it("never splits at an abbreviation, and never touches a person page", () => {
    expect(withoutDanglingStart("They met Acme Co. and Dr. Lee about the plan. Reviews are weekly.")).toBe("Reviews are weekly.");
    expect(danglingStart("They also lead the board.", { entity: true })).toBeNull();
  });

  it("drops that sentence from a new page's section, and a section with nothing else", () => {
    const reply = JSON.stringify({
      updates: [], new_pages: [{
        drawer: "decisions", key: "decision:acme-scope-reviews", title: "Acme scope reviews", fields: {}, related: [],
        sections: [
          { heading: "Decision", text: "They also named Lee as reviewer. Acme Co reviews scope changes every Friday." },
          { heading: "Why", text: "This was agreed." },
        ],
      }],
    });
    const r = checkReply(reply, ctx);
    const n = r.ok ? r.plan.newPages[0]! : null;
    expect(n?.sections).toEqual([{ heading: "Decision", text: "Acme Co reviews scope changes every Friday." }]);
    expect(r.ok && r.plan.repaired?.join(" ")).toMatch(/opened on "They"/);
  });
});

describe("a near-duplicate decision is shown to the writer, never merged by code", () => {
  const EXISTING = page({
    key: "decision:scope-management", drawer: "decisions", title: "Scope management and approval process",
    fields: { date: "2026-11-20", project: "project:acme-support" }, related: ["project:acme-support"],
    body: "# Scope management and approval process\n\n## Decision\nAcme Co approves every scope change in writing.\n",
  });
  const row = (p: typeof EXISTING): IndexRow => ({ key: p.key, drawer: p.drawer, title: p.title, aliases: [], description: null, identities: [], score: 1, matched_on: "search" });
  const proposal = (over: Record<string, unknown> = {}) => ({
    drawer: "decisions", key: "decision:scope-weekly-reviews", title: "Scope management weekly reviews", fields: { project: "project:acme-support" }, related: [],
    sections: [{ heading: "Decision", text: "Acme Co reviews open scope changes every Friday." }], ...over,
  });
  const asUpdate = { updates: [{ key: EXISTING.key, patches: [{ op: "append-paragraph", section: "Decision", text: "Open scope changes are reviewed every Friday." }] }], new_pages: [] };
  function replying(...replies: unknown[]): ModelBackend & { complete: ReturnType<typeof vi.fn> } {
    const complete = vi.fn();
    for (const r of replies) complete.mockResolvedValueOnce({ text: JSON.stringify(r), finish: "stop", inputTokens: 10, outputTokens: 10 });
    return { complete };
  }
  const deps = (store: ReturnType<typeof fakeStore>["store"], model: ModelBackend): CurateDeps => ({
    store, model, modelName: "anthropic-claude-sonnet-5.5", schema, now: NOW, writer: {},
  });
  const meeting = item({ id: "item-dec", source: "fireflies", source_id: "ff-9", title: "Acme scope call", source_created_at: "2026-11-22T15:00:00Z", body: "Pat: we review scope weekly." });

  it("finds near subjects by two or more shared title words, the anchors' own names left out", () => {
    expect(nearSubject("Scope management and approval process", "Scope management weekly reviews")).toBe(true);
    expect(nearSubject("Acme support retainer", "Acme support ticket triage", ["Acme Co"])).toBe(false);
    expect(nearSubject("Acme Co retainer", "Acme Co website", ["Acme Co"])).toBe(false);
    expect(similarTitle("Reporting add-on", "Acme reporting add-on")).toBe(true);
    expect(similarTitle("Reporting add-on", "Ticket triage")).toBe(false);
  });

  it("asks once more with the near decision on the shortlist, and files it there when the writer says it is the same", async () => {
    const f = fakeStore([EXISTING]);
    f.store.pageIndex.mockResolvedValue([row(EXISTING)]);
    const model = replying({ updates: [], new_pages: [proposal()] }, asUpdate);
    const r = await curateItem(meeting, deps(f.store, model));
    expect(model.complete).toHaveBeenCalledTimes(2);
    const second = String(model.complete.mock.calls[1]![1]);
    expect(second).toMatch(/=== PAGE key=decision:scope-management/);
    expect(second).toMatch(/an existing decision on a similar subject/);
    expect(r.routing).toMatch(/asked once more for a similar decision/);
    expect(f.saves.map((s) => [s.page["key"], s.hash])).toEqual([["decision:scope-management", EXISTING.content_hash]]);
  });

  it("keeps the new decision when the writer says it is a different one", async () => {
    const f = fakeStore([EXISTING]);
    f.store.pageIndex.mockResolvedValue([row(EXISTING)]);
    const model = replying({ updates: [], new_pages: [proposal()] }, { updates: [], new_pages: [proposal()] });
    await curateItem(meeting, deps(f.store, model));
    expect(f.saves.map((s) => s.page["key"])).toEqual(["decision:scope-weekly-reviews"]);
  });

  it("never asks for another project, or when the existing one is older than 30 days", async () => {
    const other = fakeStore([EXISTING]);
    other.store.pageIndex.mockResolvedValue([row(EXISTING)]);
    const m1 = replying({ updates: [], new_pages: [proposal({ fields: { project: "project:other" } })] });
    await curateItem(meeting, deps(other.store, m1));
    expect(m1.complete).toHaveBeenCalledTimes(1);
    expect(other.saves.map((s) => s.page["key"])).toEqual(["decision:scope-weekly-reviews"]);

    const old = page({ ...EXISTING, fields: { ...EXISTING.fields, date: "2026-09-01" } });
    const late = fakeStore([old]);
    late.store.pageIndex.mockResolvedValue([row(old)]);
    const m2 = replying({ updates: [], new_pages: [proposal()] });
    await curateItem(meeting, deps(late.store, m2));
    expect(m2.complete).toHaveBeenCalledTimes(1);
  });
});

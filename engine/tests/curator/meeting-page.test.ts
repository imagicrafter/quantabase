import { describe, expect, it } from "vitest";
import { newPage } from "../../src/curator/apply.js";
import {
  PAGE_BUDGET, firefliesMeeting, meetingSections, meetingTitle, parseMeetingBody, transcriptLine, withMeetingPage,
} from "../../src/curator/meeting-page.js";
import type { Plan, PlannedNewPage } from "../../src/curator/output.js";
import { meetingBody } from "../../src/fireflies/body.js";
import { entitySchema } from "../../src/entities/templates.js";
import { transcript } from "../fireflies/fakes.js";
import { item, page } from "./fixtures.js";

/**
 * A Fireflies meeting page is built from the item in a fixed shape, keyed by
 * the meeting id, with the transcript on it. Fiction only.
 */

const schema = entitySchema([]);

// The body a webhook item had before the detailed notes and timestamps were kept.
const OLD_BODY = [
  "Participants: pat@acme.example, ann@northwind.example",
  "",
  "Summary:\nThey agreed the retainer tiers.",
  "",
  "Notes:\n- Tiers\n- Scope",
  "",
  "Action items:\nPat sends the proposal.",
  "",
  "Transcript:\nPat: Hello.\nAnn: The budget is 40 units.",
].join("\n");

const meetingItem = (over: Parameters<typeof item>[0] = {}) =>
  item({
    source: "fireflies", source_id: "01ABC", title: "Retainer sync", body: OLD_BODY,
    metadata: { via: "webhook", meeting_id: "01ABC" }, source_created_at: "2026-12-01T15:00:00Z", ...over,
  });

const modelPage = (over: Partial<PlannedNewPage> = {}): PlannedNewPage => ({
  drawer: "meetings", key: "meeting:2026-12-01-retainer-sync", title: "Retainer sync (2026-12-01)",
  description: "Retainer tiers for Acme.", fields: { organisation: "acme.example" }, related: ["acme.example"],
  sections: [{ heading: "Summary", text: "A short model summary." }], ...over,
});

const plan = (newPages: readonly PlannedNewPage[], over: Partial<Plan> = {}): Plan => ({ updates: [], newPages, notes: "", ...over });
const none = async () => null;

describe("parseMeetingBody", () => {
  it("reads a body stored before the detailed notes were kept", () => {
    const m = parseMeetingBody(OLD_BODY);
    expect(m.participants).toEqual(["pat@acme.example", "ann@northwind.example"]);
    expect(m.summary).toBe("They agreed the retainer tiers.");
    expect(m.topics).toBe("- Tiers\n- Scope");
    expect(m.actions).toBe("Pat sends the proposal.");
    expect(m.transcript).toEqual(["Pat: Hello.", "Ann: The budget is 40 units."]);
  });

  it("reads the full body the webhook builds now", () => {
    const body = meetingBody(transcript("M1", {
      duration: 31.6,
      sentences: [{ speaker_name: "Pat", text: "Hello.", start_time: 65 }],
      summary: { short_summary: "Short.", overview: "Longer overview.", notes: "## **Budget**\nForty units.", shorthand_bullet: "- Budget", keywords: ["budget", "plan"] },
    }));
    const m = parseMeetingBody(body);
    expect(m).toMatchObject({
      summary: "Short.", overview: "Longer overview.", meetingNotes: "## **Budget**\nForty units.",
      topics: "- Budget", keywords: "budget, plan", minutes: 32, transcript: ["Pat [01:05]: Hello."],
    });
  });

  it("drops a part header and reads an empty transcript", () => {
    const m = parseMeetingBody("(Part 1 of 2 of this meeting; Fireflies meeting X.)\nParticipants: (none listed)\n\nTranscript: none yet (Fireflies has no transcript for this meeting).");
    expect(m.participants).toEqual([]);
    expect(m.transcript).toEqual([]);
  });
});

describe("meetingSections", () => {
  it("lays the page out in the old kb-engine order, with the transcript and a link", () => {
    const sections = meetingSections(parseMeetingBody(OLD_BODY), "01ABC");
    expect(sections.map((s) => s.heading)).toEqual(["Summary", "Topics", "Action Items", "Attendees", "Transcript", "Source"]);
    expect(sections.find((s) => s.heading === "Transcript")?.text).toBe("**Pat**: Hello.\n**Ann**: The budget is 40 units.");
    expect(sections.at(-1)?.text).toContain("https://app.fireflies.ai/view/01ABC");
  });

  it("nests Fireflies' note headings under Notes", () => {
    const m = { ...parseMeetingBody(OLD_BODY), meetingNotes: "## **Budget**\nForty." };
    expect(meetingSections(m, "X").find((s) => s.heading === "Notes")?.text).toBe("#### **Budget**\nForty.");
  });

  it("cuts a very long transcript to fit the page and says so", () => {
    const long = Array.from({ length: 5000 }, (_, i) => `Pat [00:${String(i % 60).padStart(2, "0")}]: ${"word ".repeat(20)}`);
    const sections = meetingSections({ ...parseMeetingBody(OLD_BODY), transcript: long }, "X");
    const total = sections.reduce((n, s) => n + s.heading.length + s.text.length + 8, 0);
    expect(total).toBeLessThanOrEqual(PAGE_BUDGET + 200);
    expect(sections.find((s) => s.heading === "Transcript")?.text).toMatch(/cut here to fit/);
  });

  it("bolds speakers and keeps other lines as they are", () => {
    expect(transcriptLine("Ann [1:02:03]: Yes.")).toBe("**Ann** [1:02:03]: Yes.");
    expect(transcriptLine("carry-on text")).toBe("carry-on text");
  });
});

describe("meetingTitle", () => {
  it("keeps Fireflies' title, but not a bare Meet code", () => {
    expect(meetingTitle(meetingItem(), "x")).toBe("Retainer sync");
    expect(meetingTitle(meetingItem({ title: "xqz-pwmt-kdr" }), "Acme retainer review")).toBe("Acme retainer review");
    expect(meetingTitle(meetingItem({ title: "xqz-pwmt-kdr" }), undefined)).toBe("Meeting on 2026-12-01");
    expect(meetingTitle(meetingItem({ title: "Retainer sync (part 1 of 2)" }), undefined)).toBe("Retainer sync");
  });
});

describe("withMeetingPage", () => {
  it("only touches Fireflies items", async () => {
    expect(firefliesMeeting(item(), schema)).toBeNull();
    const p = plan([modelPage()]);
    expect(await withMeetingPage(p, item(), schema, none)).toBe(p);
  });

  it("re-keys the model's page to the meeting id and builds the fixed sections, keeping its links", async () => {
    const out = await withMeetingPage(plan([modelPage()]), meetingItem(), schema, none);
    expect(out.newPages).toHaveLength(1);
    const n = out.newPages[0]!;
    expect(n).toMatchObject({
      key: "meeting:01abc", title: "Retainer sync", description: "Retainer tiers for Acme.", fixed: true,
      fields: { date: "2026-12-01", organisation: "acme.example" }, related: ["acme.example"],
    });
    expect(n.sections.map((s) => s.heading)).toContain("Transcript");
  });

  it("makes the page for a webhook meeting even when the model made none, with fields and links from its plan", async () => {
    const project = { key: "project:acme-retainer", patches: [], fields: {}, related: [] };
    const person = modelPage({ drawer: "people", key: "pat@acme.example", title: "Pat" });
    const out = await withMeetingPage(plan([person], { updates: [project] }), meetingItem(), schema, none);
    expect(out.newPages.map((n) => n.key)).toEqual(["meeting:01abc", "pat@acme.example"]);
    expect(out.newPages[0]).toMatchObject({
      title: "Retainer sync", description: "They agreed the retainer tiers.", fixed: true,
      fields: { date: "2026-12-01", project: "project:acme-retainer" }, related: ["project:acme-retainer"],
    });
  });

  it("makes no page the model did not propose for a partly personal or non-webhook meeting", async () => {
    const p = plan([]);
    expect(await withMeetingPage(p, meetingItem({ personal: "mixed" }), schema, none)).toBe(p);
    expect(await withMeetingPage(p, meetingItem({ metadata: { meeting_id: "01ABC" } }), schema, none)).toBe(p);
  });

  it("drops a second meeting page the model proposed for the same item", async () => {
    const person = modelPage({ drawer: "people", key: "pat@acme.example", title: "Pat" });
    const out = await withMeetingPage(plan([modelPage(), modelPage({ key: "meeting:retainer-sync" }), person]), meetingItem(), schema, none);
    expect(out.newPages.map((n) => n.key)).toEqual(["meeting:01abc", "pat@acme.example"]);
  });

  it("makes no second page when the meeting already has one", async () => {
    const existing = page({ key: "meeting:01abc", title: "Retainer sync", drawer: "meetings", body: "# x\n" });
    const out = await withMeetingPage(plan([modelPage()]), meetingItem(), schema, async (k) => (k === "meeting:01abc" ? existing : null));
    expect(out.newPages).toEqual([]);
  });

  it("makes no page from a later part of a long meeting", async () => {
    const later = meetingItem({ source_id: "01ABC#part2", metadata: { meeting_id: "01ABC", part: 2, parts: 2 } });
    expect((await withMeetingPage(plan([modelPage()]), later, schema, none)).newPages).toEqual([]);
  });

  it("leaves a wholly personal meeting as the plan has it", async () => {
    const p = plan([]);
    expect(await withMeetingPage(p, meetingItem({ personal: "whole" }), schema, none)).toBe(p);
  });
});

describe("withMeetingPage keeps the checks around it", () => {
  it("keeps the model page's review reasons", async () => {
    const out = await withMeetingPage(plan([modelPage({ review: ["needs your yes"] })]), meetingItem(), schema, none);
    expect(out.newPages[0]?.review).toEqual(["needs your yes"]);
  });

  it("points links to the model's key at the meeting key", async () => {
    const org = modelPage({ drawer: "organisations", key: "acme.example", title: "Acme", related: ["meeting:2026-12-01-retainer-sync"] });
    const update = { key: "pat@acme.example", patches: [], fields: {}, related: ["meeting:2026-12-01-retainer-sync"] };
    const out = await withMeetingPage(plan([modelPage(), org], { updates: [update] }), meetingItem(), schema, none);
    expect(out.newPages[1]?.related).toEqual(["meeting:01abc"]);
    expect(out.updates[0]?.related).toEqual(["meeting:01abc"]);
  });

  it("keeps the model's sections, with the meeting key, for a body not from the webhook", async () => {
    const plugin = meetingItem({ metadata: { meeting_id: "01ABC" }, body: "Summary: they agreed the tiers.\nPat: hello" });
    const n = (await withMeetingPage(plan([modelPage()]), plugin, schema, none)).newPages[0]!;
    expect(n.key).toBe("meeting:01abc");
    expect(n.fixed).toBeUndefined();
    expect(n.sections).toEqual(modelPage().sections);
  });

  it("keeps the model's sections for a partly personal meeting", async () => {
    const n = (await withMeetingPage(plan([modelPage()]), meetingItem({ personal: "mixed" }), schema, none)).newPages[0]!;
    expect(n.fixed).toBeUndefined();
    expect(n.sections).toEqual(modelPage().sections);
  });

  it("does not take a label inside a block for a new block", () => {
    const m = parseMeetingBody("Participants: pat@acme.example\n\nAction items:\nPat sends it.\nTranscript: goes to Ann.\nNotes:\nstill an action\n\nKeywords:\nscope\n\nTranscript:\nPat: Hi.");
    expect(m.actions).toBe("Pat sends it.\nTranscript: goes to Ann.\nNotes:\nstill an action");
    expect(m.keywords).toBe("scope");
    expect(m.transcript).toEqual(["Pat: Hi."]);
  });

  it("pushes headings below the page's own in every section, and defangs role tags", () => {
    const m = { ...parseMeetingBody(OLD_BODY), actions: "## Do this", transcript: ["## Not a section"] };
    const sections = meetingSections(m, "X");
    expect(sections.find((s) => s.heading === "Action Items")?.text).toBe("#### Do this");
    expect(sections.find((s) => s.heading === "Transcript")?.text).toBe("#### Not a section");
  });

  it("treats the stand-in title as no title", () => {
    expect(meetingTitle(meetingItem({ title: "Fireflies meeting" }), "Acme retainer review")).toBe("Acme retainer review");
  });

  it("builds a page body under the database's 200,000-character limit", async () => {
    const long = Array.from({ length: 6000 }, (_, i) => `Pat [00:${String(i % 60).padStart(2, "0")}]: ${"word ".repeat(20)}`);
    const big = meetingItem({ body: `${OLD_BODY}\n${long.join("\n")}` });
    const n = (await withMeetingPage(plan([modelPage({ update_line: "x".repeat(300) })]), big, schema, none)).newPages[0]!;
    const ref = { item: "item-1", source: "fireflies", source_id: "01ABC", version: 1 };
    const body = String(newPage(n, ["Summary"], [], ref, { by: "curator", model: "m", at: "t" })["body"]);
    expect(body.length).toBeLessThanOrEqual(200_000 - 1_000);
    expect(body).toMatch(/cut here to fit/);
  });
});

describe("newPage with fixed sections", () => {
  it("keeps the given order instead of the drawer's", () => {
    const n: PlannedNewPage = {
      ...modelPage(), fixed: true,
      sections: [{ heading: "Summary", text: "S" }, { heading: "Overview", text: "O" }, { heading: "Notes", text: "N" }],
    };
    const ref = { item: "item-1", source: "fireflies", source_id: "01ABC", version: 1 };
    const body = String(newPage(n, ["Summary", "Decisions", "Actions", "Notes"], [], ref, { by: "curator", model: "m", at: "t" })["body"]);
    expect(body.indexOf("## Overview")).toBeLessThan(body.indexOf("## Notes"));
  });
});

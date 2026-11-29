import { describe, expect, it, vi } from "vitest";
import { curateItem, type CurateDeps } from "../../src/curator/curate.js";
import { keepsContent, missingDeal, seenPages } from "../../src/curator/deals.js";
import { fileOnSameMeeting, isMeetingRecap } from "../../src/curator/meetings.js";
import { isBulkMail } from "../../src/curator/bulk.js";
import { checkReply, type PlannedNewPage } from "../../src/curator/output.js";
import { withoutDanglingStart } from "../../src/curator/opening.js";
import type { ModelBackend } from "../../src/curator/model.js";
import { entitySchema } from "../../src/entities/templates.js";
import { fakeStore, item, page } from "./fixtures.js";

/** Fiction only: an invented client (Acme Co), invented owner (Ann Owner) and people; example domains. */

const schema = entitySchema(["consulting"]);
const ACME = page({ key: "acme.example", drawer: "organisations", title: "Acme Co", body: "# Acme\n" });
const dec = (text: string, title = "Acme reporting add-on"): PlannedNewPage => ({
  drawer: "decisions", key: "decision:x", title, fields: {}, related: ["acme.example"], sections: [{ heading: "Decision", text }],
});
const ctx = (extra: ReturnType<typeof page>[] = [], ownerNames: string[] = [], fromOwner = false) => ({
  schema, pages: seenPages([ACME, ...extra], [], schema), itemKeys: ["acme.example"], ownerNames, fromOwner,
});
const ask = (text: string, c = ctx()) => missingDeal({ updates: [], newPages: [dec(text)] }, c)?.organisation.key ?? null;

describe("R2: prices on the owner's side", () => {
  it("never reads 'i.e.' or 'Phase I' as the owner speaking", () => {
    expect(ask("Acme raises the price it charges its customers to $0.50 per gallon, i.e. a 10% rise.")).toBeNull();
    expect(ask("Acme Co moves to Phase I pricing at $2 per gallon.")).toBeNull();
    expect(ask("I quoted the monthly report at $900.")).toBe("acme.example");
  });

  it("counts an offered, proposed, quoted, accepted or agreed price, and the owner's first name", () => {
    expect(ask("The reporting add-on is offered to Acme Co at $500 a month.")).toBe("acme.example");
    expect(ask("Acme Co accepted the $500/month price for monthly reporting.")).toBe("acme.example");
    expect(ask("Ann priced the reporting add-on at $500 a month.", ctx([], ["Ann Owner"]))).toBe("acme.example");
    expect(ask("Ann priced the reporting add-on at $500 a month.")).toBeNull();
  });

  it("counts 'Price: $X/month for <service>' in an email from the owner", () => {
    expect(ask("Price: $500/month for the reporting add-on.")).toBeNull();
    expect(ask("Price: $500/month for the reporting add-on.", ctx([], [], true))).toBe("acme.example");
  });

  it("knows an item from the owner by its sender, through curateItem", async () => {
    const f = fakeStore([ACME]);
    const reply = { updates: [], new_pages: [dec("Price: $500/month for the reporting add-on.")] };
    const complete = vi.fn().mockResolvedValue({ text: JSON.stringify(reply), finish: "stop", inputTokens: 1, outputTokens: 1 });
    const deps: CurateDeps = {
      store: f.store, model: { complete } as ModelBackend, modelName: "m", schema, now: () => new Date("2026-11-24T00:00:00Z"), writer: {},
      people: [{ email: "owner@example.com", name: "Ann Owner", pageName: "Ann" }],
    };
    await curateItem(item({ body: "From: owner@example.com\nTo: pat@acme.example\n\nPrice: $500/month for the reporting add-on." }), deps);
    expect(complete).toHaveBeenCalledTimes(2);
  });
});

describe("R2: a won deal covers only the work it holds", () => {
  const WON3 = page({ key: "deal:acme.example-phase-3", drawer: "deals", title: "Acme Co: Phase 3", fields: { organisation: "acme.example", stage: "won" }, body: "# d\n" });
  const WONR = page({ key: "deal:acme.example-support", drawer: "deals", title: "Acme Co: Support retainer", fields: { organisation: "acme.example", stage: "won" }, body: "# d\n" });

  it("asks for a new phase even when the text names the won one", () => {
    expect(ask("After Phase 3 was signed, Acme Co asked for a Phase 4 proposal: a care plan retainer.", ctx([WON3]))).toBe("acme.example");
    expect(ask("Phase 3 ($19,225, signed) delivers in two steps.", ctx([WON3]))).toBeNull();
  });

  it("asks for a second retainer; title words cover only a renewal or extension", () => {
    expect(ask("Acme Co agreed a second support retainer for its Ohio site.", ctx([WONR]))).toBe("acme.example");
    expect(ask("Acme Co renews its support retainer for 2027.", ctx([WONR]))).toBeNull();
  });
});

describe("R2: a renamed page is kept", () => {
  it("treats a new page with a new key but the same drawer and a similar title as kept", () => {
    const first = { updates: [], newPages: [dec("x")] };
    const deal = { drawer: "deals", key: "deal:acme.example-reporting", title: "Reporting", fields: { organisation: "acme.example" }, related: [], sections: [] } as PlannedNewPage;
    expect(keepsContent(first, { updates: [], newPages: [{ ...dec("x"), key: "decision:acme-reporting-add-on" }, deal] })).toBe(true);
    expect(keepsContent(first, { updates: [], newPages: [{ ...dec("x", "Ticket triage"), key: "decision:triage" }, deal] })).toBe(false);
  });
});

describe("R2: meeting recaps", () => {
  const SYNC = page({ key: "meeting:ff-501", drawer: "meetings", title: "Acme weekly sync", fields: { date: "2026-11-20" }, related: ["acme.example"], body: "# Acme weekly sync\n" });
  const recap = item({ source: "gmail", title: "Your meeting recap - Acme weekly sync", body: "From: fred@fireflies.ai\nTo: owner@example.com\n\nx",
    metadata: { provider: { from: ["fred@fireflies.ai"], to: ["owner@example.com"] } }, source_created_at: "2026-11-21T08:00:00Z" });
  const n = (date: string): PlannedNewPage => ({ drawer: "meetings", key: "meeting:acme-weekly-sync", title: "Acme weekly sync", fields: { date }, related: [], sections: [] });
  const rows = (ps: ReturnType<typeof page>[]) => ps.map((p) => ({ key: p.key, drawer: p.drawer, title: p.title }));

  it("files a recap with no links on the one same-title meeting of the exact date", async () => {
    const out = await fileOnSameMeeting({ updates: [], newPages: [n("2026-11-20")], notes: "" }, recap, schema, rows([SYNC]), async () => SYNC);
    expect(out.newPages[0]!.key).toBe("meeting:ff-501");
  });

  it("makes no merge without links a day away, or when two meetings share the exact date", async () => {
    const dayAway = await fileOnSameMeeting({ updates: [], newPages: [n("2026-11-21")], notes: "" }, recap, schema, rows([SYNC]), async () => SYNC);
    expect(dayAway.newPages[0]!.key).toBe("meeting:acme-weekly-sync");
    const twin = page({ ...SYNC, key: "meeting:ff-502" });
    const read = async (k: string) => [SYNC, twin].find((p) => p.key === k) ?? null;
    const tie = await fileOnSameMeeting({ updates: [], newPages: [n("2026-11-20")], notes: "" }, recap, schema, rows([SYNC, twin]), read);
    expect(tie.newPages[0]!.key).toBe("meeting:acme-weekly-sync");
  });

  it("knows recap senders of more tools, and sends a tool's newsletters to the bulk check", () => {
    for (const s of ["notes@granola.so", "no-reply@grain.com", "noreply@avoma.com", "no-reply@fellow.app", "notifications@supernormal.com", "notetaker@e.read.ai", "messenger@webex.com"]) {
      expect(isMeetingRecap(item({ source: "gmail", body: `From: ${s}\n\nx`, metadata: { provider: { from: [s] } } }))).toBe(true);
    }
    const news = item({ source: "gmail", title: "New: AI notetaker features", body: "From: news@fireflies.ai\n\nUnsubscribe",
      metadata: { provider: { from: ["news@fireflies.ai"], labels: ["CATEGORY_PROMOTIONS"] } } });
    expect(isMeetingRecap(news)).toBe(false);
    expect(isBulkMail(news)).toBe(true);
    const zoom = item({ source: "gmail", title: "Zoom Webinar: what's new", body: "From: zoom@e.zoom.us\n\nUnsubscribe", metadata: { provider: { from: ["zoom@e.zoom.us"] } } });
    expect(isMeetingRecap(zoom)).toBe(false);
    const zoomRecap = item({ source: "gmail", title: "Meeting assets for Acme weekly sync are ready!", body: "From: zoom@e.zoom.us\n\nx", metadata: { provider: { from: ["zoom@e.zoom.us"] } } });
    expect(isMeetingRecap(zoomRecap)).toBe(true);
  });
});

describe("R2: organisation pages say 'They'", () => {
  it("keeps a 'They ...' opening on an organisation page, and still drops it on a decision", () => {
    const text = "They moved their offices to Riverton in March. The lease runs three years.";
    const reply = (drawer: string, key: string) => JSON.stringify({ updates: [], new_pages: [{ drawer, key, title: "Acme Co", fields: {}, related: [], sections: [{ heading: drawer === "organisations" ? "Summary" : "Decision", text }] }] });
    const org = checkReply(reply("organisations", "acme.example"), { shortlist: [], schema, sourceText: "x" });
    expect(org.ok && org.plan.newPages[0]!.sections[0]!.text).toBe(text);
    const d = checkReply(reply("decisions", "decision:acme-offices"), { shortlist: [], schema, sourceText: "x" });
    expect(d.ok && d.plan.newPages[0]!.sections[0]!.text).toBe("The lease runs three years.");
    expect(withoutDanglingStart(text, { entity: true })).toBe(text);
  });
});

describe("R3: a renamed page is matched one-to-one", () => {
  const d = (key: string, title: string): PlannedNewPage => ({ drawer: "decisions", key, title, fields: {}, related: ["acme.example"], sections: [] });
  const deal = { drawer: "deals", key: "deal:acme.example-x", title: "Acme Co: X", fields: { organisation: "acme.example" }, related: [], sections: [] } as PlannedNewPage;

  it("counts a dropped page as lost even when a kept page has a similar title", () => {
    const first = { updates: [], newPages: [d("decision:driver-hours", "Driver hours"), d("decision:driver-training", "Driver training")] };
    expect(keepsContent(first, { updates: [], newPages: [d("decision:driver-training", "Driver training"), deal] })).toBe(false);
  });

  it("uses each second page once, and the count of new pages per drawer may not drop", () => {
    const first = { updates: [], newPages: [d("decision:a", "Driver hours policy"), d("decision:b", "Driver hours limits")] };
    expect(keepsContent(first, { updates: [], newPages: [d("decision:c", "Driver hours policy"), deal] })).toBe(false);
    expect(keepsContent(first, { updates: [], newPages: [d("decision:c", "Driver hours policy"), d("decision:e", "Driver hours limits"), deal] })).toBe(true);
  });

  it("needs a close title (three quarters of the words) for a rename", () => {
    const first = { updates: [], newPages: [d("decision:x", "Driver weekly hours review")] };
    expect(keepsContent(first, { updates: [], newPages: [d("decision:y", "Driver weekly hours review process")] })).toBe(true);
    expect(keepsContent(first, { updates: [], newPages: [d("decision:y", "Driver training review")] })).toBe(false);
  });

  it("counts a new page filed on the near page it was shown as kept", () => {
    const first = { updates: [], newPages: [d("decision:new", "Scope weekly reviews")] };
    const update = { key: "decision:scope-management", patches: [], fields: {}, related: [] };
    expect(keepsContent(first, { updates: [update], newPages: [] }, new Map([["decision:new", "decision:scope-management"]]))).toBe(true);
    expect(keepsContent(first, { updates: [update], newPages: [] })).toBe(false);
  });
});

describe("R3: Google and Microsoft marketing is not a recap", () => {
  it("sends a 'Notes:' subject from a Google or Microsoft marketing address to the bulk check", () => {
    const g = item({ source: "gmail", title: "Notes: what's new in Workspace", body: "From: workspace-noreply@google.com\n\nUnsubscribe",
      metadata: { provider: { from: ["workspace-noreply@google.com"], labels: ["CATEGORY_PROMOTIONS"] } } });
    expect(isMeetingRecap(g)).toBe(false);
    expect(isBulkMail(g)).toBe(true);
    const m = item({ source: "gmail", title: "Meeting recap: Copilot tips", body: "From: news@microsoft.com\n\nUnsubscribe", metadata: { provider: { from: ["news@microsoft.com"] } } });
    expect(isMeetingRecap(m)).toBe(false);
    expect(isBulkMail(m)).toBe(true);
    expect(isMeetingRecap(item({ source: "gmail", title: "Notes: Acme weekly sync", body: "From: gemini-notes@google.com\n\nx", metadata: { provider: { from: ["gemini-notes@google.com"] } } }))).toBe(true);
  });
});

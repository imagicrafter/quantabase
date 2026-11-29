import { describe, expect, it, vi } from "vitest";
import { curateItem, type CurateDeps } from "../../src/curator/curate.js";
import { fileOnSameMeeting, isMeetingRecap, recapTitle } from "../../src/curator/meetings.js";
import { BULK_NOTE, isBulkMail, unquoted } from "../../src/curator/bulk.js";
import type { PlannedNewPage } from "../../src/curator/output.js";
import { durabilityBlock } from "../../src/curator/prompt.js";
import type { ModelBackend } from "../../src/curator/model.js";
import type { IndexRow } from "../../src/curator/page-index.js";
import { entitySchema } from "../../src/entities/templates.js";
import { fakeStore, item, page } from "./fixtures.js";

/** Fiction only: invented meetings, vendors and people; example.com domains. */

const schema = entitySchema(["consulting"]);
const NOW = () => new Date("2026-11-24T12:00:00Z");

function replying(...replies: unknown[]): ModelBackend & { complete: ReturnType<typeof vi.fn> } {
  const complete = vi.fn();
  for (const r of replies) complete.mockResolvedValueOnce({ text: JSON.stringify(r), finish: "stop", inputTokens: 100, outputTokens: 20 });
  return { complete };
}
const deps = (writer: ModelBackend, store: ReturnType<typeof fakeStore>["store"]): CurateDeps => ({
  store, model: writer, modelName: "anthropic-claude-sonnet-5.5", schema, now: NOW, writer: {},
});
const row = (key: string, drawer: string, title: string): IndexRow => ({ key, drawer, title, aliases: [], description: null, identities: [], score: 1, matched_on: "search" });

const SYNC = page({
  key: "meeting:ff-501", drawer: "meetings", title: "Acme weekly sync", fields: { date: "2026-11-20", organisation: "acme.example" }, related: ["acme.example"],
  body: "# Acme weekly sync\n\n## Summary\nThe team reviewed the route plan.\n\n## Decisions\n- Keep the Friday review.\n",
});

const ACME_ORG = page({ key: "acme.example", drawer: "organisations", title: "Acme Co", body: "# Acme Co\n" });

const RECAP = item({
  id: "item-recap", source: "gmail", source_id: "msg-9", title: "Your meeting recap - Acme weekly sync",
  body: "From: fred@fireflies.ai\nTo: owner@example.com\n\nAcme weekly sync. Action items: Pat sends the new route plan by Friday.\n\nUnsubscribe",
  metadata: { provider: { from: ["fred@fireflies.ai"], labels: ["CATEGORY_UPDATES"] } },
  source_created_at: "2026-11-21T08:00:00Z",
});

const recapPage = {
  drawer: "meetings", key: "meeting:acme-weekly-sync", title: "Acme weekly sync", fields: { date: "2026-11-20" }, related: ["acme.example"],
  sections: [{ heading: "Actions", text: "Pat sends the new route plan by Friday." }],
};

describe("a meeting recap email updates the meeting page it recaps", () => {
  it("reads the meeting title from recap subjects of the usual tools", () => {
    expect(recapTitle("Your meeting recap - Acme weekly sync")).toBe("Acme weekly sync");
    expect(recapTitle("Fwd: Meeting recap: Acme weekly sync")).toBe("Acme weekly sync");
    expect(recapTitle('Notes: "Acme weekly sync" Nov 20, 2026')).toBe("Acme weekly sync");
    expect(recapTitle("Meeting assets for Acme weekly sync are ready!")).toBe("Acme weekly sync");
    expect(recapTitle("Re: Route plan")).toBeNull();
    expect(isMeetingRecap(RECAP)).toBe(true);
    expect(isMeetingRecap(item({ title: "Lunch?", metadata: { provider: { from: ["gemini-notes@google.com"] } } }))).toBe(true);
    expect(isMeetingRecap(item())).toBe(false);
  });

  it("counts a recap only from a known meeting tool, never from a 'Recap:' or 'Notes:' subject alone", () => {
    const promo = item({ source: "gmail", title: "Recap: our Black Friday deals", body: "From: deals@vendor.example\n\nBuy now. Unsubscribe",
      metadata: { provider: { from: ["deals@vendor.example"], labels: ["CATEGORY_PROMOTIONS"] } } });
    expect(isMeetingRecap(promo)).toBe(false);
    expect(isBulkMail(promo)).toBe(true);
    const webinar = item({ source: "gmail", title: "Notes: Summit 2026 highlights", body: "From: news@vendor.example\n\nunsubscribe",
      metadata: { provider: { from: ["news@vendor.example"], labels: ["CATEGORY_PROMOTIONS"] } } });
    expect(isBulkMail(webinar)).toBe(true);
  });

  const standup = (key: string, date: string) => page({ key, drawer: "meetings", title: "Daily standup", fields: { date, organisation: "acme.example" }, related: ["acme.example"], body: "# Daily standup\n" });
  const rowsOf = (ps: ReturnType<typeof page>[]) => ps.map((p) => ({ key: p.key, drawer: p.drawer, title: p.title }));
  const recapOn = (date: string) => item({ source: "gmail", title: "Your meeting recap - Daily standup", source_created_at: `${date}T18:00:00Z`, metadata: { provider: { from: ["fred@fireflies.ai"] } } });
  const standupPage = (date: string, related = ["acme.example"]): PlannedNewPage => ({ drawer: "meetings", key: "meeting:daily-standup", title: "Daily standup", fields: { date }, related, sections: [] });

  it("prefers the meeting on the exact date over the day before", async () => {
    const mon = standup("meeting:ff-1", "2026-11-23");
    const tue = standup("meeting:ff-2", "2026-11-24");
    const read = async (k: string) => [mon, tue].find((p) => p.key === k) ?? null;
    const out = await fileOnSameMeeting({ updates: [], newPages: [standupPage("2026-11-24")], notes: "" }, recapOn("2026-11-24"), schema, rowsOf([mon, tue]), read);
    expect(out.newPages[0]!.key).toBe("meeting:ff-2");
  });

  it("makes no merge on a tie, with no shared organisation or attendee, or for an item that is not a recap", async () => {
    const a = standup("meeting:ff-1", "2026-11-23");
    const b = standup("meeting:ff-2", "2026-11-25");
    const read = async (k: string) => [a, b].find((p) => p.key === k) ?? null;
    const tie = await fileOnSameMeeting({ updates: [], newPages: [standupPage("2026-11-24")], notes: "" }, recapOn("2026-11-24"), schema, rowsOf([a, b]), read);
    expect(tie.newPages[0]!.key).toBe("meeting:daily-standup");
    const other = await fileOnSameMeeting({ updates: [], newPages: [standupPage("2026-11-23", ["beta.example"])] , notes: "" }, recapOn("2026-11-23"), schema, rowsOf([a]), read);
    expect(other.newPages[0]!.key).toBe("meeting:daily-standup");
    const acme = page({ key: "meeting:ff-9", drawer: "meetings", title: "Weekly sync", fields: { date: "2026-11-23" }, related: ["acme.example"], body: "# Weekly sync\n" });
    const notes = item({ source: "gmail", title: "Beta Corp notes", source_created_at: "2026-11-24T10:00:00Z" });
    const m: PlannedNewPage = { drawer: "meetings", key: "meeting:beta-weekly-sync", title: "Weekly sync", fields: { date: "2026-11-24" }, related: ["acme.example"], sections: [] };
    const plain = await fileOnSameMeeting({ updates: [], newPages: [m], notes: "" }, notes, schema, rowsOf([acme]), async () => acme);
    expect(plain.newPages[0]!.key).toBe("meeting:beta-weekly-sync");
  });

  it("files the recap's new meeting page on the existing page with the same title and date", async () => {
    const f = fakeStore([SYNC, ACME_ORG]);
    f.store.pageIndex.mockResolvedValue([row(SYNC.key, "meetings", SYNC.title), row(ACME_ORG.key, "organisations", ACME_ORG.title)]);
    const r = await curateItem(RECAP, deps(replying({ updates: [], new_pages: [recapPage] }), f.store));
    expect(f.saves).toHaveLength(1);
    expect(f.saves[0]!.page["key"]).toBe("meeting:ff-501");
    expect(f.saves[0]!.hash).toBe(SYNC.content_hash);
    expect(String(f.saves[0]!.page["body"])).toMatch(/new route plan/);
    expect(r.outcome).toBe("applied");
  });

  it("makes its own page when the meeting with that title is more than a day away", async () => {
    const old = page({ ...SYNC, fields: { date: "2026-11-13" }, body: "# Acme weekly sync\n\n## Summary\nAn older sync.\n" });
    const f = fakeStore([old, ACME_ORG]);
    f.store.pageIndex.mockResolvedValue([row(old.key, "meetings", old.title), row(ACME_ORG.key, "organisations", ACME_ORG.title)]);
    await curateItem(RECAP, deps(replying({ updates: [], new_pages: [recapPage] }), f.store));
    expect(f.saves.map((s) => s.page["key"])).toEqual(["meeting:acme-weekly-sync"]);
    expect(f.saves[0]!.hash).toBeNull();
  });
});

describe("vendor marketing makes no new page", () => {
  const AD = item({
    id: "item-ad", source: "gmail", title: "More payments, less manual payment collection",
    body: "From: news@payvendor.example\n\nTurn on ACH payments in PayVendor today.\n\nUnsubscribe | Email preferences",
    metadata: { provider: { from: ["news@payvendor.example"], labels: ["CATEGORY_PROMOTIONS", "INBOX"] } },
  });
  const concept = {
    drawer: "concepts", key: "concept:ach-payments", title: "ACH payments in PayVendor", fields: {}, related: [],
    sections: [{ heading: "Summary", text: "PayVendor offers ACH payments." }],
  };

  it("knows bulk mail by its Promotions label, or an unsubscribe line from a marketing sender", () => {
    expect(isBulkMail(AD)).toBe(true);
    expect(isBulkMail({ ...AD, metadata: { provider: { from: ["news@payvendor.example"] } } })).toBe(true);
    expect(isBulkMail({ ...AD, body: "From: pat@acme.example\n\nUnsubscribe", metadata: { provider: { from: ["pat@acme.example"], labels: ["CATEGORY_UPDATES"] } } })).toBe(false);
    expect(isBulkMail({ ...AD, body: "From: pat@acme.example\n\nPlease unsubscribe me from the old list.", metadata: { provider: { from: ["pat@acme.example"] } } })).toBe(false);
    expect(isBulkMail(item())).toBe(false);
    expect(isBulkMail(RECAP)).toBe(false);
  });

  it("never counts a client's mail from info@ or billing@, or an unsubscribe line in a quoted mail", () => {
    const signed = item({ source: "gmail", title: "Signed SOW attached", body: "From: info@acme.example\n\nSigned SOW attached, Phase 4 approved at $8,000.\n\n> earlier newsletter: unsubscribe here",
      metadata: { provider: { from: ["info@acme.example"], labels: ["INBOX"] } } });
    expect(isBulkMail(signed)).toBe(false);
    const paid = item({ source: "gmail", title: "Invoice 1042 paid", body: "From: billing@acme.example\n\nPayment received. Manage your preferences or unsubscribe",
      metadata: { provider: { from: ["billing@acme.example"], labels: ["CATEGORY_UPDATES"] } } });
    expect(isBulkMail(paid)).toBe(false);
    expect(unquoted("Hi\n> quoted unsubscribe\nOn Mon, Nov 23, 2026 Pat <pat@acme.example> wrote:\nunsubscribe")).toBe("Hi");
  });

  it("lets a Promotions mail from an organisation with a page open a deal, never a concept", async () => {
    const acme = page({ key: "acme.example", drawer: "organisations", title: "Acme Co", body: "# Acme Co\n" });
    const promo = item({ source: "gmail", title: "Our renewal offer", body: "From: sales@acme.example\n\nRenew the retainer at $900 a month.",
      metadata: { provider: { from: ["sales@acme.example"], labels: ["CATEGORY_PROMOTIONS"] } } });
    const deal = { drawer: "deals", key: "deal:acme.example-renewal", title: "Acme Co: Renewal", fields: { stage: "proposal", organisation: "acme.example" }, related: ["acme.example"],
      sections: [{ heading: "Summary", text: "Acme Co offers to renew the retainer at $900 a month." }] };
    const f = fakeStore([acme]);
    await curateItem(promo, deps(replying({ updates: [], new_pages: [deal, concept] }), f.store));
    expect(f.saves.map((s) => s.page["key"])).toEqual(["deal:acme.example-renewal"]);
  });

  it("leaves out the new page and tells the writer, with no price hint", async () => {
    const f = fakeStore([]);
    const writer = replying({ updates: [], new_pages: [concept] });
    const r = await curateItem({ ...AD, body: `${AD.body}\nOnly $5 per transfer.` }, deps(writer, f.store));
    expect(f.saves).toHaveLength(0);
    expect(f.reviews).toHaveLength(0);
    expect(r.outcome).toBe("no_change");
    const prompt = String(writer.complete.mock.calls[0]![1]);
    expect(prompt).toContain(BULK_NOTE);
    expect(prompt).not.toMatch(/HINT: this item may concern a deal/);
  });

  it("still applies an update to a page the owner already has", async () => {
    const vendor = page({ key: "payvendor.example", drawer: "organisations", title: "PayVendor", body: "# PayVendor\n\n## Summary\nThe payments vendor.\n" });
    const f = fakeStore([vendor]);
    const writer = replying({ updates: [{ key: vendor.key, patches: [], fields: { role: "vendor" } }], new_pages: [concept] });
    await curateItem(AD, deps(writer, f.store));
    expect(f.saves.map((s) => s.page["key"])).toEqual(["payvendor.example"]);
  });

  it("has the base skip rule for vendor marketing", () => {
    expect(durabilityBlock(schema)).toMatch(/Vendor marketing, newsletters and product announcements, unless the owner asked about it or it changes a decision/);
  });
});

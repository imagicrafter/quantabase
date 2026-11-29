import { describe, expect, it, vi } from "vitest";
import { curateItem, type CurateDeps } from "../../src/curator/curate.js";
import { keepsContent, missingDeal, seenPages, type DealContext } from "../../src/curator/deals.js";
import { UNLINKED_DEAL_REVIEW, dealTitle, linkNewDeals } from "../../src/curator/deal-links.js";
import { preferOpen } from "../../src/curator/consensus.js";
import type { ModelBackend } from "../../src/curator/model.js";
import type { Plan, PlannedNewPage } from "../../src/curator/output.js";
import { entitySchema } from "../../src/entities/templates.js";
import { PERSONAL_SKIP } from "../../src/curator/topics.js";
import { fakeStore, item, page } from "./fixtures.js";

/** Fiction only: invented clients (Acme Co, Partner Co), invented people, example domains. */

const schema = entitySchema(["consulting"]);
const NOW = () => new Date("2026-11-24T12:00:00Z");

const ACME = page({
  key: "acme.example", drawer: "organisations", title: "Acme Co", fields: { role: "client", domains: ["acme-co.example"] },
  body: "# Acme Co\n\n## Summary\nAcme Co is a client.\n",
});
const PARTNER = page({ key: "partner.example", drawer: "organisations", title: "Partner Co", body: "# Partner Co\n" });
const PROJECT = page({ key: "project:acme-support", drawer: "projects", title: "Acme Support", body: "# Acme Support\n\n## Summary\nSupport work.\n" });
const PAGES = [ACME, PROJECT];

const MEETING = item({
  id: "item-deal", source: "fireflies", source_id: "ff-77", title: "Acme support review",
  body: "Participants: pat@acme.example, owner@example.com\n\nTranscript:\nPat: We agree to the support retainer in three monthly tiers.",
  metadata: { meeting_id: "ff-77", provider: { participants: ["pat@acme.example", "owner@example.com"] } },
});

const decision = (over: Partial<PlannedNewPage> = {}): PlannedNewPage => ({
  drawer: "decisions", key: "decision:acme-support-model", title: "Reset the support model", fields: {}, related: ["acme.example"],
  sections: [{ heading: "Decision", text: "Acme Co moves to a support retainer in three monthly tiers." }], ...over,
});
const plan = (over: Partial<Plan> = {}): Plan => ({ updates: [], newPages: [decision()], notes: "", ...over });
const ctx: DealContext = { schema, pages: seenPages(PAGES, [], schema), itemKeys: ["pat@acme.example", "acme.example"], ownerNames: ["Ann Owner", "Ann"] };

function replying(...replies: unknown[]): ModelBackend & { complete: ReturnType<typeof vi.fn> } {
  const complete = vi.fn();
  for (const r of replies) complete.mockResolvedValueOnce({ text: typeof r === "string" ? r : JSON.stringify(r), finish: "stop", inputTokens: 100, outputTokens: 20 });
  return { complete };
}
const deps = (writer: ModelBackend, store: ReturnType<typeof fakeStore>["store"]): CurateDeps => ({
  store, model: writer, modelName: "anthropic-claude-sonnet-5.5", schema, now: NOW, writer: {},
});
const DEAL_REPLY = {
  drawer: "deals", key: "deal:acme.example-support-retainer", title: "Acme Co: Support retainer", fields: { stage: "proposal", organisation: "acme.example" },
  related: ["acme.example"], sections: [{ heading: "Summary", text: "Acme Co agreed a support retainer in three monthly tiers." }],
};

describe("paid work agreed in an item needs a deal (required_with)", () => {
  it("finds a decision about a retainer for an organisation with a page and no deal", () => {
    expect(missingDeal(plan(), ctx)).toMatchObject({ drawer: { id: "deals" }, organisation: { key: "acme.example" } });
  });

  it("finds the organisation from the item's addresses when the decision links none", () => {
    expect(missingDeal(plan({ newPages: [decision({ related: [] })] }), ctx)?.organisation.key).toBe("acme.example");
  });

  it("is satisfied by a new deal or an update to a deal page, and quiet for decisions without paid work", () => {
    const deal: PlannedNewPage = { drawer: "deals", key: "deal:acme.example-support", title: "Support", fields: {}, related: [], sections: [] };
    expect(missingDeal(plan({ newPages: [decision(), deal] }), ctx)).toBeNull();
    const open = seenPages(PAGES, [{ key: "deal:acme.example-2026", drawer: "deals", title: "Acme Co: Audit", aliases: [], description: null, identities: [], score: 1, matched_on: "search" }], schema);
    const upd = { key: "deal:acme.example-2026", patches: [], fields: { stage: "proposal" }, related: [] };
    expect(missingDeal(plan({ updates: [upd] }), { ...ctx, pages: open })).toBeNull();
    const plain = decision({ sections: [{ heading: "Decision", text: "Acme Co moves its stand-up to Tuesdays." }], title: "Stand-up day" });
    expect(missingDeal(plan({ newPages: [plain] }), ctx)).toBeNull();
  });

  it("is quiet when no organisation with a page is named, when two are named and none linked, and without required_with", () => {
    expect(missingDeal(plan({ newPages: [decision({ related: [] })] }), { ...ctx, itemKeys: ["someone@other.example"] })).toBeNull();
    const two = { ...ctx, pages: seenPages([PARTNER, ACME], [], schema), itemKeys: ["acme.example", "partner.example"] };
    expect(missingDeal(plan({ newPages: [decision({ related: [] })] }), two)).toBeNull();
    expect(missingDeal(plan(), { ...ctx, schema: entitySchema([]) })).toBeNull();
  });

  it("does not ask when the organisation's won deal already covers that work", () => {
    const WON = page({ key: "deal:acme.example-phase-3", drawer: "deals", title: "Acme Co: Phase 3", fields: { organisation: "acme.example", stage: "won" }, body: "# d\n" });
    const restated = decision({ title: "Phase 3 delivery dates", sections: [{ heading: "Decision", text: "Phase 3 ($19,225, signed) delivers in two steps." }] });
    expect(missingDeal(plan({ newPages: [restated] }), { ...ctx, pages: seenPages([ACME, WON], [], schema) })).toBeNull();
    const next = decision({ title: "Phase 4 plan", sections: [{ heading: "Decision", text: "We propose Phase 4 at $8,000." }] });
    expect(missingDeal(plan({ newPages: [next] }), { ...ctx, pages: seenPages([ACME, WON], [], schema) })?.organisation.key).toBe("acme.example");
  });

  it("does not ask for a client's own prices, only for prices on the owner's side", () => {
    const own = decision({ title: "Client's own service pricing", sections: [{ heading: "Decision", text: "Acme raises the price it charges its customers to $0.50 per gallon." }] });
    expect(missingDeal(plan({ newPages: [own] }), ctx)).toBeNull();
    const ours = decision({ title: "Report pricing", sections: [{ heading: "Decision", text: "Ann quoted the monthly report at $900." }] });
    expect(missingDeal(plan({ newPages: [ours] }), ctx)?.organisation.key).toBe("acme.example");
  });

  it("keeps content: a second reply that drops a page of the first is not better", () => {
    const first = plan();
    const deal: PlannedNewPage = { ...decision(), drawer: "deals", key: "deal:acme.example-r" };
    expect(keepsContent(first, plan({ newPages: [decision(), deal] }))).toBe(true);
    expect(keepsContent(first, plan({ newPages: [deal] }))).toBe(false);
  });

  it("asks the writer once more and saves the deal the second reply makes", async () => {
    const f = fakeStore(PAGES);
    const writer = replying({ updates: [], new_pages: [decision()] }, { updates: [], new_pages: [decision(), DEAL_REPLY] });
    const r = await curateItem(MEETING, deps(writer, f.store));
    expect(writer.complete).toHaveBeenCalledTimes(2);
    expect(String(writer.complete.mock.calls[1]![1])).toMatch(/CHECK: your reply records new paid work for Acme Co \(page key acme\.example\)/);
    expect(String(writer.complete.mock.calls[1]![1])).toMatch(/keep every change you made/);
    expect(r.routing).toMatch(/asked once more for a deal/);
    expect(f.saves.map((s) => s.page["key"])).toEqual(expect.arrayContaining(["decision:acme-support-model", "deal:acme.example-support-retainer"]));
  });

  it("keeps a mixed item's PERSONAL PARTS rule on the retry prompt too (auto topics, 0089)", async () => {
    const f = fakeStore(PAGES);
    const writer = replying({ updates: [], new_pages: [decision()] }, { updates: [], new_pages: [decision(), DEAL_REPLY] });
    await curateItem({ ...MEETING, personal: "mixed" }, deps(writer, f.store));
    expect(writer.complete).toHaveBeenCalledTimes(2);
    expect(String(writer.complete.mock.calls[0]![1])).toContain(PERSONAL_SKIP);
    expect(String(writer.complete.mock.calls[1]![1])).toContain(PERSONAL_SKIP);
    const plain = replying({ updates: [], new_pages: [decision()] }, { updates: [], new_pages: [decision(), DEAL_REPLY] });
    await curateItem(MEETING, deps(plain, fakeStore(PAGES).store));
    expect(String(plain.complete.mock.calls[1]![1])).not.toContain("PERSONAL PARTS");
  });

  it("keeps the first reply when the second fails the check, still has no deal, or loses a page", async () => {
    for (const second of ["not json", { updates: [], new_pages: [decision()] }, { updates: [], new_pages: [DEAL_REPLY] }]) {
      const f = fakeStore(PAGES);
      const writer = replying({ updates: [], new_pages: [decision()] }, second);
      const r = await curateItem(MEETING, deps(writer, f.store));
      expect(writer.complete).toHaveBeenCalledTimes(2);
      expect(r.outcome).toBe("applied");
      expect(f.saves.map((s) => s.page["key"])).toEqual(["decision:acme-support-model"]);
    }
  });
});

describe("a new deal names its organisation", () => {
  const deal = (over: Partial<PlannedNewPage> = {}): PlannedNewPage => ({
    drawer: "deals", key: "deal:checklist-pdf", title: "Client Checklist PDF Attachment Appscript", fields: { stage: "proposal", value: 500, next_step: "Send the quote" },
    related: [], sections: [{ heading: "Summary", text: "A script that attaches the checklist PDF, offered at $500." }], ...over,
  });

  it("sets the organisation from the item's addresses and titles it '<Organisation>: <what>'", () => {
    const out = linkNewDeals({ updates: [], newPages: [deal()], notes: "" }, ctx).newPages[0]!;
    expect(out.fields).toMatchObject({ organisation: "acme.example", stage: "proposal", value: 500 });
    expect(out.title).toBe("Acme Co: Client Checklist PDF Attachment Appscript");
    expect(out.related).toContain("acme.example");
    expect(out.review).toBeUndefined();
  });

  it("matches a known domain of the organisation page", () => {
    const out = linkNewDeals({ updates: [], newPages: [deal()], notes: "" }, { ...ctx, itemKeys: ["lee@acme-co.example", "acme-co.example"] }).newPages[0]!;
    expect(out.fields["organisation"]).toBe("acme.example");
  });

  it("queues a deal it cannot link for the owner's yes instead of saving it unlinked", () => {
    const out = linkNewDeals({ updates: [], newPages: [deal()], notes: "" }, { ...ctx, itemKeys: [] });
    expect(out.newPages[0]!.review).toEqual([UNLINKED_DEAL_REVIEW]);
    expect(out.dropped?.join(" ")).toMatch(/names no organisation page/);
  });

  it("queues a deal when the item names two organisations and the reply links neither", () => {
    const two = { ...ctx, pages: seenPages([PARTNER, ACME], [], schema), itemKeys: ["pat@acme.example", "acme.example", "sam@partner.example", "partner.example"] };
    const out = linkNewDeals({ updates: [], newPages: [deal({ title: "Phase 4" })], notes: "" }, two).newPages[0]!;
    expect(out.review).toEqual([UNLINKED_DEAL_REVIEW]);
    expect(out.fields["organisation"]).toBeUndefined();
    const picked = linkNewDeals({ updates: [], newPages: [deal({ related: ["partner.example"] })], notes: "" }, two).newPages[0]!;
    expect(picked.fields["organisation"]).toBe("partner.example");
  });

  it("links before the open-deal check, so a new deal for an organisation with an open deal updates it", () => {
    const OPEN = page({ key: "deal:acme.example-audit", drawer: "deals", title: "Acme Co: Audit", fields: { organisation: "acme.example", stage: "proposal" }, body: "# Acme Co: Audit\n\n## Summary\nAn audit.\n" });
    const shortlist = [ACME, OPEN];
    const n = deal({ key: "deal:acme.example-retainer", title: "Support retainer", fields: { stage: "proposal" } });
    const linked = linkNewDeals({ updates: [], newPages: [n], notes: "" }, { ...ctx, pages: seenPages(shortlist, [], schema) });
    const opened = preferOpen(linked, { schema, shortlist });
    expect(opened.newPages).toHaveLength(0);
    expect(opened.updates.map((u) => u.key)).toEqual(["deal:acme.example-audit"]);
  });

  it("leaves a title that already starts with the organisation, and drops a trailing 'for <Organisation>'", () => {
    expect(dealTitle("Acme Co: Checklist PDF attachment script", "Acme Co")).toBe("Acme Co: Checklist PDF attachment script");
    expect(dealTitle("checklist script for Acme Co", "Acme Co")).toBe("Acme Co: Checklist script");
  });

  it("saves a linked deal and queues an unlinked one through curateItem", async () => {
    const reply = { updates: [], new_pages: [{ ...deal(), fields: { stage: "proposal", value: 500 } }] };
    const linked = fakeStore(PAGES);
    await curateItem(item({ body: "From: pat@acme.example\nTo: owner@example.com\n\nPlease go ahead with the checklist script at $500." }), deps(replying(reply), linked.store));
    expect(linked.saves[0]!.page).toMatchObject({ title: "Acme Co: Client Checklist PDF Attachment Appscript", fields: { organisation: "acme.example" } });

    const unlinked = fakeStore(PAGES);
    const r = await curateItem(item({ body: "From: sam@elsewhere.example\n\nGo ahead with the checklist script at $500." }), deps(replying(reply), unlinked.store));
    expect(unlinked.saves).toHaveLength(0);
    expect(unlinked.reviews[0]).toMatchObject({ kind: "new_page", reasons: expect.arrayContaining([UNLINKED_DEAL_REVIEW]) });
    expect(r.outcome).toBe("queued");
  });

  it("files a new deal on the organisation's open deal through curateItem", async () => {
    const OPEN = page({ key: "deal:acme.example-audit", drawer: "deals", title: "Acme Co: Audit", fields: { organisation: "acme.example", stage: "proposal" }, body: "# Acme Co: Audit\n\n## Summary\nAn audit.\n" });
    const f = fakeStore([ACME, OPEN]);
    const reply = { updates: [], new_pages: [{ ...deal({ key: "deal:acme.example-retainer", title: "Support retainer" }), fields: { stage: "negotiation" } }] };
    await curateItem(item({ body: "From: pat@acme.example\nTo: owner@example.com\n\nWe are ready to negotiate." }), deps(replying(reply), f.store));
    expect(f.saves.map((s) => [s.page["key"], s.hash])).toEqual([["deal:acme.example-audit", OPEN.content_hash]]);
  });
});

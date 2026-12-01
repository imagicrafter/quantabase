import { describe, expect, it, vi } from "vitest";
import { curateItem, type CurateDeps } from "../../src/curator/curate.js";
import { PARTNER_DEAL_REVIEW, namesOrg, payingClient, rekeyed, withoutPartnerPrefix } from "../../src/curator/deal-client.js";
import { renameKey } from "../../src/curator/deal-rekey.js";
import { linkNewDeals } from "../../src/curator/deal-links.js";
import { seenPages, type DealContext } from "../../src/curator/deals.js";
import type { ModelBackend } from "../../src/curator/model.js";
import type { Plan, PlannedNewPage } from "../../src/curator/output.js";
import { entitySchema } from "../../src/entities/templates.js";
import { fakeStore, item, page } from "./fixtures.js";

/** Fiction only: client "Acme Plumbing", partner "Bright Partners", vendor "Jobtool", "Cobalt Pipes", "Blue"; example domains. */

const schema = entitySchema(["consulting"]);
const NOW = () => new Date("2026-11-24T12:00:00Z");

const ACME = page({ key: "acme-plumbing.example", drawer: "organisations", title: "Acme Plumbing", fields: { role: "client" }, body: "# Acme Plumbing\n" });
const BRIGHT = page({ key: "bright-partners.example", drawer: "organisations", title: "Bright Partners", fields: { role: "partner" }, body: "# Bright Partners\n" });
const COBALT = page({ key: "cobalt-pipes.example", drawer: "organisations", title: "Cobalt Pipes", fields: { role: "prospect" }, body: "# Cobalt Pipes\n" });
const JOBTOOL = page({ key: "jobtool.example", drawer: "organisations", title: "Jobtool", fields: {}, body: "# Jobtool\n" });
const BLUE = page({ key: "blue.example", drawer: "organisations", title: "Blue", fields: { role: "client" }, body: "# Blue\n" });
const BRIGHT_NO_ROLE = { ...BRIGHT, fields: {} };

const ctxOf = (pages: readonly ReturnType<typeof page>[], keys: readonly string[]): DealContext => ({
  schema, pages: seenPages(pages, [], schema), itemKeys: keys,
});
const KEYS = ["sam@bright-partners.example", "bright-partners.example", "pat@acme-plumbing.example", "acme-plumbing.example"];
const BOTH = ctxOf([ACME, BRIGHT], KEYS);

/** The reply linked the partner first and set no organisation. */
const retainer = (over: Partial<PlannedNewPage> = {}): PlannedNewPage => ({
  drawer: "deals", key: "deal:bright-partners.example-support-retainer", title: "Support retainer",
  fields: { stage: "proposal", value: 1200 },
  related: ["bright-partners.example", "acme-plumbing.example"],
  sections: [{ heading: "Summary", text: "Acme Plumbing agreed a monthly support retainer; Bright Partners introduced the work and co-delivers it." }],
  ...over,
});
const link = (n: PlannedNewPage, ctx: DealContext = BOTH, rest: Partial<Plan> = {}) =>
  linkNewDeals({ updates: [], newPages: [n], notes: "", ...rest }, ctx);

describe("a deal's organisation is the paying client, not the partner (rc.13 fix B)", () => {
  it("asks, never moves, when a partner-linked deal has one client in related or the addresses (review S2)", () => {
    const out = link(retainer());
    const n = out.newPages[0]!;
    expect(n.review).toEqual([PARTNER_DEAL_REVIEW]);
    expect(n.key).toBe("deal:bright-partners.example-support-retainer");
    expect(out.repaired ?? []).not.toEqual(expect.arrayContaining([expect.stringMatching(/paying client/)]));
  });

  it("asks when the partner mails with the client cc'd and the reply set no organisation (review S2)", () => {
    const n = link(retainer({ related: ["bright-partners.example"] })).newPages[0]!;
    expect(n.review).toEqual([PARTNER_DEAL_REVIEW]);
  });

  it("asks, never moves, when the reply set the organisation to the partner itself", () => {
    const n = link(retainer({ fields: { organisation: "bright-partners.example" } })).newPages[0]!;
    expect(n.review).toEqual([PARTNER_DEAL_REVIEW]);
    expect(n.fields["organisation"]).toBe("bright-partners.example");
  });

  it("keeps a deal the partner pays for when the end client is only named in its text (review item 1)", () => {
    const n = link(retainer({
      title: "Bright Partners: Engine subscription", related: ["bright-partners.example"],
      sections: [{ heading: "Summary", text: "Bright pays us monthly for the Engine they resell to Acme Plumbing." }],
    }), ctxOf([ACME, BRIGHT], ["sam@bright-partners.example", "bright-partners.example"])).newPages[0]!;
    expect(n.fields["organisation"]).toBe("bright-partners.example");
    expect(n.review).toBeUndefined();
  });

  it("only a client or prospect in related or the item's addresses counts: not a vendor or an org with no role", () => {
    const ctx = ctxOf([JOBTOOL, BRIGHT], ["bright-partners.example", "jobtool.example"]);
    const n = link(retainer({ related: ["bright-partners.example", "jobtool.example"] }), ctx).newPages[0]!;
    expect(n.fields["organisation"]).toBe("bright-partners.example");
  });

  it("asks when a partner's deal has two possible clients", () => {
    const ctx = ctxOf([ACME, BRIGHT, COBALT], KEYS);
    const n = link(retainer({ related: ["bright-partners.example", "acme-plumbing.example", "cobalt-pipes.example"] }), ctx).newPages[0]!;
    expect(n.review).toEqual([PARTNER_DEAL_REVIEW]);
  });

  it("title path: a known client named in the title moves a deal from an organisation with no role", () => {
    const ctx = ctxOf([ACME, BRIGHT_NO_ROLE], KEYS);
    const n = link(retainer({ title: "Acme Plumbing support retainer", related: ["bright-partners.example"], sections: [] }), ctx).newPages[0]!;
    expect(n.fields["organisation"]).toBe("acme-plumbing.example");
  });

  it("title path never moves to a vendor or an org with no role, and has no 'for X' override (review item 2)", () => {
    const ctx = ctxOf([ACME, JOBTOOL], ["acme-plumbing.example"]);
    const a = link(retainer({ key: "deal:acme-plumbing.example-jobtool", title: "Jobtool migration", related: ["acme-plumbing.example"], sections: [] }), ctx).newPages[0]!;
    expect(a.fields["organisation"]).toBe("acme-plumbing.example");
    const b = link(retainer({ key: "deal:acme-plumbing.example-connector", title: "Acme Plumbing: Connector for Jobtool", related: ["acme-plumbing.example"], sections: [] }), ctx).newPages[0]!;
    expect(b.fields["organisation"]).toBe("acme-plumbing.example");
    expect(b.title).toBe("Acme Plumbing: Connector for Jobtool");
  });

  it("names an organisation case-sensitively on whole words, and never by a short name inside a hyphenated word (review item 3)", () => {
    expect(namesOrg("Move the blue-sky ideas", "Blue")).toBe(false);
    expect(namesOrg("Blue-Sky workshop", "Blue")).toBe(false);
    expect(namesOrg("Retainer for Blue", "Blue")).toBe(true);
    expect(namesOrg("acme plumbing retainer", "Acme Plumbing")).toBe(false);
    expect(namesOrg("Acme Plumbing retainer", "Acme Plumbing")).toBe(true);
    expect(namesOrg("The ABC review", "ABC")).toBe(false);
    const ctx = ctxOf([BLUE, BRIGHT_NO_ROLE], ["bright-partners.example"]);
    const n = link(retainer({ title: "Blue-sky support retainer", related: ["bright-partners.example"], sections: [] }), ctx).newPages[0]!;
    expect(n.fields["organisation"]).toBe("bright-partners.example");
  });

  it("rewrites [[old key]] references and related links to a rekeyed deal in the same plan (review item 9)", () => {
    const decision: PlannedNewPage = {
      drawer: "decisions", key: "decision:acme-retainer", title: "Take the retainer", fields: {}, related: ["deal:bright-partners.example-support-retainer"],
      sections: [{ heading: "Decision", text: "Agreed; see [[deal:bright-partners.example-support-retainer]]." }],
    };
    const upd = {
      key: "acme-plumbing.example", fields: {}, related: ["deal:bright-partners.example-support-retainer"],
      patches: [{ op: "append-paragraph" as const, section: "Summary", text: "Retainer: [[deal:bright-partners.example-support-retainer]]." }],
    };
    const titled = retainer({ title: "Acme Plumbing support retainer", related: ["bright-partners.example"] });
    const out = linkNewDeals({ updates: [upd], newPages: [titled, decision], notes: "" }, ctxOf([ACME, BRIGHT_NO_ROLE], KEYS));
    expect(out.newPages[0]!.key).toBe("deal:acme-plumbing.example-support-retainer");
    const NEW = "deal:acme-plumbing.example-support-retainer";
    expect(out.newPages[1]!.related).toEqual([NEW]);
    expect(out.newPages[1]!.sections[0]!.text).toBe(`Agreed; see [[${NEW}]].`);
    expect(out.updates[0]!.related).toEqual([NEW]);
    expect(out.updates[0]!.patches[0]).toMatchObject({ text: `Retainer: [[${NEW}]].` });
  });

  it("renameKey leaves replace-line 'old' text (existing page text) alone", () => {
    const plan: Plan = {
      updates: [{ key: "p", fields: {}, related: [], patches: [{ op: "replace-line", old: "x [[a]]", new: "y [[a]]" }] }], newPages: [], notes: "",
    };
    expect(renameKey(plan, "a", "b").updates[0]!.patches[0]).toEqual({ op: "replace-line", old: "x [[a]]", new: "y [[b]]" });
  });

  it("pure helpers: pick, prefix and key", () => {
    const [acme, bright] = seenPages([ACME, BRIGHT], [], schema);
    expect(payingClient(retainer(), bright!, BOTH, false)).toEqual({ kind: "review" });
    expect(payingClient(retainer(), bright!, BOTH, true)).toEqual({ kind: "review" });
    expect(payingClient(retainer(), acme!, BOTH, true)).toEqual({ kind: "keep" });
    expect(withoutPartnerPrefix("Bright Partners - Support", bright!)).toBe("Support");
    expect(rekeyed("deal:bright-partners.example-x", "deal", "bright-partners.example", "acme-plumbing.example")).toBe("deal:acme-plumbing.example-x");
    expect(rekeyed("deal:other-x", "deal", "bright-partners.example", "acme-plumbing.example")).toBe("deal:other-x");
  });

  it("saves the deal on the client end to end (title path)", async () => {
    const f = fakeStore([ACME, BRIGHT_NO_ROLE]);
    const reply = { updates: [], notes: "", new_pages: [retainer({ title: "Acme Plumbing support retainer", related: ["bright-partners.example"] })] };
    const complete = vi.fn().mockResolvedValue({ text: JSON.stringify(reply), finish: "stop", inputTokens: 10, outputTokens: 10 });
    const writer: ModelBackend = { complete };
    const meeting = item({
      id: "item-retainer", source: "fireflies", source_id: "ff-r", title: "Support retainer",
      body: "Participants: pat@acme-plumbing.example, sam@bright-partners.example, owner@example.com\n\nPat: Acme Plumbing signs the monthly support retainer at $1,200.",
      metadata: { meeting_id: "ff-r" },
    });
    const deps: CurateDeps = { store: f.store, model: writer, modelName: "anthropic-claude-sonnet-5.5", schema, now: NOW, writer: {} };
    await curateItem(meeting, deps);
    const saved = f.saves.find((s) => s.page["drawer"] === "deals");
    expect(saved?.page["fields"]).toMatchObject({ organisation: "acme-plumbing.example" });
    expect(saved?.page["key"]).toBe("deal:acme-plumbing.example-support-retainer");
  });

  it("tells the writer the deal's organisation is the paying client", async () => {
    const { writerSystem } = await import("../../src/curator/prompt.js");
    expect(writerSystem(schema)).toMatch(/organisation" is the client who pays/);
  });
});

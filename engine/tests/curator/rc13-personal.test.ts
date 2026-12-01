import { describe, expect, it, vi } from "vitest";
import { curateItem, type CurateDeps } from "../../src/curator/curate.js";
import type { ModelBackend } from "../../src/curator/model.js";
import { OWNER_ONLY_HINT, PERSONAL_WHOLE, isWholePersonal, ownerOnlyHint, withoutBusinessPages } from "../../src/curator/personal.js";
import type { ClaimedItem } from "../../src/curator/store.js";
import { durabilityBlock } from "../../src/curator/prompt.js";
import { NAME_TWIN_REVIEW, TWIN_REASON } from "../../src/curator/twins.js";
import type { Plan } from "../../src/curator/output.js";
import { entitySchema } from "../../src/entities/templates.js";
import { fakeStore, item, page } from "./fixtures.js";

/**
 * Fiction only: the owner (owner@example.com), an invented employer
 * ("Brightworks Ltd", brightworks.example), an invented client ("Acme
 * Plumbing", acme-plumbing.example) and invented people.
 */

const schema = entitySchema(["consulting"]);
const NOW = () => new Date("2026-11-24T12:00:00Z");

/** A meeting only the owner took part in: chat about the owner's own new day job. */
const CAREER_CHAT = item({
  id: "item-career", source: "fireflies", source_id: "ff-career", title: "Catch-up notes",
  body:
    "Participants: owner@example.com\n\nTranscript:\nOwner: So I started at Brightworks Ltd last week after leaving my old job. " +
    "Brightworks was founded in 2009 and was bought by a bigger group in 2024. They are hiring two more analysts this winter.",
  metadata: { meeting_id: "ff-career" },
});

/** A business meeting with the client, which mentions in passing where someone used to work. */
const CLIENT_MEETING = item({
  id: "item-client", source: "fireflies", source_id: "ff-client", title: "Acme Plumbing support review",
  body:
    "Participants: pat@acme-plumbing.example, owner@example.com\n\nTranscript:\nPat: Before Acme Plumbing I worked at Brightworks Ltd. " +
    "We agree to move the support review to every second Friday from 2026-12-04.",
  metadata: { meeting_id: "ff-client" },
});

const ACME = page({
  key: "acme-plumbing.example", drawer: "organisations", title: "Acme Plumbing", fields: { role: "client" },
  body: "# Acme Plumbing\n\n## Summary\nAcme Plumbing is a client.\n", matched_on: "key",
});

const ORG_REPLY = {
  updates: [],
  new_pages: [{
    drawer: "organisations", key: "brightworks.example", title: "Brightworks Ltd", fields: {}, related: [],
    sections: [{ heading: "Summary", text: "Brightworks Ltd was founded in 2009 and was bought by a bigger group in 2024." }],
  }],
  notes: "",
};

function replying(...replies: unknown[]): ModelBackend & { complete: ReturnType<typeof vi.fn> } {
  const complete = vi.fn();
  for (const r of replies) complete.mockResolvedValueOnce({ text: typeof r === "string" ? r : JSON.stringify(r), finish: "stop", inputTokens: 100, outputTokens: 20 });
  return { complete };
}

const deps = (writer: ModelBackend, store: ReturnType<typeof fakeStore>["store"], triage?: ModelBackend): CurateDeps => ({
  store, model: writer, modelName: "anthropic-claude-sonnet-5.5", schema, now: NOW,
  writer: triage ? { triage: { model: triage, name: "openai-gpt-oss-120b" } } : {},
});

describe("the owner's own job and life are personal (rc.13 fix A)", () => {
  it("names the owner's job, employer and job change as personal in the templates' skip rules", () => {
    const rules = durabilityBlock(schema);
    expect(rules).toMatch(/owner's own job, career and private life/);
    expect(rules).toMatch(/a move between employers/);
    expect(rules).toMatch(/mentions in passing where someone works or used to work is not this/);
  });

  it("hints that an owner-only meeting naming no page may be the owner's own life", () => {
    expect(ownerOnlyHint(CAREER_CHAT, [], [])).toBe(OWNER_ONLY_HINT);
  });

  it("gives no hint to a business meeting with the client in it, even one that names an ex-employer", () => {
    expect(ownerOnlyHint(CLIENT_MEETING, [ACME], [])).toBe("");
    expect(ownerOnlyHint(CLIENT_MEETING, [], [])).toBe("");
  });

  it("gives no hint when the item names a page outright, or is not a meeting", () => {
    expect(ownerOnlyHint(CAREER_CHAT, [ACME], [])).toBe("");
    expect(ownerOnlyHint({ ...CAREER_CHAT, source: "gmail", metadata: {} }, [], [])).toBe("");
  });

  it("tells triage and the writer about an owner-only career chat; triage stops it as personal", async () => {
    const f = fakeStore([]);
    const triage = replying({ durable: false, reason: "personal: the owner's own job or life", crm: false });
    const writer = replying(ORG_REPLY);
    const r = await curateItem(CAREER_CHAT, deps(writer, f.store, triage));
    expect(triage.complete.mock.calls[0]![1]).toContain("OWNER ONLY");
    expect(writer.complete).not.toHaveBeenCalled();
    expect(r.outcome).toBe("no_change");
    expect(f.saves).toHaveLength(0);
  });

  it("keeps a business meeting that mentions an ex-employer as business: no hint, its facts are written", async () => {
    const f = fakeStore([ACME]);
    const writer = replying({
      updates: [{ key: ACME.key, patches: [{ op: "append-paragraph", section: "Summary", text: "From 2026-12-04 the support review is every second Friday." }] }],
      new_pages: [], notes: "",
    });
    const r = await curateItem(CLIENT_MEETING, deps(writer, f.store));
    expect(writer.complete.mock.calls[0]![1]).not.toContain("OWNER ONLY");
    expect(r.outcome).toBe("applied");
    expect(f.saves.map((s) => s.page["key"])).toEqual([ACME.key]);
  });
});

describe("a personal item makes no business page (rc.13 fix A)", () => {
  const plan: Plan = {
    updates: [{ key: ACME.key, patches: [], fields: { next_step: "x" }, related: [] }],
    newPages: [
      { drawer: "organisations", key: "brightworks.example", title: "Brightworks Ltd", fields: {}, related: [], sections: [] },
      { drawer: "meetings", key: "meeting:ff-career", title: "Catch-up notes", fields: {}, related: [], sections: [] },
    ],
    notes: "",
  };
  const drawerOf = (key: string) => (key === ACME.key ? "organisations" : undefined);

  it("leaves out organisation, person and deal pages of a 'whole' personal item, and keeps the rest", () => {
    const out = withoutBusinessPages(plan, { ...CAREER_CHAT, personal: "whole" }, schema, drawerOf);
    expect(out.updates).toHaveLength(0);
    expect(out.newPages.map((n) => n.key)).toEqual(["meeting:ff-career"]);
    expect(out.dropped?.join(" ")).toMatch(/personal item makes no business page/);
  });

  it("acts only on an explicit 'whole': anything unknown is business (review item 4)", () => {
    const as = (v: unknown) => ({ ...CAREER_CHAT, personal: v } as unknown as ClaimedItem);
    expect(isWholePersonal(as(" Whole "))).toBe(true);
    for (const v of [undefined, null, "", "None", "business", "personal", "yes", 1]) {
      expect(isWholePersonal(as(v))).toBe(false);
      expect(withoutBusinessPages(plan, as(v), schema, drawerOf)).toBe(plan);
    }
  });

  it("leaves a business or mixed item's plan as it is", () => {
    expect(withoutBusinessPages(plan, CAREER_CHAT, schema, drawerOf)).toBe(plan);
    expect(withoutBusinessPages(plan, { ...CAREER_CHAT, personal: "mixed" }, schema, drawerOf)).toBe(plan);
  });

  it("tells the writer, and saves no organisation page from a 'whole' personal item", async () => {
    const f = fakeStore([]);
    const writer = replying(ORG_REPLY);
    const r = await curateItem({ ...CAREER_CHAT, personal: "whole", topics: ["personal"] }, deps(writer, f.store));
    expect(writer.complete.mock.calls[0]![1]).toContain(PERSONAL_WHOLE);
    expect(f.saves).toHaveLength(0);
    expect(r.outcome).toBe("no_change");
  });
});

describe("a private item never makes a private twin of a shared page (rc.13 fix A)", () => {
  const PRIVATE_ITEM = { ...CLIENT_MEETING, id: "item-private", metadata: { ...CLIENT_MEETING.metadata, private: true } };
  const orgReply = (key: string, title = "Acme Plumbing") => ({
    updates: [], notes: "",
    new_pages: [{
      drawer: "organisations", key, title, fields: {}, related: [],
      sections: [{ heading: "Summary", text: "Acme Plumbing moved its support review to every second Friday from 2026-12-04." }],
    }],
  });
  const NEW_ACME = orgReply("acme-plumbing.example");
  const withTwin = (twin: "key" | "name" | null) => {
    const f = fakeStore([]);
    const sharedTwin = vi.fn().mockResolvedValue(twin);
    return { f, store: Object.assign(f.store, { sharedTwin }), sharedTwin };
  };

  it("writes nothing and records why when a shared page has the same key", async () => {
    const { f, store, sharedTwin } = withTwin("key");
    const r = await curateItem(PRIVATE_ITEM, deps(replying(NEW_ACME), store));
    expect(sharedTwin).toHaveBeenCalledWith("item-private", "organisations", "acme-plumbing.example", "Acme Plumbing", true);
    expect(f.saves).toHaveLength(0);
    expect(f.reviews).toHaveLength(0);
    expect(r.outcome).toBe("no_change");
    expect(r.reason).toBe(TWIN_REASON);
    expect(f.done.at(-1)).toMatchObject({ outcome: "no_change", error: TWIN_REASON });
    expect(r.dropped?.join(" ")).toContain(TWIN_REASON);
  });

  it("asks the owner, never drops silently, when only the name matches a shared page (review item 5)", async () => {
    const { f, store } = withTwin("name");
    const r = await curateItem(PRIVATE_ITEM, deps(replying(NEW_ACME), store));
    expect(f.saves).toHaveLength(0);
    expect(f.reviews).toHaveLength(1);
    expect(JSON.stringify(f.reviews[0]!["reasons"])).toContain(NAME_TWIN_REVIEW);
    expect(r.outcome).toBe("queued");
  });

  it("asks the database to match a person or organisation by key only when it has a real address or domain", async () => {
    const strong = withTwin(null);
    await curateItem(PRIVATE_ITEM, deps(replying(NEW_ACME), strong.store));
    expect(strong.sharedTwin.mock.calls[0]![4]).toBe(true);
    const fallback = withTwin(null);
    await curateItem(PRIVATE_ITEM, deps(replying(orgReply("org:acme-plumbing")), fallback.store));
    expect(fallback.sharedTwin.mock.calls[0]![4]).toBe(false);
  });

  it("still makes a private page when no shared page has that key or name", async () => {
    const { f, store } = withTwin(null);
    const r = await curateItem(PRIVATE_ITEM, deps(replying(NEW_ACME), store));
    expect(r.outcome).toBe("applied");
    expect(f.saves.map((s) => s.page["key"])).toEqual(["acme-plumbing.example"]);
  });

  it("never asks about an item that is not private (it sees the shared pages itself)", async () => {
    const { f, store, sharedTwin } = withTwin("key");
    const r = await curateItem(CLIENT_MEETING, deps(replying(NEW_ACME), store));
    expect(sharedTwin).not.toHaveBeenCalled();
    expect(r.outcome).toBe("applied");
    expect(f.saves).toHaveLength(1);
  });

  it("0091 matches a strong key's drawer by key and identities only, and says which kind of match it found", async () => {
    const { readFileSync } = await import("node:fs");
    const sql = readFileSync(new URL("../../../supabase/migrations/0091_curator_shared_twin.sql", import.meta.url), "utf8");
    expect(sql).toMatch(/p_strong\s+boolean/);
    expect(sql).toMatch(/if p_strong and v_key <> '' then\s+return null;/);
    expect(sql).toMatch(/return 'key'/);
    expect(sql).toMatch(/return 'name'/);
    // Rerunnable, and a deleted or missing item answers null (review S1, N2).
    expect(sql).toMatch(/drop function if exists workspace\.curator_shared_twin\(uuid, text, text, text\);/);
    expect(sql).toMatch(/exception\s+when sqlstate '22023' or sqlstate '42501' then\s+return null;/);
  });
});

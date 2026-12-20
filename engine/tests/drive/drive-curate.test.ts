import { describe, expect, it, vi } from "vitest";
import { curateItem } from "../../src/curator/curate.js";
import { StoreError } from "../../src/curator/store.js";
import type { DrivePage } from "../../src/curator/drive-match.js";
import { entitySchema } from "../../src/entities/templates.js";
import { fakeStore, item, modelSaying, page } from "../curator/fixtures.js";

/** A Drive file card goes through the curator by code: no model, no page per file. Fiction only. */

const schema = entitySchema(["consulting"]);
const NOW = () => new Date("2026-12-12T12:00:00Z");
const CARD = { kind: "drive-file", file_id: "FILEID00001", name: "Northwind kickoff.docx", folders: ["Clients"], modified: "2026-12-10T09:00:00Z" };

const NW = page({ key: "northwind.example", drawer: "organisations", title: "Northwind Bakery", aliases: ["Northwind"], body: "# Northwind\n\n## Summary\nA client.\n\n## Notes\n- one\n" });
const OTHER_OWNER = page({ key: "northwind.example", drawer: "organisations", title: "Northwind Bakery", body: "# other\n" });
const dp = (p: { key: string; drawer: string; title: string; aliases?: readonly string[] }, over: Partial<DrivePage> = {}): DrivePage => ({
  id: `page-${p.key}`, key: p.key, drawer: p.drawer, title: p.title, aliases: p.aliases ?? [], organisation: null, topics: ["clients"], day: null, reachable: true, ...over,
});

function setup(pages: readonly DrivePage[] | null, rows = [NW]) {
  const f = fakeStore(rows);
  const drivePages = vi.fn().mockResolvedValue(pages);
  const store = Object.assign(f.store, { drivePages });
  const model = modelSaying({ updates: [], new_pages: [] });
  return { f, store, model, drivePages, deps: { store, model, modelName: "m", schema, now: NOW } };
}
const cardItem = (over: Record<string, unknown> = {}) =>
  item({ source: "drive", source_id: "FILEID00001", title: "Northwind kickoff.docx", body: "SECRET TEXT of the file", metadata: { card: CARD }, ...over });

describe("a Drive file card in the curator", () => {
  it("adds one Files line to the matched page, and never calls a model", async () => {
    const s = setup([dp(NW)]);
    const r = await curateItem(cardItem(), s.deps);
    expect(r.outcome).toBe("applied");
    expect(s.model.complete).not.toHaveBeenCalled();
    const body = String(s.f.saves[0]?.page["body"]);
    expect(body).toContain("## Files\n- [Northwind kickoff.docx](https://drive.google.com/open?id=FILEID00001) · Clients · modified 2026-12-10");
    expect(body.indexOf("## Files")).toBeLessThan(body.indexOf("## Notes"));
    expect(s.f.saves[0]?.page["sources"]).toEqual([{ item: "item-1", source: "drive", source_id: "FILEID00001", version: 1 }]);
    expect(s.f.saves).toHaveLength(1);
  });

  it("does not search on, or send, the body text on the card", async () => {
    const s = setup([dp(NW)]);
    await curateItem(cardItem(), s.deps);
    for (const c of s.f.store.candidates.mock.calls) expect(JSON.stringify(c)).not.toContain("SECRET");
    expect(s.f.store.pageIndex).not.toHaveBeenCalled();
  });

  it("makes no page per file", async () => {
    const s = setup([dp(NW)]);
    await curateItem(cardItem(), s.deps);
    expect(s.f.saves.every((x) => x.hash !== null)).toBe(true);
  });

  it("leaves it out with a reason when nothing matches, and writes nothing", async () => {
    const s = setup([dp({ key: "acme.example", drawer: "organisations", title: "Acme Corp" })]);
    const r = await curateItem(cardItem(), s.deps);
    expect(r).toMatchObject({ outcome: "no_change", dropped: ["no page matched this file"] });
    expect(s.f.saves).toHaveLength(0);
  });

  it("a tie writes nothing and says which shelf", async () => {
    const s = setup([dp(NW, { }), dp({ key: "nw2.example", drawer: "organisations", title: "Northwind Foods", aliases: ["Northwind"] })]);
    const r = await curateItem(cardItem(), s.deps);
    expect(r.dropped).toEqual(["more than one page matched: organisations"]);
    expect(s.f.saves).toHaveLength(0);
  });

  it("never writes on a page shared more widely than the file", async () => {
    const s = setup([dp(NW, { reachable: false })]);
    const r = await curateItem(cardItem(), s.deps);
    expect(r.dropped).toEqual(["page is shared more widely than the file"]);
    expect(s.f.saves).toHaveLength(0);
  });

  it("only reads the pages the database offered, so another owner's same-title page is never touched", async () => {
    const s = setup([], [OTHER_OWNER]);
    await curateItem(cardItem(), s.deps);
    expect(s.f.saves).toHaveLength(0);
    expect(s.f.store.candidates).not.toHaveBeenCalled();
  });

  it("a re-run (Repair) of the same card changes nothing more", async () => {
    const s = setup([dp(NW)]);
    await curateItem(cardItem(), s.deps);
    const once = String(s.f.saves[0]?.page["body"]);
    const again = setup([dp(NW)], [{ ...NW, body: once }]);
    const r = await curateItem(cardItem(), again.deps);
    expect(r.outcome).toBe("no_change");
    expect(again.f.saves).toHaveLength(0);
  });

  it("before 0105 the card is set aside with a reason, not failed and not retried", async () => {
    const s = setup(null);
    const r = await curateItem(cardItem(), s.deps);
    expect(r).toMatchObject({ outcome: "no_change", reason: "needs database update 0105" });
    expect(s.f.done).toEqual([{ itemId: "item-1", outcome: "no_change", pages: [], error: "needs database update 0105" }]);
    expect(s.f.saves).toHaveLength(0);
  });

  it("passes the addresses to the database for matching only, and never puts them on a page or in a reason", async () => {
    const s = setup([dp(NW)]);
    const r = await curateItem(cardItem({ metadata: { card: { ...CARD, owner: "alice@example.com", editors: ["bob@example.com"] } } }), s.deps);
    expect(s.drivePages.mock.calls[0]?.[1]).toEqual(["alice@example.com", "bob@example.com"]);
    expect(JSON.stringify(s.f.saves)).not.toMatch(/@example/);
    expect(JSON.stringify(r)).not.toMatch(/@example/);
  });

  it("other store errors still fail the item (so a real outage is not hidden)", async () => {
    const s = setup([dp(NW)]);
    s.drivePages.mockRejectedValue(new StoreError("curator_drive_pages", "XX000", "boom"));
    await expect(curateItem(cardItem(), s.deps)).rejects.toThrow();
  });

  it("an ordinary Drive item without a card still goes the normal way", async () => {
    const s = setup([dp(NW)]);
    await curateItem(item({ source: "drive", metadata: {} }), s.deps);
    expect(s.model.complete).toHaveBeenCalled();
    expect(s.drivePages).not.toHaveBeenCalled();
  });
});

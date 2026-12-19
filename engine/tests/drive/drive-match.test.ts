import { describe, expect, it } from "vitest";
import { driveCardSchema } from "../../src/sources/drive-card.js";
import { matchCard, NO_PAGE, SHARED_WIDER, type DrivePage } from "../../src/curator/drive-match.js";

const card = (over: Record<string, unknown> = {}) =>
  driveCardSchema.parse({ kind: "drive-file", file_id: "FILEID00001", name: "Plan.docx", folders: [], modified: "2026-12-10T09:00:00Z", ...over });

const pg = (over: Partial<DrivePage> & Pick<DrivePage, "key" | "drawer" | "title">): DrivePage => ({
  id: `id-${over.key}`, aliases: [], organisation: null, topics: ["clients"], day: null, reachable: true, ...over,
});

const NORTHWIND = pg({ key: "northwind.example", drawer: "organisations", title: "Northwind Bakery", aliases: ["Northwind"] });
const ACME = pg({ key: "acme.example", drawer: "organisations", title: "Acme Corp" });
const PILOT = pg({ key: "project:route-pilot", drawer: "projects", title: "Route Pilot" });

describe("matching a card", () => {
  it("a folder name alone matches", () => {
    const r = matchCard(card({ folders: ["Clients", "Northwind"] }), [NORTHWIND, ACME]);
    expect(r.matches.map((m) => [m.page.key, m.level])).toEqual([["northwind.example", "folder"]]);
  });

  it("a name in the file name alone matches, as whole words", () => {
    expect(matchCard(card({ name: "Northwind Q3 plan.docx" }), [NORTHWIND]).matches[0]?.level).toBe("name");
    expect(matchCard(card({ name: "Northwindish plan.docx" }), [NORTHWIND]).matches).toHaveLength(0);
  });

  it("an editor's person page that points at an organisation matches it", () => {
    const person = pg({ key: "dana@northwind.example", drawer: "people", title: "Dana Lee", organisation: "northwind.example" });
    const r = matchCard(card({ editors: ["dana@northwind.example"] }), [NORTHWIND, ACME, person]);
    expect(r.matches.map((m) => [m.page.key, m.level])).toEqual([["northwind.example", "person"]]);
  });

  it("a tie leaves it out with the shelf named", () => {
    const twin = pg({ key: "northwind2.example", drawer: "organisations", title: "Northwind Foods", aliases: ["Northwind"] });
    const r = matchCard(card({ folders: ["Northwind"] }), [NORTHWIND, twin]);
    expect(r.matches).toHaveLength(0);
    expect(r.reasons).toEqual(["more than one page matched: organisations"]);
  });

  it("the stronger level wins on a shelf", () => {
    const r = matchCard(card({ folders: ["Acme Corp"], name: "Northwind plan.docx" }), [NORTHWIND, ACME]);
    expect(r.matches.map((m) => m.page.key)).toEqual(["acme.example"]);
  });

  it("no match leaves a reason", () => {
    expect(matchCard(card(), [NORTHWIND, PILOT]).reasons).toEqual([NO_PAGE]);
  });

  it("writes on every shelf that has exactly one match", () => {
    const r = matchCard(card({ name: "Northwind Route Pilot plan.docx" }), [NORTHWIND, PILOT]);
    expect(r.matches.map((m) => m.shelf).sort()).toEqual(["organisations", "projects"]);
  });

  it("never writes on a page shared more widely than the file", () => {
    const shared = { ...NORTHWIND, reachable: false };
    const r = matchCard(card({ folders: ["Northwind"] }), [shared]);
    expect(r.matches).toHaveLength(0);
    expect(r.reasons).toEqual([SHARED_WIDER]);
  });

  it("a recap goes to the meeting of that day or the day before, and to no other", () => {
    const meeting = pg({ key: "meeting:m1", drawer: "meetings", title: "Retainer sync", day: "2026-12-09" });
    const wrongDay = pg({ key: "meeting:m2", drawer: "meetings", title: "Retainer sync", day: "2026-12-01" });
    const r = matchCard(card({ name: "Retainer sync recap.docx" }), [meeting, wrongDay]);
    expect(r.matches.map((m) => m.page.key)).toEqual(["meeting:m1"]);
    expect(matchCard(card({ name: "Retainer sync recap.docx", modified: "2026-12-12T00:00:00Z" }), [meeting]).matches).toHaveLength(0);
  });

  it("does not put the card's addresses in a reason", () => {
    const r = matchCard(card({ owner: "alice@example.com", editors: ["bob@example.com"] }), []);
    expect(JSON.stringify(r)).not.toMatch(/@example/);
  });
});

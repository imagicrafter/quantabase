import { describe, expect, it } from "vitest";
import { cardOf, driveCardSchema, modifiedDay, renderCard, safeUrl } from "../../src/sources/drive-card.js";

/** The Drive file card: what is kept, what is refused. Fiction only. */

const ID = "1AbCdEfGhIjKlMnOp";
const base = { kind: "drive-file", file_id: ID, name: "Northwind kickoff.docx", folders: ["Clients", "Northwind"], modified: "2026-12-10T09:30:00Z" };

describe("the card", () => {
  it("is accepted with no body, no description and no url", () => {
    expect(driveCardSchema.safeParse(base).success).toBe(true);
  });

  it("refuses a file id that is not a Drive id", () => {
    for (const bad of ["short", "has space 12345", "../../etc/passwd", "a".repeat(201), "ok_ok_ok_ok;drop"]) {
      expect(driveCardSchema.safeParse({ ...base, file_id: bad }).success).toBe(false);
    }
  });

  it("refuses unknown keys and long names", () => {
    expect(driveCardSchema.safeParse({ ...base, text: "file text" }).success).toBe(false);
    expect(driveCardSchema.safeParse({ ...base, name: "x".repeat(301) }).success).toBe(false);
  });
});

describe("the link", () => {
  it("keeps a plain https Drive or Docs link that holds the id", () => {
    const u = `https://docs.google.com/document/d/${ID}/edit`;
    expect(safeUrl(u, ID)).toBe(u);
  });

  it("builds its own link for a javascript: address", () => {
    expect(safeUrl(`javascript:alert(1)//${ID}`, ID)).toBe(`https://drive.google.com/open?id=${ID}`);
  });

  it("builds its own link for look-alike hosts, http, user info and a missing id", () => {
    for (const u of [
      `https://drive.google.com.evil.example/open?id=${ID}`,
      `https://evil.example/drive.google.com/${ID}`,
      `http://drive.google.com/open?id=${ID}`,
      `https://drive.google.com@evil.example/open?id=${ID}`,
      `https://user:pw@drive.google.com/open?id=${ID}`,
      "https://drive.google.com/open?id=someoneelse",
      "not an address",
    ]) {
      expect(safeUrl(u, ID)).toBe(`https://drive.google.com/open?id=${ID}`);
    }
  });
});

describe("the one-line body", () => {
  it("changes when the file is renamed, moved or edited, and never holds an address of a person", () => {
    const a = renderCard(driveCardSchema.parse({ ...base, owner: "alice@example.com", editors: ["bob@example.com"] }));
    expect(a).not.toMatch(/@/);
    const b = renderCard(driveCardSchema.parse({ ...base, name: "Northwind kickoff v2.docx" }));
    const c = renderCard(driveCardSchema.parse({ ...base, folders: ["Archive"] }));
    const d = renderCard(driveCardSchema.parse({ ...base, modified: "2026-12-11T09:30:00Z" }));
    expect(new Set([a, b, c, d]).size).toBe(4);
  });

  it("reads the card back from metadata, or null", () => {
    expect(cardOf({ card: base })?.file_id).toBe(ID);
    expect(cardOf({ card: { ...base, file_id: "x" } })).toBeNull();
    expect(cardOf({})).toBeNull();
    expect(modifiedDay("2026-12-10T09:30:00Z")).toBe("2026-12-10");
    expect(modifiedDay("2026-13-45")).toBe("");
  });
});

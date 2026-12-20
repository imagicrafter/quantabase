import { describe, expect, it } from "vitest";
import { driveCardSchema } from "../../src/sources/drive-card.js";
import { fileLine, linksTo, withFileLine } from "../../src/curator/drive-line.js";

const card = (over: Record<string, unknown> = {}) =>
  driveCardSchema.parse({
    kind: "drive-file", file_id: "FILEID00001", name: "Kickoff notes", folders: ["Northwind"], modified: "2026-12-10T09:00:00Z", ...over,
  });

const PAGE = "# Northwind\n\n## Summary\nA client.\n\n## Notes\n- one\n";

describe("the Files line", () => {
  it("is `- [name](url) · folder · modified day`", () => {
    expect(fileLine(card())).toBe("- [Kickoff notes](https://drive.google.com/open?id=FILEID00001) · Northwind · modified 2026-12-10");
  });

  it("adds a Files section before Notes", () => {
    const out = withFileLine(PAGE, card());
    expect(out.indexOf("## Files")).toBeGreaterThan(out.indexOf("## Summary"));
    expect(out.indexOf("## Files")).toBeLessThan(out.indexOf("## Notes"));
    expect(out).toContain("- one");
  });

  it("adds the section at the end when there is no Notes", () => {
    const out = withFileLine("# X\n\n## Summary\nHi\n", card());
    expect(out.trimEnd().endsWith("modified 2026-12-10")).toBe(true);
    expect(out).toContain("## Files");
  });

  it("replaces its own line when re-sent with a new name, folder and date", () => {
    const first = withFileLine(PAGE, card());
    const second = withFileLine(first, card({ name: "Kickoff notes v2", folders: ["Archive"], modified: "2026-12-12T09:00:00Z" }));
    expect(second.match(/FILEID00001/g)).toHaveLength(1);
    expect(second).toContain("[Kickoff notes v2]");
    expect(second).toContain("Archive · modified 2026-12-12");
    expect(second).not.toContain("modified 2026-12-10");
  });

  it("is steady: the same card twice changes nothing", () => {
    const once = withFileLine(PAGE, card());
    expect(withFileLine(once, card())).toBe(once);
  });

  it("gives two different files two lines", () => {
    const out = withFileLine(withFileLine(PAGE, card()), card({ file_id: "FILEID00002", name: "Budget" }));
    expect(out.match(/- \[/g)).toHaveLength(2);
    expect(out.match(/## Files/g)).toHaveLength(1);
  });

  it("finds its line by the WHOLE id: an id that begins another never matches", () => {
    const longer = fileLine(card({ file_id: "FILEID00001XYZ", name: "Other" }));
    expect(linksTo(longer, "FILEID00001")).toBe(false);
    expect(linksTo(longer, "FILEID00001XYZ")).toBe(true);
    const out = withFileLine(withFileLine(PAGE, card({ file_id: "FILEID00001XYZ", name: "Other" })), card());
    expect(out.match(/- \[/g)).toHaveLength(2);
  });

  it("does not let a name break the link", () => {
    expect(fileLine(card({ name: "a](http://evil.example) [b" }))).not.toContain("](http://evil");
  });
});

describe("a link that holds a longer id", () => {
  it("gets the canonical link, and sending the card twice leaves one line", () => {
    const c = card({ file_id: "abcdefghij", url: "https://docs.google.com/document/d/abcdefghijKLM/edit" });
    expect(fileLine(c)).toContain("(https://drive.google.com/open?id=abcdefghij)");
    const once = withFileLine(PAGE, c);
    expect(withFileLine(once, c)).toBe(once);
    expect(once.match(/- \[/g)).toHaveLength(1);
  });
});

import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { compareVersions, newerEntries } from "../../src/app/release-check.js";

const root = new URL("../../../", import.meta.url);
const changelog = readFileSync(new URL("CHANGELOG.md", root), "utf8");
const version = readFileSync(new URL("VERSION", root), "utf8").trim();

describe("CHANGELOG.md, as the Updates screen reads it", () => {
  it("has an entry for the running version, newest first, newer than the one before", () => {
    const entries = newerEntries(changelog, "1.0.0-rc.14", version);
    expect(entries[0]?.version).toBe(version);
    expect(compareVersions(version, "1.0.0-rc.14")).toBeGreaterThan(0);
    expect(entries[0]?.text.length ?? 0).toBeGreaterThan(200);
  });

  it("says how to update, and names no menu that no longer exists", () => {
    const entry = newerEntries(changelog, "1.0.0-rc.14", version)[0]?.text ?? "";
    expect(entry).toContain("**Updating:**");
    expect(changelog.split("## ")[0]).not.toContain("Staff & settings");
  });
});

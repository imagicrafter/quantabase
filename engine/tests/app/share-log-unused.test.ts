import { readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";

/**
 * Migration 0112 (topic owners and the share log) changes no behaviour: no
 * screen, tool or job calls what it adds directly. The administrators' screen
 * (S5, 0114) reads the log ONLY through app_sharing_changes, the display form
 * that never returns an own topic's slug or name; the raw app_share_log (which
 * does) must stay uncalled. This fails when an engine file mentions the raw
 * names, so a slice that starts to use them has to say so (and update this list).
 */

const NEW_NAMES = ["app_share_log", "share_log", "owner_principal_id", "_topic_owner_of", "_share_log_write"];

function sources(dir: string): string[] {
  return readdirSync(dir).flatMap((name) => {
    const path = join(dir, name);
    return statSync(path).isDirectory() ? sources(path) : /\.(ts|js)$/.test(name) ? [path] : [];
  });
}

describe("what migration 0112 adds", () => {
  it("is called by no engine source file", () => {
    const root = new URL("../../src", import.meta.url).pathname;
    const hits = sources(root).flatMap((file) => {
      const text = readFileSync(file, "utf8");
      return NEW_NAMES.filter((n) => text.includes(n)).map((n) => `${file}: ${n}`);
    });
    expect(hits).toEqual([]);
  });
});

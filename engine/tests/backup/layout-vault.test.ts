import { mkdirSync, readFileSync, readdirSync, statSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import { layoutFile, renderVault, LAYOUT_FILE, type BackupPage } from "../../src/backup/render.js";

/**
 * The backup keeps the owner's layout as one file, and a restore reads it
 * back (scripts/kbe/pages_import_backup.py). The folder scripts/kbe/tests/fixtures/backup_own_shelf is
 * the vault this code writes for one owner-made shelf; the Python restore test
 * reads the SAME folder, so a change on either side breaks the other's test.
 * Fiction only. To rewrite the folder after a deliberate change:
 * UPDATE_GOLDEN=1 npx vitest run tests/backup/layout-vault.test.ts
 */

const GOLDEN = resolve(dirname(fileURLToPath(import.meta.url)), "../../../scripts/kbe/tests/fixtures/backup_own_shelf");
const NOW = new Date("2026-12-18T03:00:00Z");

const OVERLAY = {
  shelves: [{ id: "risks", label: "Risks", icon: "flag", when: "Something that could go wrong on a job.", fields: [{ name: "impact", kind: "enum", values: ["low", "high"], label: "Impact" }], sections: ["Summary", "Mitigation"], list_views: [] }],
  edits: { projects: { add_fields: [{ name: "budget", kind: "number", label: "Budget" }] } },
};

const risk: BackupPage = {
  id: "00000000-0000-4000-8000-0000000000a1", key: "risks:vendor-delay", drawer: "risks", template: null, title: "Vendor delay",
  aliases: [], description: "The oven vendor is two weeks late.", fields: { impact: "high" }, topics: ["clients"], status: "unreviewed",
  reviewed: null, tags: [], related: [], sources: [], generated: null, verified: [], body: "# Vendor delay\n\n## Summary\nThe oven vendor is two weeks late.\n",
  created_at: "2026-12-01T10:00:00Z", updated_at: "2026-12-02T10:00:00Z", owner: "ann@example.com", links: [],
};

const render = () => renderVault({ pages: [risk], log: [], now: NOW, labels: { risks: "Risks" }, layout: { version: 3, overlay: OVERLAY, houseStyle: "Short and plain." } });

function onDisk(dir: string, base = dir): Map<string, string> {
  return new Map(readdirSync(dir).flatMap((n) => {
    const p = join(dir, n);
    return statSync(p).isDirectory() ? [...onDisk(p, base)] : [[p.slice(base.length + 1), readFileSync(p, "utf8")] as const];
  }));
}

describe("the vault and the owner's layout", () => {
  it("writes the layout as one file, and the vault matches the folder the restore test reads", () => {
    const files = render();
    expect(files.has(LAYOUT_FILE)).toBe(true);
    if (process.env["UPDATE_GOLDEN"]) {
      for (const [path, text] of files) {
        mkdirSync(dirname(join(GOLDEN, path)), { recursive: true });
        writeFileSync(join(GOLDEN, path), text);
      }
    }
    expect(Object.fromEntries(files)).toEqual(Object.fromEntries(onDisk(GOLDEN)));
  });

  it("writes no layout file before one is saved (an unchanged vault stays unchanged)", () => {
    expect(renderVault({ pages: [risk], log: [], now: NOW, labels: {} }).has(LAYOUT_FILE)).toBe(false);
    expect(renderVault({ pages: [risk], log: [], now: NOW, labels: {}, layout: { version: 0, overlay: {}, houseStyle: "" } }).has(LAYOUT_FILE)).toBe(false);
  });

  it("holds what the owner typed and nothing about people", () => {
    const text = layoutFile({ version: 3, overlay: OVERLAY, houseStyle: "Short and plain." });
    const doc = JSON.parse(text) as Record<string, unknown>;
    expect(Object.keys(doc).sort()).toEqual(["format", "house_style", "layout", "version"]);
    expect(text).not.toMatch(/@|by"|created_by|token|secret/i);
    expect(doc["layout"]).toEqual(OVERLAY);
  });
});

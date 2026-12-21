import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { appLayout } from "../../src/app/html.js";
import { guideFile } from "../../src/app/guide-routes.js";

/**
 * docs/guide.md is for a person with no training. It may only use the words the
 * screens use, and any label it names in bold must be one the app really shows.
 */

const guide = readFileSync(guideFile(), "utf8");

/** The text with fenced blocks and `code spans` taken out: names of tools and files may keep their old words there. */
const outsideCode = (md: string): string => md.replace(/^```[\s\S]*?^```/gm, "").replace(/`[^`\n]*`/g, "");

/** The labels in the menu, as the pages render it (the app menu, the Engine section, Settings and the Guide link). */
function menuLabels(): Set<string> {
  const html = appLayout("setup", "/setup/pipeline", "Pipeline", "");
  return new Set([...html.matchAll(/<span>([^<]+)<\/span>/g)].map((m) => m[1]!));
}

/** Every .ts file under engine/src: the text a screen can show lives in one of them. */
function sourceText(dir = new URL("../../src", import.meta.url).pathname): string {
  return readdirSync(dir, { withFileTypes: true })
    .map((e) => (e.isDirectory() ? sourceText(join(dir, e.name)) : e.name.endsWith(".ts") ? readFileSync(join(dir, e.name), "utf8") : ""))
    .join("\n");
}

const bold = (md: string): string[] => [...outsideCode(md).matchAll(/\*\*([^*]+?)\*\*/g)].map((m) => m[1]!.replace(/\s+/g, " ").trim());

const BANNED: readonly RegExp[] = [/\bdrawers?\b/i, /\bentit(?:y|ies)\b/i, /\bledger\b/i, /staff\s*&(?:amp;)?\s*settings/i, /find a page/i, /\b(?:bronze|silver|gold)\b/i, /\bstatus\b/i];

describe("docs/guide.md", () => {
  it("is short and has the sections in order", () => {
    expect(guide.split("\n").length).toBeLessThan(380);
    const headings = [...guide.matchAll(/^## (.+)$/gm)].map((m) => m[1]);
    expect(headings).toEqual(["What it is", "Look for a page", "Read a page", "Trust a page", "Change a page", "What needs me", "Files", "Sharing", "For the owner", "Where to go next"]);
  });

  it("uses no word a screen no longer uses, outside code spans", () => {
    const text = outsideCode(guide);
    for (const word of BANNED) expect(text, String(word)).not.toMatch(word);
  });

  it('says "curator" only inside a bold label copied from the screen', () => {
    const text = outsideCode(guide).replace(/\*\*[^*]+?\*\*/g, "");
    expect(text).not.toMatch(/curator/i);
  });

  it("names in bold only labels the app shows: menu items, or text found in the app's own code", () => {
    const menu = menuLabels();
    const code = sourceText();
    for (const label of new Set(bold(guide))) {
      const parts = label.split(" > ");
      const ok = parts.length > 1 ? parts.every((p) => menu.has(p)) : menu.has(label) || code.includes(label);
      expect(ok, `"${label}" is not a menu label or text in engine/src`).toBe(true);
    }
  });

  it("knows the menu it checks against", () => {
    const menu = menuLabels();
    for (const label of ["Home", "Reading room", "To do", "Sources", "Guide", "Pipeline", "Costs", "Settings", "Layouts", "Agents", "Backups"]) expect(menu.has(label), label).toBe(true);
  });
});

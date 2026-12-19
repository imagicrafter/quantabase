import { modifiedDay, safeUrl, type DriveCard } from "../sources/drive-card.js";

/**
 * The one line a Drive file gets on a page, in a section called Files:
 *
 *   - [file name](link) · folder name · modified YYYY-MM-DD
 *
 * The line is found again by the file id inside its link (as a whole id, so
 * one id that begins another never matches), never by a hidden marker. A
 * re-sent card replaces its own line; another file adds another line. Pure.
 */

export const FILES = "Files";
/** Where a new Files section goes: before the first of these, else at the end. */
const BEFORE: readonly string[] = ["notes", "transcript"];

const HEADING = /^(#{1,6})\s+(.*?)\s*#*\s*$/;
const idChar = "[A-Za-z0-9_-]";

/** Text safe inside a link label: one line, no brackets, parentheses or markup: a name can neither break its link nor fake another file's. */
const label = (s: string): string => s.replace(/\s+/g, " ").trim().replace(/[[\]()<>\\`]/g, "");

export function fileLine(card: DriveCard): string {
  const folder = card.folders.length > 0 ? card.folders[card.folders.length - 1] : "";
  const day = modifiedDay(card.modified);
  const parts = [`[${label(card.name)}](${safeUrl(card.url, card.file_id)})`, ...(folder ? [label(folder)] : []), ...(day ? [`modified ${day}`] : [])];
  return `- ${parts.join(" · ")}`;
}

/** Does this bullet link to the file id (the id is a whole id inside the link target)? */
export function linksTo(line: string, fileId: string): boolean {
  const re = new RegExp(`(?<!${idChar})${fileId.replace(/[-_]/g, (c) => `\\${c}`)}(?!${idChar})`);
  return [...line.matchAll(/\]\(([^)\s]+)\)/g)].some((m) => re.test(m[1] ?? ""));
}

type Span = { readonly start: number; readonly end: number };

/** The lines of the section called `name` (level 2 or any level): after its heading up to the next heading. */
function sectionSpan(lines: readonly string[], name: string): Span | null {
  const at = lines.findIndex((l) => HEADING.exec(l)?.[2]?.toLowerCase() === name.toLowerCase());
  if (at === -1) return null;
  const next = lines.findIndex((l, i) => i > at && HEADING.test(l));
  return { start: at + 1, end: next === -1 ? lines.length : next };
}

/** The page body with the file's line in its Files section: replaced in place, or added. */
export function withFileLine(body: string, card: DriveCard): string {
  const line = fileLine(card);
  const lines = body.replace(/\s+$/, "").split("\n");
  const files = sectionSpan(lines, FILES);
  if (files) {
    const own = lines.map((l, i) => (i >= files.start && i < files.end && linksTo(l, card.file_id) ? i : -1)).filter((i) => i >= 0);
    if (own.length > 0) {
      const [first, ...extra] = own as [number, ...number[]];
      const out = lines.filter((_, i) => !extra.includes(i));
      out[first] = line;
      return `${out.join("\n")}\n`;
    }
    let end = files.end;
    while (end > files.start && (lines[end - 1] ?? "").trim() === "") end -= 1;
    return `${[...lines.slice(0, end), line, ...(files.end > end ? [""] : []), ...lines.slice(files.end)].join("\n")}\n`;
  }
  const before = lines.findIndex((l) => {
    const h = HEADING.exec(l);
    return h !== null && h[1]!.length === 2 && BEFORE.includes((h[2] ?? "").toLowerCase());
  });
  const section = [`## ${FILES}`, line, ""];
  if (before === -1) return `${[...lines, ...(lines.length > 0 && lines[lines.length - 1] !== "" ? [""] : []), `## ${FILES}`, line].join("\n")}\n`;
  return `${[...lines.slice(0, before), ...section, ...lines.slice(before)].join("\n")}\n`;
}

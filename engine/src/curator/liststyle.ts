import type { Patch } from "../entities/sections.js";

/**
 * A new line in a dated list looks like the lines already there. Imported
 * pages often write their lists as "- **2026-10-01 (Weekly sync):** text";
 * a model tends to answer "2026-10-30 Weekly sync: text". When every dated
 * line of the section already shares a bold-date form, the new line's date
 * (and its label, when it has one) is rewritten to that form. Anything else
 * is left exactly as written. Pure functions; no model.
 */

const DATE = "\\d{4}-\\d{2}-\\d{2}";
const BOLD_LABEL = new RegExp(`^\\*\\*${DATE} \\([^)]+\\):\\*\\*\\s`);
const BOLD = new RegExp(`^\\*\\*${DATE}[^*]*\\*\\*`);
const DATED = new RegExp(`^(?:\\*\\*)?${DATE}`);
const HEADING = /^#{1,6}\s+(.*?)\s*#*\s*$/;
const BULLET = /^\s*[-*]\s+/;

export type ListStyle = "bold-label" | "bold";

/** The section's bullet lines (without their "- "), or [] when it has none. */
export function sectionBullets(body: string, section: string): string[] {
  const lines = body.split("\n");
  const want = section.trim().toLowerCase();
  const at = lines.findIndex((l) => (HEADING.exec(l)?.[1] ?? "").trim().toLowerCase() === want);
  if (at === -1) return [];
  const out: string[] = [];
  for (const l of lines.slice(at + 1)) {
    if (HEADING.test(l)) break;
    if (BULLET.test(l)) out.push(l.replace(BULLET, "").trim());
  }
  return out;
}

/** The form every dated line of this list shares, or null (fewer than two, or mixed). */
export function listStyle(bullets: readonly string[]): ListStyle | null {
  const dated = bullets.filter((b) => DATED.test(b));
  if (dated.length < 2) return null;
  if (dated.every((b) => BOLD_LABEL.test(b))) return "bold-label";
  if (dated.every((b) => BOLD.test(b))) return "bold";
  return null;
}

const PARSE = new RegExp(`^(?:\\*\\*)?(${DATE})(?:\\s*\\(([^)]+)\\))?(?::\\*\\*|\\*\\*:?)?\\s*[:\\-\\u2013\\u2014]?\\s*(.*)$`);
const LABEL = /^([^:]{1,80}):\s+(.+)$/;
/** A date range ("2026-10-30 to 2026-11-02", "2026-10-30-11-02"): left as written. */
const RANGE = new RegExp(`^(?:(?:to|until|through|thru|[-\\u2013\\u2014/])\\s*(?:${DATE}|\\d{1,2}(?:-\\d{2})?)|${DATE}|\\d{2}-\\d{2})\\b`, "i");

const same = (a: string, b: string): boolean => a.trim().toLowerCase() === b.trim().toLowerCase();

/**
 * One new list line in the list's own form; unchanged when it has no leading
 * date or starts with a date range. A "(label)" is written only when the
 * label is exactly a known title (the item's, a page's): a guess such as
 * "Tova said" or "$5,000 per site" stays in the text after the bold date.
 */
export function restyle(text: string, style: ListStyle, labels: readonly string[] = []): string {
  const t = text.trim().replace(BULLET, "");
  if (style === "bold-label" ? BOLD_LABEL.test(t) : BOLD.test(t)) return t;
  const m = PARSE.exec(t);
  if (!m) return text;
  const [, date, paren, rest0] = m;
  const rest = (rest0 ?? "").trim();
  if (!rest || (!paren && RANGE.test(rest))) return text;
  const named = paren ? null : LABEL.exec(rest);
  const candidate = paren?.trim() ?? named?.[1]?.trim();
  const known = style === "bold-label" && candidate !== undefined && labels.some((l) => same(l, candidate));
  if (known) return `**${date} (${candidate}):** ${paren ? rest : (named?.[2] ?? rest).trim()}`;
  return `**${date}:** ${paren ? `${paren.trim()}: ${rest}` : rest}`;
}

/** The patches with each new line in a dated list rewritten to that list's form. */
export function matchListStyle(body: string, patches: readonly Patch[], labels: readonly string[] = []): Patch[] {
  return patches.map((p) => {
    if (p.op !== "append-bullet") return p;
    const style = listStyle(sectionBullets(body, p.section));
    if (!style) return p;
    const text = restyle(p.text, style, labels);
    return text === p.text ? p : { ...p, text };
  });
}

/** Up to `n` of the section's last dated lines, shown to the writer as the form to copy. */
export function listExamples(body: string, section: string, n = 2): string[] {
  return sectionBullets(body, section).filter((b) => DATED.test(b)).slice(-n);
}

import type { Patch } from "../entities/sections.js";
import { LEGACY_UPDATES_HEADING } from "../entities/templates.js";
import { isLog, type EventsRule } from "./repair.js";

/**
 * Pages read as narratives, like an encyclopedia article: prose in
 * sections, not a changelog. The writer is told so (prompt.ts RULES 2a);
 * this is the cheap check after it, with no model. A patch is left out
 * alone, with the reason, when it:
 *   - adds a section whose heading carries a date ("Routes (2026-11-22)")
 *   - adds a section, or appends to a prose section, as dated entries
 *     (most lines start "YYYY-MM-DD"), when it is not the page's own
 *     dated list (Timeline, Key Interactions)
 *   - rewrites an existing line instead of editing it: it keeps less than
 *     LINE_KEEP_SHARE of the old line's words, in order, unless it is a
 *     correction that keeps the line's subject (its first SUBJECT_WORDS
 *     words and content words, and at least SUBJECT_KEEP_SHARE of its
 *     content words, stopwords left out)
 *   - blanks a prose line of more than BLANK_MAX_WORDS words
 *   - edits or adds to the Engine's updates list (the current heading or
 *     the legacy "Major updates")
 *   - takes the reply's rewrites past REWRITE_BUDGET of the page's words
 *     (at least BUDGET_FLOOR_WORDS)
 * Pure functions.
 */

/** A replace-line must keep at least this share of the old line's words, in order. */
export const LINE_KEEP_SHARE = 0.6;
/** Lines this short (in words) may be replaced whole: a status, a role, a field-like line. */
export const SHORT_LINE_WORDS = 10;
/** A correction that keeps the line's first words (its subject) may keep this little of the line. */
export const SUBJECT_WORDS = 3;
export const SUBJECT_KEEP_SHARE = 0.3;
/** A prose line longer than this may not be blanked (replace-line with new ""). */
export const BLANK_MAX_WORDS = 5;
/** The most of the page's words all replace-lines of one reply may drop together, and the floor for small pages. */
export const REWRITE_BUDGET = 0.2;
export const BUDGET_FLOOR_WORDS = 25;
/** A block is "dated entries" when more than this share of its lines start with a date. */
export const DATED_LINES_SHARE = 0.5;

const HEADING = /^(#{1,6})\s+(.*?)\s*#*\s*$/;
const DATED_LINE = /^\s*(?:[-*]\s+)?(?:\*\*)?\d{4}-\d{2}-\d{2}\b/;
const MONTHS = "jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|june?|july?|aug(?:ust)?|sept?(?:ember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?";
// A real date: ISO year-month(-day) with a valid month and day, m/d with a
// year (never "24/7", "10/11" or "3/4"), or a month name with a year.
const DATE_IN_HEADING = [
  /\b(?:19|20)\d{2}-(?:0[1-9]|1[0-2])(?:-(?:0[1-9]|[12]\d|3[01]))?\b/,
  /\b(?:0?[1-9]|1[0-2])\/(?:0?[1-9]|[12]\d|3[01])\/(?:\d{4}|\d{2})\b/,
  new RegExp(`\\b(?:${MONTHS})\\.?\\s+(?:\\d{1,2},?\\s+)?\\d{4}\\b`, "i"),
  new RegExp(`\\b\\d{1,2}\\s+(?:${MONTHS})\\.?\\s+\\d{4}\\b`, "i"),
];

const norm = (s: string): string => s.trim().toLowerCase();
const words = (s: string): string[] => s.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? [];
const nonEmpty = (text: string): string[] => text.split("\n").map((l) => l.trim()).filter((l) => l !== "");

export function hasDateInHeading(heading: string): boolean {
  return DATE_IN_HEADING.some((re) => re.test(heading));
}

/** Most lines of the text start with a date: a log, not prose. */
export function isDatedEntries(text: string): boolean {
  const lines = nonEmpty(text);
  return lines.length > 0 && lines.filter((l) => DATED_LINE.test(l)).length / lines.length > DATED_LINES_SHARE;
}

/** The lines of a section (any heading level below the title), or null when the page lacks it. */
function sectionLines(body: string, name: string): string[] | null {
  const lines = body.split("\n");
  const at = lines.findIndex((l) => {
    const m = HEADING.exec(l);
    return m !== null && (m[1] ?? "").length >= 2 && norm(m[2] ?? "") === norm(name);
  });
  if (at === -1) return null;
  const level = (HEADING.exec(lines[at]!)?.[1] ?? "").length;
  const end = lines.findIndex((l, i) => i > at && (HEADING.exec(l)?.[1] ?? "#######").length <= level);
  return lines.slice(at + 1, end === -1 ? lines.length : end);
}

/**
 * The heading the line `old` sits under, or null. Searched in `section` when
 * the page has it; else on the whole page, as repair.ts replaces it then.
 */
function headingOf(body: string, old: string, named?: string): string | null {
  const lines = body.split("\n");
  const section = named !== undefined && sectionLines(body, named) !== null ? named : undefined;
  const target = old.trimEnd();
  let current: string | null = null;
  let inSection = section === undefined;
  for (const l of lines) {
    const m = HEADING.exec(l);
    if (m && (m[1] ?? "").length >= 2) {
      current = (m[2] ?? "").trim();
      if (section !== undefined) inSection = norm(current) === norm(section);
    } else if (inSection && l.trimEnd() === target) return current;
  }
  return null;
}

const isProseLine = (line: string): boolean => !/^\s*([-*+]|\d+[.)]|\||#)/.test(line);

/** A section written as prose: most of its lines are paragraphs, not list items or table rows. */
function isProse(lines: readonly string[]): boolean {
  const text = lines.map((l) => l.trim()).filter((l) => l !== "" && !HEADING.test(l));
  if (text.length === 0) return false;
  const listy = text.filter((l) => /^([-*+]|\d+[.)]|\|)\s?/.test(l)).length;
  return listy / text.length < 0.5;
}

/** Length of the longest common subsequence of two word lists. */
function lcs(a: readonly string[], b: readonly string[]): number {
  let prev = new Array<number>(b.length + 1).fill(0);
  for (const x of a) {
    const row = new Array<number>(b.length + 1).fill(0);
    for (let j = 0; j < b.length; j += 1) row[j + 1] = x === b[j] ? prev[j]! + 1 : Math.max(prev[j + 1]!, row[j]!);
    prev = row;
  }
  return prev[b.length]!;
}

/** Old-line words a replace-line drops, and the share it keeps. */
export function lineChange(oldLine: string, newLine: string): { readonly dropped: number; readonly kept: number } {
  const before = words(oldLine);
  if (before.length === 0) return { dropped: 0, kept: 1 };
  const same = lcs(before, words(newLine));
  return { dropped: before.length - same, kept: same / before.length };
}

/** Small English words that carry no content: left out when a correction is measured. */
const STOPWORDS = new Set(
  ("a an the and or but nor so of to in on at by for with from as into onto over under about after before " +
    "is are was were be been being am it its this that these those there here then than " +
    "he she we they you i me us him her them his their our your my " +
    "do does did has have had will would should could can may might must shall " +
    "not no also just only very too each per which who whom what when where why how all any some").split(" "),
);
const contentWords = (s: string): string[] => words(s).filter((w) => !STOPWORDS.has(w));
const sameStart = (a: readonly string[], b: readonly string[]): boolean =>
  a.length >= SUBJECT_WORDS && a.slice(0, SUBJECT_WORDS).every((w, i) => w === b[i]);

/**
 * A correction of the whole line that keeps what it is about: the same first
 * SUBJECT_WORDS words and the same first SUBJECT_WORDS content words, and at
 * least SUBJECT_KEEP_SHARE of the old line's content words, in order
 * (stopwords never count, so "the ... and the ... on each" cannot carry it).
 */
function keepsSubject(oldLine: string, newLine: string): boolean {
  const before = contentWords(oldLine);
  const after = contentWords(newLine);
  return sameStart(words(oldLine), words(newLine)) && sameStart(before, after) && lcs(before, after) / before.length >= SUBJECT_KEEP_SHARE;
}

export type Guarded = {
  readonly patches: readonly Patch[];
  /** One line per patch left out, with why. */
  readonly dropped: readonly string[];
  /**
   * The dropped lines that are content judgements (a dated heading, dated
   * entries, the Engine's own list): a reply with nothing else left is "no
   * change". Rewrites, blanks and the budget are not: they are often real
   * corrections, and the reply is refused as before.
   */
  readonly judged: readonly string[];
};

type Problem = { readonly why: string; readonly judged: boolean };
const judgement = (why: string): Problem => ({ why, judged: true });
const refusal = (why: string): Problem => ({ why, judged: false });

/** Why this patch is not narrative, or null. `budget` is the words rewrites may still drop. */
function problem(body: string, p: Patch, rule: EventsRule | undefined, budget: number): Problem | null {
  const owned = [rule?.updatesHeading, LEGACY_UPDATES_HEADING].filter((h): h is string => Boolean(h)).map(norm);
  const isOwned = (name: string | null | undefined): boolean => name !== null && name !== undefined && owned.includes(norm(name));
  switch (p.op) {
    case "new-section-after": {
      if (hasDateInHeading(p.heading)) return judgement(`new section "${p.heading}": a date in its heading; write the fact into the page's prose instead`);
      if (!isLog(p.heading, rule) && isDatedEntries(p.text ?? "")) return judgement(`new section "${p.heading}": dated entries, not prose`);
      return null;
    }
    case "append-bullet":
    case "append-paragraph": {
      if (isOwned(p.section)) return judgement(`${p.op} in "${p.section}": that list is written by the Engine`);
      const lines = sectionLines(body, p.section);
      if (!lines || isLog(p.section, rule) || !isProse(lines)) return null;
      return isDatedEntries(p.text) ? judgement(`${p.op} in "${p.section}": dated entries in a prose section; weave the fact into its sentences`) : null;
    }
    case "replace-line": {
      const where = isOwned(p.section) ? p.section! : headingOf(body, p.old, p.section);
      if (isOwned(where)) return judgement(`replace-line in "${where}": that list is written by the Engine`);
      if (words(p.new).length === 0 && isProseLine(p.old) && words(p.old).length > BLANK_MAX_WORDS) {
        return refusal(`replace-line${p.section ? ` in "${p.section}"` : ""}: deletes a prose line; edit it instead`);
      }
      const change = lineChange(p.old, p.new);
      if (words(p.old).length > SHORT_LINE_WORDS && change.kept < LINE_KEEP_SHARE && !keepsSubject(p.old, p.new)) {
        return refusal(`replace-line${p.section ? ` in "${p.section}"` : ""}: rewrites the line (keeps ${Math.round(change.kept * 100)}% of it); edit only what the fact changes`);
      }
      return change.dropped > budget ? refusal(`replace-line${p.section ? ` in "${p.section}"` : ""}: rewrites too much of the page in one item`) : null;
    }
  }
}

/** The patches that keep the page a narrative, and why each other one was left out. */
export function narrativeGuard(body: string, patches: readonly Patch[], rule?: EventsRule): Guarded {
  const start = Math.max(BUDGET_FLOOR_WORDS, Math.floor(words(body).length * REWRITE_BUDGET));
  const out = patches.reduce<Guarded & { readonly budget: number }>(
    (acc, p) => {
      const bad = problem(body, p, rule, acc.budget);
      if (bad) return { ...acc, dropped: [...acc.dropped, bad.why], judged: bad.judged ? [...acc.judged, bad.why] : acc.judged };
      const spent = p.op === "replace-line" ? lineChange(p.old, p.new).dropped : 0;
      return { ...acc, patches: [...acc.patches, p], budget: acc.budget - spent };
    },
    { patches: [], dropped: [], judged: [], budget: start },
  );
  return { patches: out.patches, dropped: out.dropped, judged: out.judged };
}

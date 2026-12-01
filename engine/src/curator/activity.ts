import type { Patch } from "../entities/sections.js";
import { isLog, type EventsRule } from "./repair.js";

/**
 * A dated list line states the fact, not the act of sending it. When unsure
 * the line is kept exactly as written: this check never deletes or rewrites
 * good content.
 *
 *   strip  "<Person> emailed|forwarded|cc'd|sent|shared <Person> ...: <fact>"
 *          (or "<Person> sent the <thing> to <Person> ...: <fact>")
 *          loses the leading sending clause when what follows (after a
 *          colon, a dash, "that" or the first sentence) stands alone with
 *          its own subject (not a pronoun, at least three words)
 *   drop   only a pure activity line: the sending clause between two people
 *          and nothing else ("Ann emailed Pat the link."), with no number,
 *          $, date or deal word (signed, paid, proposal, contract, offer,
 *          invoice, payment) anywhere in it
 *   keep   everything else, unchanged: "Acme sent the signed contract",
 *          "Acme shared that it will not renew", "Pat replied: yes"
 * Pure functions; no model.
 */

const PREFIX = /^((?:\*\*)?\d{4}-\d{2}-\d{2}(?:\s*\([^)]*\))?(?::\*\*|\*\*:?|:)?\s*(?:[-\u2013\u2014:]\s*)?)(.*)$/s;
const SEND = "(?:e-?mailed|forwarded|cc'?d|cc'ed|sent|shared|messaged)";
const NAME = "[A-Z][\\p{L}'-]*(?:\\s+[A-Z][\\p{L}'-]*){0,2}";
const CC = "(?:\\s*\\((?:and\\s+)?cc'?d?\\s+[^)]*\\))?";
/** "<Person> <verb> <Person>", optionally "(cc <Person>)": the clause that may go. */
const LEAD = new RegExp(`^${NAME}\\s+(?:(?:also|then|again)\\s+)?${SEND}\\s+(?:to\\s+)?${NAME}${CC}(?=[\\s,.:;]|$)`, "u");
/**
 * "<Person> sent the <thing> to <Person>" (rc.13): the same clause with its
 * object first, a thing of one to three words after an article or a
 * possessive ("the link", "the Zoom link", "her notes").
 */
const LEAD_OBJECT = new RegExp(
  `^${NAME}\\s+(?:(?:also|then|again)\\s+)?${SEND}\\s+(?:the|a|an|his|her|their|our|my)\\s+(?:[\\p{L}'-]+\\s+){1,3}to\\s+${NAME}${CC}(?=[\\s,.:;]|$)`, "u",
);
/** A list marker the model left on the line ("- **2026-11-24:** ..."): not part of the line's text. */
const MARKER = /^[-*]\s+(?=\S)/;
/** Where the fact starts after the sending clause, earliest first. */
const SPLITS: readonly RegExp[] = [/:\s+/, /\s+[\u2013\u2014-]\s+/, /\s+that\s+/i, /\.\s+/];
const MIN_WORDS = 3;
/** A line that carries a fact somewhere: never dropped. */
const PROTECTED = /\d|\$|\b(?:signed|paid|payments?|proposals?|contracts?|offers?|counter-offers?|invoices?|quotes?|sow|agreed|approved|declined)\b/i;
const PRONOUN_START = /^(?:it|its|they|them|their|he|she|this|these|those|that|we|us)\b/i;

const words = (s: string): number => (s.match(/[\p{L}\p{N}$]+/gu) ?? []).length;

export type LineFix = { readonly text: string } | { readonly drop: true } | null;

/** The fact after the sending clause, or null when none stands alone. */
function standingFact(after: string): string | null {
  let best: string | null = null;
  let at = Number.POSITIVE_INFINITY;
  for (const re of SPLITS) {
    const hit = re.exec(after);
    if (hit && hit.index < at) {
      at = hit.index;
      best = after.slice(hit.index + hit[0].length).trim();
    }
  }
  if (!best || words(best) < MIN_WORDS || PRONOUN_START.test(best)) return null;
  return `${best.charAt(0).toUpperCase()}${best.slice(1)}`;
}

/** The line without its sending clause, a drop of a pure activity line, or null (keep it as written). */
export function factLine(line: string): LineFix {
  const bare = line.trim().replace(MARKER, "");
  const m = PREFIX.exec(bare);
  const prefix = m ? (m[1] ?? "") : "";
  const rest = (m ? (m[2] ?? "") : bare).trim();
  const lead = LEAD.exec(rest) ?? LEAD_OBJECT.exec(rest);
  if (!lead) return null;
  const after = rest.slice(lead[0].length);
  const fact = standingFact(after);
  if (fact) return { text: prefix ? `${prefix.trimEnd()} ${fact}` : fact };
  // Nothing stands alone: drop it only when it is nothing but the act of sending.
  const pure = words(after.replace(/^\s*(?:the|a|an|their|his|her|our)\s+/i, "")) <= 3 && !/[:;]/.test(after);
  return pure && !PROTECTED.test(rest) ? { drop: true } : null;
}

export type ActivityChecked = {
  readonly patches: readonly Patch[];
  readonly repaired: readonly string[];
  /** Lines left out: content judgements (a reply with nothing else is "no change"). */
  readonly judged: readonly string[];
};

/** New dated-list lines in the patches with their sending clause dropped, or left out. */
export function activityGuard(patches: readonly Patch[], rule: EventsRule): ActivityChecked {
  const repaired: string[] = [];
  const judged: string[] = [];
  const kept: Patch[] = [];
  for (const p of patches) {
    if ((p.op !== "append-bullet" && p.op !== "append-paragraph") || !isLog(p.section, rule)) {
      kept.push(p);
      continue;
    }
    const fix = factLine(p.text);
    if (fix === null) kept.push(p);
    else if ("drop" in fix) judged.push(`${p.op} in "${p.section}": says who sent what to whom, not a fact; left out`);
    else {
      repaired.push(`${p.op} in "${p.section}": the sending clause was dropped`);
      // A paragraph's own "- " stays (the Engine adds one only to append-bullet).
      const marker = p.op === "append-paragraph" ? (MARKER.exec(p.text.trim())?.[0] ?? "") : "";
      kept.push({ ...p, text: `${marker}${fix.text}` });
    }
  }
  return { patches: kept, repaired, judged };
}

/** A new page's dated-list section with each activity line repaired or left out. */
export function activitySection(text: string): { readonly text: string; readonly changed: number } {
  let changed = 0;
  const lines = text.split("\n").flatMap((l) => {
    const bullet = /^(\s*[-*]\s+)(.*)$/.exec(l);
    const fix = factLine(bullet ? (bullet[2] ?? "") : l);
    if (fix === null || l.trim() === "") return [l];
    changed += 1;
    return "drop" in fix ? [] : [`${bullet?.[1] ?? ""}${fix.text}`];
  });
  return { text: lines.join("\n"), changed };
}

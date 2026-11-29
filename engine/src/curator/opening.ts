/**
 * A section stands on its own: its first sentence never leans on text that
 * is not there ("They also named ...", "This means ..."). The writer is told
 * so (prompt.ts RULES 2c); this is the cheap check after it. When unsure the
 * text is kept as written: only a first sentence that
 *   - starts with "They", or "This"/"These"/"Those" followed by a verb,
 *   - and has no number, $ or date in it,
 *   - on a page that is not a person or organisation page ("They moved
 *     their offices ..." is how such a page talks about its subject),
 * is left out; a section with nothing else is left out. "It costs $500 a
 * month", "She leads procurement ..." and "This decision replaces ..." stay.
 * Sentences are never split at an abbreviation (Co., Inc., Dr., e.g. ...).
 * List sections are left as they are. Pure.
 */

const THEY = /^They\s+[a-z]/;
const POINTER = /^(?:This|These|Those)\s+(?:is|are|was|were|means|meant|will|would|also|has|have|had|includes?|included|covers?|covered|leaves?|left|led|leads|lets?|makes?|made|keeps?|kept|came|comes)\b/;
const FACT = /\d|\$/;
const ABBREVIATIONS = ["Co", "Inc", "Ltd", "LLC", "Corp", "Dr", "Mr", "Mrs", "Ms", "St", "No", "Jr", "Sr", "vs", "etc", "e.g", "i.e", "U.S", "U.K", "a.m", "p.m"];

/** Where the first sentence ends (the index after its stop), or -1 when it is the whole text. */
export function firstSentenceEnd(text: string): number {
  const re = /[.!?](?=\s+|$)/g;
  for (let m = re.exec(text); m; m = re.exec(text)) {
    const before = text.slice(0, m.index);
    const word = /([\p{L}.]+)$/u.exec(before)?.[1] ?? "";
    if (ABBREVIATIONS.some((a) => word === a || word.endsWith(`.${a}`))) continue;
    if (/\b[A-Z]$/.test(before)) continue; // an initial: "J. Smith"
    return m.index + 1;
  }
  return -1;
}

/** The first word of a dangling opening, or null when the text opens well (or the check is unsure). */
export function danglingStart(text: string, opts: { readonly entity?: boolean } = {}): string | null {
  if (opts.entity) return null;
  const t = text.trimStart();
  if (/^[-*+|#]|^\d+[.)]/.test(t)) return null;
  if (!THEY.test(t) && !POINTER.test(t)) return null;
  const end = firstSentenceEnd(t);
  const first = end === -1 ? t : t.slice(0, end);
  return FACT.test(first) ? null : (t.split(/\s+/)[0] ?? null);
}

/** The text without a dangling first sentence; "" when that was all of it. */
export function withoutDanglingStart(text: string, opts: { readonly entity?: boolean } = {}): string {
  if (danglingStart(text, opts) === null) return text;
  const t = text.trimStart();
  const end = firstSentenceEnd(t);
  if (end !== -1) return t.slice(end).trimStart();
  // One sentence with no clear end: only a short one goes; a long one is kept (unsure).
  return t.split(/\s+/).length <= 30 ? "" : text;
}

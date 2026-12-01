/**
 * One bullet marker per list line (rc.13). An append-bullet's text is the
 * line without its "- ": the Engine adds the marker. A model copying a
 * list's form often sent "- **2026-11-24:** ..." as the text, and the page
 * got "- - **2026-11-24:** ...". Two pure functions:
 *
 *   bulletText            the text of a new bullet, without one leading
 *                         "- " or "* " the model put there ("+ 2 more" is
 *                         text, and stays)
 *   withoutDoubledBullets  a page body with each "- - <entry>" line written
 *                         "- <entry>", where the entry starts with a date
 *                         or a bold marker (the Engine's dated lines).
 *                         Idempotent. Never touches an intentional "- - item"
 *                         nested list, a thematic break, a line inside a
 *                         fenced code block (its fence character and length
 *                         tracked), or an indented code line (four spaces or
 *                         a tab).
 */

const LEADING_MARKER = /^[-*][ \t]+(?=\S)/;
/** "- - <entry>" with at most three spaces of indent, the entry a date or bold text. */
const DOUBLED = /^( {0,3})-[ \t]+-[ \t]+(?=\*\*|\d{4}-\d{2}-\d{2}\b)/;
const FENCE = /^ {0,3}(`{3,}|~{3,})/;
const INDENTED_CODE = /^(?: {4}|\t)/;

export function bulletText(text: string): string {
  const t = text.trim();
  return LEADING_MARKER.test(t) ? t.replace(LEADING_MARKER, "") : t;
}

type Fence = { readonly char: string; readonly length: number } | null;

/** The open fence after this line: a fence opens on its own run, and closes only on a run of the same character at least as long. */
function nextFence(line: string, open: Fence): Fence {
  const run = FENCE.exec(line)?.[1];
  if (!run) return open;
  if (open === null) return { char: run.charAt(0), length: run.length };
  const closes = run.charAt(0) === open.char && run.length >= open.length && line.trim() === run;
  return closes ? null : open;
}

/** One line: mended unless it is inside or opens a fence, or is indented code. */
function mended(line: string, open: Fence): string {
  if (open !== null || FENCE.test(line) || INDENTED_CODE.test(line)) return line;
  return line.replace(DOUBLED, "$1- ");
}

/** One pass over the lines, the open fence carried from each line to the next (O(n)). */
export function withoutDoubledBullets(body: string): string {
  const lines = body.split("\n");
  const out: string[] = [];
  let open: Fence = null;
  for (const line of lines) {
    out.push(mended(line, open));
    open = nextFence(line, open);
  }
  return out.join("\n");
}

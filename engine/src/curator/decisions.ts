import type { EntitySchema } from "../entities/templates.js";
import { inline } from "./guard.js";
import type { Plan, PlannedNewPage } from "./output.js";
import { itemDate } from "./prompt.js";
import type { ClaimedItem, PageRow } from "./store.js";
import type { TitledRow } from "./meetings.js";

/**
 * Update first, for decisions. Two meetings two days apart can produce two
 * pages on one decision ("Scope management and approval process" and
 * "Scope management weekly reviews"). Whether they are one decision is a
 * judgement, so no code merges them: the writer is shown the existing page
 * and asked once more (writer.ts). A drawer with `curator.same_subject_days`
 * (base: decisions, 30) looks, for each new page the reply makes there, for
 * existing pages of that drawer that
 *   - share at least NEAR_MIN_WORDS title words (small words and the
 *     organisation's and project's own names left out)
 *   - name the same project or organisation (a key field or a link, never
 *     a person)
 *   - are dated at most N days from the item
 * Pure, apart from reading the candidate pages.
 */

export const NEAR_MIN_WORDS = 2;

const SMALL = new Set(
  "a an the and or of to in on at by for with from as is are was be its this that new our their per via vs into about over under".split(" "),
);

function titleWords(title: string, exclude: ReadonlySet<string> = new Set()): Set<string> {
  return new Set((title.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? []).filter((w) => w.length >= 3 && !/^\d+$/.test(w) && !SMALL.has(w) && !exclude.has(w)));
}

function shared(a: string, b: string, exclude: ReadonlySet<string> = new Set()): { readonly count: number; readonly shorter: number } {
  const x = titleWords(a, exclude);
  const y = titleWords(b, exclude);
  let count = 0;
  for (const w of x) if (y.has(w)) count += 1;
  return { count, shorter: Math.min(x.size, y.size) };
}

/**
 * Two titles about the same page: the same text, or at least `share` of the
 * shorter title's words (at least one). Lenient (0.5) by default.
 */
export function similarTitle(a: string, b: string, share = 0.5): boolean {
  if (a.trim().toLowerCase() === b.trim().toLowerCase()) return true;
  const s = shared(a, b);
  return s.count >= 1 && s.shorter > 0 && s.count / s.shorter >= share;
}

/** Two titles near enough to show the writer: at least NEAR_MIN_WORDS shared words besides the anchors' own names. */
export function nearSubject(a: string, b: string, anchorTitles: readonly string[] = []): boolean {
  const exclude = new Set(anchorTitles.flatMap((t) => t.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? []));
  return shared(a, b, exclude).count >= NEAR_MIN_WORDS;
}

/** The project and organisation keys a page names: key fields and links, never a person's address. */
function anchors(fields: Record<string, unknown>, related: readonly string[], keyFields: readonly string[]): Set<string> {
  const fromFields = keyFields.map((f) => fields[f]).filter((v): v is string => typeof v === "string");
  return new Set([...fromFields, ...related].map((k) => k.trim().toLowerCase()).filter((k) => k !== "" && !k.includes("@")));
}

const DAY_MS = 86_400_000;
const days = (a: string, b: string): number =>
  Math.abs(Date.parse(`${a.slice(0, 10)}T00:00:00Z`) - Date.parse(`${b.slice(0, 10)}T00:00:00Z`)) / DAY_MS;

export type NearDecision = { readonly newKey: string; readonly page: PageRow };

async function nearFor(
  n: PlannedNewPage, rows: readonly TitledRow[], keyFields: readonly string[], within: number, date: string,
  read: (key: string) => Promise<PageRow | null>,
): Promise<PageRow[]> {
  const mine = anchors(n.fields, n.related, keyFields);
  if (mine.size === 0) return [];
  const names = rows.filter((r) => mine.has(r.key.toLowerCase())).map((r) => r.title);
  const keys = [...new Set(rows.filter((x) => x.drawer === n.drawer && x.key !== n.key && nearSubject(x.title, n.title, names)).map((x) => x.key))];
  const out: PageRow[] = [];
  for (const key of keys) {
    const page = await read(key).catch(() => null);
    const when = page && typeof page.fields["date"] === "string" ? page.fields["date"] : null;
    if (!page || !when || !(days(when, date) <= within)) continue;
    const theirs = anchors(page.fields, page.related, keyFields);
    if ([...mine].some((k) => theirs.has(k))) out.push(page);
  }
  return out;
}

/** Existing pages near each new page of the reply (same subject words, anchor and window): for the writer to judge. */
export async function nearDecisions(
  plan: Pick<Plan, "newPages">, item: ClaimedItem, schema: EntitySchema, rows: readonly TitledRow[], read: (key: string) => Promise<PageRow | null>,
): Promise<NearDecision[]> {
  const date = itemDate(item);
  const out: NearDecision[] = [];
  for (const n of plan.newPages) {
    const drawer = schema.drawers.find((d) => d.id === n.drawer);
    const within = drawer?.curator?.same_subject_days;
    if (!drawer || !within) continue;
    const keyFields = drawer.fields.filter((f) => f.kind === "key").map((f) => f.name);
    for (const page of await nearFor(n, rows, keyFields, within, date, read)) out.push({ newKey: n.key, page });
  }
  return out;
}

/** The retry note: each near page, and what to do with it. */
export function nearNote(near: readonly NearDecision[]): string {
  return near
    .map((d) => `CHECK: an existing decision on a similar subject is now on the SHORTLIST: "${inline(d.page.title, 120)}" (key ${d.page.key}). ` +
      `Your new page "${inline(d.newKey, 120)}" may be the same decision: if it is, update that page instead of making a new one; ` +
      "if it is a different decision, keep your new page.")
    .join("\n");
}

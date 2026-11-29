import type { DrawerDef, EntitySchema } from "../entities/templates.js";
import { inline } from "./guard.js";
import type { Plan, PlannedNewPage, PlannedUpdate } from "./output.js";
import { similarTitle } from "./decisions.js";

/**
 * Paid work agreed in an item becomes a deal (a drawer's
 * `curator.required_with`; consulting: deals, with decisions). The reply
 * makes or updates a page in one of those drawers whose text names new paid
 * work for an organisation with a page, and touches no page in this drawer:
 * the writer is asked once more (writer.ts). When unsure, no ask:
 *   - `when` patterns (a retainer, a new phase, a SOW, a proposal) count as
 *     they stand; `owner_when` patterns (a price, tiers, $n) count only in a
 *     sentence that ties them to the owner's side ("we propose", "our
 *     price", "<owner> quoted"): a client's own prices are not a deal
 *   - the organisation is the one the page links, else the only one the
 *     item's addresses name (two or more: unsure, no ask)
 *   - no ask when the organisation's won deal already covers that work
 *     (the same phase number, or most of the won deal's title words)
 * Linking new deals to their organisation is in deal-links.ts. Pure.
 */

/** A page the item can see: shown in full or listed in the index. */
export type SeenPage = {
  readonly key: string;
  readonly drawer: string;
  readonly title: string;
  readonly identities?: readonly string[];
  /** Shown pages only: their fields (an index row has none). */
  readonly fields?: Readonly<Record<string, unknown>>;
};

export type DealContext = {
  readonly schema: EntitySchema;
  readonly pages: readonly SeenPage[];
  /** Keys the item names (addresses and domains, the owner's left out: keys.ts itemKeys). */
  readonly itemKeys: readonly string[];
  /** The owner's and account users' names (their side of a price). */
  readonly ownerNames?: readonly string[];
  /** The item came from the owner (or an account user): its prices are theirs. */
  readonly fromOwner?: boolean;
};

type Listed = {
  readonly key: string;
  readonly drawer: string;
  readonly title: string;
  readonly fields?: Readonly<Record<string, unknown>>;
  readonly identities?: readonly string[];
};

/** The pages shown and the index rows as one list, each page's known addresses or domains with it. */
export function seenPages(shown: readonly Listed[], index: readonly Listed[], schema: EntitySchema): SeenPage[] {
  const known = (p: Listed): string[] => {
    const field = schema.drawers.find((d) => d.id === p.drawer)?.key_rule.identities;
    const v = field ? p.fields?.[field] : undefined;
    return [...(p.identities ?? []), ...(Array.isArray(v) ? v.filter((x): x is string => typeof x === "string") : [])];
  };
  const seen = new Set<string>();
  return [...shown, ...index].flatMap((p) => {
    if (seen.has(p.key)) return [];
    seen.add(p.key);
    return [{ key: p.key, drawer: p.drawer, title: p.title, identities: known(p), ...(p.fields ? { fields: p.fields } : {}) }];
  });
}

export const lower = (s: string): string => s.trim().toLowerCase();

/** Pages in drawers keyed by web domain (organisations). */
export function orgPages(ctx: Pick<DealContext, "schema" | "pages">): SeenPage[] {
  const ids = new Set(ctx.schema.drawers.filter((d) => d.key_rule.kind === "domain").map((d) => d.id));
  return ctx.pages.filter((p) => ids.has(p.drawer));
}

/** Organisation pages the item's own addresses name, by key or a known domain. */
export function itemOrganisations(ctx: DealContext): SeenPage[] {
  const named = new Set(ctx.itemKeys.map(lower));
  return orgPages(ctx).filter((p) => named.has(lower(p.key)) || (p.identities ?? []).some((i) => named.has(lower(i))));
}

/**
 * The organisation a page of the reply is about: the first one it links,
 * else the only one the item's addresses name. Null when none, and when the
 * item names two or more and the page links none (unsure which).
 */
export function organisationFor(related: readonly string[], ctx: DealContext): SeenPage | null {
  const orgs = orgPages(ctx);
  const linked = related.map((r) => orgs.find((o) => lower(o.key) === lower(r))).find((o) => o !== undefined);
  if (linked) return linked;
  const named = itemOrganisations(ctx);
  return named.length === 1 ? named[0]! : null;
}

function drawerOf(key: string, ctx: DealContext, plan: Pick<Plan, "newPages">): string | undefined {
  return plan.newPages.find((n) => n.key === key)?.drawer ?? ctx.pages.find((p) => lower(p.key) === lower(key))?.drawer;
}

const pageText = (n: PlannedNewPage): string => [n.title, n.description ?? "", ...n.sections.map((s) => s.text)].join("\n");
const updateText = (u: PlannedUpdate): string =>
  u.patches.map((p) => (p.op === "replace-line" ? p.new : p.op === "new-section-after" ? `${p.heading}\n${p.text ?? ""}` : p.text)).join("\n");

const escape = (s: string): string => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
const sentences = (text: string): string[] => text.split(/(?<=[.!?])\s+|\n+/).filter((s) => s.trim() !== "");

/** A lone capital "I" (the owner speaking): never "i.e.", "I." or "Phase I". */
const LONE_I = /(?<!\b[Pp]hase\s)(?<![\p{L}.])I(?![\p{L}.])/u;
/** Words that make a price in the same sentence an offer or an agreement: deal-worthy whoever says it. */
const DEAL_VERBS = /\b(?:offered|offers|proposed|proposes|quoted|quotes|accepted|accepts|agreed)\b/i;

/** Each name and its first word ("Ann Owner" and "Ann"), at least two letters. */
function namesOf(ownerNames: readonly string[]): string[] {
  const all = ownerNames.flatMap((n) => [n.trim(), n.trim().split(/\s+/)[0] ?? ""]);
  return [...new Set(all.filter((n) => n.length >= 2))];
}

/**
 * The text names new paid work: a `when` pattern; or an `owner_when`
 * pattern in a sentence that is on the owner's side (we, our, us, a lone
 * "I", the owner's or an account user's full or first name), that offers or
 * agrees it (offered, proposed, quoted, accepted, agreed), or any such
 * sentence when the item came from the owner.
 */
function namesPaidWork(text: string, rule: NonNullable<NonNullable<DrawerDef["curator"]>["required_with"]>, ctx: DealContext): boolean {
  if (rule.when.some((w) => new RegExp(w, "i").test(text))) return true;
  const owned = rule.owner_when ?? [];
  if (owned.length === 0) return false;
  const names = namesOf(ctx.ownerNames ?? []).map(escape);
  const side = new RegExp(`\\b(?:we|our|us${names.length > 0 ? `|${names.join("|")}` : ""})\\b`, "i");
  const ownerSide = (s: string) => ctx.fromOwner === true || side.test(s) || LONE_I.test(s) || DEAL_VERBS.test(s);
  return sentences(text).some((s) => owned.some((w) => new RegExp(w, "i").test(s)) && ownerSide(s));
}

const phases = (text: string): Set<string> => new Set([...text.toLowerCase().matchAll(/\bphase\s+(\d+)\b/g)].map((m) => m[1]!));
const titleWords = (s: string): string[] => (s.toLowerCase().match(/[\p{L}\p{N}]{4,}/gu) ?? []);
const CONTINUES = /\b(?:renew(?:s|ed|al|ing)?|extend(?:s|ed|ing)?|extension|continu(?:e|es|ed|ing|ation))\b/i;

/**
 * The organisation's won deals already cover the work this text is about:
 * every phase number the text names is on a won deal; or, with no phase
 * number, the text renews, extends or continues a won deal whose title words
 * it names (at least 75% of them).
 */
function wonCovers(text: string, org: SeenPage, drawer: DrawerDef, ctx: DealContext): boolean {
  const anchor = drawer.key_rule.anchor?.field ?? "organisation";
  const stage = drawer.key_rule.anchor?.single_open?.field ?? "stage";
  const won = ctx.pages.filter((p) => p.drawer === drawer.id && lower(String(p.fields?.[anchor] ?? "")) === lower(org.key) && p.fields?.[stage] === "won");
  if (won.length === 0) return false;
  const mine = phases(text);
  if (mine.size > 0) {
    const covered = new Set(won.flatMap((d) => [...phases(`${d.title} ${d.key.replace(/[-_.:]+/g, " ")}`)]));
    return [...mine].every((p) => covered.has(p));
  }
  if (!CONTINUES.test(text)) return false;
  const words = new Set(titleWords(text));
  return won.some((d) => {
    const own = titleWords(d.title.replace(new RegExp(escape(org.title), "i"), ""));
    return own.length >= 2 && own.filter((w) => words.has(w)).length / own.length >= 0.75;
  });
}

export type MissingDeal = { readonly drawer: DrawerDef; readonly organisation: SeenPage };

/** The deal the reply should have made or updated, or null (also when unsure). */
export function missingDeal(plan: Pick<Plan, "updates" | "newPages">, ctx: DealContext): MissingDeal | null {
  for (const d of ctx.schema.drawers) {
    const rule = d.curator?.required_with;
    if (!rule) continue;
    const touched = plan.newPages.some((n) => n.drawer === d.id) || plan.updates.some((u) => drawerOf(u.key, ctx, plan) === d.id);
    if (touched) continue;
    const triggers = [
      ...plan.newPages.filter((n) => rule.drawers.includes(n.drawer)).map((n) => ({ text: pageText(n), related: n.related })),
      ...plan.updates.filter((u) => rule.drawers.includes(drawerOf(u.key, ctx, plan) ?? "")).map((u) => ({ text: updateText(u), related: u.related })),
    ].filter((t) => namesPaidWork(t.text, rule, ctx));
    for (const t of triggers) {
      const organisation = organisationFor(t.related, ctx);
      if (organisation && !wonCovers(t.text, organisation, d, ctx)) return { drawer: d, organisation };
    }
  }
  return null;
}

/** The note added to the writer prompt on the one retry. */
export function dealNote(m: MissingDeal): string {
  const anchor = m.drawer.key_rule.anchor?.field ?? "organisation";
  const label = m.drawer.label.toLowerCase().replace(/s$/, "");
  const org = inline(m.organisation.title, 120);
  return [
    `CHECK: your reply records new paid work for ${org} (page key ${m.organisation.key}): a retainer, a new phase, a SOW or a price ` +
      `the owner's side proposes or agreed. It makes or updates no ${label} page (drawer ${m.drawer.id}).`,
    `Send the whole reply again: keep every change you made, and add the ${label}. If the SHORTLIST or PAGE INDEX has an open ` +
      `${label} for ${org}, update it; else make a new ${label} page with fields.${anchor} "${m.organisation.key}", the title ` +
      `"${inline(m.organisation.title, 80)}: <short plain description>", and stage and value only when the item states them.`,
    `If this work is already on a won ${label}, or it is not work the owner is paid for, send the same reply as before.`,
  ].join("\n");
}

/** How alike a renamed page's title must be to count as the same page (keepsContent). */
export const RENAMED_SHARE = 0.75;

/**
 * The second reply loses nothing the first had. Every page the first
 * updated is updated again. Every page it made is matched ONE-TO-ONE to a
 * page of the second: the same key; else a page named in `accepted` for it
 * (the existing page the retry pointed it to); else a new page of the
 * second in the same drawer with a similar title (at least RENAMED_SHARE of
 * the shorter title's words), each second page used once. And the second
 * makes at least as many new pages per drawer as the first, besides those
 * filed on an accepted page.
 */
export function keepsContent(
  first: Pick<Plan, "updates" | "newPages">, second: Pick<Plan, "updates" | "newPages">,
  accepted: ReadonlyMap<string, string> = new Map(),
): boolean {
  const updated = new Set(second.updates.map((u) => lower(u.key)));
  if (!first.updates.every((u) => updated.has(lower(u.key)))) return false;
  const unused = [...second.newPages];
  const take = (find: (m: PlannedNewPage) => boolean): boolean => {
    const at = unused.findIndex(find);
    if (at === -1) return false;
    unused.splice(at, 1);
    return true;
  };
  const filed: PlannedNewPage[] = [];
  const firstPass = first.newPages.filter((n) => {
    if (take((m) => lower(m.key) === lower(n.key))) return false;
    const to = accepted.get(n.key);
    if (to && (updated.has(lower(to)) || take((m) => lower(m.key) === lower(to)))) {
      filed.push(n);
      return false;
    }
    return true;
  });
  const allMatched = firstPass.every((n) => take((m) => m.drawer === n.drawer && similarTitle(m.title, n.title, RENAMED_SHARE)));
  if (!allMatched) return false;
  const count = (pages: readonly PlannedNewPage[]) => pages.reduce((acc, p) => acc.set(p.drawer, (acc.get(p.drawer) ?? 0) + 1), new Map<string, number>());
  const before = count(first.newPages.filter((n) => !filed.includes(n)));
  const after = count(second.newPages);
  return [...before].every(([drawer, n]) => (after.get(drawer) ?? 0) >= n);
}

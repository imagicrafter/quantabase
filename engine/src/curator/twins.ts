import { fallbackPrefix, type EntitySchema } from "../entities/templates.js";
import { logger } from "../log/logger.js";
import type { Plan, PlannedNewPage } from "./output.js";
import { StoreError, TWIN_MERGE_CODE, TWIN_REVIEW_CODE, type ClaimedItem, type Store } from "./store.js";

/**
 * A private item never makes a private twin of a shared page (0091).
 *
 * A private item cannot see the pages others read, so a page it proposes
 * may already exist, shared. The database says how it matches:
 *   key   the same key or a known address or domain: the new page is left
 *         out. Nothing is written to the shared page (a private item never
 *         reaches it) and no private duplicate is made; the reason is kept,
 *         so a "no change" says why
 *   name  only the name matches (and, for people and organisations, the
 *         page has no real address or domain to tell them apart): the page
 *         waits for the owner's yes, never dropped silently
 * A person or organisation with a real key is matched by key only: two
 * people with one name and different addresses are two people. Only
 * private items are asked about; any other plan is returned as it is.
 */

export const TWIN_REASON = "a private item about a page others can read: nothing written there, and no private copy made";
export const NAME_TWIN_REVIEW = "a private item's new page has the name of a page others can read: it needs your yes";

/**
 * 0092: a new page's key is on a live page of the owner's in another topic.
 * The database refuses the create with its own code: KBT01 (HINT: the
 * page's id) when only the owner reads both, so the curator updates that
 * page instead; KBT02 when merging could widen who reads it, so the owner
 * decides. The review carries TOPIC_TWIN_CODE in its proposal: the
 * database reads that code, never the sentence, before it lets an
 * approved page be made.
 */
export const TOPIC_TWIN_CODE = "topic_twin";
export const TOPIC_TWIN_REVIEW = "the same page exists in another topic: it needs your yes";

export type TopicTwin = { readonly kind: "merge"; readonly pageId: string } | { readonly kind: "review" } | null;

/** What a refused create says about a twin in another topic, if anything. */
export function topicTwinOf(err: unknown): TopicTwin {
  if (!(err instanceof StoreError)) return null;
  if (err.code === TWIN_MERGE_CODE) return err.hint ? { kind: "merge", pageId: err.hint } : { kind: "review" };
  return err.code === TWIN_REVIEW_CODE ? { kind: "review" } : null;
}

/** Is this item private (a private source rule kept it: metadata.private)? */
export const isPrivateItem = (item: Pick<ClaimedItem, "metadata">): boolean => item.metadata["private"] === true;

export type Twinned = { readonly plan: Plan; readonly twins: number };

/** An email or domain drawer, and the key is a real address or domain (not "org:<name>"). */
export function strongKey(n: Pick<PlannedNewPage, "drawer" | "key">, schema: EntitySchema): boolean {
  const drawer = schema.drawers.find((d) => d.id === n.drawer);
  if (!drawer || (drawer.key_rule.kind !== "email" && drawer.key_rule.kind !== "domain")) return false;
  const fallback = fallbackPrefix(drawer);
  const key = n.key.trim().toLowerCase();
  return key !== "" && !(fallback && key.startsWith(`${fallback}:`));
}

type Match = "key" | "name" | null;

/** The plan without new pages that twin a shared page by key; name-only twins wait for a yes. A failed check keeps the page. */
export async function withoutSharedTwins(
  plan: Plan, item: ClaimedItem, store: Pick<Store, "sharedTwin">, schema: EntitySchema,
): Promise<Twinned> {
  if (!isPrivateItem(item) || plan.newPages.length === 0) return { plan, twins: 0 };
  const match: Match[] = await Promise.all(plan.newPages.map((n) =>
    store.sharedTwin(item.id, n.drawer, n.key, n.title, strongKey(n, schema)).catch((err: unknown): Match => {
      logger.warn({ item: item.id, error: err instanceof Error ? err.message : "error" }, "curator: shared-twin check failed; page kept");
      return null;
    })));
  if (match.every((m) => m === null)) return { plan, twins: 0 };
  const newPages = plan.newPages.flatMap((n, i) =>
    match[i] === "key" ? [] : match[i] === "name" ? [{ ...n, review: [...(n.review ?? []), NAME_TWIN_REVIEW] }] : [n]);
  const twins = match.filter((m) => m === "key").length;
  const named = match.filter((m) => m === "name").length;
  logger.info({ item: item.id, twins, named }, "curator: private item checked against shared pages");
  const left = plan.newPages.filter((_, i) => match[i] === "key").map((n) => `new page "${n.key}": ${TWIN_REASON}`);
  return { plan: { ...plan, newPages, dropped: [...(plan.dropped ?? []), ...left] }, twins };
}

import type { EntitySchema } from "../entities/templates.js";
import type { ClaimedItem } from "./store.js";
import type { Plan, PlannedNewPage } from "./output.js";
import { isMeetingRecap } from "./meetings.js";
import { pipelineDrawers } from "./crm.js";
import type { SeenPage } from "./deals.js";

/**
 * Vendor marketing never becomes knowledge. The writer is told so (base
 * template skip rule); this is the cheap check after it.
 *
 * What the Engine keeps of a Gmail message (0063 _src_meta) is its
 * addresses, date and label ids: no List-Unsubscribe or Precedence header.
 * So a mail is bulk when:
 *   promotions  Gmail filed it under Promotions (CATEGORY_PROMOTIONS)
 *   marketing   its own text (not a quoted earlier mail) has an unsubscribe
 *               or opt-out line AND it came from a no-reply, newsletter or
 *               marketing sender (info@, hello@, team@ or billing@ alone
 *               are not marketing: clients write from them)
 * A meeting tool's recap is never bulk (meetings.ts isMeetingRecap).
 *
 * Bulk mail makes no NEW page; an update to a page the owner has still
 * goes through the durability rules. One exception: mail Gmail filed under
 * Promotions from an organisation that already has a page may still open a
 * page in a pipeline drawer (a deal): Gmail's tab is a guess, the sender is not.
 */

const PROMOTIONS = "CATEGORY_PROMOTIONS";
const UNSUBSCRIBE = /\bunsubscribe\b|\bopt[ -]out\b/i;
const MARKETING_SENDER = /^(?:no-?reply|do-?not-?reply|newsletters?|news|marketing|promo(?:tions)?|offers?|deals?|campaigns?|digest)[@+.]/i;

export type BulkKind = "promotions" | "marketing";

function provider(item: Pick<ClaimedItem, "metadata">): Record<string, unknown> {
  const p = item.metadata["provider"];
  return p && typeof p === "object" && !Array.isArray(p) ? (p as Record<string, unknown>) : {};
}

const strings = (v: unknown): string[] => (Array.isArray(v) ? v.filter((x): x is string => typeof x === "string") : typeof v === "string" ? [v] : []);

/** The item's Gmail label ids, upper case (stored as `labels`; `label_ids` as passed). */
export function labelsOf(item: Pick<ClaimedItem, "metadata">): Set<string> {
  const p = provider(item);
  return new Set([...strings(p["labels"]), ...strings(p["label_ids"])].map((l) => l.toUpperCase()));
}

/** The sender addresses: the provider's from list, else the From header line. */
export function sendersOf(item: Pick<ClaimedItem, "metadata" | "body">): string[] {
  const header = /^from\s*:.*?([a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,})/im.exec(item.body.slice(0, 2000))?.[1];
  return [...strings(provider(item)["from"]), ...(header ? [header] : [])].map((e) => e.trim().toLowerCase());
}

/** The mail's own text: quoted lines ("> ...") and everything after an "On ... wrote:" line left out. */
export function unquoted(body: string): string {
  const lines = body.split("\n");
  const cut = lines.findIndex((l) => /^\s*On .{4,200} wrote:\s*$/.test(l) || /^\s*-{2,}\s*(?:Original|Forwarded) Message\s*-{2,}/i.test(l));
  return (cut === -1 ? lines : lines.slice(0, cut)).filter((l) => !/^\s*>/.test(l)).join("\n");
}

/** Why this item is bulk mail, or null. */
export function bulkKind(item: Pick<ClaimedItem, "source" | "title" | "metadata" | "body">): BulkKind | null {
  if (item.source !== "gmail" || isMeetingRecap(item)) return null;
  if (labelsOf(item).has(PROMOTIONS)) return "promotions";
  return UNSUBSCRIBE.test(unquoted(item.body)) && sendersOf(item).some((e) => MARKETING_SENDER.test(e)) ? "marketing" : null;
}

export function isBulkMail(item: Pick<ClaimedItem, "source" | "title" | "metadata" | "body">): boolean {
  return bulkKind(item) !== null;
}

export const BULK_NOTE =
  "BULK MAIL: this item looks like marketing, a newsletter or a product announcement. Make no new page from it (only a deal for an organisation " +
  "that already has a page, when the item really opens one). " +
  'Update an existing page only for a lasting fact the owner asked about or one that changes a decision; else answer with no changes and say why in "notes".';

/** The sender's organisation page, when one of the pages seen has the sender's domain. */
function senderHasPage(item: Pick<ClaimedItem, "metadata" | "body">, pages: readonly SeenPage[], schema: EntitySchema): boolean {
  const orgs = new Set(schema.drawers.filter((d) => d.key_rule.kind === "domain").map((d) => d.id));
  const domains = new Set(sendersOf(item).map((e) => e.split("@")[1] ?? "").filter((d) => d !== ""));
  return pages.some((p) => orgs.has(p.drawer) && [p.key, ...(p.identities ?? [])].some((k) => domains.has(k.toLowerCase())));
}

/** The plan without the new pages bulk mail may not make, one dropped line each. */
export function bulkNewPages(
  plan: Plan, kind: BulkKind, item: Pick<ClaimedItem, "metadata" | "body">, pages: readonly SeenPage[], schema: EntitySchema,
): Plan {
  if (plan.newPages.length === 0) return plan;
  const pipeline = new Set(pipelineDrawers(schema));
  const knownSender = kind === "promotions" && senderHasPage(item, pages, schema);
  const keep = (n: PlannedNewPage) => knownSender && pipeline.has(n.drawer);
  const left = plan.newPages.filter((n) => !keep(n));
  if (left.length === 0) return plan;
  const dropped = left.map((n) => `new page "${n.key}": left out: bulk or marketing mail makes no new page`);
  return { ...plan, newPages: plan.newPages.filter(keep), dropped: [...(plan.dropped ?? []), ...dropped] };
}

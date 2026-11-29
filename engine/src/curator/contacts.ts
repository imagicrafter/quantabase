import type { EntitySchema } from "../entities/templates.js";
import { logger } from "../log/logger.js";
import type { Plan } from "./output.js";
import type { ClaimedItem, Store } from "./store.js";

/**
 * Deterministic contact tracking (migration 0086). Every curated item moves
 * last_contact forward on the people and organisation pages its addresses
 * name, whether or not the model wrote anything: a thank-you mail is not
 * worth a sentence, but it is a contact.
 *
 * The database does the work (curator_contact_touch): it reads the item's
 * own addresses, leaves out the owner's (and every account user's), keeps
 * to the item's topics, never moves the date backwards and writes no page
 * history. Here the curator only names the drawers that track contact and
 * calls it once per item. A failure is logged and never fails the item.
 */

/** Outcomes that count as a contact: the item was read and closed. */
const TOUCHED = new Set(["applied", "queued", "mixed", "no_change"]);

/** Drawers with a last_contact date field and an identities list (emails or domains). */
export function contactDrawers(schema: EntitySchema): string[] {
  return schema.drawers
    .filter((d) => d.key_rule.identities && d.fields.some((f) => f.name === "last_contact" && f.kind === "date"))
    .map((d) => d.id);
}

export async function touchContacts(item: Pick<ClaimedItem, "id">, outcome: string, store: Store, schema: EntitySchema): Promise<number> {
  if (!TOUCHED.has(outcome)) return 0;
  const drawers = contactDrawers(schema);
  if (drawers.length === 0) return 0;
  try {
    const n = await store.contactTouch(item.id, drawers);
    if (n > 0) logger.info({ item: item.id, pages: n }, "curator: last contact moved forward");
    return n;
  } catch (err) {
    logger.warn({ item: item.id, error: err instanceof Error ? err.message : "error" }, "curator: last contact not updated");
    return 0;
  }
}

/** The last day a last_contact may name: tomorrow (UTC), the database's own cap (0086). */
export function latestContactDay(now: Date): string {
  return new Date(now.getTime() + 86_400_000).toISOString().slice(0, 10);
}

/**
 * The plan with any last_contact more than a day ahead left out (a model's
 * typo would otherwise sit on the page as the latest contact), one dropped
 * line each.
 */
export function withoutFutureContacts(plan: Plan, now: Date): Plan {
  const latest = latestContactDay(now);
  const dropped: string[] = [];
  const clean = <T extends { readonly key: string; readonly fields: Record<string, string | number> }>(p: T, what: string): T => {
    const v = p.fields["last_contact"];
    if (typeof v !== "string" || v <= latest) return p;
    dropped.push(`${what} "${p.key}": field left out: "last_contact" is more than a day ahead`);
    const fields = Object.fromEntries(Object.entries(p.fields).filter(([k]) => k !== "last_contact"));
    return { ...p, fields };
  };
  const updates = plan.updates.map((u) => clean(u, "update"));
  const newPages = plan.newPages.map((n) => clean(n, "new page"));
  return dropped.length === 0 ? plan : { ...plan, updates, newPages, dropped: [...(plan.dropped ?? []), ...dropped] };
}

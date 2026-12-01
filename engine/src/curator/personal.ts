import { logger } from "../log/logger.js";
import type { EntitySchema } from "../entities/templates.js";
import type { AccountPerson } from "./accounts.js";
import { pipelineDrawers } from "./crm.js";
import { itemKeys, meetingKey } from "./keys.js";
import type { Plan } from "./output.js";
import type { ClaimedItem, PageRow } from "./store.js";

/**
 * The owner's own life is not the business (rc.13). Two pieces, both cheap:
 *
 *   ownerOnlyHint   a hint, never proof: a meeting where nobody but the
 *                   owner and account users takes part (no other address in
 *                   it) and that names no page by key, address or alias. The
 *                   triage and the writer are told to check whether it is
 *                   the owner's own job, career or private life, and to
 *                   write nothing if so. A business item with other people
 *                   in it never gets the hint.
 *   withoutBusinessPages  an item filed "whole" personal (topics.ts) makes
 *                   no organisation, person or deal page and changes none:
 *                   its pages stay in its own (personal) topics.
 *
 * The rule itself is in the templates' skip list (base.yaml), so every
 * prompt that reads the durability rules has it. Pure functions.
 */

/** Pages an item names this strongly were named on purpose: business, not a hint. */
const STRONG = new Set(["key", "identity", "alias"]);

export const OWNER_ONLY_HINT =
  "OWNER ONLY\nNobody but the owner takes part in this meeting, and it names no page by key, address or alias. " +
  "If it is about the owner's own job or career (their employer, its history, news or hiring, a move between " +
  "employers, pay, a job search) or their private life, and not about the business's clients, deals or work, " +
  'it is personal: answer with nothing to write and say "personal: the owner\'s own job or life" in your reason or notes.';

export const PERSONAL_WHOLE =
  "PERSONAL ITEM\nThis item is about the owner's private life or own job, not the business. Make no organisation, " +
  "person or deal page and change none: write only to pages in this item's own topics, or write nothing.";

const lower = (s: string | null | undefined): string => (s ?? "").trim().toLowerCase();

/** The addresses in the item that are not the owner's or an account user's. */
export function otherAddresses(item: ClaimedItem, people: readonly AccountPerson[]): string[] {
  const mine = new Set([lower(item.owner_email), ...people.map((p) => lower(p.email))].filter((e) => e !== ""));
  return itemKeys(item).filter((k) => k.includes("@") && !mine.has(k));
}

/** The OWNER ONLY hint for a meeting, or "" for other items, when other people take part or a page is named outright. */
export function ownerOnlyHint(item: ClaimedItem, shown: readonly Pick<PageRow, "matched_on">[], people: readonly AccountPerson[]): string {
  if (isWholePersonal(item) || meetingKey(item) === null) return "";
  if (otherAddresses(item, people).length > 0) return "";
  return shown.some((p) => STRONG.has(p.matched_on)) ? "" : OWNER_ONLY_HINT;
}

/**
 * The item is filed "whole" personal: only that explicit answer (trimmed,
 * any case) counts. Anything else, missing or unknown, is business: a
 * wrong "business" leaves the CRM as it was before rc.13, a wrong
 * "personal" would silently drop real CRM writes.
 */
export function isWholePersonal(item: Pick<ClaimedItem, "personal">): boolean {
  const v: unknown = item.personal;
  return typeof v === "string" && v.trim().toLowerCase() === "whole";
}

/** Notes for the writer's prompt: the personal-item rule, and the owner-only hint. */
export function withPersonalNotes(user: string, item: ClaimedItem, hint: string): string {
  const notes = [isWholePersonal(item) ? PERSONAL_WHOLE : "", hint].filter((n) => n !== "");
  return notes.length === 0 ? user : `${user}\n\n${notes.join("\n\n")}`;
}

/** Drawers a personal item never writes to: people and organisations (email or domain keys) and the pipeline. */
export function businessDrawers(schema: EntitySchema): ReadonlySet<string> {
  const entity = schema.drawers.filter((d) => d.key_rule.kind === "email" || d.key_rule.kind === "domain").map((d) => d.id);
  return new Set([...entity, ...pipelineDrawers(schema)]);
}

/** A "whole" personal item's plan without business pages; any other plan as it is. */
export function withoutBusinessPages(
  plan: Plan, item: ClaimedItem, schema: EntitySchema, drawerOf: (key: string) => string | undefined,
): Plan {
  if (!isWholePersonal(item)) return plan;
  const business = businessDrawers(schema);
  const isBusiness = (drawer: string | undefined) => drawer !== undefined && business.has(drawer);
  const updates = plan.updates.filter((u) => !isBusiness(drawerOf(u.key)));
  const newPages = plan.newPages.filter((n) => !business.has(n.drawer));
  const left = [
    ...plan.updates.filter((u) => !updates.includes(u)).map((u) => `update "${u.key}": a personal item changes no business page; left out`),
    ...plan.newPages.filter((n) => !newPages.includes(n)).map((n) => `new page "${n.key}": a personal item makes no business page; left out`),
  ];
  if (left.length === 0) return plan;
  // Counts only (the lines name page keys, which are never logged).
  logger.info({ item: item.id, left: left.length }, "curator: personal item: business pages left out");
  return { ...plan, updates, newPages, dropped: [...(plan.dropped ?? []), ...left] };
}

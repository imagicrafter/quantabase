import { keyPrefix, type DrawerDef } from "../entities/templates.js";
import { pipelineDrawers } from "./crm.js";
import { PARTNER_DEAL_REVIEW, payingClient, rekeyed, withoutPartnerPrefix } from "./deal-client.js";
import { renameKey } from "./deal-rekey.js";
import { lower, orgPages, organisationFor, type DealContext, type SeenPage } from "./deals.js";
import type { Plan, PlannedNewPage } from "./output.js";

/**
 * A new page in a pipeline drawer (stage and value) whose key has an anchor
 * field (deals: organisation) always names its organisation page: the one
 * the reply sets, else the one it links, else the only one the item's
 * addresses name. Its title reads "<Organisation>: <what>". A deal with no
 * organisation, or with two or more the item names and none it links
 * (unsure which), waits for the owner's yes instead of being saved
 * unlinked. The organisation is the paying client, never a partner
 * (deal-client.ts): a deal linked to a partner moves to the one known
 * client it links, or waits for a yes; a moved deal's new key is followed
 * by every reference in the plan (deal-rekey.ts).
 * Runs before the open-deal check (consensus.ts preferOpen), so a
 * new deal for an organisation with an open deal updates that deal. Pure.
 */

export const UNLINKED_DEAL_REVIEW = "a new deal that names no organisation page: it needs your yes";

/** "<Organisation>: <what>", unless the title already starts with the organisation's name. */
export function dealTitle(title: string, organisation: string): string {
  const t = title.trim();
  const org = organisation.trim();
  if (!org || lower(t).startsWith(lower(org))) return t;
  const rest = t.replace(new RegExp(`\\s+(?:for|with|at|from)\\s+${org.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}\\s*$`, "i"), "");
  return `${org}: ${rest.charAt(0).toUpperCase()}${rest.slice(1)}`.slice(0, 200);
}

/** The deal moved from a partner to the client it names: key, title and related follow; the partner stays related. */
function onClient(n: PlannedNewPage, drawer: DrawerDef, partner: SeenPage, client: SeenPage, repaired: string[]): PlannedNewPage {
  const key = rekeyed(n.key, keyPrefix(drawer), partner.key, client.key);
  repaired.push(`new page "${n.key}": organisation is the paying client "${client.key}", not "${partner.key}"`);
  const related = n.related.some((r) => lower(r) === lower(partner.key)) ? n.related : [...n.related, partner.key];
  return { ...n, key, title: withoutPartnerPrefix(n.title, partner), related };
}

function linkOne(n: PlannedNewPage, drawer: DrawerDef, ctx: DealContext, dropped: string[], repaired: string[]): PlannedNewPage {
  const anchor = drawer.key_rule.anchor?.field;
  if (!anchor) return n;
  const set = typeof n.fields[anchor] === "string" ? lower(String(n.fields[anchor])) : "";
  const chosen = set ? orgPages(ctx).find((o) => lower(o.key) === set) ?? null : organisationFor(n.related, ctx);
  if (!set && !chosen) {
    dropped.push(`new page "${n.key}": waits for a yes: it names no organisation page, or the item names more than one`);
    return { ...n, review: [...(n.review ?? []), UNLINKED_DEAL_REVIEW] };
  }
  // A deal's organisation is the client who pays, not a partner (deal-client.ts).
  const pick = chosen ? payingClient(n, chosen, ctx, set !== "") : { kind: "keep" as const };
  if (pick.kind === "review") {
    dropped.push(`new page "${n.key}": waits for a yes: its paying client is unclear (a partner, or another client named)`);
    return { ...n, review: [...(n.review ?? []), PARTNER_DEAL_REVIEW] };
  }
  const moved = pick.kind === "move" && chosen ? onClient(n, drawer, chosen, pick.client, repaired) : n;
  const org = pick.kind === "move" ? pick.client : chosen;
  const key = org?.key ?? set;
  const title = org ? dealTitle(moved.title, org.title) : moved.title;
  if (!set && pick.kind !== "move") repaired.push(`new page "${n.key}": ${anchor} set to "${key}"`);
  if (title !== n.title) repaired.push(`new page "${n.key}": titled "${title}"`);
  const related = moved.related.some((r) => lower(r) === lower(key)) || !org ? moved.related : [...moved.related, org.key];
  return { ...moved, title, related, fields: { ...moved.fields, [anchor]: key } };
}

/** New pipeline pages with their organisation set and named in the title; unlinked ones wait for a yes. */
export function linkNewDeals(plan: Plan, ctx: DealContext): Plan {
  const pipeline = new Set(pipelineDrawers(ctx.schema));
  const dropped: string[] = [];
  const repaired: string[] = [];
  const newPages = plan.newPages.map((n) => {
    const drawer = ctx.schema.drawers.find((d) => d.id === n.drawer);
    return drawer && pipeline.has(n.drawer) ? linkOne(n, drawer, ctx, dropped, repaired) : n;
  });
  if (dropped.length === 0 && repaired.length === 0) return plan;
  const linked: Plan = { ...plan, newPages, dropped: [...(plan.dropped ?? []), ...dropped], repaired: [...(plan.repaired ?? []), ...repaired] };
  // A deal moved to its client's key: the plan's links and related lists follow it.
  return plan.newPages.reduce((acc, old, i) => {
    const now = newPages[i]!.key;
    return now === old.key ? acc : renameKey(acc, old.key, now);
  }, linked);
}

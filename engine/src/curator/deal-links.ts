import type { DrawerDef } from "../entities/templates.js";
import { pipelineDrawers } from "./crm.js";
import { lower, orgPages, organisationFor, type DealContext } from "./deals.js";
import type { Plan, PlannedNewPage } from "./output.js";

/**
 * A new page in a pipeline drawer (stage and value) whose key has an anchor
 * field (deals: organisation) always names its organisation page: the one
 * the reply sets, else the one it links, else the only one the item's
 * addresses name. Its title reads "<Organisation>: <what>". A deal with no
 * organisation, or with two or more the item names and none it links
 * (unsure which), waits for the owner's yes instead of being saved
 * unlinked. Runs before the open-deal check (consensus.ts preferOpen), so a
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

function linkOne(n: PlannedNewPage, drawer: DrawerDef, ctx: DealContext, dropped: string[], repaired: string[]): PlannedNewPage {
  const anchor = drawer.key_rule.anchor?.field;
  if (!anchor) return n;
  const set = typeof n.fields[anchor] === "string" ? lower(String(n.fields[anchor])) : "";
  const org = set ? orgPages(ctx).find((o) => lower(o.key) === set) ?? null : organisationFor(n.related, ctx);
  if (!set && !org) {
    dropped.push(`new page "${n.key}": waits for a yes: it names no organisation page, or the item names more than one`);
    return { ...n, review: [...(n.review ?? []), UNLINKED_DEAL_REVIEW] };
  }
  const key = org?.key ?? set;
  const title = org ? dealTitle(n.title, org.title) : n.title;
  if (!set) repaired.push(`new page "${n.key}": ${anchor} set to "${key}"`);
  if (title !== n.title) repaired.push(`new page "${n.key}": titled "${title}"`);
  const related = n.related.some((r) => lower(r) === lower(key)) || !org ? n.related : [...n.related, org.key];
  return { ...n, title, related, fields: { ...n.fields, [anchor]: key } };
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
  return { ...plan, newPages, dropped: [...(plan.dropped ?? []), ...dropped], repaired: [...(plan.repaired ?? []), ...repaired] };
}

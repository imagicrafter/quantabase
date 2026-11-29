import type { DrawerDef, EntitySchema } from "../entities/templates.js";
import { inline } from "./guard.js";
import type { Plan, PlannedNewPage, PlannedUpdate } from "./output.js";

/**
 * CRM fields get through when the story gets nothing. Triage may say an item
 * holds nothing durable for the page text (durable false) but states a CRM
 * change (crm true: a deal stage or value, a next step or date, a role, a new
 * client). The writer then runs in a fields-only mode: it sets "fields" on
 * existing pages in the contact drawers, and may propose a page in a
 * pipeline drawer when the item clearly opens a deal. That page is never
 * made on its own: it waits for the owner's yes (a price in a promotion is
 * not a deal), and only when its organisation already has a page. Nothing
 * else is applied: the plan is cut here, whatever the model answered. Fields
 * still go through the drawer's update rules (policy.ts: a needs_yes field
 * waits for the owner).
 *
 * No drawer is named in code: the contact drawers are those with a
 * last_contact field (people, organisations, deals in the shipped
 * templates); pipeline drawers are those with both a stage and a value field.
 */

const hasField = (d: DrawerDef, name: string): boolean => d.fields.some((f) => f.name === name);

/** Drawers whose pages carry CRM fields: those with a last_contact field. */
export function crmDrawers(schema: EntitySchema): string[] {
  return schema.drawers.filter((d) => hasField(d, "last_contact")).map((d) => d.id);
}

/** Drawers a fields-only item may open a page in: a stage and a value (a deal pipeline). */
export function pipelineDrawers(schema: EntitySchema): string[] {
  return schema.drawers.filter((d) => hasField(d, "last_contact") && hasField(d, "stage") && hasField(d, "value")).map((d) => d.id);
}

/** The writer's extra instruction in fields-only mode. */
export function crmOnlyBlock(schema: EntitySchema, reason: string): string {
  const pipeline = pipelineDrawers(schema);
  return [
    "CRM FIELDS ONLY",
    `A first reader found nothing for the page text in this item, but a CRM change: ${inline(reason || "a CRM change", 300)}.`,
    `Answer with "fields" only, on existing pages in these drawers: ${crmDrawers(schema).join(", ") || "(none)"}. ` +
      'No patches, no "related", no "identities", no "update_line".',
    pipeline.length > 0
      ? `A new page only in ${pipeline.join(", ")}, only when the item clearly opens one with an organisation that already has a page ` +
        '(set its "organisation" field to that page\'s key), and never for a promotion or newsletter: set its stage and value ' +
        "when the item states them, with a short Summary section of whole sentences. The owner is asked before it is made."
      : "No new pages.",
    "Set a field only when the item states its new value. Who is away or available is never a field.",
  ].join("\n");
}

function fieldsOnly(u: PlannedUpdate): PlannedUpdate {
  // update_line is story, not a field: left out with the rest.
  return { key: u.key, fields: u.fields, patches: [], related: [], identities: [], aliases: [] };
}

export const CRM_NEW_PAGE_REVIEW = "a new page from an item with only a CRM change: it needs your yes";

/** The plan cut to fields-only mode, with one dropped line per thing left out. New pipeline pages wait for a yes. */
export function fieldsOnlyPlan(plan: Plan, schema: EntitySchema, drawerOf: (key: string) => string | undefined): Plan {
  const contact = new Set(crmDrawers(schema));
  const pipeline = new Set(pipelineDrawers(schema));
  const dropped: string[] = [];
  const updates = plan.updates.flatMap((u) => {
    const drawer = drawerOf(u.key);
    if (!drawer || !contact.has(drawer)) {
      dropped.push(`update "${u.key}": left out: fields-only item, not a CRM page`);
      return [];
    }
    if (u.patches.length > 0 || u.related.length > 0) dropped.push(`update "${u.key}": patches and links left out: fields-only item`);
    const next = fieldsOnly(u);
    if (Object.keys(next.fields).length === 0) {
      dropped.push(`update "${u.key}": left out: fields-only item with no fields`);
      return [];
    }
    return [next];
  });
  const newPages = plan.newPages.flatMap((n): PlannedNewPage[] => {
    if (!pipeline.has(n.drawer)) {
      dropped.push(`new page "${n.key}": left out: a fields-only item opens only a pipeline page`);
      return [];
    }
    return [{ ...n, related: [], review: [CRM_NEW_PAGE_REVIEW] }];
  });
  return { ...plan, updates, newPages, dropped: [...(plan.dropped ?? []), ...dropped] };
}

/**
 * New pipeline pages of a fields-only plan whose organisation has a page
 * (`hasPage`: the pages shown, the index, or one lookup); the others are
 * left out, said in `dropped`.
 */
export async function withKnownOrganisation(plan: Plan, hasPage: (key: string) => Promise<boolean>): Promise<Plan> {
  const dropped: string[] = [];
  const newPages: PlannedNewPage[] = [];
  for (const n of plan.newPages) {
    const org = typeof n.fields["organisation"] === "string" ? n.fields["organisation"].trim().toLowerCase() : "";
    if (org && (await hasPage(org))) newPages.push(n);
    else dropped.push(`new page "${n.key}": left out: a fields-only item opens a page only for an organisation that has one`);
  }
  return dropped.length === 0 ? plan : { ...plan, newPages, dropped: [...(plan.dropped ?? []), ...dropped] };
}

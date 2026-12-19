import { z } from "zod";
import { McpAppError } from "../../mcp/errors.js";
import type { ToolSpec } from "../../mcp/tool-helpers.js";
import { firstValue, groupByKey, summariseEntities, type PageRow } from "../../entities/group.js";
import { TEMPLATE_NAMES, allDrawerIds, entitySchema, type DrawerDef } from "../../entities/templates.js";
import { flagsOverdue, isOverdue, todayIso, viewPlan, type ViewPlan } from "../../entities/views.js";
import { getLayout } from "../../entities/layout-store.js";
import { effectiveLayout, ownShelfIds } from "../../entities/layout.js";
import { env } from "../../env.js";
import { pageRpc, rowsOf } from "./rpc.js";
import {
  entitySchemaSchema,
  findEntitySchema,
  listEntitiesSchema,
  relatedSchema,
} from "./schemas.js";

const asRows = (data: unknown): PageRow[] => rowsOf(data) as unknown as PageRow[];

export async function findEntity(input: z.infer<typeof findEntitySchema>, sub: string) {
  const data = await pageRpc(
    "entity_find",
    sub,
    { p_query: input.query, p_drawer: input.drawer ?? null, p_limit: input.limit },
    "The lookup failed",
  );
  return { entities: groupByKey(asRows(data)) };
}

/** The drawer's definition: the chosen templates first, then any template. */
async function drawerDef(id: string): Promise<DrawerDef | undefined> {
  const chosen = (await getLayout()).schema.drawers.find((d) => d.id === id);
  return chosen ?? entitySchema(TEMPLATE_NAMES).drawers.find((d) => d.id === id);
}

function planFor(def: DrawerDef | undefined, drawer: string, view: string | undefined): ViewPlan | undefined {
  if (!view) return undefined;
  const plan = def ? viewPlan(def, view) : undefined;
  if (!plan) {
    const names = def ? def.list_views.map((lv) => lv.name).join(", ") : "";
    throw new McpAppError("invalid_argument", `Drawer "${drawer}" has no list view "${view}". Its views: ${names || "none"}.`);
  }
  return plan;
}

/** The most page rows list_entities reads; rows_truncated says when more matched. */
const LIST_ROWS_CAP = 2000;

/**
 * The date field the list needs present, so the database returns only pages
 * holding it (a due view's sort field, else the first date field with a
 * range filter that needs a value), and which end of it the 2000-row cap
 * keeps: oldest first for a due view or a range with an upper bound (lt,
 * lte), newest first for a range with only a lower bound (gt, gte). No
 * field for every other list.
 *
 * Known edge: with a field, a key's other page that lacks the field is not
 * read, so that entity's merged fields show only the page that has it.
 */
function neededField(
  def: DrawerDef | undefined,
  plan: ViewPlan | undefined,
  filter: Readonly<Record<string, unknown>> | undefined,
): { field: string | null; desc: boolean } {
  if (plan?.dueOnly && plan.sort) return { field: plan.sort, desc: false };
  const isDate = (name: string) => def?.fields.some((f) => f.name === name && f.kind === "date") === true;
  const hit = Object.entries(filter ?? {}).find(
    ([name, want]) => isDate(name) && typeof want === "object" && want !== null && (want as { exists?: boolean }).exists !== false,
  );
  if (!hit) return { field: null, desc: false };
  const range = hit[1] as { lt?: unknown; lte?: unknown; gt?: unknown; gte?: unknown };
  const upper = range.lt !== undefined || range.lte !== undefined;
  const lower = range.gt !== undefined || range.gte !== undefined;
  return { field: hit[0], desc: lower && !upper };
}

/** {rows, truncated} from entity_list_rows (an array is read as rows, not cut). */
function listRowsOf(data: unknown): { rows: PageRow[]; truncated: boolean } {
  if (Array.isArray(data)) return { rows: asRows(data), truncated: false };
  const o = data && typeof data === "object" ? (data as Record<string, unknown>) : {};
  return { rows: asRows(o["rows"]), truncated: o["truncated"] === true };
}

export async function listEntities(input: z.infer<typeof listEntitiesSchema>, sub: string) {
  const layout = await getLayout();
  if (!allDrawerIds().has(input.drawer) && !ownShelfIds(layout.overlay).has(input.drawer)) {
    throw new McpAppError("invalid_argument", `Unknown drawer "${input.drawer}"`);
  }
  const def = await drawerDef(input.drawer);
  const plan = await planFor(def, input.drawer, input.view);
  const need = neededField(def, plan, input.filter);
  const data = await pageRpc(
    "entity_list_rows",
    sub,
    { p_drawer: input.drawer, p_has_field: need.field, p_desc: need.desc, p_limit: LIST_ROWS_CAP },
    "The list failed",
  );
  const { rows, truncated: rowsTruncated } = listRowsOf(data);
  const today = todayIso(Date.now(), env.ENGINE_TIME_ZONE.zone);
  const sort = input.sort ?? plan?.sort;
  const desc = input.sort ? input.desc : (plan?.desc ?? input.desc);
  const due = plan?.dueOnly && plan.sort ? { [plan.sort]: { exists: true } } : {};
  const result = summariseEntities(rows, {
    filter: { ...due, ...input.filter },
    ...(sort ? { sort } : {}),
    ...(sort && def ? { sortKind: def.fields.find((f) => f.name === sort)?.kind } : {}),
    desc,
    limit: input.limit,
    today,
    ...(plan?.group ? { group: plan.group } : {}),
  });
  if (!plan) return { drawer: input.drawer, rows_truncated: rowsTruncated, ...result };
  const flag = flagsOverdue(plan) && sort === plan.sort ? plan.sort : undefined;
  return {
    drawer: input.drawer,
    rows_truncated: rowsTruncated,
    view: { name: plan.name, label: plan.label, ...(plan.group ? { group_by: plan.group.field } : {}), today },
    ...result,
    entities: flag
      ? result.entities.map((e) => ({ ...e, overdue: isOverdue(firstValue(e.fields[flag]), today) }))
      : result.entities,
  };
}

export type RelatedEntry = {
  readonly key: string;
  readonly drawer: string;
  readonly title: string;
  readonly description: string | null;
  readonly reason: string;
  readonly pages: readonly { id: string; owner: string; is_own: boolean; updated_at: string }[];
};

/** Pages one link away from these keys, one entry per key, at most `limit`. */
export async function relatedFor(keys: readonly string[], limit: number, sub: string): Promise<RelatedEntry[]> {
  const wanted = [...new Set(keys.map((k) => k.trim().toLowerCase()).filter((k) => k.length > 0))];
  if (wanted.length === 0) return [];
  const data = await pageRpc("page_related", sub, { p_keys: wanted, p_limit: limit }, "Related pages failed");
  return groupByKey(asRows(data))
    .slice(0, limit)
    .map((g) => {
      const first = g.pages[0]!;
      return {
        key: g.key,
        drawer: g.drawer,
        title: first.title,
        description: first.description,
        reason: `${String(first["reason"])} (${String(first["direction"])})`,
        pages: g.pages.map((p) => ({
          id: p.id,
          owner: p.owner_handle,
          is_own: p.is_own,
          updated_at: p.updated_at,
        })),
      };
    });
}

export const findEntityTool: ToolSpec = {
  name: "find_entity",
  description:
    "Find pages by exact entity key, alias or title (any case). Returns one entry per key; your own page first, then other people's pages you may see, each with its full header, body and content_hash (needed to change your page with save_page).",
  shape: findEntitySchema.shape,
  run: async (params, ctx) => findEntity(findEntitySchema.parse(params), ctx.sub),
};

export const listEntitiesTool: ToolSpec = {
  name: "list_entities",
  description:
    "List the entities in one drawer (e.g. deals, organisations, people). filter takes exact values ({\"stage\": \"proposal\"}) or ranges on date and number fields ({\"next_date\": {\"lte\": \"today+7\"}}, {\"value\": {\"gte\": 10000}}; lt/lte/gt/gte, exists true/false; dates are YYYY-MM-DD, or today, today+N, today-N). view runs one of the drawer's list views by name (get_entity_schema lists them): people follow_up = pages with a next_date, soonest first, each flagged overdue when the date has passed; people recent_contact = last_contact newest first; deals pipeline = grouped by stage in order, then next_date. rows_truncated is true when the Engine read only the first 2000 pages (a due view or a date range keeps the oldest dates). So \"follow-ups due this week\" is view follow_up with filter {\"next_date\": {\"lte\": \"today+7\"}}. Sorting puts empty values last. Counts keys, not pages: an entity held on two people's pages is counted once. When their header fields disagree, the field shows both values and is listed under conflicts.",
  shape: listEntitiesSchema.shape,
  run: async (params, ctx) => listEntities(listEntitiesSchema.parse(params), ctx.sub),
};

export const relatedTool: ToolSpec = {
  name: "related",
  description:
    "Pages one link away from an entity key: what it links to (out) and what links to it (in), with the reason (related list, [[link]], tag). Only pages you may see.",
  shape: relatedSchema.shape,
  run: async (params, ctx) => {
    const input = relatedSchema.parse(params);
    return { key: input.key.toLowerCase(), related: await relatedFor([input.key], input.limit, ctx.sub) };
  },
};

export const entitySchemaTool: ToolSpec = {
  name: "get_entity_schema",
  description:
    "The drawers (entity types) pages are filed in: for each, the key rule, header fields, page sections, signals, which fields may change without a person's yes, and list views. Without arguments: the templates this Engine uses (chosen at setup; base is always on). save_page accepts only these drawers. Name other templates only to look at them.",
  shape: entitySchemaSchema.shape,
  run: async (params) => {
    const input = entitySchemaSchema.parse(params);
    const layout = await getLayout();
    const chosen = layout.templates;
    const schema = input.templates ? effectiveLayout(entitySchema(input.templates), layout.overlay) : layout.schema;
    return { available: TEMPLATE_NAMES, chosen: ["base", ...chosen], ...schema };
  },
};

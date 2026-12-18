import type { DrawerDef } from "../entities/templates.js";
import {
  addDays,
  compareValues,
  flagsOverdue,
  isOverdue,
  parseDay,
  runView,
  todayIso,
  viewPlans,
  type ViewGroup,
  type ViewPlan,
} from "../entities/views.js";
import { card, esc } from "./html.js";
import { cellText, fieldLabel } from "./labels.js";
import { drawerIcon, icon } from "./icons.js";
import { ENTITY_ROWS_CAP, type EntityRows, type Row } from "./store.js";

/**
 * The template list views on a drawer screen (?lv=<name>) and the Follow up
 * card on To do. Rows come from app_entity_rows (0087): the person's own
 * pages, the same as the drawer list. The rules are in entities/views.ts.
 * A due list (Follow up) and the card ask the database only for pages that
 * hold the date, oldest first, so the cap never drops the most overdue.
 */

const CUT = `<p class="hint">This list was cut at ${ENTITY_ROWS_CAP} pages; the oldest dates are kept.</p>`;
const CUT_ANY = `<p class="hint">This list was cut at ${ENTITY_ROWS_CAP} pages; the most recently changed are kept.</p>`;

/** What to ask app_entity_rows for when running this plan. */
export function rowsOptionsFor(plan: ViewPlan): { hasField?: string } {
  return plan.dueOnly && plan.sort ? { hasField: plan.sort } : {};
}

/** Rows shown in one view; the drawer list pages through the rest. */
export const VIEW_ROWS = 500;
/** The Follow up card: pages due within this many days, at most FOLLOW_UP_LIMIT. */
export const FOLLOW_UP_DAYS = 7;
export const FOLLOW_UP_LIMIT = 10;
const FOLLOW_FIELD = "next_date";

const fieldsOf = (r: Row): Readonly<Record<string, unknown>> => {
  const f = r["fields"];
  return f && typeof f === "object" && !Array.isArray(f) ? (f as Record<string, unknown>) : {};
};

/** Tabs: "All pages" then each list view. `hrefFor(null)` is the plain list. */
export function viewTabsHtml(def: DrawerDef | undefined, current: string | null, hrefFor: (lv: string | null) => string): string {
  const plans = def ? viewPlans(def) : [];
  if (plans.length === 0) return "";
  const tab = (lv: string | null, label: string) =>
    `<a href="${esc(hrefFor(lv))}"${current === lv ? ' aria-current="page"' : ""}>${esc(label)}</a>`;
  return `<nav class="tabs view-tabs" aria-label="Views">${[tab(null, "All pages"), ...plans.map((p) => tab(p.name, p.label))].join("")}</nav>`;
}

/** The columns a view shows besides the title: its sort field and the drawer's list columns, not the group field. */
function viewColumns(plan: ViewPlan, def: DrawerDef, listColumns: readonly string[]): string[] {
  const extra = plan.dueOnly && def.fields.some((f) => f.name === "next_step") ? ["next_step"] : [];
  const names = [plan.sort, ...listColumns, ...extra].filter((n): n is string => typeof n === "string");
  return [...new Set(names)].filter((n) => n !== plan.group?.field).slice(0, 4);
}

type ViewTable = {
  readonly plan: ViewPlan;
  readonly cols: readonly string[];
  readonly def: DrawerDef;
  readonly timeZone?: string;
  readonly today: string;
  readonly open: string | null;
  readonly pageHref: (id: string) => string;
};

function tableHtml(t: ViewTable, group: ViewGroup<Row>): string {
  const head = `<tr><th>Title</th>${t.cols.map((c) => `<th>${esc(fieldLabel(c))}</th>`).join("")}</tr>`;
  const body = group.rows
    .map((r) => {
      const id = String(r["id"] ?? "");
      const f = fieldsOf(r);
          const late = !group.closed && flagsOverdue(t.plan) && t.plan.sort !== undefined && isOverdue(f[t.plan.sort], t.today);
      const cls = [late ? "overdue" : "", t.open === id ? "current" : ""].filter(Boolean).join(" ");
      const badge = late ? ' <span class="badge warn">overdue</span>' : "";
      return `<tr${cls ? ` class="${cls}"` : ""}><td><a href="${esc(t.pageHref(id))}">${esc(r["title"])}</a>${badge}</td>${t.cols.map((c) => `<td>${esc(cellText(t.def.fields.find((x) => x.name === c)?.kind, f[c], t.timeZone))}</td>`).join("")}</tr>`;
    })
    .join("");
  return `<div class="table-wrap"><table class="page-table">${`<thead>${head}</thead>`}<tbody>${body}</tbody></table></div>`;
}

export type ViewPaneInput = {
  readonly plan: ViewPlan;
  readonly def: DrawerDef;
  readonly rows: EntityRows | null;
  readonly listColumns: readonly string[];
  readonly nowMs: number;
  readonly timeZone?: string;
  readonly open: string | null;
  readonly pageHref: (id: string) => string;
};

/** The list pane for one view: a table, or one collapsible table per group. */
export function viewPaneHtml(input: ViewPaneInput): string {
  if (input.rows === null) return '<p class="empty">This view could not be read just now.</p>';
  const groups = runView(input.rows.rows, input.plan, fieldsOf);
  const cut = input.rows.truncated ? (input.plan.dueOnly ? CUT : CUT_ANY) : "";
  const total = groups.reduce((n, g) => n + g.rows.length, 0);
  if (total === 0) return `${cut}<p class="empty">Nothing to show in this view.</p>`;
  const t: ViewTable = {
    plan: input.plan,
    cols: viewColumns(input.plan, input.def, input.listColumns),
    def: input.def,
    ...(input.timeZone ? { timeZone: input.timeZone } : {}),
    today: todayIso(input.nowMs, input.timeZone),
    open: input.open,
    pageHref: input.pageHref,
  };
  let left = VIEW_ROWS;
  const capped = groups.map((g) => {
    const rows = g.rows.slice(0, Math.max(0, left));
    left -= rows.length;
    return { ...g, rows, all: g.rows.length };
  }).filter((g) => g.rows.length > 0);
  const more = total > VIEW_ROWS ? `<p class="hint">Showing the first ${VIEW_ROWS}.</p>` : "";
  const hint = `<p class="hint">${esc(total)} ${total === 1 ? "page" : "pages"}${input.plan.dueOnly ? `, soonest ${esc(input.plan.sort ?? "")} first` : ""}</p>`;
  const inner = input.plan.group
    ? capped
        .map((g) => `<details class="view-group"${g.closed ? "" : " open"}><summary><span>${esc(g.label)}</span> <span class="count">${esc(g.all)}</span></summary>${tableHtml(t, g)}</details>`)
        .join("")
    : tableHtml(t, capped[0]!);
  return `${cut}${hint}${inner}${more}`;
}

// ── the Follow up card ──────────────────────────────────────────────────────

/** Drawers whose pages carry a next_date (people, organisations, deals...). */
export function followUpDrawers(drawers: readonly DrawerDef[]): DrawerDef[] {
  return drawers.filter((d) => d.fields.some((f) => f.name === FOLLOW_FIELD && f.kind === "date"));
}

/** The card asks only for pages holding next_date, oldest first. */
export const FOLLOW_UP_ROWS = { hasField: FOLLOW_FIELD } as const;

/**
 * Pages with a next_date on or before today + 7, soonest first; closed deals
 * left out. A next_date that is not a real YYYY-MM-DD date is never due.
 */
export function followUps(rows: readonly Row[], drawers: readonly DrawerDef[], nowMs: number, timeZone?: string): Row[] {
  const until = addDays(todayIso(nowMs, timeZone), FOLLOW_UP_DAYS);
  const closed = (r: Row): boolean => {
    const single = drawers.find((d) => d.id === r["drawer"])?.key_rule.anchor?.single_open;
    return single !== undefined && single.closed.includes(String(fieldsOf(r)[single.field] ?? ""));
  };
  return rows
    .filter((r) => {
      const day = parseDay(fieldsOf(r)[FOLLOW_FIELD]);
      return day !== null && day <= until && !closed(r);
    })
    .sort((a, b) => compareValues(fieldsOf(a)[FOLLOW_FIELD], fieldsOf(b)[FOLLOW_FIELD], false, "date"));
}

export function followUpCardHtml(result: EntityRows | null, drawers: readonly DrawerDef[], nowMs: number, timeZone?: string): string {
  const all = followUpDrawers(drawers);
  const href = all.some((d) => d.id === "people") ? "/app/knowledge/people?lv=follow_up" : "/app/knowledge";
  if (result === null) {
    return card(`<h2>Follow up</h2><p class="hint">This list could not be read just now. <a href="${esc(href)}">Open it</a>.</p>`);
  }
  const due = followUps(result.rows, all, nowMs, timeZone);
  const today = todayIso(nowMs, timeZone);
  const label = (id: unknown) => all.find((d) => d.id === id)?.label ?? String(id);
  const items = due
    .slice(0, FOLLOW_UP_LIMIT)
    .map((r) => {
      const date = parseDay(fieldsOf(r)[FOLLOW_FIELD]) ?? "";
      const late = isOverdue(date, today) ? ' <span class="badge warn">overdue</span>' : "";
      const step = fieldsOf(r)["next_step"];
      const stepHtml = step === undefined || step === null || step === "" ? "" : ` · ${esc(step)}`;
      return `<li>${icon(drawerIcon(String(r["drawer"])), 16)} <a href="/app/pages/${esc(r["id"])}">${esc(r["title"])}</a>${late} <span class="hint">${esc(date)} · ${esc(label(r["drawer"]))}${stepHtml}</span></li>`;
    })
    .join("");
  const more = due.length > FOLLOW_UP_LIMIT ? `<p><a href="${esc(href)}">See the people to follow up</a></p>` : "";
  return card(`<h2>Follow up <span class="count">${esc(due.length)}</span></h2><p class="hint">Pages whose next date is in the next ${FOLLOW_UP_DAYS} days or has passed.</p>${result.truncated ? CUT : ""}${
    due.length ? `<ul class="todo">${items}</ul>${more}` : "<p>Nothing here.</p>"}`);
}

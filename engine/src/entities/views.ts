import type { DrawerDef } from "./templates.js";

/**
 * Template list views, run by name.
 *
 * A drawer's `list_views` (engine/templates/entities/*.yaml) name a sort field
 * and, optionally, a field to filter on. Both the app's drawer screen and the
 * MCP list_entities tool run them with these rules:
 *
 *   - Sorting by a field puts empty values (missing, null, "") last, in
 *     either direction. Date and number fields are parsed first (parseDay,
 *     parseNumber); a value that does not parse sorts as empty.
 *   - "Today" is the Engine's time zone (ENGINE_TIME_ZONE, UTC by default).
 *   - A view with a filter field groups by that field: an enum in its value
 *     order, other values after it, "none" next, and the values that close a
 *     page (key_rule.anchor.single_open.closed, e.g. won and lost) at the end,
 *     collapsed.
 *   - A view with no filter that sorts a date oldest-first is a due list
 *     (e.g. follow_up): only pages with that date, overdue ones flagged.
 */

export type Bound = string | number;
export type Range = {
  readonly lt?: Bound;
  readonly lte?: Bound;
  readonly gt?: Bound;
  readonly gte?: Bound;
  readonly exists?: boolean;
};
export type FilterWant = string | number | boolean | Range;

export type ViewGroupBy = {
  readonly field: string;
  /** The field's plain label, for the empty group ("No stage set"). */
  readonly label: string;
  readonly order: readonly string[];
  readonly closed: readonly string[];
};

export type ViewPlan = {
  readonly name: string;
  readonly label: string;
  readonly group?: ViewGroupBy;
  readonly sort?: string;
  readonly desc: boolean;
  readonly sortKind?: string;
  readonly dueOnly: boolean;
};

export type ViewGroup<T> = {
  readonly value: string | null;
  readonly label: string;
  readonly closed: boolean;
  readonly rows: readonly T[];
};

const DAY_MS = 86_400_000;
const RELATIVE = /^today(?:([+-])(\d{1,4}))?$/;

/** "recent_contact" -> "Recent contact". */
export function viewLabel(name: string): string {
  const words = name.replace(/[_-]+/g, " ").trim();
  return words.charAt(0).toUpperCase() + words.slice(1);
}

/** True for an IANA time zone this runtime knows ("UTC", "America/Chicago"). */
export function validTimeZone(tz: string): boolean {
  if (tz.trim() === "") return false;
  try {
    new Intl.DateTimeFormat("en-CA", { timeZone: tz });
    return true;
  } catch {
    return false;
  }
}

/** ENGINE_TIME_ZONE as used: the zone, and the value refused (null when none was). */
export type TimeZoneSetting = { readonly zone: string; readonly rejected: string | null };

/** A set value that is not a real zone never stops the boot: UTC is used instead. */
export function resolveTimeZone(raw: string | undefined): TimeZoneSetting {
  const v = raw?.trim() ?? "";
  if (v === "") return { zone: "UTC", rejected: null };
  return validTimeZone(v) ? { zone: v, rejected: null } : { zone: "UTC", rejected: v };
}

/** The boot log line and the Health screen text for a refused zone, or null. */
export function timeZoneWarning(s: TimeZoneSetting): string | null {
  return s.rejected === null ? null : `ENGINE_TIME_ZONE '${s.rejected}' is not a real time zone; using UTC`;
}

/** Today's date (YYYY-MM-DD) in this time zone; UTC by default. */
export function todayIso(nowMs: number, timeZone = "UTC"): string {
  const parts = new Intl.DateTimeFormat("en-CA", { timeZone, year: "numeric", month: "2-digit", day: "2-digit" }).formatToParts(nowMs);
  const part = (t: string) => parts.find((p) => p.type === t)?.value ?? "";
  return `${part("year")}-${part("month")}-${part("day")}`;
}

// YYYY-MM-DD, optionally followed by a real time: THH:MM[:SS[.fff]][Z|±HH:MM].
const DAY_TEXT = /^(\d{4}-\d{2}-\d{2})(?:T([01]\d|2[0-3]):[0-5]\d(?::[0-5]\d(?:\.\d{1,9})?)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)?)?$/;

/**
 * A field value as a real calendar day (YYYY-MM-DD), or null. Only ISO dates
 * (or timestamps that start with one) count: "12/05/2026", "2026-12-1" and
 * "Dec 5" are not dates here, so they are never due or overdue and sort last.
 */
export function parseDay(v: unknown): string | null {
  if (typeof v !== "string") return null;
  const m = DAY_TEXT.exec(v.trim());
  const day = m?.[1];
  if (!day) return null;
  const d = new Date(`${day}T00:00:00Z`);
  return !Number.isNaN(d.getTime()) && d.toISOString().slice(0, 10) === day ? day : null;
}

const DECIMAL = /^[+-]?(?:\d+(?:\.\d+)?|\.\d+)$/;

/**
 * A number, or a decimal number written as text ("12000", "$12,000",
 * "USD 2,500.50"); else null. Hex, binary, exponents and words are not
 * numbers here (Number() would read "0x10" as 16).
 */
export function parseNumber(v: unknown): number | null {
  if (typeof v === "number") return Number.isFinite(v) ? v : null;
  if (typeof v !== "string") return null;
  const text = v.trim().replace(/^[A-Z]{3}\s*/, "").replace(/[$€£,\s]/g, "");
  if (!DECIMAL.test(text)) return null;
  const n = Number(text);
  return Number.isFinite(n) ? n : null;
}

export function addDays(iso: string, days: number): string {
  return new Date(Date.parse(`${iso}T00:00:00Z`) + days * DAY_MS).toISOString().slice(0, 10);
}

export function isBlank(v: unknown): boolean {
  return v === undefined || v === null || v === "" || (Array.isArray(v) && v.length === 0);
}

export function isOverdue(v: unknown, today: string): boolean {
  const day = parseDay(v);
  return day !== null && day < today;
}

/** The value a field sorts by: a day or number for those kinds (null when it does not parse). */
function sortValue(v: unknown, kind: string | undefined): unknown {
  if (kind === "date") return parseDay(v);
  if (kind === "number") return parseNumber(v);
  return v;
}

/**
 * Ascending or descending, with empty values last either way. With a kind,
 * dates and numbers are parsed first; one that does not parse sorts as empty.
 */
export function compareValues(a: unknown, b: unknown, desc: boolean, kind?: string): number {
  if (kind === "date" || kind === "number") {
    a = sortValue(a, kind);
    b = sortValue(b, kind);
  }
  const ae = isBlank(a);
  const be = isBlank(b);
  if (ae || be) return Number(ae) - Number(be);
  const base = typeof a === "number" && typeof b === "number" ? a - b : String(a).localeCompare(String(b));
  return desc ? -base : base;
}

/** "today", "today+7", "today-3" become dates; anything else is kept. */
function resolveBound(b: Bound, today: string): Bound {
  if (typeof b !== "string") return b;
  const m = RELATIVE.exec(b.trim().toLowerCase());
  if (!m) return b;
  const n = m[2] ? Number(m[2]) * (m[1] === "-" ? -1 : 1) : 0;
  return addDays(today, n);
}

/** -1, 0, 1, or null when the two cannot be compared (text against a number). */
function order(value: unknown, bound: Bound): number | null {
  if (typeof bound === "number") {
    const n = parseNumber(value);
    return n === null ? null : Math.sign(n - bound);
  }
  const s = typeof value === "string" ? value : typeof value === "number" ? String(value) : null;
  if (s === null) return null;
  return s < bound ? -1 : s > bound ? 1 : 0;
}

const same = (a: unknown, b: unknown): boolean => JSON.stringify(a) === JSON.stringify(b);

function inRange(value: unknown, want: Range, today: string): boolean {
  if (want.exists !== undefined && want.exists === isBlank(value)) return false;
  const checks: ReadonlyArray<readonly [Bound | undefined, (o: number) => boolean]> = [
    [want.lt, (o) => o < 0],
    [want.lte, (o) => o <= 0],
    [want.gt, (o) => o > 0],
    [want.gte, (o) => o >= 0],
  ];
  return checks.every(([bound, ok]) => {
    if (bound === undefined) return true;
    if (isBlank(value)) return false;
    const resolved = resolveBound(bound, today);
    const boundDay = parseDay(resolved);
    if (boundDay !== null) {
      const day = parseDay(value);
      return day !== null && ok(day < boundDay ? -1 : day > boundDay ? 1 : 0);
    }
    const o = order(value, resolved);
    return o !== null && ok(o);
  });
}

/** An exact value, or a range ({lte, gte, lt, gt, exists}). */
export function fieldMatches(value: unknown, want: FilterWant, today: string): boolean {
  return typeof want === "object" ? inRange(value, want, today) : same(value, want);
}

function groupBy(def: DrawerDef, field: string, values: readonly string[] | undefined): ViewGroupBy {
  const single = def.key_rule.anchor?.single_open;
  const closed = single && single.field === field ? single.closed : [];
  return { field, label: def.fields.find((f) => f.name === field)?.label ?? viewLabel(field), order: values ?? [], closed };
}

export function viewPlans(def: DrawerDef): ViewPlan[] {
  return def.list_views.map((lv) => {
    const filterField = lv.filter ? def.fields.find((f) => f.name === lv.filter) : undefined;
    const sortKind = lv.sort ? def.fields.find((f) => f.name === lv.sort)?.kind : undefined;
    const desc = lv.desc === true;
    return {
      name: lv.name,
      label: lv.label ?? viewLabel(lv.name),
      ...(lv.filter ? { group: groupBy(def, lv.filter, filterField?.values) } : {}),
      ...(lv.sort ? { sort: lv.sort } : {}),
      ...(sortKind ? { sortKind } : {}),
      desc,
      dueOnly: !lv.filter && sortKind === "date" && !desc,
    };
  });
}

export function viewPlan(def: DrawerDef, name: string): ViewPlan | undefined {
  return viewPlans(def).find((p) => p.name === name);
}

/** True when this plan's sort field should flag dates before today. */
export function flagsOverdue(plan: ViewPlan): boolean {
  return plan.sortKind === "date" && !plan.desc;
}

/** Group rank: enum order, then other values, then none, then closed values. */
export function groupRank(g: ViewGroupBy, value: unknown): number {
  const v = isBlank(value) ? null : String(value);
  if (v !== null && g.closed.includes(v)) return 3_000 + g.closed.indexOf(v);
  if (v === null) return 2_000;
  const at = g.order.indexOf(v);
  return at >= 0 ? at : 1_000;
}

function groupLabel(g: ViewGroupBy, value: string | null): string {
  return value === null ? `No ${g.label.toLowerCase()} set` : viewLabel(value);
}

/** Run a view over rows: one group (no group field) or one per value, in order. */
export function runView<T>(
  rows: readonly T[],
  plan: ViewPlan,
  fieldsOf: (row: T) => Readonly<Record<string, unknown>>,
): ViewGroup<T>[] {
  const sortField = plan.sort;
  const kept = plan.dueOnly && sortField ? rows.filter((r) => !isBlank(fieldsOf(r)[sortField])) : rows;
  const sorted = sortField
    ? [...kept].sort((a, b) => compareValues(fieldsOf(a)[sortField], fieldsOf(b)[sortField], plan.desc, plan.sortKind))
    : [...kept];
  const g = plan.group;
  if (!g) return [{ value: null, label: "", closed: false, rows: sorted }];
  const valueOf = (r: T): string | null => {
    const v = fieldsOf(r)[g.field];
    return isBlank(v) ? null : String(v);
  };
  const values = [...new Set(sorted.map(valueOf))].sort(
    (a, b) => groupRank(g, a) - groupRank(g, b) || String(a).localeCompare(String(b)),
  );
  return values.map((value) => ({
    value,
    label: groupLabel(g, value),
    // The group with no value is closed by default, like the values that close a page.
    closed: value === null || g.closed.includes(value),
    rows: sorted.filter((r) => valueOf(r) === value),
  }));
}

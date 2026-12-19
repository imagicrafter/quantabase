import { effectiveLayout } from "./layout.js";
import {
  MAX_HOUSE_STYLE, MAX_LAYOUT_CHARS, isPlain, PROTECTED_FIELDS, PROTECTED_SECTIONS, RESERVED_IDS, overlaySchema,
  type Overlay, type OverlayEdit, type OverlayShelf,
} from "./layout-schema.js";
import { fallbackPrefix, keyPrefix, loadTemplates, templateSchema, type DrawerDef, type EntitySchema } from "./templates.js";

/**
 * The rules a layout must pass before it is stored (and the plain reasons
 * when it does not). Pure: the facts about the pages come in as `usage`.
 * Any problem refuses the WHOLE save; nothing half-saves. The database
 * checks the ones it can see (size, shape, stale version, shelves and fields
 * that hold data, owner only); the merged-schema check lives here because
 * only the Engine can run it (migration 0106).
 */

/** What the pages hold right now (engine_layout_usage, 0106). */
export type Usage = {
  readonly drawers: Readonly<Record<string, number>>;
  readonly fields: Readonly<Record<string, readonly string[]>>;
};

export const NO_USAGE: Usage = { drawers: {}, fields: {} };

export type CheckInput = {
  /** The shipped schema for the chosen templates (before the overlay). */
  readonly shipped: EntitySchema;
  readonly previous: Overlay;
  readonly next: Overlay;
  readonly usage: Usage;
  /** Icon names the app can draw; absent: not checked here. */
  readonly icons?: ReadonlySet<string>;
  readonly houseStyle?: string;
};

const lower = (s: string) => s.toLowerCase();

/** Every id and key prefix any shipped template uses (chosen or not): an owner shelf may take none. */
export function shippedNames(): ReadonlySet<string> {
  const out = new Set<string>();
  for (const t of loadTemplates().values()) {
    for (const d of t.drawers) {
      out.add(d.id);
      for (const p of [keyPrefix(d), fallbackPrefix(d)]) if (p) out.add(p);
    }
  }
  return out;
}

const dup = (names: readonly string[]): string[] => names.filter((n, i) => names.findIndex((m) => lower(m) === lower(n)) !== i);

function shelfProblems(s: OverlayShelf, taken: ReadonlySet<string>, input: CheckInput): string[] {
  const at = `Shelf "${s.id}"`;
  const out: string[] = [];
  if (RESERVED_IDS.has(s.id)) out.push(`${at}: "${s.id}" is a word the app uses in its addresses. Pick another id.`);
  if (taken.has(s.id)) out.push(`${at}: "${s.id}" is already a shelf or a key prefix. Pick another id.`);
  if (input.icons && s.icon && !input.icons.has(s.icon)) out.push(`${at}: there is no icon called "${s.icon}".`);
  out.push(...dup(s.fields.map((f) => f.name)).map((n) => `${at}: the field "${n}" is there twice.`));
  out.push(...dup(s.sections).map((n) => `${at}: the section "${n}" is there twice.`));
  out.push(...dup(s.list_views.map((v) => v.name)).map((n) => `${at}: the view "${n}" is there twice.`));
  const names = new Set(s.fields.map((f) => f.name));
  out.push(...(s.curator_auto ?? []).filter((n) => !names.has(n)).map((n) => `${at}: "${n}" is not a field of this shelf.`));
  return out;
}

const KEEP_ON_FROZEN: ReadonlySet<string> = new Set(["label", "field_labels", "view_labels"]);

function hidingProblems(d: DrawerDef, e: OverlayEdit): string[] {
  const used = new Set([
    ...d.list_views.flatMap((v) => [v.filter, v.sort]),
    ...(e.add_views ?? []).flatMap((v) => [v.filter, v.sort]),
    d.key_rule.anchor?.field,
    d.key_rule.anchor?.single_open?.field,
  ]);
  const fields = (e.hide_fields ?? []).flatMap((n) => {
    if (!d.fields.some((f) => f.name === n) && !(e.add_fields ?? []).some((f) => f.name === n)) return [`${d.label}: there is no field "${n}" to hide.`];
    if (PROTECTED_FIELDS.has(n) || used.has(n)) return [`${d.label}: the field "${n}" is used by the Engine (a list, a link or follow-ups) and cannot be hidden.`];
    return [];
  });
  const sections = (e.hide_sections ?? []).flatMap((n) => {
    if (!d.sections.some((s) => lower(s) === lower(n))) return [`${d.label}: there is no section "${n}" to hide.`];
    return PROTECTED_SECTIONS.has(lower(n)) ? [`${d.label}: the section "${n}" holds dated lines and cannot be hidden.`] : [];
  });
  return [...fields, ...sections];
}

function editProblems(d: DrawerDef, e: OverlayEdit): string[] {
  const at = d.label;
  const frozen = d.key_rule.kind === "source_id";
  if (frozen) {
    const bad = Object.keys(e).filter((k) => !KEEP_ON_FROZEN.has(k));
    if (bad.length > 0) return [`${at}: this shelf's page shape is fixed; only its names on screen can change (not ${bad.join(", ")}).`];
  }
  const have = new Set(d.fields.map((f) => f.name));
  const out: string[] = [];
  out.push(...(e.add_fields ?? []).filter((f) => have.has(f.name)).map((f) => `${at}: the field "${f.name}" already exists.`));
  out.push(...dup((e.add_fields ?? []).map((f) => f.name)).map((n) => `${at}: the field "${n}" is added twice.`));
  out.push(...Object.keys(e.field_labels ?? {}).filter((n) => !have.has(n)).map((n) => `${at}: no field "${n}" to rename.`));
  out.push(...Object.keys(e.view_labels ?? {}).filter((n) => !d.list_views.some((v) => v.name === n)).map((n) => `${at}: no view "${n}" to rename.`));
  const secs = d.sections.map(lower);
  out.push(...(e.add_sections ?? []).filter((s) => secs.includes(lower(s.name))).map((s) => `${at}: the section "${s.name}" already exists.`));
  out.push(...(e.add_sections ?? []).filter((s) => s.after && !secs.includes(lower(s.after)) && !(e.add_sections ?? []).some((a) => lower(a.name) === lower(s.after as string)))
    .map((s) => `${at}: no section "${s.after}" to put "${s.name}" after.`));
  const later = new Set([...secs, ...(e.add_sections ?? []).map((s) => lower(s.name))]);
  out.push(...(e.section_order ?? []).filter((n) => !later.has(lower(n))).map((n) => `${at}: no section "${n}" to put in order.`));
  out.push(...dup((e.add_views ?? []).map((v) => v.name)).map((n) => `${at}: the view "${n}" is added twice.`));
  out.push(...hidingProblems(d, e));
  return out;
}

function viewRefProblems(d: DrawerDef): string[] {
  const names = new Set(d.fields.map((f) => f.name));
  return d.list_views.flatMap((v) =>
    [v.filter, v.sort].filter((n): n is string => n !== undefined && !names.has(n)).map((n) => `${d.label}: the view "${v.name}" uses "${n}", which is not a field here.`));
}

/** What the pages hold: no removed shelf with pages, no in-use field changed or dropped. */
function dataProblems(prev: Overlay, next: Overlay, usage: Usage): string[] {
  const out: string[] = [];
  const kept = new Map((next.shelves ?? []).map((s) => [s.id, s]));
  for (const old of prev.shelves ?? []) {
    const now = kept.get(old.id);
    const pages = usage.drawers[old.id] ?? 0;
    if (!now) {
      if (pages > 0) out.push(`The shelf "${old.label}" holds ${pages} page${pages === 1 ? "" : "s"} and cannot be removed.`);
      continue;
    }
    const inUse = new Set(usage.fields[old.id] ?? []);
    for (const f of old.fields.filter((x) => inUse.has(x.name))) {
      const after = now.fields.find((x) => x.name === f.name);
      if (!after) out.push(`${old.label}: the field "${f.name}" holds values on pages and cannot be removed. Hide it instead.`);
      else if (after.kind !== f.kind) out.push(`${old.label}: the field "${f.name}" holds values, so its kind cannot change.`);
    }
  }
  for (const [id, e] of Object.entries(prev.edits ?? {})) {
    const inUse = new Set(usage.fields[id] ?? []);
    const after = next.edits?.[id];
    for (const f of (e.add_fields ?? []).filter((x) => inUse.has(x.name))) {
      const now = (after?.add_fields ?? []).find((x) => x.name === f.name);
      if (!now) out.push(`${id}: the field "${f.name}" holds values on pages and cannot be removed. Hide it instead.`);
      else if (now.kind !== f.kind) out.push(`${id}: the field "${f.name}" holds values, so its kind cannot change.`);
    }
  }
  return out;
}

function zodLines(label: string, issues: readonly { path: PropertyKey[]; message: string }[]): string[] {
  return issues.slice(0, 8).map((i) => `${label}${i.path.length ? ` (${i.path.join(" > ")})` : ""}: ${i.message}`);
}

/** Plain reasons the layout may not be saved, one per line; empty means it may. */
export function layoutProblems(input: CheckInput): string[] {
  const { next } = input;
  const parsed = overlaySchema.safeParse(next);
  if (!parsed.success) return zodLines("The layout", parsed.error.issues);
  const out: string[] = [];
  if (JSON.stringify(next).length > MAX_LAYOUT_CHARS) out.push("The layout is too large.");
  if ((input.houseStyle ?? "").length > MAX_HOUSE_STYLE) out.push(`The house style is over ${MAX_HOUSE_STYLE} characters.`);
  if (!isPlain(input.houseStyle ?? "")) out.push("The house style is plain words: no < > { } backticks, backslashes or line breaks.");
  const taken = shippedNames();
  const ids = (next.shelves ?? []).map((s) => s.id);
  out.push(...dup(ids).map((n) => `The shelf id "${n}" is used twice.`));
  for (const s of next.shelves ?? []) out.push(...shelfProblems(s, taken, input));
  const base = effectiveLayout(input.shipped, { shelves: next.shelves ?? [] });
  for (const [id, e] of Object.entries(next.edits ?? {})) {
    const d = base.drawers.find((x) => x.id === id);
    out.push(...(d ? editProblems(d, e) : [`There is no shelf "${id}" to change.`]));
  }
  out.push(...dataProblems(input.previous, next, input.usage));
  if (out.length > 0) return out;
  const merged = effectiveLayout(input.shipped, next);
  out.push(...merged.drawers.flatMap(viewRefProblems));
  const whole = templateSchema.safeParse({ name: "layout", label: "Layout", description: "The merged layout", drawers: merged.drawers });
  return whole.success ? out : [...out, ...zodLines("The merged layout", whole.error.issues)];
}

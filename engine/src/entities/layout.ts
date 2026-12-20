import type { DrawerDef, EntitySchema } from "./templates.js";
import type { Overlay, OverlayEdit, OverlayField, OverlayShelf } from "./layout-schema.js";

/**
 * The effective layout: the shipped templates the Engine uses, plus what the
 * owner changed on top (the overlay, stored by migration 0106). ONE pure
 * function; every reader of templates takes its schema from here, so a new
 * release's template changes still arrive for everything the owner did not
 * touch. With an empty overlay the answer is the shipped schema itself.
 *
 * The merge is lenient on purpose (an edit for a shelf that is gone is
 * skipped): the strict rules are layout-check.ts, run before anything is
 * stored. Nothing here changes its inputs.
 */

type FieldDef = DrawerDef["fields"][number];
type ViewDef = DrawerDef["list_views"][number];

const same = (a: string, b: string): boolean => a.toLowerCase() === b.toLowerCase();

/** The plain `key_rule` text of an owner shelf: generated here, never typed by the owner. */
export function shelfKeyText(id: string): string {
  return `${id}: followed by a short lower-case name, e.g. ${id}:first-one.`;
}

const fieldOf = (f: OverlayField): FieldDef => ({
  name: f.name,
  kind: f.kind,
  ...(f.values ? { values: [...f.values] } : {}),
  ...(f.label ? { label: f.label } : {}),
});

const viewOf = (v: OverlayShelf["list_views"][number]): ViewDef => ({
  name: v.name,
  ...(v.filter ? { filter: v.filter } : {}),
  ...(v.sort ? { sort: v.sort } : {}),
  ...(v.desc !== undefined ? { desc: v.desc } : {}),
  ...(v.label ? { label: v.label } : {}),
});

/** A shelf the owner made: a slug key, curator behaviour fixed by code. */
function shelfDrawer(s: OverlayShelf): DrawerDef {
  const auto = new Set(s.curator_auto ?? []);
  const names = s.fields.map((f) => f.name);
  return {
    id: s.id,
    label: s.label,
    key_rule: { kind: "slug", text: shelfKeyText(s.id) },
    ...(s.icon ? { icon: s.icon } : {}),
    fields: s.fields.map(fieldOf),
    sections: [...s.sections],
    signals: s.when ? [s.when] : [],
    update_rules: { auto: names.filter((n) => auto.has(n)), needs_yes: names.filter((n) => !auto.has(n)) },
    curator: { new_page: "auto" },
    list_views: s.list_views.map(viewOf),
  };
}

function fieldsAfter(d: DrawerDef, e: OverlayEdit): FieldDef[] {
  const hidden = new Set(e.hide_fields ?? []);
  const labels = e.field_labels ?? {};
  const kept = d.fields
    .filter((f) => !hidden.has(f.name))
    .map((f) => (labels[f.name] ? { ...f, label: labels[f.name] as string } : f));
  const have = new Set(d.fields.map((f) => f.name));
  return [...kept, ...(e.add_fields ?? []).filter((f) => !have.has(f.name) && !hidden.has(f.name)).map(fieldOf)];
}

function sectionsAfter(d: DrawerDef, e: OverlayEdit): string[] {
  const hidden = (e.hide_sections ?? []).map((h) => h.toLowerCase());
  let out = d.sections.filter((s) => !hidden.includes(s.toLowerCase()));
  for (const add of e.add_sections ?? []) {
    if (out.some((s) => same(s, add.name))) continue;
    const at = add.after ? out.findIndex((s) => same(s, add.after as string)) : -1;
    out = at >= 0 ? [...out.slice(0, at + 1), add.name, ...out.slice(at + 1)] : [...out, add.name];
  }
  const order = e.section_order ?? [];
  const first = order.flatMap((n) => out.filter((s) => same(s, n)));
  return order.length > 0 ? [...first, ...out.filter((s) => !first.includes(s))] : out;
}

function viewsAfter(d: DrawerDef, e: OverlayEdit): ViewDef[] {
  const labels = e.view_labels ?? {};
  const have = new Set(d.list_views.map((v) => v.name));
  return [
    ...d.list_views.map((v) => (labels[v.name] ? { ...v, label: labels[v.name] as string } : v)),
    ...(e.add_views ?? []).filter((v) => !have.has(v.name)).map(viewOf),
  ];
}

function editDrawer(d: DrawerDef, e: OverlayEdit | undefined): DrawerDef {
  if (!e) return d;
  const fields = fieldsAfter(d, e);
  const names = new Set(fields.map((f) => f.name));
  const added = (e.add_fields ?? []).map((f) => f.name).filter((n) => !d.fields.some((f) => f.name === n));
  const auto = new Set(e.curator_auto ?? []);
  return {
    ...d,
    label: e.label ?? d.label,
    fields,
    sections: sectionsAfter(d, e),
    signals: e.when ? [...d.signals, e.when] : d.signals,
    update_rules: {
      auto: [...d.update_rules.auto.filter((n) => names.has(n)), ...added.filter((n) => auto.has(n))],
      needs_yes: [...d.update_rules.needs_yes.filter((n) => names.has(n)), ...added.filter((n) => !auto.has(n))],
    },
    list_views: viewsAfter(d, e),
  };
}

export function effectiveLayout(shipped: EntitySchema, overlay: Overlay): EntitySchema {
  const shelves = overlay.shelves ?? [];
  const edits = overlay.edits ?? {};
  if (shelves.length === 0 && Object.keys(edits).length === 0) return shipped;
  const taken = new Set(shipped.drawers.map((d) => d.id));
  const own = shelves.filter((s) => !taken.has(s.id)).map(shelfDrawer);
  return { ...shipped, drawers: [...shipped.drawers, ...own].map((d) => editDrawer(d, edits[d.id])) };
}

/** The shelf ids the owner made (the ones no shipped template has). */
export const ownShelfIds = (overlay: Overlay): ReadonlySet<string> => new Set((overlay.shelves ?? []).map((s) => s.id));

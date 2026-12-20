import { effectiveLayout } from "./layout.js";
import type { Overlay } from "./layout-schema.js";
import type { DrawerDef, EntitySchema } from "./templates.js";

type FieldDef = DrawerDef["fields"][number];

/**
 * What a layout change does, in people's words, one line each:
 * "New shelf: Risks", "Projects: new field Budget", "Projects: Notes hidden
 * from new writing". Pure: it compares the two merged layouts, so every kind
 * of change (a shelf, a field, a section, a name) is described the same way.
 */

const label = (f: FieldDef): string => f.label ?? f.name;
const byName = <T extends { name: string }>(list: readonly T[]): Map<string, T> => new Map(list.map((x) => [x.name, x]));
const lower = (s: string): string => s.toLowerCase();

function fieldLines(a: DrawerDef, b: DrawerDef): string[] {
  const before = byName(a.fields);
  const after = byName(b.fields);
  const at = b.label;
  return [
    ...b.fields.filter((f) => !before.has(f.name)).map((f) => `${at}: new field ${label(f)}`),
    ...a.fields.filter((f) => !after.has(f.name)).map((f) => `${at}: ${label(f)} hidden from new writing`),
    ...b.fields.flatMap((f) => {
      const old = before.get(f.name);
      return old && label(old) !== label(f) ? [`${at}: the field ${label(old)} now shows as "${label(f)}"`] : [];
    }),
  ];
}

function sectionLines(a: DrawerDef, b: DrawerDef): string[] {
  const before = new Set(a.sections.map(lower));
  const after = new Set(b.sections.map(lower));
  const kept = (d: DrawerDef, other: Set<string>) => d.sections.filter((s) => other.has(lower(s))).map(lower);
  const moved = kept(a, after).join("|") !== kept(b, before).join("|");
  return [
    ...b.sections.filter((s) => !before.has(lower(s))).map((s) => `${b.label}: new section ${s}`),
    ...a.sections.filter((s) => !after.has(lower(s))).map((s) => `${b.label}: ${s} hidden from new writing`),
    ...(moved ? [`${b.label}: sections in a new order`] : []),
  ];
}

function viewLines(a: DrawerDef, b: DrawerDef): string[] {
  const before = byName(a.list_views);
  return b.list_views.flatMap((v) => {
    const old = before.get(v.name);
    if (!old) return [`${b.label}: new list ${v.label ?? v.name}`];
    return (old.label ?? old.name) !== (v.label ?? v.name) ? [`${b.label}: the list ${old.label ?? old.name} now shows as "${v.label ?? v.name}"`] : [];
  });
}

/** The "when to make a page" sentence an overlay holds for a shelf. */
export function whenOf(o: Overlay, id: string): string {
  return o.edits?.[id]?.when ?? o.shelves?.find((s) => s.id === id)?.when ?? "";
}

function shelfLines(a: DrawerDef, b: DrawerDef, before: Overlay, after: Overlay): string[] {
  return [
    ...(a.label !== b.label ? [`${a.label}: now called ${b.label}`] : []),
    ...(whenOf(before, a.id) !== whenOf(after, a.id) ? [`${b.label}: the "when to make a page" line changes`] : []),
    ...fieldLines(a, b),
    ...sectionLines(a, b),
    ...viewLines(a, b),
  ];
}

export function describeChanges(shipped: EntitySchema, before: Overlay, after: Overlay): string[] {
  const a = new Map(effectiveLayout(shipped, before).drawers.map((d) => [d.id, d]));
  const b = new Map(effectiveLayout(shipped, after).drawers.map((d) => [d.id, d]));
  const added = [...b.values()].filter((d) => !a.has(d.id)).map((d) => `New shelf: ${d.label}`);
  const removed = [...a.values()].filter((d) => !b.has(d.id)).map((d) => `Shelf removed: ${d.label}`);
  const changed = [...b.values()].flatMap((d) => {
    const old = a.get(d.id);
    return old ? shelfLines(old, d, before, after) : [];
  });
  return [...added, ...removed, ...changed];
}

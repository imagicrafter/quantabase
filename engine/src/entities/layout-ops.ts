import { effectiveLayout } from "./layout.js";
import { viewLabel } from "./views.js";
import { isPlain, NAME_PATTERN, SHELF_ID, type Overlay, type OverlayEdit, type OverlayField } from "./layout-schema.js";
import type { DrawerDef, EntitySchema } from "./templates.js";

/**
 * One change from the Layouts screen's forms, applied to the current overlay:
 * pure, and the result is only a proposal (layout-check.ts decides whether it
 * may be saved). A form that is wrong in a way a person can fix gives plain
 * lines back instead; what they typed stays in the form.
 */

export type Form = Readonly<Record<string, string>>;
export type OpResult = { readonly ok: true; readonly overlay: Overlay } | { readonly ok: false; readonly errors: readonly string[] };

export const OPS = [
  "add-shelf", "remove-shelf", "names", "labels", "add-field", "hide-field", "show-field",
  "add-section", "hide-section", "show-section", "section-up", "section-down", "add-view", "reset", "house-style",
] as const;
export type Op = (typeof OPS)[number];

const fail = (...errors: string[]): OpResult => ({ ok: false, errors });
const good = (overlay: Overlay): OpResult => ({ ok: true, overlay });
const lower = (s: string): string => s.toLowerCase();
const text = (f: Form, k: string): string => (f[k] ?? "").trim();

const isEmpty = (v: unknown): boolean =>
  v === undefined || v === "" || (Array.isArray(v) && v.length === 0) ||
  (typeof v === "object" && v !== null && !Array.isArray(v) && Object.keys(v).length === 0);

/** An object without its empty parts, so a layout holds only what was really changed. */
function clean<T extends object>(o: T): T {
  return Object.fromEntries(Object.entries(o).filter(([, v]) => !isEmpty(v))) as T;
}

function withEdit(o: Overlay, id: string, e: OverlayEdit): Overlay {
  const others = Object.fromEntries(Object.entries(o.edits ?? {}).filter(([k]) => k !== id));
  const mine = clean(e);
  return clean({ ...o, edits: isEmpty(mine) ? others : { ...others, [id]: mine } });
}

const editOf = (o: Overlay, id: string): OverlayEdit => o.edits?.[id] ?? {};
const ownShelf = (o: Overlay, id: string) => (o.shelves ?? []).find((s) => s.id === id);

/** "Project budget" -> "project_budget": the stored name of a field or list. Empty when there is no letter to start with. */
export function slugOf(s: string): string {
  const slug = s.toLowerCase().replace(/[^a-z0-9]+/g, "_").replace(/^_+|_+$/g, "").slice(0, 40);
  return /^[a-z]/.test(slug) ? slug : "";
}

const plainLabel = (s: string, what: string): string[] =>
  s.length === 0 || s.length > 40 || !isPlain(s) ? [`${what} must be plain words, 1 to 40 characters (no < > { } \` or \\).`] : [];

const sectionErrors = (s: string): string[] =>
  s.length > 0 && s.length <= 60 && NAME_PATTERN.test(s) ? [] : ["A section name is plain words and numbers, up to 60 characters."];

const WHEN_ERROR = 'The "when to make a page" line is plain words, up to 200 characters.';
const whenErrors = (s: string): string[] => (s.length > 200 || !isPlain(s) ? [WHEN_ERROR] : []);

/** The shelf as the shipped templates and the owner's own shelves have it, before any edit. */
export function baseShelf(shipped: EntitySchema, overlay: Overlay, id: string): DrawerDef | undefined {
  return effectiveLayout(shipped, { shelves: overlay.shelves ?? [] }).drawers.find((d) => d.id === id);
}

/** The shelf as people see it now. */
export function currentShelf(shipped: EntitySchema, overlay: Overlay, id: string): DrawerDef | undefined {
  return effectiveLayout(shipped, overlay).drawers.find((d) => d.id === id);
}

// ── a shelf's name and its "when" line ──────────────────────────────────────

function names(o: Overlay, id: string, f: Form): OpResult {
  const label = text(f, "label");
  const when = text(f, "when");
  const own = ownShelf(o, id);
  const errors = [...(label ? plainLabel(label, "The shelf name") : own ? ["A shelf needs a name."] : []), ...whenErrors(when)];
  if (errors.length > 0) return { ok: false, errors };
  if (own) {
    const shelves = (o.shelves ?? []).map((s) => (s.id === id ? clean({ ...s, label, when: when || undefined }) : s));
    return good({ ...o, shelves });
  }
  return good(withEdit(o, id, { ...editOf(o, id), label: label || undefined, when: when || undefined }));
}

// ── names on screen for fields and lists ────────────────────────────────────

function relabel<T extends { name: string; label?: string | undefined }>(items: readonly T[], f: Form, prefix: string): T[] {
  return items.map((x) => {
    const v = f[`${prefix}${x.name}`];
    if (v === undefined) return x;
    const rest = Object.fromEntries(Object.entries(x).filter(([k]) => k !== "label"));
    return (v.trim() ? { ...rest, label: v.trim() } : rest) as T;
  });
}

function labelMap(base: readonly { name: string; label?: string | undefined }[], current: Readonly<Record<string, string>> | undefined, f: Form, prefix: string) {
  const next: Record<string, string> = { ...(current ?? {}) };
  for (const x of base) {
    const v = f[`${prefix}${x.name}`];
    if (v === undefined) continue;
    const typed = v.trim();
    if (typed === "" || typed === (x.label ?? x.name) || typed === (x.label ?? viewLabel(x.name))) delete next[x.name];
    else next[x.name] = typed;
  }
  return next;
}

function labels(shipped: EntitySchema, o: Overlay, id: string, f: Form): OpResult {
  const base = baseShelf(shipped, o, id);
  if (!base) return fail("That shelf does not exist.");
  const typed = Object.entries(f).filter(([k]) => k.startsWith("field.") || k.startsWith("view."));
  const errors = typed.flatMap(([k, v]) => (v.trim() ? plainLabel(v.trim(), `The name for ${k.split(".")[1]}`) : []));
  if (errors.length > 0) return { ok: false, errors };
  const e = editOf(o, id);
  return good(withEdit(o, id, {
    ...e,
    field_labels: labelMap(base.fields, e.field_labels, f, "field."),
    view_labels: labelMap(base.list_views, e.view_labels, f, "view."),
    add_fields: relabel((e.add_fields ?? []) as OverlayField[], f, "field."),
    add_views: relabel(e.add_views ?? [], f, "view."),
  }));
}

// ── adding fields, sections and lists ───────────────────────────────────────

const KINDS = new Set(["text", "date", "number", "enum", "url", "email"]);

function choicesOf(raw: string): string[] {
  return raw.split(/[,\n]/).map((s) => s.trim()).filter((s) => s.length > 0);
}

function addField(o: Overlay, id: string, f: Form): OpResult {
  const label = text(f, "label");
  const kind = text(f, "kind");
  const name = slugOf(label);
  const values = kind === "enum" ? choicesOf(f["choices"] ?? "") : [];
  const errors = [
    ...plainLabel(label, "The field name"),
    ...(label && !name ? ["The field name needs a letter to start with."] : []),
    ...(KINDS.has(kind) ? [] : ["Pick what kind of value the field holds."]),
    ...(kind === "enum" && values.length === 0 ? ["A choice field needs its choices, separated by commas."] : []),
    ...values.filter((v) => !/^[A-Za-z0-9][A-Za-z0-9 _/-]{0,39}$/.test(v)).map((v) => `The choice "${v}" is plain words and numbers, up to 40 characters.`),
  ];
  if (errors.length > 0) return { ok: false, errors };
  const e = editOf(o, id);
  const field: OverlayField = { name, kind: kind as OverlayField["kind"], label, ...(kind === "enum" ? { values } : {}) };
  return good(withEdit(o, id, {
    ...e,
    add_fields: [...(e.add_fields ?? []), field],
    curator_auto: f["auto"] === "1" ? [...(e.curator_auto ?? []), name] : e.curator_auto,
  }));
}

function addSection(o: Overlay, id: string, f: Form): OpResult {
  const name = text(f, "name");
  const after = text(f, "after");
  const errors = sectionErrors(name);
  if (errors.length > 0) return { ok: false, errors };
  const e = editOf(o, id);
  return good(withEdit(o, id, { ...e, add_sections: [...(e.add_sections ?? []), { name, ...(after ? { after } : {}) }] }));
}

function addView(o: Overlay, id: string, f: Form): OpResult {
  const label = text(f, "label");
  const name = slugOf(label);
  const errors = [...plainLabel(label, "The list name"), ...(label && !name ? ["The list name needs a letter to start with."] : [])];
  if (errors.length > 0) return { ok: false, errors };
  const e = editOf(o, id);
  const view = { name, label, ...(text(f, "filter") ? { filter: text(f, "filter") } : {}), ...(text(f, "sort") ? { sort: text(f, "sort") } : {}), ...(f["desc"] === "1" ? { desc: true } : {}) };
  return good(withEdit(o, id, { ...e, add_views: [...(e.add_views ?? []), view] }));
}

// ── hiding, showing and moving ──────────────────────────────────────────────

function hideField(o: Overlay, id: string, name: string, hide: boolean): OpResult {
  const e = editOf(o, id);
  const rest = (e.hide_fields ?? []).filter((n) => n !== name);
  return good(withEdit(o, id, { ...e, hide_fields: hide ? [...rest, name] : rest }));
}

/** A section the owner added is taken away; a shipped one is hidden from new writing (the pages keep their text). */
function hideSection(o: Overlay, id: string, name: string, hide: boolean): OpResult {
  const e = editOf(o, id);
  if (!hide) return good(withEdit(o, id, { ...e, hide_sections: (e.hide_sections ?? []).filter((n) => lower(n) !== lower(name)) }));
  if ((e.add_sections ?? []).some((s) => lower(s.name) === lower(name))) {
    return good(withEdit(o, id, {
      ...e,
      add_sections: (e.add_sections ?? []).filter((s) => lower(s.name) !== lower(name)).map((s) => (s.after && lower(s.after) === lower(name) ? { name: s.name } : s)),
      section_order: (e.section_order ?? []).filter((n) => lower(n) !== lower(name)),
    }));
  }
  return good(withEdit(o, id, { ...e, hide_sections: [...(e.hide_sections ?? []), name] }));
}

function moveSection(shipped: EntitySchema, o: Overlay, id: string, name: string, step: -1 | 1): OpResult {
  const now = currentShelf(shipped, o, id)?.sections ?? [];
  const at = now.findIndex((s) => lower(s) === lower(name));
  const to = at + step;
  if (at < 0 || to < 0 || to >= now.length) return good(o);
  const order = [...now];
  [order[at], order[to]] = [order[to] as string, order[at] as string];
  return good(withEdit(o, id, { ...editOf(o, id), section_order: order }));
}

// ── shelves ─────────────────────────────────────────────────────────────────

function addShelf(o: Overlay, f: Form): OpResult {
  const id = text(f, "id");
  const label = text(f, "label");
  const when = text(f, "when");
  const icon = text(f, "icon");
  const sections = (f["sections"] ?? "").split("\n").map((s) => s.trim()).filter((s) => s.length > 0);
  const errors = [
    ...(SHELF_ID.test(id) ? [] : ["The shelf id is 2 to 40 lower-case letters or hyphens (no digits or spaces)."]),
    ...plainLabel(label, "The shelf name"),
    ...whenErrors(when),
    ...(sections.length === 0 ? ["A shelf needs at least one section."] : sections.flatMap(sectionErrors)),
  ];
  if (errors.length > 0) return { ok: false, errors };
  const shelf = { id, label, ...(icon ? { icon } : {}), ...(when ? { when } : {}), fields: [], sections, list_views: [] };
  return good({ ...o, shelves: [...(o.shelves ?? []), shelf] });
}

function removeShelf(o: Overlay, id: string): OpResult {
  if (!ownShelf(o, id)) return fail("Only a shelf you made can be removed.");
  return good(withEdit({ ...o, shelves: (o.shelves ?? []).filter((s) => s.id !== id) }, id, {}));
}

/** Apply one form to the overlay. */
export function applyOp(shipped: EntitySchema, overlay: Overlay, op: Op, id: string, f: Form): OpResult {
  switch (op) {
    case "add-shelf": return addShelf(overlay, f);
    case "remove-shelf": return removeShelf(overlay, id);
    case "reset": return good({});
    case "house-style": return good(overlay);
    case "names": return names(overlay, id, f);
    case "labels": return labels(shipped, overlay, id, f);
    case "add-field": return addField(overlay, id, f);
    case "hide-field": return hideField(overlay, id, text(f, "name"), true);
    case "show-field": return hideField(overlay, id, text(f, "name"), false);
    case "add-section": return addSection(overlay, id, f);
    case "hide-section": return hideSection(overlay, id, text(f, "name"), true);
    case "show-section": return hideSection(overlay, id, text(f, "name"), false);
    case "section-up": return moveSection(shipped, overlay, id, text(f, "name"), -1);
    case "section-down": return moveSection(shipped, overlay, id, text(f, "name"), 1);
    case "add-view": return addView(overlay, id, f);
  }
}

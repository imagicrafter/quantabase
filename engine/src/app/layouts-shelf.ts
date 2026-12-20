import { currentShelf, baseShelf, type Form, type Op } from "../entities/layout-ops.js";
import type { Current } from "../entities/layout-service.js";
import { PROTECTED_FIELDS, PROTECTED_SECTIONS, type OverlayEdit } from "../entities/layout-schema.js";
import type { DrawerDef, EntitySchema } from "../entities/templates.js";
import { viewLabel } from "../entities/views.js";
import { card, esc, hidden, postForm } from "./html.js";

/**
 * One shelf's page on the Layouts screen: its names, fields, sections and
 * lists, each change its own small form (no script). A refused change shows
 * its reasons above and keeps what the person typed in that form. An
 * administrator who is not the Engine owner sees the same page with no forms.
 * Row actions are small and quiet and sit on one line; each form's one main
 * action is the solid button.
 */

export const SCOPE = "layouts";
export type Failed = { readonly op: Op; readonly form: Form; readonly errors: readonly string[] };

export const KIND_WORDS: Readonly<Record<string, string>> = {
  text: "Text", date: "Date", number: "Number", enum: "One of a list", url: "Web link", email: "Email address", key: "Link to another page",
};

type FieldDef = DrawerDef["fields"][number];
/** What people read now: the label if there is one, else the name in plain words. */
export const fieldName = (f: FieldDef): string => f.label ?? viewLabel(f.name);

/** The error lines of a refused change, as written, one per line. */
export function errorsCard(lines: readonly string[]): string {
  return lines.length === 0 ? "" : `<div class="card errors" role="alert"><p><strong>Not saved. Nothing was changed.</strong></p><ul>${lines.map((l) => `<li>${esc(l)}</li>`).join("")}</ul></div>`;
}

type Ctx = { readonly csrf: string; readonly shelf: string; readonly failed?: Failed | undefined };

/** A form for one change; `inner` holds its inputs. The button is the form's one main action. */
function act(x: Ctx, op: Op, inner: string, button: string): string {
  return postForm("/setup/layouts/change", x.csrf, `${hidden("op", op)}${hidden("shelf", x.shelf)}${inner}`, button);
}

/** A small quiet button for one row (side by side with its neighbours). */
function quiet(x: Ctx, op: Op, name: string, button: string): string {
  return `<form method="post" action="/setup/layouts/change" class="inline">${hidden("csrf", x.csrf)}${hidden("op", op)}${hidden("shelf", x.shelf)}${hidden("name", name)}<button type="submit" class="quiet">${esc(button)}</button></form>`;
}

const actions = (...buttons: string[]): string => `<div class="row-actions">${buttons.join("")}</div>`;

/** What was typed in this form last time, else the default. */
const typed = (x: Ctx, op: Op, key: string, fallback: string): string => (x.failed?.op === op ? x.failed.form[key] : undefined) ?? fallback;

const input = (x: Ctx, op: Op, key: string, label: string, fallback = "", hint = ""): string =>
  `<label for="${esc(`${op}-${key}`)}">${label}</label><input type="text" id="${esc(`${op}-${key}`)}" name="${esc(key)}" value="${esc(typed(x, op, key, fallback))}" maxlength="200" autocomplete="off">${hint ? `<p class="hint">${esc(hint)}</p>` : ""}`;

const options = (list: readonly { value: string; text: string }[], chosen: string): string =>
  list.map((o) => `<option value="${esc(o.value)}"${o.value === chosen ? " selected" : ""}>${esc(o.text)}</option>`).join("");

/** A closed block for an "add" form; it opens by itself when its last try was refused. */
const adding = (x: Ctx, op: Op, title: string, body: string): string =>
  `<details class="add"${x.failed?.op === op ? " open" : ""}><summary>${esc(title)}</summary>${body}</details>`;

const kindHint = (f: FieldDef): string => ` <span class="hint">${esc(KIND_WORDS[f.kind] ?? f.kind)}</span>`;

function namesCard(x: Ctx, now: DrawerDef, when: string): string {
  const rows = [
    ...now.fields.map((f) => input(x, "labels", `field.${f.name}`, `${esc(viewLabel(f.name))}${kindHint(f)}`, fieldName(f))),
    ...now.list_views.map((v) => input(x, "labels", `view.${v.name}`, `${esc(viewLabel(v.name))} <span class="hint">list</span>`, v.label ?? viewLabel(v.name))),
  ];
  const first = act(x, "names", `${input(x, "names", "label", "Shelf name", now.label)}${input(x, "names", "when", "When should a page be made here? (optional)", when, "One plain sentence the writer reads.")}`, "Save the name");
  const second = rows.length === 0 ? "" : `<h3>Names people see</h3><p class="hint">Only what is shown on screen changes. Pages keep what they hold.</p>${act(x, "labels", rows.join(""), "Save the names")}`;
  return card(`<h2>Names</h2>${first}${second}`);
}

/** A field the Engine itself reads (follow-ups, lists, links) can never be hidden. */
function locked(now: DrawerDef, f: FieldDef): boolean {
  const used = new Set([...now.list_views.flatMap((v) => [v.filter, v.sort]), now.key_rule.anchor?.field, now.key_rule.anchor?.single_open?.field]);
  return PROTECTED_FIELDS.has(f.name) || used.has(f.name);
}

function fieldsCard(x: Ctx, now: DrawerDef, base: DrawerDef, edit: OverlayEdit, frozen: boolean, owner: boolean): string {
  const known = [...base.fields, ...(edit.add_fields ?? [])];
  const change = owner && !frozen;
  const rows = now.fields.map((f) => {
    const button = !change ? "" : locked(now, f) ? '<span class="hint">always shown</span>' : actions(quiet(x, "hide-field", f.name, "Hide from new writing"));
    return `<tr><td>${esc(fieldName(f))}</td><td>${esc(KIND_WORDS[f.kind] ?? f.kind)}${f.values ? `: ${esc(f.values.join(", "))}` : ""}</td><td>${button}</td></tr>`;
  }).join("");
  const back = (edit.hide_fields ?? []).map((n) => {
    const f = known.find((k) => k.name === n);
    return `<tr><td>${esc(f ? fieldName(f) : viewLabel(n))}</td><td class="hint">hidden from new writing</td><td>${owner ? actions(quiet(x, "show-field", n, "Show again")) : ""}</td></tr>`;
  }).join("");
  const kinds = options(["text", "date", "number", "enum", "url", "email"].map((k) => ({ value: k, text: KIND_WORDS[k] ?? k })), typed(x, "add-field", "kind", "text"));
  const form = act(x, "add-field", `${input(x, "add-field", "label", "Field name")}<label for="add-field-kind">Kind</label><select id="add-field-kind" name="kind">${kinds}</select>${input(x, "add-field", "choices", "Choices (only for One of a list)", "", "Separate them with commas.")}<label class="choice"><input type="checkbox" name="auto" value="1"${typed(x, "add-field", "auto", "") === "1" ? " checked" : ""}> The writer may fill this in without asking first</label>`, "Preview the new field");
  const table = rows || back ? `<table><thead><tr><th>Field</th><th>Kind</th><th></th></tr></thead><tbody>${rows}${back}</tbody></table>` : "<p>No fields yet.</p>";
  return card(`<h2>Fields</h2>${table}${change ? adding(x, "add-field", "Add a field", form) : ""}`);
}

function sectionRow(x: Ctx, s: string, i: number, last: number, change: boolean): string {
  const fixed = PROTECTED_SECTIONS.has(s.toLowerCase());
  const buttons = [i > 0 ? quiet(x, "section-up", s, "Move up") : "", i < last ? quiet(x, "section-down", s, "Move down") : "", fixed ? '<span class="hint">always shown</span>' : quiet(x, "hide-section", s, "Hide from new writing")];
  return `<tr><td>${esc(s)}</td><td>${change ? actions(...buttons) : ""}</td></tr>`;
}

function sectionsCard(x: Ctx, now: DrawerDef, edit: OverlayEdit, frozen: boolean, owner: boolean): string {
  const change = owner && !frozen;
  const rows = now.sections.map((s, i) => sectionRow(x, s, i, now.sections.length - 1, change)).join("");
  const back = (edit.hide_sections ?? []).map((s) => `<tr><td>${esc(s)} <span class="hint">hidden from new writing</span></td><td>${owner ? actions(quiet(x, "show-section", s, "Show again")) : ""}</td></tr>`).join("");
  const after = options([{ value: "", text: "At the end" }, ...now.sections.map((s) => ({ value: s, text: `After ${s}` }))], typed(x, "add-section", "after", ""));
  const form = act(x, "add-section", `${input(x, "add-section", "name", "Section name")}<label for="add-section-after">Where</label><select id="add-section-after" name="after">${after}</select>`, "Preview the new section");
  return card(`<h2>Sections</h2><table><tbody>${rows}${back}</tbody></table>${change ? adding(x, "add-section", "Add a section", form) : ""}`);
}

function viewsCard(x: Ctx, now: DrawerDef, frozen: boolean, owner: boolean): string {
  if (!owner || frozen) return "";
  const fields = [{ value: "", text: "None" }, ...now.fields.map((f) => ({ value: f.name, text: fieldName(f) }))];
  const body = `<p class="hint">A list is a tab on the shelf: the pages of this shelf, grouped and sorted the way you choose.</p>${input(x, "add-view", "label", "List name")}<label for="add-view-filter">Group the pages by this field</label><select id="add-view-filter" name="filter">${options(fields, typed(x, "add-view", "filter", ""))}</select><label for="add-view-sort">Sort by</label><select id="add-view-sort" name="sort">${options(fields, typed(x, "add-view", "sort", ""))}</select><label class="choice"><input type="checkbox" name="desc" value="1"${typed(x, "add-view", "desc", "") === "1" ? " checked" : ""}> Newest or largest first</label>`;
  const names = now.list_views.map((v) => esc(v.label ?? viewLabel(v.name))).join(", ");
  return card(`<h2>Lists</h2><p>${names ? `This shelf has: ${names}.` : "No lists yet."}</p>${adding(x, "add-view", "Add a list", act(x, "add-view", body, "Preview the new list"))}`);
}

/** The shelf's page: its title (the shelf's name) and body, or null when there is no such shelf. */
export function shelfBody(cur: Current, shipped: EntitySchema, id: string, csrf: string, failed?: Failed): { readonly title: string; readonly html: string } | null {
  const now = currentShelf(shipped, cur.overlay, id);
  const base = baseShelf(shipped, cur.overlay, id);
  if (!now || !base) return null;
  const x: Ctx = { csrf, shelf: id, failed };
  const edit = cur.overlay.edits?.[id] ?? {};
  const mine = (cur.overlay.shelves ?? []).find((s) => s.id === id);
  const frozen = base.key_rule.kind === "source_id";
  const when = edit.when ?? mine?.when ?? "";
  const owner = cur.isOwner;
  const trail = `<p class="trail"><a href="/setup/layouts">Layouts</a> &gt; ${esc(now.label)}</p>`;
  const readOnly = owner ? "" : '<p class="hint">Only the Engine owner can change the layout. You can look.</p>';
  const fixed = frozen ? '<p class="hint">This shelf\'s page shape is fixed. Only the names shown on screen can change.</p>' : "";
  const remove = owner && mine ? card(`<h2>Remove this shelf</h2><p>Only a shelf with no pages can go.</p>${actions(quiet(x, "remove-shelf", "", "Preview removing this shelf").replace('class="quiet"', 'class="quiet warn"'))}`) : "";
  const names = owner ? namesCard(x, now, when) : card(`<h2>${esc(now.label)}</h2>${when ? `<p>${esc(when)}</p>` : ""}`);
  const html = `${trail}${failed ? errorsCard(failed.errors) : ""}${readOnly}${fixed}${names}${fieldsCard(x, now, base, edit, frozen, owner)}${sectionsCard(x, now, edit, frozen, owner)}${viewsCard(x, now, frozen, owner)}${remove}<p><a href="/setup/layouts">All shelves</a></p>`;
  return { title: now.label, html };
}

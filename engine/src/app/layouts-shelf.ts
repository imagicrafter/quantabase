import { currentShelf, baseShelf, type Form, type Op } from "../entities/layout-ops.js";
import type { Current } from "../entities/layout-service.js";
import type { OverlayEdit } from "../entities/layout-schema.js";
import type { DrawerDef, EntitySchema } from "../entities/templates.js";
import { card, esc, hidden, postForm } from "./html.js";

/**
 * One shelf's page on the Layouts screen: its names, fields, sections and
 * lists, each change its own small form (no script). A refused change shows
 * its reasons above and keeps what the person typed in that form. An
 * administrator who is not the Engine owner sees the same page with no forms.
 */

export const SCOPE = "layouts";
export type Failed = { readonly op: Op; readonly form: Form; readonly errors: readonly string[] };

export const KIND_WORDS: Readonly<Record<string, string>> = {
  text: "Text", date: "Date", number: "Number", enum: "One of a list", url: "Web link", email: "Email address", key: "Key",
};

type FieldDef = DrawerDef["fields"][number];
export const fieldName = (f: FieldDef): string => f.label ?? f.name;

/** The error lines of a refused change, as written, one per line. */
export function errorsCard(lines: readonly string[]): string {
  return lines.length === 0 ? "" : `<div class="card errors" role="alert"><p><strong>Not saved. Nothing was changed.</strong></p><ul>${lines.map((l) => `<li>${esc(l)}</li>`).join("")}</ul></div>`;
}

type Ctx = {
  readonly csrf: string;
  readonly shelf: string;
  readonly failed?: Failed | undefined;
};

/** A small form for one change; `inner` holds its inputs. */
function act(x: Ctx, op: Op, inner: string, button: string): string {
  return postForm("/setup/layouts/change", x.csrf, `${hidden("op", op)}${hidden("shelf", x.shelf)}${inner}`, button);
}

/** What was typed in this form last time, else the default. */
const typed = (x: Ctx, op: Op, key: string, fallback: string): string => (x.failed?.op === op ? x.failed.form[key] : undefined) ?? fallback;

const input = (x: Ctx, op: Op, key: string, label: string, fallback = "", extra = ""): string =>
  `<label for="${esc(`${op}-${key}`)}">${esc(label)}</label><input id="${esc(`${op}-${key}`)}" name="${esc(key)}" value="${esc(typed(x, op, key, fallback))}" maxlength="200" autocomplete="off"${extra}>`;

const options = (list: readonly { value: string; text: string }[], chosen: string): string =>
  list.map((o) => `<option value="${esc(o.value)}"${o.value === chosen ? " selected" : ""}>${esc(o.text)}</option>`).join("");

function namesForm(x: Ctx, now: DrawerDef, when: string): string {
  return act(x, "names", `${input(x, "names", "label", "Shelf name", now.label)}${input(x, "names", "when", "When should a page be made here? One plain sentence for the writer (optional).", when)}`, "Save the name");
}

function labelsForm(x: Ctx, now: DrawerDef): string {
  const rows = [
    ...now.fields.map((f) => input(x, "labels", `field.${f.name}`, `Field: ${KIND_WORDS[f.kind] ?? f.kind}`, fieldName(f))),
    ...now.list_views.map((v) => input(x, "labels", `view.${v.name}`, "List", v.label ?? v.name)),
  ];
  return rows.length === 0 ? "" : card(`<h2>Names people see</h2><p class="hint">Only what is shown on screen changes. Pages keep what they hold.</p>${act(x, "labels", rows.join(""), "Save the names")}`);
}

function fieldsCard(x: Ctx, now: DrawerDef, base: DrawerDef, edit: OverlayEdit, frozen: boolean, owner: boolean): string {
  const known = [...base.fields, ...(edit.add_fields ?? [])];
  const hiddenNames = edit.hide_fields ?? [];
  const rows = now.fields.map((f) => `<tr><td>${esc(fieldName(f))}</td><td>${esc(KIND_WORDS[f.kind] ?? f.kind)}${f.values ? `: ${esc(f.values.join(", "))}` : ""}</td><td>${owner && !frozen ? act(x, "hide-field", hidden("name", f.name), "Hide from new writing") : ""}</td></tr>`).join("");
  const back = hiddenNames.map((n) => {
    const f = known.find((k) => k.name === n);
    return `<tr><td>${esc(f ? fieldName(f) : n)}</td><td class="hint">hidden from new writing</td><td>${owner ? act(x, "show-field", hidden("name", n), "Show again") : ""}</td></tr>`;
  }).join("");
  const kinds = options(["text", "date", "number", "enum", "url", "email"].map((k) => ({ value: k, text: KIND_WORDS[k] ?? k })), typed(x, "add-field", "kind", "text"));
  const add = owner && !frozen
    ? `<h3>Add a field</h3>${act(x, "add-field", `${input(x, "add-field", "label", "Field name")}<label for="add-field-kind">Kind</label><select id="add-field-kind" name="kind">${kinds}</select>${input(x, "add-field", "choices", "Choices, separated by commas (only for One of a list)")}<label><input type="checkbox" name="auto" value="1"${typed(x, "add-field", "auto", "") === "1" ? " checked" : ""}> The writer may fill this in without asking first</label>`, "Preview the new field")}`
    : "";
  const table = rows || back ? `<table><thead><tr><th>Field</th><th>Kind</th><th></th></tr></thead><tbody>${rows}${back}</tbody></table>` : "<p>No fields yet.</p>";
  return card(`<h2>Fields</h2>${table}${add}`);
}

function sectionsCard(x: Ctx, now: DrawerDef, edit: OverlayEdit, frozen: boolean, owner: boolean): string {
  const last = now.sections.length - 1;
  const rows = now.sections.map((s, i) => `<tr><td>${esc(s)}</td><td>${owner && !frozen ? `${i > 0 ? act(x, "section-up", hidden("name", s), "Move up") : ""}${i < last ? act(x, "section-down", hidden("name", s), "Move down") : ""}${act(x, "hide-section", hidden("name", s), "Hide from new writing")}` : ""}</td></tr>`).join("");
  const back = (edit.hide_sections ?? []).map((s) => `<tr><td>${esc(s)} <span class="hint">hidden from new writing</span></td><td>${owner ? act(x, "show-section", hidden("name", s), "Show again") : ""}</td></tr>`).join("");
  const after = options([{ value: "", text: "At the end" }, ...now.sections.map((s) => ({ value: s, text: `After ${s}` }))], typed(x, "add-section", "after", ""));
  const add = owner && !frozen
    ? `<h3>Add a section</h3>${act(x, "add-section", `${input(x, "add-section", "name", "Section name")}<label for="add-section-after">Where</label><select id="add-section-after" name="after">${after}</select>`, "Preview the new section")}`
    : "";
  return card(`<h2>Sections</h2><table><tbody>${rows}${back}</tbody></table>${add}`);
}

function viewsCard(x: Ctx, now: DrawerDef, frozen: boolean, owner: boolean): string {
  if (!owner || frozen) return "";
  const fields = [{ value: "", text: "None" }, ...now.fields.map((f) => ({ value: f.name, text: fieldName(f) }))];
  const body = `${input(x, "add-view", "label", "List name")}<label for="add-view-filter">Show only pages where this field is set</label><select id="add-view-filter" name="filter">${options(fields, typed(x, "add-view", "filter", ""))}</select><label for="add-view-sort">Sort by</label><select id="add-view-sort" name="sort">${options(fields, typed(x, "add-view", "sort", ""))}</select><label><input type="checkbox" name="desc" value="1"${typed(x, "add-view", "desc", "") === "1" ? " checked" : ""}> Newest or largest first</label>`;
  return card(`<h2>Add a list</h2>${act(x, "add-view", body, "Preview the new list")}`);
}

/** The whole page of one shelf (the caller wraps it). */
export function shelfBody(cur: Current, shipped: EntitySchema, id: string, csrf: string, failed?: Failed): string | null {
  const now = currentShelf(shipped, cur.overlay, id);
  const base = baseShelf(shipped, cur.overlay, id);
  if (!now || !base) return null;
  const x: Ctx = { csrf, shelf: id, failed };
  const edit = cur.overlay.edits?.[id] ?? {};
  const mine = (cur.overlay.shelves ?? []).find((s) => s.id === id);
  const frozen = base.key_rule.kind === "source_id";
  const when = edit.when ?? mine?.when ?? "";
  const owner = cur.isOwner;
  const readOnly = owner ? "" : '<p class="hint">Only the Engine owner can change the layout. You can look.</p>';
  const fixed = frozen ? '<p class="hint">This shelf\'s page shape is fixed. Only the names shown on screen can change.</p>' : "";
  const remove = owner && mine ? card(`<h2>Remove this shelf</h2><p>Only a shelf with no pages can go.</p>${act(x, "remove-shelf", "", "Preview removing this shelf")}`) : "";
  return `${failed ? errorsCard(failed.errors) : ""}${readOnly}${fixed}` +
    (owner ? card(`<h2>Name</h2>${namesForm(x, now, when)}`) : card(`<h2>${esc(now.label)}</h2>${when ? `<p>${esc(when)}</p>` : ""}`)) +
    (owner ? labelsForm(x, now) : "") +
    fieldsCard(x, now, base, edit, frozen, owner) + sectionsCard(x, now, edit, frozen, owner) + viewsCard(x, now, frozen, owner) + remove +
    '<p><a href="/setup/layouts">All shelves</a></p>';
}

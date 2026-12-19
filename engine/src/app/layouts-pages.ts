import type { Current, HistoryRow, Preview } from "../entities/layout-service.js";
import { ownShelfIds } from "../entities/layout.js";
import { effectiveLayout } from "../entities/layout.js";
import type { Form } from "../entities/layout-ops.js";
import type { EntitySchema } from "../entities/templates.js";
import { errorsCard, type Failed } from "./layouts-shelf.js";
import { ICON_NAMES } from "./icons.js";
import { card, esc, hidden, postForm, when } from "./html.js";
import { MAX_HOUSE_STYLE } from "../entities/layout-schema.js";

/** The other pages of the Layouts screen: the shelves, Add a shelf, Preview and History. */

const ownerNote = (cur: Current): string =>
  cur.isOwner ? "" : '<p class="hint">Only the Engine owner can change the layout. You can look.</p>';

const count = (n: number, one: string): string => (n === 0 ? `no ${one}s` : n === 1 ? `1 ${one}` : `${n} ${one}s`);

/** The house style card: one text box for the owner, the note as it stands for everyone else. */
function styleCard(cur: Current, csrf: string, typed?: string): string {
  const intro = `<p class="hint">A few plain words about tone and form that the writer follows on every page, such as "Short sentences. Plain words. Dates first." Up to ${MAX_HOUSE_STYLE} characters. It only changes how pages are worded: it can never change who sees what, where facts come from, or how they are checked.</p>`;
  if (!cur.isOwner) return card(`<h2>House style</h2>${cur.houseStyle ? `<p>${esc(cur.houseStyle)}</p>` : "<p>No note set.</p>"}`);
  const box = `${hidden("op", "house-style")}<label for="house_style">House style note</label><textarea id="house_style" name="house_style" rows="4" maxlength="${MAX_HOUSE_STYLE * 2}">${esc(typed ?? cur.houseStyle)}</textarea>`;
  return card(`<h2>House style</h2>${intro}${postForm("/setup/layouts/change", csrf, box, "Preview the note")}`);
}

export function listBody(cur: Current, shipped: EntitySchema, csrf: string, errors: readonly string[] = [], typedStyle?: string): string {
  const own = ownShelfIds(cur.overlay);
  const rows = effectiveLayout(shipped, cur.overlay).drawers.map((d) =>
    `<tr><td><a href="/setup/layouts/shelf?id=${esc(d.id)}">${esc(d.label)}</a>${own.has(d.id) ? ' <span class="hint">yours</span>' : ""}</td><td>${esc(count(d.fields.length, "field"))}, ${esc(count(d.sections.length, "section"))}</td></tr>`).join("");
  const edited = Object.keys(cur.overlay.edits ?? {}).length + (cur.overlay.shelves ?? []).length > 0;
  const top = `<p class="actions-line">${cur.isOwner ? '<a class="button" href="/setup/layouts/new">Add a shelf</a> ' : ""}<a href="/setup/layouts/history">History</a></p>`;
  const again = cur.isOwner && edited
    ? card(`<h2>Start again</h2><p class="hint">Back to the layout that came with this release. Your pages stay; a shelf that holds pages stops this.</p>${postForm("/setup/layouts/change", csrf, hidden("op", "reset"), "Preview going back to the shipped layout").replace('<button type="submit">', '<button type="submit" class="quiet warn">')}`)
    : "";
  return `${errorsCard(errors)}${ownerNote(cur)}${top}${card(`<table><thead><tr><th>Shelf</th><th>What it holds</th></tr></thead><tbody>${rows}</tbody></table>`)}${styleCard(cur, csrf, typedStyle)}${again}`;
}

export function newShelfBody(csrf: string, failed?: Failed): string {
  const v = (k: string, d = ""): string => (failed?.op === "add-shelf" ? failed.form[k] : undefined) ?? d;
  const icons = [...ICON_NAMES].sort().map((n) => `<option value="${esc(n)}"${v("icon", "folder") === n ? " selected" : ""}>${esc(n)}</option>`).join("");
  const text = (id: string, label: string, max: number): string => `<label for="${id}">${label}</label><input type="text" id="${id}" name="${id}" value="${esc(v(id))}" maxlength="${max}" autocomplete="off">`;
  const inner = `${hidden("op", "add-shelf")}${text("label", "Shelf name", 40)}
${text("id", "Shelf id", 40)}<p class="hint">Used inside the keys of this shelf's pages, such as <code>risks:vendor-delay</code>. Lower-case letters and hyphens. <strong>It cannot be changed later.</strong></p>
<label for="icon">Icon</label><select id="icon" name="icon">${icons}</select>
${text("when", "When should a page be made here? (optional)", 200)}<p class="hint">One plain sentence the writer reads.</p>
<label for="sections">Sections, one per line</label><textarea id="sections" name="sections" rows="4">${esc(v("sections", "Summary"))}</textarea>`;
  const body = card(`<h2>Add a shelf</h2>${postForm("/setup/layouts/change", csrf, inner, "Preview the new shelf")}<p class="hint">You add fields after the shelf is made.</p>`);
  return `<p class="trail"><a href="/setup/layouts">Layouts</a> &gt; Add a shelf</p>${failed ? errorsCard(failed.errors) : ""}${body}`;
}

/** What would change, in people's words, and the one Apply button for exactly this content. */
export function previewBody(p: Preview, csrf: string, back: string, extra = "", style?: string): string {
  const list = p.changes.length === 0 ? "<p>Nothing changes.</p>" : `<ul>${p.changes.map((c) => `<li>${esc(c)}</li>`).join("")}</ul>`;
  const apply = p.isOwner && p.changes.length > 0
    ? postForm("/setup/layouts/apply", csrf, `${hidden("layout", JSON.stringify(p.next))}${hidden("expected", String(p.version))}${style === undefined ? "" : hidden("house_style", style)}<label for="note">A short note for the history (optional)</label><input id="note" name="note" maxlength="200" autocomplete="off">`, "Apply these changes")
    : "";
  const note = style === undefined || style === "" ? "" : `<p class="hint">The note would read:</p><p>${esc(style)}</p>`;
  return `${card(`<h2>Check this change</h2>${list}${note}${extra}${apply}<p><a href="${esc(back)}">No, go back</a></p>`)}`;
}

function historyRow(r: HistoryRow, current: number, owner: boolean): string {
  const open = r.version === current ? '<span class="hint">current</span>' : `<a href="/setup/layouts/restore?version=${esc(r.version)}">${owner ? "Look and restore" : "Look"}</a>`;
  return `<tr><td>${esc(r.version)}</td><td>${esc(when(r.at))}</td><td>${esc(r.by)}</td><td>${esc(r.note)}</td><td>${open}</td></tr>`;
}

export function historyBody(cur: Current, errors: readonly string[] = []): string {
  const rows = cur.history.map((r) => historyRow(r, cur.version, cur.isOwner)).join("");
  const table = rows ? `<table><thead><tr><th>Version</th><th>When</th><th>Who</th><th>Note</th><th></th></tr></thead><tbody>${rows}</tbody></table>` : "<p>No changes saved yet. The shipped layout is in use.</p>";
  return `${errorsCard(errors)}${card(`<h2>History</h2>${table}<p class="hint">Restoring an old version saves it as a new one. Nothing is lost.</p>`)}<p><a href="/setup/layouts">All shelves</a></p>`;
}

export function restoreBody(p: Preview, version: number, csrf: string, styleChanges: boolean): string {
  const extra = styleChanges ? "<p>The house style note changes too.</p>" : "";
  const apply = p.isOwner
    ? postForm("/setup/layouts/restore", csrf, `${hidden("version", String(version))}${hidden("expected", String(p.version))}`, `Restore version ${version}`)
    : "";
  const list = p.changes.length === 0 ? "<p>Nothing changes.</p>" : `<ul>${p.changes.map((c) => `<li>${esc(c)}</li>`).join("")}</ul>`;
  return card(`<h2>Version ${esc(version)} would bring back</h2>${list}${extra}${apply}<p><a href="/setup/layouts/history">No, go back</a></p>`);
}

export const typedForm = (form: Form, keep: readonly string[] = []): Form => Object.fromEntries(Object.entries(form).filter(([k]) => k !== "csrf" && !keep.includes(k)));

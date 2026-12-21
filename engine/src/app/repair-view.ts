import { card, esc, hidden, postForm, previewBlock, when } from "./html.js";
import type { Row } from "./store.js";

/**
 * The Repair screen's HTML (Phase 0, slice 5b): the owner's page rules, the
 * repair forms (rebuild an item, fetch a meeting again, delete or restore a
 * page), each change's preview and the "left out" reasons. Every value is
 * escaped; no script.
 */

const str = (v: unknown): string => (typeof v === "string" ? v : v === null || v === undefined ? "" : String(v));
const strs = (v: unknown): string[] => (Array.isArray(v) ? v.map((x) => (typeof x === "string" ? x : JSON.stringify(x))) : []);

export type Prefill = { readonly page: string; readonly item: string; readonly meeting: string };

const SCOPE_HINT = "Where the lesson applies: a shelf id such as projects or people, all for every page, or none when the input was bad, not the curator.";

/** One text field; `form` keeps ids unique when two forms share a field name. */
function field(form: string, name: string, label: string, value = "", extra = ""): string {
  const id = `${form}-${name}`;
  return `<label for="${esc(id)}">${esc(label)}</label><input type="text" id="${esc(id)}" name="${esc(name)}" value="${esc(value)}"${extra}>`;
}

/** "What was wrong?" and where it applies: asked on every rebuild. */
function teachFields(form: string): string {
  return field(form, "reason", "What was wrong?", "", ' minlength="3" maxlength="300" required') +
    field(form, "rule_scope", "Where does that apply?", "", ' pattern="all|none|[a-z][a-z0-9\\-]{0,39}" required') +
    `<p class="hint">${esc(SCOPE_HINT)} Unless it is none, your words are kept as a page rule the curator follows on every later build.</p>`;
}

const scopeText = (drawer: unknown): string => (drawer === null || drawer === undefined || drawer === "" ? "all pages" : `${str(drawer)} pages`);

export function rulesCard(rules: readonly Row[], csrf: string): string {
  const body = rules.map((r) => `<tr><td>${esc(r["rule"])}</td><td>${esc(scopeText(r["drawer"]))}</td><td>${r["origin"] === "rebuild" ? "a rebuild" : "you"}</td><td>${r["held"] === true ? "in use" : "waits for your first yes"}</td><td>${esc(when(r["created_at"]))}</td><td>${postForm("/setup/repair/rule/delete", csrf, hidden("rule_id", str(r["id"])), "Delete")}</td></tr>`).join("");
  const table = rules.length
    ? `<table><thead><tr><th>Rule</th><th>Covers</th><th>From</th><th>State</th><th>Added</th><th></th></tr></thead><tbody>${body}</tbody></table>`
    : "<p>No page rules yet. A rebuild teaches one, or add one below.</p>";
  const add = postForm("/setup/repair/rule/add", csrf, field("rule", "rule", "New rule, in your words", "", ' minlength="3" maxlength="300" required') + teachFieldsScopeOnly(), "Add rule");
  return card(`<h2>Your page rules</h2><p>How you want pages built. The curator follows them on every build, and checks its work against them before saving. The first change under a new rule waits for your yes.</p>${table}<h3>Add a rule</h3>${add}`);
}

function teachFieldsScopeOnly(): string {
  return field("rule", "rule_scope", "Which pages", "", ' pattern="all|[a-z][a-z0-9\\-]{0,39}" required') +
    '<p class="hint">A shelf id such as projects or people, or all for every page.</p>';
}

export function repairForms(csrf: string, pre: Prefill): string {
  const leftOut = pre.item ? `<p><a href="/setup/repair/left-out?item=${esc(pre.item)}">Why did the curator leave parts of this item out?</a></p>` : "";
  const item = card(`<h2>Rebuild an item</h2><p>Undo what one source item wrote (every version of it), then hand it to the curator again. Lines someone edited stay.</p>${leftOut}` +
    postForm("/setup/repair/item", csrf, field("item", "item_id", "Item id (or a link that holds it)", pre.item, " required") + teachFields("item"), "Preview the rebuild"));
  const meeting = card("<h2>Fetch a meeting again</h2><p>Undo what a Fireflies meeting wrote, then fetch it fresh from Fireflies.</p>" +
    postForm("/setup/repair/meeting", csrf, field("meeting", "meeting_id", "Fireflies meeting id", pre.meeting, ' required maxlength="128"') +
      field("meeting", "account_id", "Account id (only if the preview asks)") + teachFields("meeting"), "Preview the fetch"));
  const pages = card("<h2>Delete or restore a page</h2><p>A deleted page leaves search and lists at once, and can be brought back.</p>" +
    postForm("/setup/repair/page/delete", csrf, field("delete", "page_id", "Page id (or the page's link)", pre.page, " required"), "Preview the delete") +
    postForm("/setup/repair/page/restore", csrf, field("restore", "page_id", "Page id to bring back", "", " required"), "Preview the restore"));
  return item + meeting + pages;
}

/** The preview of one change and its yes; the same fields go back with the code. */
export function confirmHtml(action: string, csrf: string, fields: Readonly<Record<string, string>>, preview: string, code: string): string {
  const inner = Object.entries(fields).map(([k, v]) => hidden(k, v)).join("") + hidden("confirm_code", code);
  return card(`<h2>Check this change</h2>${previewBlock(preview)}`) +
    card(postForm(action, csrf, inner, "Yes, do it") +
      '<p><a href="/setup/repair">No, go back</a></p><p class="hint">The confirmation works once, for this exact change, for 10 minutes.</p>');
}

export function doneHtml(summary: string, extra = ""): string {
  return card(`<p><strong>${esc(summary || "Done.")}</strong></p>${extra}<p><a href="/setup/repair">Back to Repair</a></p>`);
}

function list(title: string, lines: readonly string[]): string {
  return `<h3>${esc(title)} (${esc(lines.length)})</h3>${lines.length ? `<ul>${lines.map((l) => `<li>${esc(l)}</li>`).join("")}</ul>` : '<p class="hint">None.</p>'}`;
}

export function leftOutHtml(row: Row): string {
  const item = row["item"] && typeof row["item"] === "object" ? (row["item"] as Row) : {};
  const head = `<p><strong>${esc(item["title"] || "(no title)")}</strong> · ${esc(item["source"])} · version ${esc(item["version"])} · outcome ${esc(item["outcome"] || "not curated yet")}${item["reason"] ? ` · ${esc(item["reason"])}` : ""}</p>`;
  const uncertain = strs(Array.isArray(row["uncertain"]) ? (row["uncertain"] as Row[]).map((u) => str(u["decision"])) : []);
  return card(head + list("Left out", strs(row["left_out"])) + list("Repaired to fit", strs(row["repaired"])) + list("Uncertain decisions", uncertain)) +
    card(`<p><a href="/setup/repair?item=${esc(item["id"])}">Rebuild this item</a> · <a href="/setup/repair">Back to Repair</a></p>`);
}

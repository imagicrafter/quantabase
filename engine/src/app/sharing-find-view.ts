import { card, esc, hidden, postForm, when } from "./html.js";
import type { Row } from "./store.js";

/**
 * "Find pages for this topic" and the one confirm step that puts pages in an
 * own topic (0117). Pure HTML builders; the handlers are in
 * sharing-find-routes.ts. Every name is escaped. No script.
 *
 * Nothing is filed by a find. The yes is the confirm step: it says in words
 * who will read the pages right now, which pages cannot be shared and why, and
 * which OTHER pages become readable as a side effect.
 */

const HOME = "/app/sharing";
const str = (v: unknown): string => (typeof v === "string" ? v : v === null || v === undefined ? "" : String(v));
const rowsOf = (v: unknown): Row[] => (Array.isArray(v) ? (v as Row[]).filter((r) => r && typeof r === "object") : []);
const num = (v: unknown): number => (Number.isFinite(Number(v)) ? Number(v) : 0);
const pages = (n: number): string => `${n} ${n === 1 ? "page" : "pages"}`;
const href = (topic: string, tail: string): string => `${HOME}/${encodeURIComponent(topic)}${tail}`;

/** Form field names that carry one page id each: the form reader keeps one value per name. */
export const PAGE_FIELD = "p_";
export const OTHER_FIELD = "x_";

/** "Only you for now", or "Bea and Dan, who this topic is shared with". */
export function whoReads(names: readonly string[]): string {
  if (names.length === 0) return "Only you for now";
  const list = names.length === 1 ? names[0]! : `${names.slice(0, -1).join(", ")} and ${names[names.length - 1]!}`;
  return `${list}, who this topic is shared with`;
}

const tickRow = (r: Row, ticked: boolean): string =>
  `<li><label><input type="checkbox" name="${esc(PAGE_FIELD + str(r["id"]))}" value="1"${ticked ? " checked" : ""}> <a href="/app/pages/${esc(r["id"])}">${esc(r["title"])}</a></label> <span class="hint">${esc(r["drawer"])}${r["updated_at"] ? ` · ${esc(when(r["updated_at"]))}` : ""}${r["reason"] ? ` · ${esc(r["reason"])}` : ""}</span></li>`;

/** A list of pages with a tick box each and the one button that goes to the confirm step. */
export function tickList(topic: string, csrf: string, rows: readonly Row[], find: string | null, ticked: boolean): string {
  if (rows.length === 0) return '<p class="empty">None.</p>';
  return postForm(href(topic, "/review"), csrf,
    `${find ? hidden("find", find) : ""}<ul class="link-list">${rows.map((r) => tickRow(r, ticked)).join("")}</ul>`, "Review before putting them in the topic");
}

export type FindScreen = { readonly csrf: string; readonly topic: Row; readonly state: Row };

export function findHtml(s: FindScreen): string {
  const slug = str(s.topic["topic"]);
  const name = esc(s.topic["name"]);
  const status = str(s.state["status"]);
  const back = `<p><a href="${HOME}">Back to Sharing</a></p>`;
  const again = postForm(href(slug, "/find"), s.csrf, "", "Look through my pages again");
  if (status === "waiting" || status === "running") {
    return card(`<h2>Find pages for "${name}"</h2><p>Looking through your pages. Come back in a minute.</p><p class="hint">${esc(`${num(s.state["pages_read"])} of ${pages(num(s.state["pages_to_read"]))} read so far. Nothing is filed by this: you see the list and say yes.`)}</p><p><a class="button secondary" href="${esc(href(slug, "/find"))}">Check again</a></p>${postForm(href(slug, "/find/cancel"), s.csrf, "", "Stop looking")}${back}`);
  }
  if (status === "error") {
    return card(`<h2>Find pages for "${name}"</h2><p>The search did not finish: ${esc(s.state["error"])}.</p>${again}${back}`);
  }
  if (status === "done") {
    const rows = rowsOf(s.state["rows"]);
    const intro = rows.length === 0
      ? "<p>No page of yours seems to belong in this topic.</p>"
      : `<p>${esc(`${pages(rows.length)} may belong in "${str(s.topic["name"])}". All are ticked: untick any you do not want. Nothing is filed until you say yes on the next step.`)}</p>`;
    return card(`<h2>Find pages for "${name}"</h2>${intro}${tickList(slug, s.csrf, rows, str(s.state["find"]), true)}${again}${postForm(href(slug, "/find/cancel"), s.csrf, "", "Discard this list")}${back}`);
  }
  return card(`<h2>Find pages for "${name}"</h2><p>The Engine looks through your pages and suggests the ones that belong in this topic. It reads up to 300 of them. Nothing is filed until you say yes.</p>${postForm(href(slug, "/find"), s.csrf, "", "Find pages")}${back}`);
}

export type ReviewScreen = {
  readonly csrf: string;
  readonly topic: Row;
  readonly preview: Row;
  readonly find: string | null;
  readonly changed: boolean;
};

/** The confirm step: who reads them now, what cannot be shared and why, what else becomes readable. */
export function reviewHtml(s: ReviewScreen): string {
  const slug = str(s.topic["topic"]);
  const ok = rowsOf(s.preview["ok"]);
  const blocked = rowsOf(s.preview["blocked"]);
  const others = rowsOf(s.preview["others"]);
  const names = (Array.isArray(s.preview["who"]) ? (s.preview["who"] as unknown[]) : []).map(str);
  const already = num(s.preview["already"]);
  const warn = s.changed ? '<div class="card errors" role="alert"><p>What this would open changed since you looked. Check the lists again.</p></div>' : "";
  const list = (rows: readonly Row[], reason: boolean): string =>
    `<ul class="link-list">${rows.map((r) => `<li><a href="/app/pages/${esc(r["id"])}">${esc(r["title"])}</a> <span class="hint">${esc(r["drawer"])}${reason && r["reason"] ? ` · ${esc(r["reason"])}` : ""}</span></li>`).join("")}</ul>`;
  const hiddenIds = ok.map((r) => hidden(PAGE_FIELD + str(r["id"]), "1")).join("") + others.map((r) => hidden(OTHER_FIELD + str(r["id"]), "1")).join("");
  const side = others.length === 0
    ? ""
    : `<h3>Also waiting for your yes</h3><p>${esc(`${pages(others.length)} you did not tick ${others.length === 1 ? "is" : "are"} built from the same sources. ${others.length === 1 ? "It" : "They"} will not be shared: ${others.length === 1 ? "it waits" : "they wait"} for your own yes:`)}</p>${list(others, false)}`;
  const stuck = blocked.length === 0
    ? ""
    : `<h3>Cannot be shared</h3><p>${esc(`${pages(blocked.length)} will stay yours alone:`)}</p>${list(blocked, true)}`;
  const go = ok.length === 0
    ? '<p class="hint">There is nothing here to put in the topic.</p>'
    : postForm(href(slug, "/put"), s.csrf, `${s.find ? hidden("find", s.find) : ""}${hiddenIds}`, `Yes, put ${pages(ok.length)} in the topic`);
  return `${warn}${card(`<h2>Put pages in "${esc(s.topic["name"])}"</h2><p>${esc(whoReads(names))}, will be able to read ${esc(pages(ok.length))} right away.${already > 0 ? ` ${esc(pages(already))} ${already === 1 ? "is" : "are"} already shared.` : ""}</p>${ok.length > 0 ? `<h3>Going in</h3>${list(ok, false)}` : ""}${side}${stuck}${go}<p><a href="${HOME}">Cancel</a></p>`)}`;
}

/** What the yes did. */
export function doneHtml(topic: Row, result: Row): string {
  const failed = rowsOf(result["failed"]);
  const stuck = failed.length === 0
    ? ""
    : `<h3>Not put in</h3><ul class="link-list">${failed.map((r) => `<li>${esc(r["title"])} <span class="hint">${esc(r["reason"])}</span></li>`).join("")}</ul>`;
  return card(`<h2>Done</h2><p>${esc(`${pages(num(result["shared"]))} put in "${str(topic["name"])}".`)}</p>${stuck}<p><a href="${HOME}">Back to Sharing</a></p>`);
}

/** The line on a topic card, and the link to the list that clears it. */
export function stoppedLine(slug: string, stopped: number): string {
  if (stopped <= 0) return "";
  return `<p class="hint">${esc(`${pages(stopped)} stopped being shared since new sources arrived.`)} <a href="${esc(href(slug, "/not-shared"))}">Review</a><br>To keep a shared page shared when new mail arrives, <a href="/app/sources">add a source rule</a> that puts that mail in this topic. New pages always wait for your yes.</p>`;
}

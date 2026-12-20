import type { DrawerDef } from "../entities/templates.js";
import { day, esc } from "./html.js";
import { drawerIcon, icon } from "./icons.js";
import { renderMarkdown, wikiKeys, type KeyLinker } from "./markdown.js";
import { factsHtml, trustHtml } from "./page-view.js";
import type { Row } from "./store.js";

/**
 * "Shared with me" (0111): the pages other people shared with this person.
 * Pure HTML builders; the handlers are in shared-routes.ts. Everything shown
 * here is something the read tools already return to the same person; there
 * are no buttons, no sources, no history, no share card.
 */

export const SHARED_HOME = "/app/shared";
/** What a Viewer (or a Member with nothing shared yet) is told. */
export const SHARED_EMPTY = "Pages shared with you appear here.";
export const SHARED_PAGE_SIZE = 50;

const str = (v: unknown): string => (typeof v === "string" ? v : v === null || v === undefined ? "" : String(v));
const rowsOf = (v: unknown): Row[] => (Array.isArray(v) ? (v as Row[]).filter((r) => r && typeof r === "object") : []);
const strs = (v: unknown): string[] => (Array.isArray(v) ? v.map(String) : []);
const num = (v: unknown): number => (Number.isFinite(Number(v)) ? Number(v) : 0);

export const sharedPageAddress = (id: string): string => `${SHARED_HOME}/${id}`;

/** The people in app_shared_tree's answer (empty when the answer is missing or odd). */
export function sharedPeople(tree: Row | null | undefined): Row[] {
  return rowsOf(tree?.["people"]);
}

const count = (n: number): string => `${n} ${n === 1 ? "page" : "pages"}`;

/** One line for a person: "Ona Owner · Clients, Ops · 14 pages". */
function personLine(p: Row): string {
  const topics = rowsOf(p["topics"]).map((t) => str(t["name"]) || str(t["topic"]));
  const shown = topics.slice(0, 3).join(", ") + (topics.length > 3 ? ` and ${topics.length - 3} more` : "");
  return `<li>${icon("users", 16)} <a href="${esc(`${SHARED_HOME}?owner=${encodeURIComponent(str(p["handle"]))}`)}">${esc(str(p["name"]) || str(p["handle"]))}</a> <span class="hint">${shown ? `${esc(shown)} · ` : ""}${esc(count(num(p["pages"])))}</span></li>`;
}

/**
 * The "Shared with me" part of the Reading room front page. Nothing shared:
 * nothing for a Member; one plain line for a Viewer (whose Reading room
 * would otherwise be empty). `tree` is null when it could not be read (an
 * old database): then a Viewer still gets the line, a Member nothing.
 */
export function sharedPartHtml(tree: Row | null, viewer: boolean): string {
  const people = sharedPeople(tree);
  if (people.length === 0) return viewer ? `<p class="hint">${esc(SHARED_EMPTY)}</p>` : "";
  return `<section class="card"><h2>Shared with me</h2><ul class="todo">${people.map(personLine).join("")}</ul><p><a href="${SHARED_HOME}">See all shared pages</a></p></section>`;
}

/** The "Shared with me" group under a search's own results: the first few, and a way to see them all. */
export function sharedResultsHtml(q: string, result: Row, timeZone?: string): string {
  const rows = rowsOf(result["rows"]);
  const total = num(result["total"]);
  if (rows.length === 0) return "";
  const items = rows
    .map((r) => `<li>${icon(drawerIcon(str(r["drawer"])), 16)} <a href="${esc(sharedPageAddress(str(r["id"])))}">${esc(r["title"])}</a>${r["description"] ? `<p class="hint">${esc(r["description"])}</p>` : ""}<span class="hint">Shared by ${esc(r["owner_name"])} · ${esc(day(r["updated_at"], timeZone))}</span></li>`)
    .join("");
  const more = total > rows.length ? `<p><a href="${esc(`${SHARED_HOME}?q=${encodeURIComponent(q)}`)}">See all ${esc(total)} shared matches</a></p>` : "";
  return `<section class="card"><h2>Shared with me</h2><ul class="results">${items}</ul>${more}</section>`;
}

export type SharedView = {
  readonly owner: string | null;
  readonly topic: string | null;
  readonly query: string | null;
  readonly sort: "updated" | "title" | "owner";
  readonly pageNo: number;
};

/** The list address with some parameters changed (null removes one). */
export function sharedHref(v: SharedView, change: Readonly<Record<string, string | number | null>> = {}): string {
  const base: Record<string, string | number | null> = {
    owner: v.owner, topic: v.topic, q: v.query, sort: v.sort === "updated" ? null : v.sort, p: v.pageNo === 1 ? null : v.pageNo,
  };
  const qs = Object.entries({ ...base, ...change })
    .filter(([, val]) => val !== null && val !== "")
    .map(([k, val]) => `${encodeURIComponent(k)}=${encodeURIComponent(String(val))}`)
    .join("&");
  return `${SHARED_HOME}${qs ? `?${qs}` : ""}`;
}

function filterChips(v: SharedView, tree: Row | null): string {
  const people = sharedPeople(tree);
  const chip = (on: boolean, href: string, label: string) => `<a class="chip link${on ? " on" : ""}" href="${esc(href)}">${esc(label)}</a>`;
  const who = people.length < 2 ? "" : `<p class="chips">${[chip(v.owner === null, sharedHref(v, { owner: null, topic: null, p: null }), "Everyone"), ...people.map((p) => chip(v.owner === str(p["handle"]), sharedHref(v, { owner: str(p["handle"]), topic: null, p: null }), str(p["name"]) || str(p["handle"])))].join(" ")}</p>`;
  const topics = new Map<string, string>();
  for (const p of people) for (const t of rowsOf(p["topics"])) topics.set(str(t["topic"]), str(t["name"]) || str(t["topic"]));
  const what = topics.size < 2 ? "" : `<p class="chips">${[chip(v.topic === null, sharedHref(v, { topic: null, p: null }), "All topics"), ...[...topics].map(([slug, name]) => chip(v.topic === slug, sharedHref(v, { topic: slug, p: null }), name))].join(" ")}</p>`;
  return who + what;
}

function pager(v: SharedView, total: number): string {
  const pages = Math.max(1, Math.ceil(total / SHARED_PAGE_SIZE));
  if (pages === 1) return "";
  const at = Math.min(v.pageNo, pages);
  const prev = at > 1 ? `<a href="${esc(sharedHref(v, { p: at - 1 === 1 ? null : at - 1 }))}" rel="prev">Previous</a>` : '<span class="disabled">Previous</span>';
  const next = at < pages ? `<a href="${esc(sharedHref(v, { p: at + 1 }))}" rel="next">Next</a>` : '<span class="disabled">Next</span>';
  return `<nav class="pager" aria-label="Pages">${prev} <strong aria-current="page">${at}</strong> of ${pages} ${next}</nav>`;
}

/** /app/shared: the search box, who and topic chips, and the table. */
export function sharedListHtml(v: SharedView, result: Row, tree: Row | null, shelves: ReadonlyMap<string, string>, timeZone?: string): string {
  const rows = rowsOf(result["rows"]);
  const total = num(result["total"]);
  const keep = [v.owner ? `<input type="hidden" name="owner" value="${esc(v.owner)}">` : "", v.topic ? `<input type="hidden" name="topic" value="${esc(v.topic)}">` : ""].join("");
  const search = `<form method="get" action="${SHARED_HOME}" class="search-row">${keep}<label class="sr-only" for="q">Search shared pages</label><input type="search" id="q" name="q" value="${esc(v.query ?? "")}" maxlength="100" placeholder="Search shared pages"><button type="submit">${icon("search", 16)}<span class="sr-only">Search</span></button></form>`;
  const sortLink = (col: SharedView["sort"], label: string) =>
    `<a href="${esc(sharedHref(v, { sort: col === "updated" ? null : col, p: null }))}">${esc(label)}${v.sort === col ? " ↓" : ""}</a>`;
  const body = rows
    .map((r) => {
      const drawer = str(r["drawer"]);
      const topics = strs(r["topics"]).join(", ");
      return `<tr><td>${icon(drawerIcon(drawer), 16)} <a href="${esc(sharedPageAddress(str(r["id"])))}">${esc(r["title"])}</a>${r["description"] ? `<p class="hint">${esc(r["description"])}</p>` : ""}</td><td>${esc(r["owner_name"])}</td><td>${esc(shelves.get(drawer) ?? drawer)}</td><td>${esc(topics)}</td><td class="nowrap">${esc(day(r["updated_at"], timeZone))}</td></tr>`;
    })
    .join("");
  const head = `<tr><th>${sortLink("title", "Title")}</th><th>${sortLink("owner", "Shared by")}</th><th>Shelf</th><th>Topics</th><th>${sortLink("updated", "Updated")}</th></tr>`;
  const table = rows.length === 0
    ? `<p class="empty">${v.query || v.owner || v.topic ? "Nothing matches." : esc(SHARED_EMPTY)}</p>`
    : `<div class="table-wrap"><table class="page-table"><thead>${head}</thead><tbody>${body}</tbody></table></div>`;
  return `<p class="hint crumbs"><a href="/app/knowledge">Reading room</a> / Shared with me</p><div class="card shelf">${search}${filterChips(v, tree)}<p class="hint">${esc(count(total))}</p>${table}${pager(v, total)}</div>`;
}

/** The keys a shared page may link to: its [[links]] and its related keys (at most 50, as the database takes). */
export function linkKeys(p: Row): string[] {
  return [...new Set([...wikiKeys(str(p["body"])), ...strs(p["related"]).map((k) => k.toLowerCase())])].slice(0, 50);
}

/** Link every key the person can read; show the rest as plain text. `found` is app_shared_link_check's answer. */
export function keyLinker(found: readonly Row[]): KeyLinker {
  const byKey = new Map(found.map((r) => [str(r["key"]), r] as const));
  return (key) => {
    const hit = byKey.get(key);
    if (!hit) return null;
    return hit["own"] === true ? `/app/pages/${str(hit["id"])}` : sharedPageAddress(str(hit["id"]));
  };
}

function relatedHtml(p: Row, link: KeyLinker): string {
  const keys = strs(p["related"]).map((k) => k.toLowerCase());
  const chips = keys
    .map((k) => {
      const href = link(k);
      return href === null ? `<span class="chip">${esc(k)}</span>` : `<a class="chip link" href="${esc(href)}">${esc(k)}</a>`;
    })
    .join(" ");
  return keys.length === 0 ? "" : `<section class="card"><h2>Related</h2><p>${chips}</p></section>`;
}

/**
 * One shared page, read only: "Shared by Ona Owner in Clients.", the lead,
 * the facts, the checked line, the text and the related pages the person can
 * read. No Edit, Pin, Mark as checked, Share, History or More; no sources.
 */
export function sharedPageHtml(p: Row, drawer: DrawerDef | undefined, found: readonly Row[], timeZone?: string): string {
  const link = keyLinker(found);
  const topics = strs(p["topics"]);
  const where = topics.length > 0 ? ` in ${esc(topics.join(", "))}` : "";
  const crumb = `<p class="hint crumbs"><a href="${SHARED_HOME}">← Back to Shared with me</a></p>`;
  const by = `<p class="hint shared-by">Shared by ${esc(p["owner_name"])}${where}.</p>`;
  const lead = p["description"] ? `<p class="lead">${esc(p["description"])}</p>` : "";
  const text = `<article class="card markdown">${renderMarkdown(str(p["body"]), link)}</article>`;
  const updated = `<p class="hint">Updated ${esc(day(p["updated_at"], timeZone))}.</p>`;
  return `${crumb}${by}<div class="page-read">${lead}${factsHtml(p, drawer, timeZone)}${trustHtml(p, timeZone)}${updated}${text}${relatedHtml(p, link)}</div>`;
}

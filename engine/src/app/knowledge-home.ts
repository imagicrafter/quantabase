import { day, esc } from "./html.js";
import { drawerIcon, icon } from "./icons.js";
import type { Row } from "./store.js";

/**
 * The Reading room front page: one search box, then what a person most
 * likely wants (Pinned, Recently changed, the shelves), or, with a search,
 * only its results. Pure HTML builders; the handler is in knowledge-routes.ts.
 */

export const RECENT_LIMIT = 10;
const HOME = "/app/knowledge";

export type Shelf = { readonly id: string; readonly label: string; readonly count: number };
export type PageLink = { readonly id: string; readonly title: string; readonly drawer: string };

const str = (v: unknown): string => (typeof v === "string" ? v : v === null || v === undefined ? "" : String(v));

const pageHref = (id: string, back: string): string => `/app/pages/${esc(id)}?back=${esc(encodeURIComponent(back))}`;

export function searchFormHtml(q: string): string {
  return `<form method="get" action="${HOME}" class="search-row"><label class="sr-only" for="q">Search all your pages</label><input type="search" id="q" name="q" value="${esc(q)}" maxlength="100" placeholder="Search all your pages"><button type="submit">${icon("search", 16)}<span class="sr-only">Search</span></button></form>`;
}

function linkListHtml(title: string, links: readonly PageLink[], labels: ReadonlyMap<string, string>): string {
  if (links.length === 0) return "";
  const items = links
    .map((l) => `<li>${icon(drawerIcon(l.drawer), 16)} <a href="${pageHref(l.id, HOME)}">${esc(l.title || l.id)}</a> <span class="hint">${esc(labels.get(l.drawer) ?? l.drawer)}</span></li>`)
    .join("");
  return `<section class="card"><h2>${esc(title)}</h2><ul class="todo">${items}</ul></section>`;
}

function shelvesHtml(shelves: readonly Shelf[]): string {
  const total = shelves.reduce((n, f) => n + f.count, 0);
  const ordered = [...shelves.filter((f) => f.count > 0), ...shelves.filter((f) => f.count === 0)];
  const tiles = ordered
    .map((f) => `<li><a class="folder${f.count === 0 ? " empty" : ""}" href="/app/knowledge/${esc(f.id)}"><span class="folder-icon">${icon(drawerIcon(f.id), 24)}</span><span class="folder-name">${esc(f.label)}</span><span class="count">${esc(f.count)} ${f.count === 1 ? "page" : "pages"}</span></a></li>`)
    .join("");
  const sum = `${esc(total)} ${total === 1 ? "page" : "pages"} ${shelves.length === 1 ? "on 1 shelf" : `on ${esc(shelves.length)} shelves`}.`;
  return `<h2>Shelves</h2><p class="hint">${sum}</p><ul class="folders">${tiles}</ul>`;
}

/** The "Recently changed" card, the same on the front page and on Home. */
export function recentCardHtml(recent: readonly PageLink[], shelves: readonly Shelf[]): string {
  return linkListHtml("Recently changed", recent.slice(0, RECENT_LIMIT), new Map(shelves.map((s) => [s.id, s.label])));
}

/** The front page with no search. */
export function homeHtml(ask: string, shelves: readonly Shelf[], pinned: readonly PageLink[], recent: readonly PageLink[]): string {
  const labels = new Map(shelves.map((s) => [s.id, s.label]));
  return `${searchFormHtml("")}<div class="card callout"><p>${icon("bulb", 18)} ${esc(ask)}</p></div>${linkListHtml("Pinned", pinned, labels)}${recentCardHtml(recent, shelves)}${shelvesHtml(shelves)}`;
}

/** The search results, and nothing else but a way back. */
export function resultsHtml(q: string, rows: readonly Row[], shelves: readonly Shelf[], timeZone?: string): string {
  const labels = new Map(shelves.map((s) => [s.id, s.label]));
  const back = `${HOME}?q=${encodeURIComponent(q)}`;
  const items = rows
    .map((r) => {
      const drawer = str(r["drawer"]);
      const description = str(r["description"]);
      const when = day(r["updated_at"], timeZone);
      return `<li>${icon(drawerIcon(drawer), 16)} <a href="${pageHref(str(r["id"]), back)}">${esc(r["title"])}</a>${description ? `<p class="hint">${esc(description)}</p>` : ""}<span class="hint">${esc(labels.get(drawer) ?? drawer)}${when ? ` · ${esc(when)}` : ""}</span></li>`;
    })
    .join("");
  const count = `${esc(rows.length)} ${rows.length === 1 ? "page matches" : "pages match"}`;
  const found = rows.length === 0 ? '<p class="empty">Nothing matches. Try fewer words.</p>' : `<p class="hint">${count}</p><ul class="results">${items}</ul>`;
  return `${searchFormHtml(q)}${found}<p><a href="${HOME}">Show all shelves</a></p>`;
}

import type { Context } from "hono";
import type { DrawerDef } from "../entities/templates.js";
import { viewPlan, type ViewPlan } from "../entities/views.js";
import { logger } from "../log/logger.js";
import { markHere } from "./chrome.js";
import { UUID, readForm, safeBack, type Allowed, type ScreenDeps } from "./guard.js";
import { appLayout, day, esc, hidden, sendMessage, sendPage } from "./html.js";
import { icon } from "./icons.js";
import { homeHtml, resultsHtml, type PageLink } from "./knowledge-home.js";
import { cellText, fieldLabel } from "./labels.js";
import { appDrawers, DRAWER_ID } from "./knowledge.js";
import { rowsOptionsFor, viewPaneHtml, viewTabsHtml } from "./list-views.js";
import { checkedState, editFormHtml, pageViewHtml } from "./page-view.js";
import { AppMissingFunctionError, type DrawerQuery, type Row } from "./store.js";
import { loadTopicNames } from "./topic-names.js";
import { shareHtml, shareStateOf } from "./share-view.js";
import { sharedPeople, sharedPartHtml, sharedResultsHtml } from "./shared-view.js";
import { isViewer } from "./viewer-gate.js";

/**
 * The Reading room screens, built for thousands of pages:
 *
 *   /app/knowledge                     shelves with counts (no page rows)
 *   /app/knowledge/:drawer             one shelf: a full-width list (paged,
 *                                      sorted, searched, filtered by topic)
 *       ?lv=<name>                     run one of the shelf's list views
 *                                      (Follow up, Pipeline...; list-views.ts)
 *       ?page=<id> [&mode=edit]        old links: redirect to the page alone
 *   /app/pages/:id?back=<shelf>        one page, with a Back link to the list
 *   /app/open?key=...                  follow a [[link]] to your page on that key
 *   POST /app/pages/:id/pin            pin or unpin
 *   POST /app/pages/:id/reviewed       mark reviewed
 *   POST /app/pages/:id/put, /share, /out    put a page in a topic, confirm a team topic, take it out (share-view.ts)
 *
 * Not a wiki app on purpose: no page creation, no rich editor, no comments.
 * New knowledge comes in through Claude; these screens check and correct it.
 */

export type Handler = (c: Context, me: Allowed, deps: ScreenDeps) => Promise<Response>;

const PAGE_SIZES = [25, 50, 100] as const;
const SORTS = ["updated", "title", "key"] as const;
const ASK_CLAUDE = "Ask your Claude to add or change knowledge; use this to check and correct it.";

const str = (v: unknown): string => (typeof v === "string" ? v : v === null || v === undefined ? "" : String(v));
const strs = (v: unknown): string[] => (Array.isArray(v) ? v.map(String) : []);
const object = (v: unknown): Row => (v && typeof v === "object" && !Array.isArray(v) ? (v as Row) : {});

/** `here` picks the menu item and helper line; `mark` (default `here`) is what the sidebar tree marks. */
const show = (c: Context, here: string, title: string, body: string, status: 200 | 400 | 404 = 200, mark: string = here) => {
  markHere(c, mark);
  return sendPage(c, status, appLayout("app", here.split("?")[0] ?? here, title, body));
};

export async function drawerFor(deps: ScreenDeps, id: string): Promise<{ all: readonly DrawerDef[]; def: DrawerDef | undefined }> {
  const all = await appDrawers(deps.store);
  return { all, def: all.find((d) => d.id === id) };
}

// ── the folders ─────────────────────────────────────────────────────────────

export const knowledgeHome: Handler = async (c, me, deps) => {
  const q = (c.req.query("q") ?? "").trim().slice(0, 100);
  const [drawers, tree, found, sharedTree] = await Promise.all([
    appDrawers(deps.store),
    deps.store.knowledgeTree(me.email),
    q ? deps.store.pages(me.email, q) : Promise.resolve(null),
    // null on an old database (no 0111) or a failure: the part is simply not shown.
    deps.store.sharedTree ? deps.store.sharedTree(me.email).catch(() => null) : Promise.resolve(null),
  ]);
  const counts = object(tree["counts"]);
  const shelves = [
    ...drawers.map((d) => ({ id: d.id, label: d.label, count: Number(counts[d.id] ?? 0) })),
    ...Object.keys(counts).filter((k) => DRAWER_ID.test(k) && !drawers.some((d) => d.id === k)).map((k) => ({ id: k, label: k, count: Number(counts[k]) })),
  ];
  const links = (v: unknown): PageLink[] => (Array.isArray(v) ? v.map((r) => ({ id: str(object(r)["id"]), title: str(object(r)["title"]), drawer: str(object(r)["drawer"]) })).filter((l) => UUID.test(l.id)) : []);
  // One more call only when something is shared (the shared tree says so); never one per page.
  const hasShared = sharedPeople(sharedTree).length > 0;
  const sharedFound = q && hasShared && deps.store.sharedPages
    ? await deps.store.sharedPages(me.email, { owner: null, topic: null, query: q, sort: "updated", offset: 0, limit: 10 }).catch(() => null)
    : null;
  const body = found !== null
    ? resultsHtml(q, found, shelves, deps.timeZone) + (sharedFound ? sharedResultsHtml(q, sharedFound, deps.timeZone) : "")
    : homeHtml(ASK_CLAUDE, shelves, links(tree["pinned"]), links(tree["recent"])) + sharedPartHtml(sharedTree, isViewer(me.who));
  return show(c, "/app/knowledge", "Reading room", body);
};

// ── one drawer: list pane + viewer pane ─────────────────────────────────────

export function parseQuery(c: Context, drawer: string): DrawerQuery & { pageNo: number } {
  const q = (c.req.query("q") ?? "").trim().slice(0, 100);
  const topic = (c.req.query("topic") ?? "").trim();
  const sortRaw = c.req.query("sort") ?? "updated";
  const sort = (SORTS as readonly string[]).includes(sortRaw) ? (sortRaw as DrawerQuery["sort"]) : "updated";
  const dir = c.req.query("dir");
  const desc = dir === undefined ? sort === "updated" : dir !== "asc";
  const sizeRaw = Number(c.req.query("size") ?? 50);
  const limit = (PAGE_SIZES as readonly number[]).includes(sizeRaw) ? sizeRaw : 50;
  const unchecked = c.req.query("checked") === "no";
  const pageNo = Math.max(1, Math.min(10_000, Math.floor(Number(c.req.query("p") ?? 1)) || 1));
  return {
    drawer, query: q || null, topic: /^[a-z0-9][a-z0-9_-]{0,62}$/.test(topic) ? topic : null,
    sort, desc, limit, offset: (pageNo - 1) * limit, pageNo, unchecked,
  };
}

type View = DrawerQuery & { pageNo: number; lv: string | null };

/** The drawer address with some parameters changed (null removes one). */
export function drawerHref(v: View, change: Readonly<Record<string, string | number | null>> = {}): string {
  const base: Record<string, string | number | null> = {
    lv: v.lv, q: v.query, topic: v.topic, checked: v.unchecked ? "no" : null, sort: v.sort === "updated" ? null : v.sort,
    dir: v.desc === (v.sort === "updated") ? null : v.desc ? "desc" : "asc",
    size: v.limit === 50 ? null : v.limit, p: v.pageNo === 1 ? null : v.pageNo,
  };
  const merged = { ...base, ...change };
  const qs = Object.entries(merged)
    .filter(([, val]) => val !== null && val !== "")
    .map(([k, val]) => `${encodeURIComponent(k)}=${encodeURIComponent(String(val))}`)
    .join("&");
  return `/app/knowledge/${v.drawer}${qs ? `?${qs}` : ""}`;
}

/** A page's address with the address its Back link goes to. */
export const pageAddress = (id: string, back: string): string => `/app/pages/${id}?back=${encodeURIComponent(back)}`;

/** A page's own address, with the shelf address it was opened from as its Back link. */
const pageLink = (v: View, id: string): string => pageAddress(id, drawerHref(v));

/** The few columns a drawer shows besides title: its list views' fields. */
export function listColumns(def: DrawerDef | undefined): string[] {
  if (!def) return [];
  const names = def.list_views.flatMap((lv) => [lv.filter, lv.sort].filter((x): x is string => typeof x === "string"));
  return [...new Set(names)].filter((n) => def.fields.some((f) => f.name === n)).slice(0, 3);
}

function pager(v: View, total: number): string {
  const pages = Math.max(1, Math.ceil(total / v.limit));
  const at = Math.min(v.pageNo, pages);
  const nums = [...new Set([1, at - 2, at - 1, at, at + 1, at + 2, pages])].filter((n) => n >= 1 && n <= pages).sort((a, b) => a - b);
  const links: string[] = [];
  let prev = 0;
  for (const n of nums) {
    if (n - prev > 1) links.push('<span class="gap">…</span>');
    links.push(n === at ? `<strong aria-current="page">${n}</strong>` : `<a href="${esc(drawerHref(v, { p: n === 1 ? null : n }))}">${n}</a>`);
    prev = n;
  }
  const prevLink = at > 1 ? `<a href="${esc(drawerHref(v, { p: at - 1 === 1 ? null : at - 1 }))}" rel="prev">Previous</a>` : '<span class="disabled">Previous</span>';
  const nextLink = at < pages ? `<a href="${esc(drawerHref(v, { p: at + 1 }))}" rel="next">Next</a>` : '<span class="disabled">Next</span>';
  const sizes = PAGE_SIZES.map((s) => (s === v.limit ? `<strong>${s}</strong>` : `<a href="${esc(drawerHref(v, { size: s === 50 ? null : s, p: null }))}">${s}</a>`)).join(" ");
  return `<nav class="pager" aria-label="Pages">${prevLink} ${links.join(" ")} ${nextLink}<span class="sizes">Per page: ${sizes}</span></nav>`;
}

function sortLink(v: View, col: DrawerQuery["sort"], label: string): string {
  const active = v.sort === col;
  const nextDesc = active ? !v.desc : col === "updated";
  const arrow = active ? (v.desc ? " ↓" : " ↑") : "";
  return `<a href="${esc(drawerHref(v, { sort: col === "updated" ? null : col, dir: nextDesc === (col === "updated") ? null : nextDesc ? "desc" : "asc", p: null }))}">${esc(label)}${arrow}</a>`;
}

function tabs(v: View, def: DrawerDef | undefined): string {
  return viewTabsHtml(def, v.lv, (lv) => drawerHref({ ...v, lv, query: null, sort: "updated", desc: true, pageNo: 1 }, { mode: null }));
}

/** The filter row: Not checked yet, then the topics (when there are any). */
function chipsRow(v: View, topics: readonly string[]): string {
  const chip = (on: boolean, href: string, label: string) => `<a class="chip link${on ? " on" : ""}" href="${esc(href)}">${label}</a>`;
  const checked = chip(v.unchecked, drawerHref(v, { checked: v.unchecked ? null : "no", p: null }), "Not checked yet");
  const all = topics.length === 0 ? [] : [chip(v.topic === null, drawerHref(v, { topic: null, p: null }), "All topics"), ...topics.map((t) => chip(v.topic === t, drawerHref(v, { topic: t, p: null }), esc(t)))];
  return `<p class="chips">${[checked, ...all].join(" ")}</p>`;
}

function listPane(v: View, def: DrawerDef | undefined, result: Row, timeZone?: string): string {
  const rows = Array.isArray(result["rows"]) ? (result["rows"] as Row[]) : [];
  const total = Number(result["total"] ?? 0);
  const cols = listColumns(def);
  const topics = strs(result["topics"]);
  const chipsHtml = chipsRow(v, topics);
  const keep = (["sort", "dir", "size", "topic", "checked"] as const)
    .map((k) => {
      const val = new URL(`http://x${drawerHref(v)}`).searchParams.get(k);
      return val ? hidden(k, val) : "";
    })
    .join("");
  const search = `<form method="get" action="/app/knowledge/${esc(v.drawer)}" class="search-row">${keep}<label class="sr-only" for="q">Search this shelf</label><input type="search" id="q" name="q" value="${esc(v.query ?? "")}" maxlength="100" placeholder="Search ${esc(def?.label ?? v.drawer)}"><button type="submit">${icon("search", 16)}<span class="sr-only">Search</span></button></form><p class="hint"><a href="/app/knowledge">Search all shelves</a></p>`;
  const head = `<tr><th>${sortLink(v, "title", "Title")}</th>${cols.map((c) => `<th>${esc(fieldLabel(c, def?.fields))}</th>`).join("")}<th>${sortLink(v, "updated", "Updated")}</th></tr>`;
  const body = rows
    .map((r) => {
      const id = str(r["id"]);
      const fields = object(r["fields"]);
      return `<tr><td><a href="${esc(pageLink(v, id))}">${esc(r["title"])}</a></td>${cols.map((c) => `<td>${esc(cellText(def?.fields.find((f) => f.name === c)?.kind, fields[c], timeZone))}</td>`).join("")}<td class="nowrap">${esc(day(r["updated_at"], timeZone))}</td></tr>`;
    })
    .join("");
  const table = rows.length === 0
    ? `<p class="empty">${v.query || v.topic ? "Nothing matches." : `No pages in ${esc(def?.label ?? v.drawer)} yet.`}</p>`
    : `<div class="table-wrap"><table class="page-table"><thead>${head}</thead><tbody>${body}</tbody></table></div>`;
  return `${tabs(v, def)}${search}${chipsHtml}<p class="hint">${esc(total)} ${total === 1 ? "page" : "pages"}</p>${table}${pager(v, total)}`;
}

/** Administrators: open Repair with this page and the item that last wrote it filled in. */
function repairLink(p: Row): string {
  const sources = Array.isArray(p["sources"]) ? (p["sources"] as unknown[]) : [];
  const last = sources[sources.length - 1];
  const item = last && typeof last === "object" ? str((last as Row)["item"]) : "";
  const q = `page=${encodeURIComponent(str(p["id"]))}${/^[0-9a-f-]{36}$/.test(item) ? `&item=${item}` : ""}`;
  return `<a class="button secondary" href="/setup/repair?${esc(q)}">Repair</a>`;
}

export function pageActions(me: Allowed, deps: ScreenDeps, p: Row, back: string): { pinForm: string; reviewForm: string; reindexForm: string } {
  const id = str(p["id"]);
  const csrf = deps.csrf.token(me.email, `page:${id}`);
  const form = (action: string, inner: string, label: string, cls = "secondary") =>
    `<form method="post" action="${esc(action)}" class="inline">${hidden("csrf", csrf)}${hidden("back", back)}${inner}<button type="submit" class="${cls}">${label}</button></form>`;
  const pinned = p["pinned"] === true;
  const isAdmin = me.who?.["role"] === "administrator";
  const adminCsrf = deps.csrf.token(me.email, "indexing");
  return {
    pinForm: form(`/app/pages/${id}/pin`, hidden("pin", pinned ? "no" : "yes"), pinned ? "Unpin" : "Pin"),
    reviewForm: checkedState(p) === "checked" ? "" : form(`/app/pages/${id}/reviewed`, "", "Mark as checked"),
    reindexForm: isAdmin
      ? `<form method="post" action="/setup/indexing/reindex" class="inline">${hidden("csrf", adminCsrf)}${hidden("page", id)}<button type="submit" class="secondary">Re-index</button></form>${repairLink(p)}`
      : "",
  };
}

const NEEDS_UPDATE = "This filter needs a database update. Ask an administrator to open Settings > Database.";

/** The shelf's page list. A database without 0102 cannot filter: give the plain list and say so. */
async function shelfPages(deps: ScreenDeps, email: string, q: DrawerQuery): Promise<{ result: Row; outdated: boolean }> {
  try {
    return { result: await deps.store.drawerPages(email, q), outdated: false };
  } catch (err) {
    if (!(q.unchecked && err instanceof AppMissingFunctionError)) throw err;
    return { result: await deps.store.drawerPages(email, { ...q, unchecked: false }), outdated: true };
  }
}

export const knowledgeDrawer: Handler = async (c, me, deps) => {
  const id = c.req.param("drawer") ?? "";
  if (!DRAWER_ID.test(id)) return sendMessage(c, "app", 404, "Not found", "There is no such shelf.");
  const { def } = await drawerFor(deps, id);
  const parsed = parseQuery(c, id);
  const lvRaw = c.req.query("lv") ?? "";
  const plan: ViewPlan | undefined = def && /^[a-z][a-z0-9_-]{0,63}$/.test(lvRaw) ? viewPlan(def, lvRaw) : undefined;
  const v: View = { ...parsed, lv: plan ? plan.name : null };
  const open = c.req.query("page") ?? "";
  if (UUID.test(open)) return c.redirect(c.req.query("mode") === "edit" ? `/app/pages/${open}/edit` : pageLink(v, open), 302);
  const [{ result, outdated }, viewRows] = await Promise.all([
    plan ? Promise.resolve({ result: { total: 1 } as Row, outdated: false }) : shelfPages(deps, me.email, parsed),
    plan
      ? deps.store.entityRows(me.email, [id], rowsOptionsFor(plan)).then(
          (got) => (v.topic ? { ...got, rows: got.rows.filter((r) => strs(r["topics"]).includes(v.topic ?? "")) } : got),
          () => null,
        )
      : Promise.resolve(null),
  ]);
  if (!def && Number(result["total"] ?? 0) === 0) return sendMessage(c, "app", 404, "Not found", "There is no such shelf.");
  const label = def?.label ?? id;
  const list = plan && def
    ? tabs(v, def) + viewPaneHtml({ plan, def, rows: viewRows, listColumns: listColumns(def), nowMs: deps.now(), ...(deps.timeZone ? { timeZone: deps.timeZone } : {}), pageHref: (pid) => pageLink(v, pid) })
    : listPane(v, def, result, deps.timeZone);
  const body = `<p class="hint crumbs"><a href="/app/knowledge">Reading room</a> / ${esc(label)} · ${esc(ASK_CLAUDE)}</p><div class="card shelf">${outdated ? `<p class="hint warn">${esc(NEEDS_UPDATE)}</p>` : ""}${list}</div>`;
  return show(c, `/app/knowledge/${id}`, label, body);
};

// ── one page alone, and following a [[link]] ────────────────────────────────

export const pageAlone: Handler = async (c, me, deps) => {
  const id = c.req.param("id") ?? "";
  if (!UUID.test(id)) return sendMessage(c, "app", 404, "Not found", "There is no such page.");
  const [p, links, history, share, names] = await Promise.all([
    deps.store.pageView(me.email, id),
    deps.store.pageLinks(me.email, id),
    deps.store.history(me.email, id).catch(() => []),
    deps.store.shareState(me.email, id).catch(() => null),
    loadTopicNames(deps.store, me.email),
  ]);
  if (!p) return sendMessage(c, "app", 404, "Not found", "You have no such page.");
  const shelf = `/app/knowledge/${str(p["drawer"])}`;
  const { def } = await drawerFor(deps, str(p["drawer"]));
  const back = safeBack(c.req.query("back"), shelf);
  const self = pageAddress(id, back);
  // A Viewer owns no page and never sees the block.
  const shared = me.who?.["role"] === "viewer" ? "" : shareHtml(shareStateOf(share), id, deps.csrf.token(me.email, `page:${id}`), self, names);
  const ctx = { back, history, share: shared, names, readOnly: me.who?.["role"] === "viewer", ...(deps.timeZone ? { timeZone: deps.timeZone } : {}) };
  return show(c, `/app/pages/${id}`, str(p["title"]), pageViewHtml(p, def, links, pageActions(me, deps, p, self), ctx), 200, shelf);
};

export const pageEdit: Handler = async (c, me, deps) => {
  const id = c.req.param("id") ?? "";
  if (!UUID.test(id)) return sendMessage(c, "app", 404, "Not found", "There is no such page.");
  const p = await deps.store.pageView(me.email, id);
  if (!p) return sendMessage(c, "app", 404, "Not found", "You have no such page.");
  const shelf = `/app/knowledge/${str(p["drawer"])}`;
  const { def } = await drawerFor(deps, str(p["drawer"]));
  const back = safeBack(c.req.query("back"), shelf);
  const crumb = `<p class="hint crumbs"><a href="${esc(pageAddress(id, back))}">Back to the page</a></p>`;
  return show(c, `/app/pages/${id}`, `Edit: ${str(p["title"])}`, crumb + editFormHtml(p, def, deps.csrf.token(me.email, `page:${id}`), deps.timeZone, back), 200, shelf);
};

export const openByKey: Handler = async (c, me, deps) => {
  const key = (c.req.query("key") ?? "").trim().toLowerCase().slice(0, 200);
  if (!key) return sendMessage(c, "app", 404, "Not found", "No page key was given.");
  const hit = (await deps.store.pages(me.email, key)).find((r) => r["key"] === key);
  if (!hit) return sendMessage(c, "app", 404, "No page yet", `You have no page with the key ${key}. Ask your Claude to add it if it should exist.`);
  return c.redirect(`/app/pages/${str(hit["id"])}`, 302);
};

export const pinPage: Handler = async (c, me, deps) => {
  const id = c.req.param("id") ?? "";
  if (!UUID.test(id)) return sendMessage(c, "app", 404, "Not found", "There is no such page.");
  const sent = await readForm(c, deps, "app", me.email, `page:${id}`);
  if (!sent.ok) return sent.response;
  const ok = await deps.store.pin(me.email, id, sent.form["pin"] === "yes");
  if (!ok) return sendMessage(c, "app", 404, "Not found", "You have no such page.");
  return c.redirect(safeBack(sent.form["back"], `/app/pages/${id}`), 303);
};

export const markReviewed: Handler = async (c, me, deps) => {
  const id = c.req.param("id") ?? "";
  if (!UUID.test(id)) return sendMessage(c, "app", 404, "Not found", "There is no such page.");
  const sent = await readForm(c, deps, "app", me.email, `page:${id}`);
  if (!sent.ok) return sent.response;
  const ok = await deps.store.markReviewed(me.email, id);
  logger.info({ page: id, ok }, "app: page marked reviewed");
  if (!ok) return sendMessage(c, "app", 404, "Not found", "You have no such page.");
  return c.redirect(safeBack(sent.form["back"], `/app/pages/${id}`), 303);
};

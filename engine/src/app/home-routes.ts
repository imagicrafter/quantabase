import type { Context, Hono } from "hono";
import { getChrome } from "./chrome.js";
import type { Allowed, ScreenDeps } from "./guard.js";
import { appLayout, card, esc, sendPage } from "./html.js";
import { appDrawers } from "./knowledge.js";
import { recentCardHtml, searchFormHtml, type PageLink, type Shelf } from "./knowledge-home.js";
import { FOLLOW_UP_ROWS, followUpCardHtml, followUpDrawers } from "./list-views.js";
import { homeBackupLine, readBackupLight } from "./backup-light.js";
import type { Row } from "./store.js";
import { sharedPartHtml, sharedPeople } from "./shared-view.js";
import { isViewer } from "./viewer-gate.js";

/**
 * /app: what needs this person today, on one screen, top to bottom: the
 * search box, what needs you (changes to approve, held mail), the follow-ups
 * of the week, what changed lately, and a quiet line when the library is
 * empty. Read only. A card that cannot be read says so; it never fails the page.
 */

type Handler = (c: Context, me: Allowed, deps: ScreenDeps) => Promise<Response>;

const EMPTY_LIBRARY = "Your library is empty. Ask your Claude to tell it about a client, a decision or how you do a job, or connect a source.";

/** The one plain line a Viewer sees where a Member would see their own pages. */
export const VIEWER_EMPTY = "Pages shared with you appear here.";

const safe = <T,>(p: Promise<T>): Promise<T | null> => p.catch(() => null);

/** The "Needs you" card: a line for each thing with a count, or the plain all-clear. */
export function needsYouHtml(reviews: readonly Row[] | null, flagged: readonly Row[] | null, extra = ""): string {
  const lines: string[] = [];
  const unread: string[] = [];
  const add = (rows: readonly Row[] | null, label: string, href: string): void => {
    if (rows === null) unread.push(`<li>${esc(label)}: this list could not be read just now. <a href="${esc(href)}">Open it</a>.</li>`);
    else if (rows.length > 0) lines.push(`<li><a href="${esc(href)}">${esc(label)}</a> <span class="count">${esc(rows.length)}</span></li>`);
  };
  add(reviews, "Changes to approve", "/app/reviews");
  add(flagged, "Held mail", "/app/flagged");
  if (extra) lines.push(extra);
  const body = lines.length + unread.length === 0
    ? "<p>Nothing needs you.</p>"
    : `<ul class="todo">${lines.join("")}${unread.join("")}</ul>`;
  return card(`<h2>Needs you</h2>${body}`);
}

const home: Handler = async (c, me, deps) => {
  const drawers = followUpDrawers(await appDrawers(deps.store).catch(() => []));
  // The backup is the Engine owner's alone: nobody else causes a backup read, or sees a line.
  const owner = me.who?.["is_owner"] === true;
  const [reviews, flagged, follow, backup] = await Promise.all([
    safe(deps.store.reviews(me.email, "pending")),
    safe(deps.store.flagged(me.email)),
    drawers.length ? safe(deps.store.entityRows(me.email, drawers.map((d) => d.id), FOLLOW_UP_ROWS)) : Promise.resolve(null),
    owner ? readBackupLight(deps.store, me.email, deps.now(), deps.timeZone) : Promise.resolve({ kind: "none" as const }),
  ]);
  // The menu already read the Reading room tree for this request: reuse it, no second call.
  const tree = getChrome(c)?.tree;
  const shelves: Shelf[] = tree?.drawers.map((d) => ({ id: d.id, label: d.label, count: d.count })) ?? [];
  const recent: PageLink[] = tree ? [...tree.recent] : [];
  const pages = shelves.reduce((n, s) => n + s.count, 0);
  const recentCard = tree
    ? recentCardHtml(recent, shelves)
    : card('<h2>Recently changed</h2><p class="hint">This list could not be read just now. <a href="/app/knowledge">Open the Reading room</a>.</p>');
  const emptyLine = tree && pages === 0 ? `<p class="hint">${esc(EMPTY_LIBRARY)} <a href="/app/sources">Sources</a></p>` : "";
  const follows = drawers.length
    ? followUpCardHtml(follow, drawers, deps.now(), deps.timeZone, "Follow up this week")
    : "";
  const viewer = isViewer(me.who);
  // A Viewer's Home is their reading list: the shared part (or the plain line when nothing is shared).
  const sharedTree = viewer && deps.store.sharedTree ? await deps.store.sharedTree(me.email).catch(() => null) : null;
  const body = viewer
    ? searchFormHtml("") + recentCard + (sharedPeople(sharedTree).length > 0 ? sharedPartHtml(sharedTree, true) : `<p class="hint">${esc(VIEWER_EMPTY)}</p>`)
    : searchFormHtml("") + needsYouHtml(reviews, flagged, homeBackupLine(backup)) + follows + recentCard + emptyLine;
  return sendPage(c, 200, appLayout("app", "/app", "Home", body));
};

export function addHomeRoutes(app: Hono, h: (handler: Handler) => (c: Context) => Promise<Response>): void {
  app.get("/", h(home));
}

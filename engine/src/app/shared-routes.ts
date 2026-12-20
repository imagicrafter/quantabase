import type { Context } from "hono";
import { UUID, type Allowed, type ScreenDeps } from "./guard.js";
import { appLayout, sendMessage, sendPage } from "./html.js";
import { markHere } from "./chrome.js";
import { UPDATE_NEEDED_TEXT } from "./db-update.js";
import { appDrawers } from "./knowledge.js";
import { drawerFor } from "./knowledge-routes.js";
import { linkKeys, SHARED_HOME, SHARED_PAGE_SIZE, sharedListHtml, sharedPageHtml, type SharedView } from "./shared-view.js";
import { AppMissingFunctionError, type Row } from "./store.js";

/**
 * "Shared with me" (0111), read only:
 *
 *   /app/shared          the pages others shared with this person (people and
 *                        topic filters, a search box, newest first)
 *   /app/shared/:id      one of them, with no buttons
 *
 * A page that does not exist and one this person may not read give the same
 * answer. An old database (no 0111) says "Database update needed".
 */

type Handler = (c: Context, me: Allowed, deps: ScreenDeps) => Promise<Response>;

const HANDLE = /^[a-z0-9][a-z0-9._-]{0,63}$/;
const TOPIC = /^[a-z0-9][a-z0-9_-]{0,62}$/;
const SORTS = ["updated", "title", "owner"] as const;

const str = (v: unknown): string => (typeof v === "string" ? v : v === null || v === undefined ? "" : String(v));

const show = (c: Context, here: string, title: string, body: string, status: 200 | 404 = 200) => {
  markHere(c, "/app/knowledge");
  return sendPage(c, status, appLayout("app", here, title, body));
};

const needsUpdate = (c: Context) => sendMessage(c, "app", 503, "Database update needed", UPDATE_NEEDED_TEXT);

export function parseShared(c: Context): SharedView {
  const owner = (c.req.query("owner") ?? "").trim();
  const topic = (c.req.query("topic") ?? "").trim();
  const q = (c.req.query("q") ?? "").trim().slice(0, 100);
  const sortRaw = c.req.query("sort") ?? "updated";
  return {
    owner: HANDLE.test(owner) ? owner : null,
    topic: TOPIC.test(topic) ? topic : null,
    query: q || null,
    sort: (SORTS as readonly string[]).includes(sortRaw) ? (sortRaw as SharedView["sort"]) : "updated",
    pageNo: Math.max(1, Math.min(10_000, Math.floor(Number(c.req.query("p") ?? 1)) || 1)),
  };
}

export const sharedList: Handler = async (c, me, deps) => {
  const { sharedPages, sharedTree } = deps.store;
  if (!sharedPages || !sharedTree) return needsUpdate(c);
  const v = parseShared(c);
  try {
    const [result, tree, drawers] = await Promise.all([
      sharedPages(me.email, { owner: v.owner, topic: v.topic, query: v.query, sort: v.sort, offset: (v.pageNo - 1) * SHARED_PAGE_SIZE, limit: SHARED_PAGE_SIZE }),
      sharedTree(me.email).catch(() => null),
      appDrawers(deps.store).catch(() => []),
    ]);
    const shelves = new Map(drawers.map((d) => [d.id, d.label] as const));
    return show(c, SHARED_HOME, "Shared with me", sharedListHtml(v, result, tree, shelves, deps.timeZone));
  } catch (err) {
    if (err instanceof AppMissingFunctionError) return needsUpdate(c);
    throw err;
  }
};

export const sharedPage: Handler = async (c, me, deps) => {
  const id = c.req.param("id") ?? "";
  const notFound = () => sendMessage(c, "app", 404, "Not found", "There is no such page.");
  if (!UUID.test(id)) return notFound();
  const { sharedPage: read, sharedLinks } = deps.store;
  if (!read) return needsUpdate(c);
  let p: Row | null;
  try {
    p = await read(me.email, id);
  } catch (err) {
    if (err instanceof AppMissingFunctionError) return needsUpdate(c);
    throw err;
  }
  if (!p) return notFound();
  const keys = linkKeys(p);
  const [found, { def }] = await Promise.all([
    sharedLinks && keys.length > 0 ? sharedLinks(me.email, keys).catch((): Row[] => []) : Promise.resolve([] as Row[]),
    drawerFor(deps, str(p["drawer"])),
  ]);
  return show(c, `${SHARED_HOME}/${id}`, str(p["title"]), sharedPageHtml(p, def, found, deps.timeZone));
};

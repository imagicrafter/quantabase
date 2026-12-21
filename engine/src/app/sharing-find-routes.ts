import type { Context, Hono } from "hono";
import { logger } from "../log/logger.js";
import { readForm, UUID, type Allowed, type ScreenDeps } from "./guard.js";
import { appLayout, sendMessage, sendPage } from "./html.js";
import { markHere } from "./chrome.js";
import { UPDATE_NEEDED_TEXT } from "./db-update.js";
import { SHARING_HOME, SHARING_SCOPE } from "./sharing-view.js";
import { OTHER_FIELD, PAGE_FIELD, doneHtml, findHtml, reviewHtml } from "./sharing-find-view.js";
import type { Row } from "./store.js";

/**
 * Find pages for an own topic, and the one confirm step (0117):
 *
 *   GET  /app/sharing/:topic/find         the state of the search (none, waiting, running, done, error)
 *   POST /app/sharing/:topic/find         ask for a search
 *   POST /app/sharing/:topic/find/cancel  stop it, or discard its list
 *   POST /app/sharing/:topic/review       the ticked pages: who reads them, what is blocked, what else opens
 *   POST /app/sharing/:topic/put          the yes (the database checks the list you saw)
 *
 * The database decides every answer; an old database says "Database update needed".
 */

type Handler = (c: Context, me: Allowed, deps: ScreenDeps) => Promise<Response>;
type Wrap = (handler: Handler) => (c: Context) => Promise<Response>;

const TOPIC = /^[a-z0-9][a-z0-9_-]{0,62}$/;
const MAX_PAGES = 200;

const str = (v: unknown): string => (typeof v === "string" ? v : v === null || v === undefined ? "" : String(v));
const rowsOf = (v: unknown): Row[] => (Array.isArray(v) ? (v as Row[]).filter((r) => r && typeof r === "object") : []);

const show = (c: Context, title: string, body: string) => {
  markHere(c, SHARING_HOME);
  return sendPage(c, 200, appLayout("app", SHARING_HOME, title, body));
};
const needsUpdate = (c: Context) => sendMessage(c, "app", 503, "Database update needed", UPDATE_NEEDED_TEXT);
const noTopic = (c: Context) => sendMessage(c, "app", 404, "Not found", "There is no such topic.");
const csrfFor = (me: Allowed, deps: ScreenDeps) => deps.csrf.token(me.email, SHARING_SCOPE);

async function ownTopic(deps: ScreenDeps, email: string, slug: string): Promise<Row | null> {
  if (!TOPIC.test(slug) || !deps.store.myTopics) return null;
  const mine = await deps.store.myTopics(email);
  return rowsOf(mine["topics"]).find((t) => str(t["topic"]) === slug) ?? null;
}

/** The page ids ticked on a form: one field per page, named by its prefix. */
export function idsWithPrefix(form: Readonly<Record<string, string>>, prefix: string): string[] {
  const ids = Object.keys(form)
    .filter((k) => k.startsWith(prefix))
    .map((k) => k.slice(prefix.length))
    .filter((id) => UUID.test(id));
  return [...new Set(ids)].slice(0, MAX_PAGES);
}

const findId = (form: Readonly<Record<string, string>>): string | null => (UUID.test(form["find"] ?? "") ? (form["find"] as string) : null);

const findPage: Handler = async (c, me, deps) => {
  const slug = c.req.param("topic") ?? "";
  const t = await ownTopic(deps, me.email, slug);
  if (!t) return noTopic(c);
  if (!deps.store.findTopicState) return needsUpdate(c);
  const state = await deps.store.findTopicState(me.email, slug);
  return show(c, "Find pages", findHtml({ csrf: csrfFor(me, deps), topic: t, state }));
};

const askFind: Handler = async (c, me, deps) => {
  const slug = c.req.param("topic") ?? "";
  const t = await ownTopic(deps, me.email, slug);
  if (!t) return noTopic(c);
  if (!deps.store.findTopicPages) return needsUpdate(c);
  const sent = await readForm(c, deps, "app", me.email, SHARING_SCOPE);
  if (!sent.ok) return sent.response;
  const state = deps.store.findTopicState ? await deps.store.findTopicState(me.email, slug) : { status: "none" };
  // A finished list is replaced by a new search; a running one is left alone.
  if (state["status"] === "done" || state["status"] === "error") await deps.store.findTopicCancel?.(me.email, slug);
  if (state["status"] !== "waiting" && state["status"] !== "running") await deps.store.findTopicPages(me.email, slug);
  return c.redirect(`${SHARING_HOME}/${encodeURIComponent(slug)}/find`, 303);
};

const cancelFind: Handler = async (c, me, deps) => {
  const slug = c.req.param("topic") ?? "";
  const t = await ownTopic(deps, me.email, slug);
  if (!t) return noTopic(c);
  if (!deps.store.findTopicCancel) return needsUpdate(c);
  const sent = await readForm(c, deps, "app", me.email, SHARING_SCOPE);
  if (!sent.ok) return sent.response;
  await deps.store.findTopicCancel(me.email, slug);
  return c.redirect(SHARING_HOME, 303);
};

async function review(c: Context, me: Allowed, deps: ScreenDeps, t: Row, ids: readonly string[], find: string | null, changed: boolean): Promise<Response> {
  if (!deps.store.topicPagesPreview) return needsUpdate(c);
  if (ids.length === 0) return sendMessage(c, "app", 400, "Nothing ticked", "Tick at least one page, then review again.");
  const preview = await deps.store.topicPagesPreview(me.email, str(t["topic"]), ids);
  return show(c, "Put pages in a topic", reviewHtml({ csrf: csrfFor(me, deps), topic: t, preview, find, changed }));
}

const reviewPages: Handler = async (c, me, deps) => {
  const slug = c.req.param("topic") ?? "";
  const t = await ownTopic(deps, me.email, slug);
  if (!t) return noTopic(c);
  const sent = await readForm(c, deps, "app", me.email, SHARING_SCOPE);
  if (!sent.ok) return sent.response;
  return review(c, me, deps, t, idsWithPrefix(sent.form, PAGE_FIELD), findId(sent.form), false);
};

const putPages: Handler = async (c, me, deps) => {
  const slug = c.req.param("topic") ?? "";
  const t = await ownTopic(deps, me.email, slug);
  if (!t) return noTopic(c);
  if (!deps.store.topicPagesApply) return needsUpdate(c);
  const sent = await readForm(c, deps, "app", me.email, SHARING_SCOPE);
  if (!sent.ok) return sent.response;
  const ids = idsWithPrefix(sent.form, PAGE_FIELD);
  const expected = idsWithPrefix(sent.form, OTHER_FIELD);
  const find = findId(sent.form);
  if (ids.length === 0) return sendMessage(c, "app", 400, "Nothing ticked", "Tick at least one page, then review again.");
  const result = await deps.store.topicPagesApply(me.email, slug, ids, expected, find);
  // What opens changed since the owner looked: show the lists again, share nothing.
  if (result["changed"] === true) return review(c, me, deps, t, ids, find, true);
  logger.info({ shared: result["shared"], failed: rowsOf(result["failed"]).length }, "app: pages put in own topic");
  return show(c, "Done", doneHtml(t, result));
};

export function addSharingFindRoutes(app: Hono, h: Wrap): void {
  app.get("/sharing/:topic/find", h(findPage));
  app.post("/sharing/:topic/find", h(askFind));
  app.post("/sharing/:topic/find/cancel", h(cancelFind));
  app.post("/sharing/:topic/review", h(reviewPages));
  app.post("/sharing/:topic/put", h(putPages));
}

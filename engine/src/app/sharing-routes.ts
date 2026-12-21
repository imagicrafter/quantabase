import type { Context, Hono } from "hono";
import { logger } from "../log/logger.js";
import { readForm, UUID, type Allowed, type ScreenDeps } from "./guard.js";
import { appLayout, sendMessage, sendPage } from "./html.js";
import { markHere } from "./chrome.js";
import { UPDATE_NEEDED_TEXT } from "./db-update.js";
import {
  SHARING_HOME, SHARING_PAGE_SIZE, SHARING_SCOPE, leaveHtml, notSharedHtml, pickerHtml, previewHtml, removeHtml, renameHtml, sharingHtml,
} from "./sharing-view.js";
import { addSharingFindRoutes } from "./sharing-find-routes.js";
import { AppMissingFunctionError, type Row } from "./store.js";

/**
 * The Sharing screen (0113):
 *
 *   GET  /app/sharing                      My topics (Members, Administrators) and Shared with me (everyone)
 *   POST /app/sharing/new                  make a topic of your own
 *   GET/POST /app/sharing/:topic/rename    rename one
 *   GET/POST /app/sharing/:topic/remove    see what it would change, then remove it
 *   GET  /app/sharing/:topic/not-shared    your pages in it that nobody can read, and why
 *   GET  /app/sharing/:topic/share         pick a person; then see everything they would read, search as them
 *   POST /app/sharing/:topic/share         confirm (the database checks the count you saw)
 *   POST /app/sharing/:topic/stop          stop sharing with one person
 *   GET/POST /app/sharing/:topic/find, review, put   find pages for a topic, then the one yes (sharing-find-routes.ts)
 *   GET/POST /app/sharing/leave            drop a topic someone shared with you (the one write a Viewer may do)
 *
 * The database decides every answer. An old database (no 0113) says
 * "Database update needed" here and has no menu item.
 */

type Handler = (c: Context, me: Allowed, deps: ScreenDeps) => Promise<Response>;

const TOPIC = /^[a-z0-9][a-z0-9_-]{0,62}$/;
const FLASH: Readonly<Record<string, string>> = {
  made: "The topic is made. Only you see it until you share it.",
  renamed: "Renamed.",
  removed: "The topic is removed.",
  shared: "Shared.",
  stopped: "Sharing stopped.",
  left: "You left the topic.",
};

const str = (v: unknown): string => (typeof v === "string" ? v : v === null || v === undefined ? "" : String(v));
const rowsOf = (v: unknown): Row[] => (Array.isArray(v) ? (v as Row[]).filter((r) => r && typeof r === "object") : []);

const show = (c: Context, title: string, body: string, status: 200 | 404 = 200) => {
  markHere(c, SHARING_HOME);
  return sendPage(c, status, appLayout("app", SHARING_HOME, title, body));
};
const needsUpdate = (c: Context) => sendMessage(c, "app", 503, "Database update needed", UPDATE_NEEDED_TEXT);
const noTopic = (c: Context) => sendMessage(c, "app", 404, "Not found", "There is no such topic.");
const csrfFor = (me: Allowed, deps: ScreenDeps) => deps.csrf.token(me.email, SHARING_SCOPE);
const back = (c: Context, done: string) => c.redirect(`${SHARING_HOME}?done=${done}`, 303);

/** The caller's own topic from the screen's list, or null (a team topic, someone else's and a made-up slug look the same). */
async function ownTopic(deps: ScreenDeps, email: string, slug: string): Promise<Row | null> {
  if (!TOPIC.test(slug) || !deps.store.myTopics) return null;
  const mine = await deps.store.myTopics(email);
  return rowsOf(mine["topics"]).find((t) => str(t["topic"]) === slug) ?? null;
}

const pageNumber = (raw: string | undefined): number => Math.max(1, Math.min(10_000, Math.floor(Number(raw ?? 1)) || 1));

export const sharingHome: Handler = async (c, me, deps) => {
  const { myTopics, sharedTopics } = deps.store;
  if (!myTopics || !sharedTopics) return needsUpdate(c);
  try {
    const [mine, shared] = await Promise.all([myTopics(me.email), sharedTopics(me.email)]);
    const flash = FLASH[c.req.query("done") ?? ""];
    // A Viewer sees only the lower part (and their own topics read-only if they have any).
    const hasOwn = mine["can_manage"] === true || rowsOf(mine["topics"]).length > 0;
    const admin = me.who?.["role"] === "administrator"
      ? '<div class="card"><p class="hint">This is your own sharing. Every team topic and who reads it is on <a href="/setup/sharing">Who sees what</a>.</p></div>'
      : "";
    return show(c, "Sharing", admin + sharingHtml({ csrf: csrfFor(me, deps), mine: hasOwn ? mine : null, shared, ...(flash ? { flash } : {}) }));
  } catch (err) {
    if (err instanceof AppMissingFunctionError) return needsUpdate(c);
    throw err;
  }
};

export const newTopic: Handler = async (c, me, deps) => {
  if (!deps.store.addMyTopic) return needsUpdate(c);
  const sent = await readForm(c, deps, "app", me.email, SHARING_SCOPE);
  if (!sent.ok) return sent.response;
  await deps.store.addMyTopic(me.email, sent.form["name"] ?? "", sent.form["description"] ?? "");
  return back(c, "made");
};

export const renameForm: Handler = async (c, me, deps) => {
  const t = await ownTopic(deps, me.email, c.req.param("topic") ?? "");
  return t ? show(c, "Rename topic", renameHtml(t, csrfFor(me, deps))) : noTopic(c);
};

export const renameTopic: Handler = async (c, me, deps) => {
  const slug = c.req.param("topic") ?? "";
  if (!TOPIC.test(slug) || !deps.store.renameMyTopic) return noTopic(c);
  const sent = await readForm(c, deps, "app", me.email, SHARING_SCOPE);
  if (!sent.ok) return sent.response;
  await deps.store.renameMyTopic(me.email, slug, sent.form["name"] ?? "", sent.form["description"] ?? "");
  return back(c, "renamed");
};

export const removeForm: Handler = async (c, me, deps) => {
  const slug = c.req.param("topic") ?? "";
  if (!TOPIC.test(slug) || !deps.store.removeMyTopicPreview) return noTopic(c);
  const preview = await deps.store.removeMyTopicPreview(me.email, slug);
  return show(c, "Remove topic", removeHtml(preview, csrfFor(me, deps)));
};

export const removeTopic: Handler = async (c, me, deps) => {
  const slug = c.req.param("topic") ?? "";
  if (!TOPIC.test(slug) || !deps.store.removeMyTopic) return noTopic(c);
  const sent = await readForm(c, deps, "app", me.email, SHARING_SCOPE);
  if (!sent.ok) return sent.response;
  if (sent.form["confirm"] !== "yes") return sendMessage(c, "app", 400, "Not removed", "Confirm to remove the topic.");
  const result = await deps.store.removeMyTopic(me.email, slug);
  logger.info({ shares: result["shares"], pages: result["pages"] }, "app: own topic removed");
  return back(c, "removed");
};

export const notShared: Handler = async (c, me, deps) => {
  const slug = c.req.param("topic") ?? "";
  const t = await ownTopic(deps, me.email, slug);
  if (!t || !deps.store.notSharedPages) return noTopic(c);
  const pageNo = pageNumber(c.req.query("p"));
  const result = await deps.store.notSharedPages(me.email, slug, SHARING_PAGE_SIZE, (pageNo - 1) * SHARING_PAGE_SIZE);
  return show(c, "Not shared", notSharedHtml(t, result, pageNo, csrfFor(me, deps)));
};

type PreviewArgs = { readonly list: "readable" | "blocked"; readonly pageNo: number; readonly query: string };

function previewArgs(c: Context): PreviewArgs {
  return {
    list: c.req.query("list") === "blocked" ? "blocked" : "readable",
    pageNo: pageNumber(c.req.query("p")),
    query: (c.req.query("q") ?? "").trim().slice(0, 100),
  };
}

async function showPreview(c: Context, me: Allowed, deps: ScreenDeps, t: Row, person: string, a: PreviewArgs, changed: boolean): Promise<Response> {
  const { shareTopicPreview, shareTopicSearch } = deps.store;
  if (!shareTopicPreview || !shareTopicSearch) return needsUpdate(c);
  const slug = str(t["topic"]);
  const [preview, search] = await Promise.all([
    shareTopicPreview(me.email, slug, person, a.list, SHARING_PAGE_SIZE, (a.pageNo - 1) * SHARING_PAGE_SIZE),
    a.query ? shareTopicSearch(me.email, slug, person, a.query) : Promise.resolve(null),
  ]);
  return show(c, "Share a topic", previewHtml({ csrf: csrfFor(me, deps), topic: t, preview, list: a.list, pageNo: a.pageNo, query: a.query, search, changed }));
}

export const shareForm: Handler = async (c, me, deps) => {
  const slug = c.req.param("topic") ?? "";
  const t = await ownTopic(deps, me.email, slug);
  if (!t || !deps.store.sharingPeople) return noTopic(c);
  const person = c.req.query("person") ?? "";
  if (UUID.test(person)) return showPreview(c, me, deps, t, person, previewArgs(c), false);
  const people = await deps.store.sharingPeople(me.email);
  const holders = rowsOf(t["shared_with"]).map((p) => str(p["id"]));
  return show(c, "Share a topic", pickerHtml(t, people, holders));
};

export const shareTopic: Handler = async (c, me, deps) => {
  const slug = c.req.param("topic") ?? "";
  const t = await ownTopic(deps, me.email, slug);
  if (!t || !deps.store.shareTopic) return noTopic(c);
  const sent = await readForm(c, deps, "app", me.email, SHARING_SCOPE);
  if (!sent.ok) return sent.response;
  const person = sent.form["person"] ?? "";
  const confirm = Number(sent.form["confirm"]);
  if (!UUID.test(person) || !Number.isInteger(confirm) || confirm < 0) return sendMessage(c, "app", 400, "Not shared", "Pick the person again.");
  const result = await deps.store.shareTopic(me.email, slug, person, confirm);
  // What the person would read changed since the owner looked: show the list again, share nothing.
  if (result["changed"] === true) return showPreview(c, me, deps, t, person, { list: "readable", pageNo: 1, query: "" }, true);
  logger.info({ readable: result["readable_total"] }, "app: own topic shared");
  return back(c, "shared");
};

export const stopShare: Handler = async (c, me, deps) => {
  const slug = c.req.param("topic") ?? "";
  if (!TOPIC.test(slug) || !deps.store.stopTopicShare) return noTopic(c);
  const sent = await readForm(c, deps, "app", me.email, SHARING_SCOPE);
  if (!sent.ok) return sent.response;
  const person = sent.form["person"] ?? "";
  if (!UUID.test(person)) return sendMessage(c, "app", 400, "Not stopped", "Pick the person again.");
  await deps.store.stopTopicShare(me.email, slug, person);
  return back(c, "stopped");
};

async function heldTopic(deps: ScreenDeps, email: string, slug: string): Promise<Row | null> {
  if (!TOPIC.test(slug) || !deps.store.sharedTopics) return null;
  return (await deps.store.sharedTopics(email)).find((t) => str(t["topic"]) === slug) ?? null;
}

export const leaveForm: Handler = async (c, me, deps) => {
  const t = await heldTopic(deps, me.email, c.req.query("topic") ?? "");
  return t ? show(c, "Leave topic", leaveHtml(t, csrfFor(me, deps))) : noTopic(c);
};

export const leaveTopic: Handler = async (c, me, deps) => {
  if (!deps.store.leaveSharedTopic) return needsUpdate(c);
  const sent = await readForm(c, deps, "app", me.email, SHARING_SCOPE);
  if (!sent.ok) return sent.response;
  const slug = sent.form["topic"] ?? "";
  if (!TOPIC.test(slug)) return noTopic(c);
  await deps.store.leaveSharedTopic(me.email, slug);
  return back(c, "left");
};

/** Wrap a handler so a database refusal is shown as a page (the owner routes do the same). */
export type Wrap = (handler: Handler) => (c: Context) => Promise<Response>;

export function addSharingRoutes(app: Hono, h: Wrap): void {
  app.get("/sharing", h(sharingHome));
  app.post("/sharing/new", h(newTopic));
  app.get("/sharing/leave", h(leaveForm));
  app.post("/sharing/leave", h(leaveTopic));
  app.get("/sharing/:topic/rename", h(renameForm));
  app.post("/sharing/:topic/rename", h(renameTopic));
  app.get("/sharing/:topic/remove", h(removeForm));
  app.post("/sharing/:topic/remove", h(removeTopic));
  app.get("/sharing/:topic/not-shared", h(notShared));
  app.get("/sharing/:topic/share", h(shareForm));
  app.post("/sharing/:topic/share", h(shareTopic));
  app.post("/sharing/:topic/stop", h(stopShare));
  addSharingFindRoutes(app, h);
}


import type { Context } from "hono";
import { TOPIC_SLUG } from "../config/engine-config.js";
import { logger } from "../log/logger.js";
import { markHere } from "./chrome.js";
import { readForm, safeBack, storeFailure, UUID, type Allowed, type ScreenDeps } from "./guard.js";
import { appLayout, esc, hidden, notice, sendMessage, sendPage, when } from "./html.js";
import { drawerIcon, icon } from "./icons.js";
import type { Row } from "./store.js";
import { loadTopicNames, topicName, type TopicNames } from "./topic-names.js";
import { ownTopic, reviewOne } from "./sharing-find-routes.js";
import { UPDATE_NEEDED_TEXT } from "./db-update.js";
import { sourceRowsOf, sourcesHtml, type SourceRow } from "./unlink-view.js";

/**
 * Who reads a page. A page's topics say what it is about; its share list says who else may read it, and
 * comes only from its source items' tags and the owner's yes. The owner's page says it in one true line
 * per topic (0119):
 *
 *   Only you. / Private page: only you. / Personal: only you.
 *   Shared in Clients with Bea and Dan.   (an own topic: its name, and the people it is shared with)
 *   Shared in Ops.                        (a team topic: its label, no names)
 *   In Clients, waiting for your yes.
 *   In Ops, not shared: a source is not in this topic.
 *
 * and two actions:
 *   * "Put this page in a topic" (POST /app/pages/:id/put): an own topic goes to the same review the
 *     Find screen uses (who reads it, what else waits); a team topic the page is filed under goes to the
 *     confirm below, which tags the page's sources as a source rule would.
 *   * "Take this page out of <topic>" (POST /app/pages/:id/out): an own topic: the yes and the membership go,
 *     the sources keep their tags; a team topic: the Engine owner only.
 * The database decides every answer and records who did it.
 */

export type OwnTopic = {
  readonly topic: string;
  readonly name: string;
  readonly state: "shared" | "waiting" | "not_shared";
  readonly readers: readonly string[];
};

export type ShareState = {
  readonly shareTopics: readonly string[];
  readonly onlyYou: readonly string[];
  readonly canShare: readonly string[];
  readonly viaTag: readonly { readonly topic: string; readonly at: string; readonly byOwner: boolean }[];
  readonly items: number;
  readonly isPrivate: boolean;
  readonly isPersonal: boolean;
  readonly own: readonly OwnTopic[];
  readonly pickOwn: readonly { readonly topic: string; readonly name: string }[];
  readonly canMoveTeam: boolean;
  readonly sources: readonly SourceRow[];
};

const str = (v: unknown): string => (typeof v === "string" ? v : v === null || v === undefined ? "" : String(v));
const strs = (v: unknown): string[] => (Array.isArray(v) ? v.map(String) : []);
const rows = (v: unknown): Row[] => (Array.isArray(v) ? (v as Row[]) : []);

/** The database's answer (app_page_share_state) as a state; null when there is none. */
export function shareStateOf(row: Row | null): ShareState | null {
  if (!row) return null;
  return {
    shareTopics: strs(row["share_topics"]),
    onlyYou: strs(row["only_you"]),
    canShare: strs(row["can_share"]),
    viaTag: rows(row["via_tag"]).map((v) => ({ topic: str(v["topic"]), at: str(v["at"]), byOwner: v["by_owner"] === true })),
    items: Number(row["items"] ?? 0) || 0,
    isPersonal: row["personal"] === true,
    own: rows(row["own"]).map((o) => ({
      topic: str(o["topic"]), name: str(o["name"]),
      state: o["state"] === "shared" ? "shared" : o["state"] === "waiting" ? "waiting" : "not_shared",
      readers: rows(o["readers"]).map((r) => str(r["name"])),
    })),
    pickOwn: rows(row["pick_own"]).map((o) => ({ topic: str(o["topic"]), name: str(o["name"]) })),
    canMoveTeam: row["can_move_team"] === true,
    isPrivate: row["private"] === true,
    sources: sourceRowsOf(row["sources"]),
  };
}

const TOPIC_PICK_ID = "put-topic";

function postTopic(pageId: string, action: string, csrf: string, back: string, topic: string, label: string, cls = "secondary"): string {
  return `<form method="post" action="/app/pages/${esc(pageId)}/${action}" class="inline">${hidden("csrf", csrf)}${hidden("back", back)}${hidden("topic", topic)}<button type="submit" class="${cls}">${esc(label)}</button></form>`;
}

/** "with Bea and Dan", "with 5 people" (a link to the list), or "with nobody yet". */
function withWho(readers: readonly string[]): string {
  if (readers.length === 0) return "with nobody yet";
  if (readers.length > 3) return `with <a href="/app/sharing">${readers.length} people</a>`;
  const names = readers.map(esc);
  return `with ${names.length === 1 ? names[0] : `${names.slice(0, -1).join(", ")} and ${names[names.length - 1]}`}`;
}

/** The one true line per topic, in words. */
export function shareLines(state: ShareState, names?: TopicNames): string[] {
  if (state.isPrivate) return ["Private page: only you."];
  if (state.isPersonal) return ["Personal: only you."];
  const own = new Map(state.own.map((o) => [o.topic, o]));
  const out: string[] = [];
  for (const t of state.shareTopics) {
    const o = own.get(t);
    out.push(o ? `Shared in ${esc(o.name)} ${withWho(o.readers)}.` : `Shared in ${esc(topicName(names, t))}.`);
  }
  for (const o of state.own) {
    if (o.state === "waiting") out.push(`In ${esc(o.name)}, waiting for your yes.`);
    else if (o.state === "not_shared") out.push(`In ${esc(o.name)}, not shared: a source is not in this topic.`);
  }
  for (const t of state.onlyYou) {
    if (!own.has(t)) out.push(`In ${esc(topicName(names, t))}, not shared: a source is not in this topic.`);
  }
  return out.length > 0 ? out : ["Only you."];
}

function actionsHtml(state: ShareState, pageId: string, csrf: string, back: string, names?: TopicNames): string {
  const forms: string[] = [];
  for (const o of state.own) {
    if (o.state === "waiting") forms.push(postTopic(pageId, "put", csrf, back, o.topic, `Yes, share this page in ${o.name}`, "primary"));
  }
  const options = [
    ...state.pickOwn.map((o) => ({ topic: o.topic, name: o.name })),
    ...state.canShare.map((t) => ({ topic: t, name: topicName(names, t) })),
  ];
  if (!state.isPrivate && !state.isPersonal && options.length > 0) {
    forms.push(`<form method="post" action="/app/pages/${esc(pageId)}/put" class="inline">${hidden("csrf", csrf)}${hidden("back", back)}<label for="${TOPIC_PICK_ID}" class="hint">Topic</label> <select id="${TOPIC_PICK_ID}" name="topic">${options
      .map((o) => `<option value="${esc(o.topic)}">${esc(o.name)}</option>`).join("")}</select> <button type="submit" class="secondary">Put this page in a topic</button></form>`);
  }
  for (const o of state.own) forms.push(postTopic(pageId, "out", csrf, back, o.topic, `Take this page out of ${o.name}`));
  if (state.canMoveTeam) {
    const own = new Set(state.own.map((o) => o.topic));
    for (const t of [...state.shareTopics, ...state.onlyYou].filter((x, i, a) => !own.has(x) && a.indexOf(x) === i)) {
      forms.push(postTopic(pageId, "out", csrf, back, t, `Take this page out of ${topicName(names, t)}`));
    }
  }
  return forms.length > 0 ? `<div class="page-actions">${forms.join("")}</div>` : "";
}

/** The "Who reads this" card: one line per topic, who put it there, and the two actions. */
export function shareHtml(state: ShareState | null, pageId: string, csrf: string, back: string, names?: TopicNames): string {
  if (!state) return "";
  const lines = shareLines(state, names).map((l) => `<p>${l}</p>`).join("");
  const via = state.viaTag
    .map((v) => `<p class="hint">${esc(topicName(names, v.topic))} was opened for this page by ${v.byOwner ? "you" : "an administrator"} on ${esc(when(v.at))}.</p>`)
    .join("");
  const note = state.own.length > 0
    ? '<p class="hint">Taking a page out of one of your topics keeps that topic on its sources, so other pages built from them are not affected unless they have their own yes.</p>'
    : "";
  return `<section class="card share"><h2>Who reads this</h2>${lines}${via}${actionsHtml(state, pageId, csrf, back, names)}${note}${sourcesHtml(state.sources, pageId, csrf, back)}</section>`;
}

/** The other pages this would share, as the database lists them. */
const otherPages = (preview: Row): Row[] => rows(preview["pages"]);
const pageIds = (preview: Row): string => otherPages(preview).map((p) => str(p["id"])).sort().join(",");

/** The confirm page for a team topic: how many source items get the topic, and every other page that becomes shared. */
export function confirmHtml(pageId: string, topic: string, preview: Row, csrf: string, back: string, changed: boolean, names?: TopicNames): string {
  const shown = topicName(names, topic);
  const items = Number(preview["items"] ?? 0) || 0;
  const others = otherPages(preview);
  const list = others.length === 0
    ? "<p>No other page becomes shared.</p>"
    : `<p>${others.length === 1 ? "This page becomes" : `These ${others.length} pages become`} shared with ${esc(shown)} too:</p><ul class="link-list">${others
        .map((p) => `<li><a href="/app/pages/${esc(p["id"])}">${icon(drawerIcon(str(p["drawer"])), 14)}<span>${esc(p["title"])}</span></a> <span class="hint">${esc(p["drawer"])}</span></li>`)
        .join("")}</ul>`;
  const form = `<form method="post" action="/app/pages/${esc(pageId)}/share">${hidden("csrf", csrf)}${hidden("back", back)}${hidden("topic", topic)}${hidden("confirm", "yes")}${hidden("expected", pageIds(preview))}<button type="submit">Put this page in it</button> <a class="button secondary" href="${esc(back)}">Cancel</a></form>`;
  return `${changed ? notice("error", "What this would share changed since you looked. Check the list again.") : ""}<section class="card"><h2>Put this page in ${esc(shown)}</h2><p>This adds ${esc(shown)} to the page's ${esc(items)} source ${items === 1 ? "item" : "items"}, as a source rule would. Everyone who has ${esc(shown)} can then read this page.</p>${list}${form}</section>`;
}

async function readTopic(c: Context, me: Allowed, deps: ScreenDeps, id: string) {
  const sent = await readForm(c, deps, "app", me.email, `page:${id}`);
  if (!sent.ok) return sent;
  const topic = (sent.form["topic"] ?? "").trim().toLowerCase();
  return { ...sent, topic };
}

const UUID_LIST = (raw: string): string[] => raw.split(",").map((x) => x.trim()).filter((x) => UUID.test(x));

async function showConfirm(c: Context, me: Allowed, deps: ScreenDeps, id: string, topic: string, preview: Row, back: string, changed: boolean): Promise<Response> {
  const names = await loadTopicNames(deps.store, me.email);
  markHere(c, `/app/pages/${id}`);
  const body = confirmHtml(id, topic, preview, deps.csrf.token(me.email, `page:${id}`), back, changed, names);
  return sendPage(c, 200, appLayout("app", `/app/pages/${id}`, `Put this page in ${topicName(names, topic)}`, body));
}

type Sent = Extract<Awaited<ReturnType<typeof readTopic>>, { ok: true }>;

async function shareWith(c: Context, me: Allowed, deps: ScreenDeps, id: string, sent: Sent): Promise<Response> {
  if (!TOPIC_SLUG.test(sent.topic)) return sendMessage(c, "app", 400, "Not shared", "That is not a topic.");
  const back = safeBack(sent.form["back"], `/app/pages/${id}`);
  try {
    if (sent.form["confirm"] !== "yes") {
      const preview = await deps.store.sharePreview(me.email, id, sent.topic);
      if (!preview) return sendMessage(c, "app", 404, "Not found", "You have no such page.");
      return await showConfirm(c, me, deps, id, sent.topic, preview, back, false);
    }
    // The database checks the list the owner saw again, under its lock.
    const result = await deps.store.shareViaTag(me.email, id, sent.topic, UUID_LIST(sent.form["expected"] ?? ""));
    if (result["changed"] === true) return await showConfirm(c, me, deps, id, sent.topic, result, back, true);
    logger.info({ page: id, topic: sent.topic, tagged: result["tagged"] }, "app: page put in a topic");
  } catch (err) {
    return storeFailure(c, "app", err);
  }
  return c.redirect(back, 303);
}

export async function sharePage(c: Context, me: Allowed, deps: ScreenDeps): Promise<Response> {
  const id = c.req.param("id") ?? "";
  if (!UUID.test(id)) return sendMessage(c, "app", 404, "Not found", "There is no such page.");
  const sent = await readTopic(c, me, deps, id);
  if (!sent.ok) return sent.response;
  return shareWith(c, me, deps, id, sent);
}

/** "Put this page in a topic": an own topic goes to the review the Find screen uses; a team topic to the confirm above. */
export async function putPage(c: Context, me: Allowed, deps: ScreenDeps): Promise<Response> {
  const id = c.req.param("id") ?? "";
  if (!UUID.test(id)) return sendMessage(c, "app", 404, "Not found", "There is no such page.");
  const sent = await readTopic(c, me, deps, id);
  if (!sent.ok) return sent.response;
  if (!TOPIC_SLUG.test(sent.topic)) return sendMessage(c, "app", 400, "Not shared", "That is not a topic.");
  const own = await ownTopic(deps, me.email, sent.topic);
  if (own && deps.store.topicPagesPreview) return reviewOne(c, me, deps, own, [id], null);
  return shareWith(c, me, deps, id, sent);
}

/** "Take this page out of a topic": a confirm first, then the database (an own topic: its owner; a team topic: the Engine owner). */
export async function outPage(c: Context, me: Allowed, deps: ScreenDeps): Promise<Response> {
  const id = c.req.param("id") ?? "";
  if (!UUID.test(id)) return sendMessage(c, "app", 404, "Not found", "There is no such page.");
  const sent = await readTopic(c, me, deps, id);
  if (!sent.ok) return sent.response;
  if (!TOPIC_SLUG.test(sent.topic)) return sendMessage(c, "app", 400, "Not changed", "That is not a topic.");
  const back = safeBack(sent.form["back"], `/app/pages/${id}`);
  const names = await loadTopicNames(deps.store, me.email);
  const shown = topicName(names, sent.topic);
  const own = await ownTopic(deps, me.email, sent.topic);
  if (sent.form["confirm"] !== "yes") {
    const words = own
      ? "The page stops being shared in this topic. Its sources keep the topic, so other pages built from them are not affected unless they have their own yes."
      : "The page leaves this topic, and the people who read it only through this topic stop reading it.";
    const form = `<form method="post" action="/app/pages/${esc(id)}/out">${hidden("csrf", deps.csrf.token(me.email, `page:${id}`))}${hidden("back", back)}${hidden("topic", sent.topic)}${hidden("confirm", "yes")}<button type="submit">Take it out</button> <a class="button secondary" href="${esc(back)}">Cancel</a></form>`;
    markHere(c, `/app/pages/${id}`);
    return sendPage(c, 200, appLayout("app", `/app/pages/${id}`, `Take this page out of ${shown}`, `<section class="card"><h2>Take this page out of ${esc(shown)}</h2><p>${esc(words)}</p>${form}</section>`));
  }
  try {
    if (own) {
      if (!deps.store.pageTopicOut) return sendMessage(c, "app", 503, "Database update needed", UPDATE_NEEDED_TEXT);
      await deps.store.pageTopicOut(me.email, id, sent.topic);
    } else {
      if (!deps.store.pageTopicLeave) return sendMessage(c, "app", 503, "Database update needed", UPDATE_NEEDED_TEXT);
      await deps.store.pageTopicLeave(me.email, id, sent.topic);
    }
  } catch (err) {
    return storeFailure(c, "app", err);
  }
  logger.info({ page: id, own: Boolean(own) }, "app: page taken out of a topic");
  return c.redirect(back, 303);
}

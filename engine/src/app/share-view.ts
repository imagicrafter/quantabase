import type { Context } from "hono";
import { TOPIC_SLUG } from "../config/engine-config.js";
import { logger } from "../log/logger.js";
import { markHere } from "./chrome.js";
import { readForm, safeBack, storeFailure, UUID, type Allowed, type ScreenDeps } from "./guard.js";
import { appLayout, esc, hidden, notice, sendMessage, sendPage, when } from "./html.js";
import { drawerIcon, icon } from "./icons.js";
import type { Row } from "./store.js";
import { loadTopicNames, topicName, type TopicNames } from "./topic-names.js";
import { sourceRowsOf, sourcesHtml, type SourceRow } from "./unlink-view.js";

/**
 * Who reads a page (0093). A page's topics say what it is about; its share
 * list says who else may read it, and comes only from its source items'
 * source tags (rule topics). On the owner's page:
 *
 *   * each topic the share list does not cover gets an "only you" badge;
 *   * "Shared with <topic> via tag by you on <date>" for each topic a
 *     Share via tag opened (from the database's audit);
 *   * "Share via tag" (POST /app/pages/:id/share) first shows a confirm
 *     page that LISTS every other page the tag would share too (pages built
 *     only from the same items), then, on "Share", tags the page's source
 *     items with the topic, as a source rule would. Never a flag on the
 *     page; the database records who did it and the share list follows.
 *     The database checks the list the owner saw again under its lock; if
 *     it changed, nothing is tagged and the confirm page shows the new
 *     list. Owner only, with the form token.
 */

export type ShareState = {
  readonly shareTopics: readonly string[];
  readonly onlyYou: readonly string[];
  readonly canShare: readonly string[];
  readonly viaTag: readonly { readonly topic: string; readonly at: string; readonly byOwner: boolean }[];
  readonly items: number;
  readonly isPrivate: boolean;
  readonly isPersonal: boolean;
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
    isPrivate: row["private"] === true,
    sources: sourceRowsOf(row["sources"]),
  };
}

function shareForm(pageId: string, topic: string, csrf: string, back: string, names?: TopicNames): string {
  return `<form method="post" action="/app/pages/${esc(pageId)}/share" class="inline">${hidden("csrf", csrf)}${hidden("back", back)}${hidden("topic", topic)}<button type="submit" class="secondary">Share via tag: ${esc(topicName(names, topic))}</button></form>`;
}

/** The "Who reads this" card: the share list, how it was shared, "only you" badges, and the Share via tag buttons. */
export function shareHtml(state: ShareState | null, pageId: string, csrf: string, back: string, names?: TopicNames): string {
  if (!state) return "";
  const shared = state.shareTopics.length === 0
    ? '<span class="hint">only you</span>'
    : state.shareTopics.map((t) => `<span class="chip">${esc(topicName(names, t))}</span>`).join(" ");
  const via = state.viaTag
    .map((v) => `<p class="hint">Shared with ${esc(topicName(names, v.topic))} via tag by ${v.byOwner ? "you" : "an administrator"} on ${esc(when(v.at))}.</p>`)
    .join("");
  const badges = state.onlyYou.map((t) => `<span class="chip">${esc(topicName(names, t))}</span> <span class="badge warn">only you</span>`).join(" ");
  const why = state.isPrivate
    ? '<p class="hint">This page is private: only you read it, whatever its topics.</p>'
    : state.isPersonal
      ? '<p class="hint">This page is filed under a Personal topic: only you read it. Move it out of Personal to share it again.</p>'
      : state.onlyYou.length > 0
      ? '<p class="hint">Filed under these topics, but no source tag shares it there, so only you read it.</p>'
      : "";
  const forms = state.canShare.map((t) => shareForm(pageId, t, csrf, back, names)).join("");
  return `<section class="card share"><h2>Who reads this</h2><p>Shared with: ${shared}</p>${via}${badges ? `<p>${badges}</p>` : ""}${why}${forms ? `<div class="page-actions">${forms}</div>` : ""}${sourcesHtml(state.sources, pageId, csrf, back)}</section>`;
}

/** The other pages a Share via tag would share, as the database lists them. */
const otherPages = (preview: Row): Row[] => rows(preview["pages"]);
const pageIds = (preview: Row): string => otherPages(preview).map((p) => str(p["id"])).sort().join(",");

/** The confirm page: how many items get the tag, and every other page that becomes shared. */
export function confirmHtml(pageId: string, topic: string, preview: Row, csrf: string, back: string, changed: boolean, names?: TopicNames): string {
  const shown = topicName(names, topic);
  const items = Number(preview["items"] ?? 0) || 0;
  const others = otherPages(preview);
  const list = others.length === 0
    ? "<p>No other page becomes shared.</p>"
    : `<p>${others.length === 1 ? "This page becomes" : `These ${others.length} pages become`} shared with ${esc(shown)} too:</p><ul class="link-list">${others
        .map((p) => `<li><a href="/app/pages/${esc(p["id"])}">${icon(drawerIcon(str(p["drawer"])), 14)}<span>${esc(p["title"])}</span></a> <span class="hint">${esc(p["drawer"])}</span></li>`)
        .join("")}</ul>`;
  const form = `<form method="post" action="/app/pages/${esc(pageId)}/share">${hidden("csrf", csrf)}${hidden("back", back)}${hidden("topic", topic)}${hidden("confirm", "yes")}${hidden("expected", pageIds(preview))}<button type="submit">Share</button> <a class="button secondary" href="${esc(back)}">Cancel</a></form>`;
  return `${changed ? notice("error", "What this would share changed since you looked. Check the list again.") : ""}<section class="card"><h2>Share via tag: ${esc(shown)}</h2><p>This tags the page's ${esc(items)} source ${items === 1 ? "item" : "items"} with ${esc(shown)}, as a source rule would. Everyone granted ${esc(shown)} can then read this page.</p>${list}${form}</section>`;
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
  return sendPage(c, 200, appLayout("app", `/app/pages/${id}`, `Share via tag: ${topicName(names, topic)}`, body));
}

export async function sharePage(c: Context, me: Allowed, deps: ScreenDeps): Promise<Response> {
  const id = c.req.param("id") ?? "";
  if (!UUID.test(id)) return sendMessage(c, "app", 404, "Not found", "There is no such page.");
  const sent = await readTopic(c, me, deps, id);
  if (!sent.ok) return sent.response;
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
    logger.info({ page: id, topic: sent.topic, tagged: result["tagged"] }, "app: page shared via tag");
  } catch (err) {
    return storeFailure(c, "app", err);
  }
  return c.redirect(back, 303);
}

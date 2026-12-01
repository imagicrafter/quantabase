import type { Context } from "hono";
import { TOPIC_SLUG } from "../config/engine-config.js";
import { logger } from "../log/logger.js";
import { markHere } from "./chrome.js";
import { readForm, safeBack, storeFailure, UUID, type Allowed, type ScreenDeps } from "./guard.js";
import { appLayout, esc, hidden, notice, sendMessage, sendPage } from "./html.js";
import type { Row } from "./store.js";

/**
 * "Remove source" (0093): the owner unlinks a wrong source from their page.
 * The database records it (source_item_tag_audit, 'unlink') and the share
 * list recomputes. Removing an untagged source can WIDEN who reads the
 * page, so every removal first shows a confirm page with the topics the
 * page would be shared with and the people who would gain access; the
 * database checks that list again under its lock and, if it changed,
 * removes nothing and the confirm page shows the new list.
 * Owner only, with the form token (scope page:<id>).
 */

export type SourceRow = {
  readonly item: string;
  readonly source: string;
  readonly sourceId: string;
  readonly state: string;
  readonly topics: readonly string[];
};

const str = (v: unknown): string => (typeof v === "string" ? v : v === null || v === undefined ? "" : String(v));
const strs = (v: unknown): string[] => (Array.isArray(v) ? v.map(String) : []);
const rows = (v: unknown): Row[] => (Array.isArray(v) ? (v as Row[]) : []);

export function sourceRowsOf(v: unknown): SourceRow[] {
  return rows(v)
    .map((r) => ({ item: str(r["item"]), source: str(r["source"]), sourceId: str(r["source_id"]), state: str(r["state"]), topics: strs(r["topics"]) }))
    .filter((r) => UUID.test(r.item));
}

/** The page's sources, each with a Remove source button. */
export function sourcesHtml(sources: readonly SourceRow[], pageId: string, csrf: string, back: string): string {
  if (sources.length === 0) return "";
  const item = (s: SourceRow) => {
    const tags = s.topics.length === 0 ? "untagged" : `tagged ${s.topics.join(", ")}`;
    const state = s.state === "live" ? tags : s.state;
    const form = `<form method="post" action="/app/pages/${esc(pageId)}/unlink" class="inline">${hidden("csrf", csrf)}${hidden("back", back)}${hidden("item", s.item)}<button type="submit" class="secondary">Remove source</button></form>`;
    return `<li>${esc(s.source || "item")} ${esc(s.sourceId)} <span class="hint">${esc(state)}</span> ${form}</li>`;
  };
  return `<details class="sources"><summary>Sources (${esc(sources.length)})</summary><ul class="link-list">${sources.map(item).join("")}</ul></details>`;
}

const gainsOf = (r: Row): string[] => strs(r["gains"]);

export function unlinkConfirmHtml(pageId: string, item: string, preview: Row, csrf: string, back: string, changed: boolean): string {
  const gains = gainsOf(preview);
  const readers = rows(preview["readers"]);
  const who = gains.length === 0
    ? "<p>No one new can read this page after it.</p>"
    : `<p>The page would then be shared with ${gains.map((t) => `<span class="chip">${esc(t)}</span>`).join(" ")}.</p>${readers.length === 0
        ? '<p class="hint">Nobody else holds those topics yet.</p>'
        : `<p>These people would gain access:</p><ul>${readers.map((r) => `<li>${esc(r["name"])} <span class="hint">${esc(r["email"])}</span></li>`).join("")}</ul>`}`;
  const form = `<form method="post" action="/app/pages/${esc(pageId)}/unlink">${hidden("csrf", csrf)}${hidden("back", back)}${hidden("item", item)}${hidden("confirm", "yes")}${hidden("expected", gains.join(","))}<button type="submit">Remove source</button> <a class="button secondary" href="${esc(back)}">Cancel</a></form>`;
  return `${changed ? notice("error", "What this would open changed since you looked. Check again.") : ""}<section class="card"><h2>Remove source</h2><p>This unlinks the source from the page; the item itself is kept.</p>${who}${form}</section>`;
}

function showConfirm(c: Context, me: Allowed, deps: ScreenDeps, id: string, item: string, preview: Row, back: string, changed: boolean): Response {
  markHere(c, `/app/pages/${id}`);
  const body = unlinkConfirmHtml(id, item, preview, deps.csrf.token(me.email, `page:${id}`), back, changed);
  return sendPage(c, 200, appLayout("app", `/app/pages/${id}`, "Remove source", body));
}

const TOPICS = (raw: string): string[] => raw.split(",").map((t) => t.trim()).filter((t) => TOPIC_SLUG.test(t));

export async function unlinkSource(c: Context, me: Allowed, deps: ScreenDeps): Promise<Response> {
  const id = c.req.param("id") ?? "";
  if (!UUID.test(id)) return sendMessage(c, "app", 404, "Not found", "There is no such page.");
  const sent = await readForm(c, deps, "app", me.email, `page:${id}`);
  if (!sent.ok) return sent.response;
  const item = (sent.form["item"] ?? "").trim().toLowerCase();
  if (!UUID.test(item)) return sendMessage(c, "app", 400, "Not removed", "That is not a source.");
  const back = safeBack(sent.form["back"], `/app/pages/${id}`);
  try {
    if (sent.form["confirm"] !== "yes") {
      const preview = await deps.store.unlinkPreview(me.email, id, item);
      if (!preview) return sendMessage(c, "app", 404, "Not found", "You have no such page or source.");
      return showConfirm(c, me, deps, id, item, preview, back, false);
    }
    const result = await deps.store.unlinkSource(me.email, id, item, TOPICS(sent.form["expected"] ?? ""));
    if (result["changed"] === true) return showConfirm(c, me, deps, id, item, result, back, true);
    logger.info({ page: id, gains: gainsOf(result).length }, "app: source removed from page");
  } catch (err) {
    return storeFailure(c, "app", err);
  }
  return c.redirect(back, 303);
}

import type { Context, Hono } from "hono";
import { DEFAULT_TRIAGE } from "../curator/model.js";
import { backfillEstimate } from "../curator/topic-filing.js";
import { logger } from "../log/logger.js";
import { readForm, UUID, type Allowed, type ScreenDeps } from "./guard.js";
import { appLayout, card, esc, hidden, notice, postForm, sendMessage, sendPage, when } from "./html.js";
import type { Row } from "./store.js";
import { liveTopicsStore, type TopicsStore } from "./topics-store.js";

/**
 * /setup/topics: the Engine owner's topics (migration 0089). The curator
 * files every new page under one or two of them by itself; here the owner
 * sees each topic (what belongs there, how many pages, who it is shared
 * with, who made it), moves a page, renames, merges or deletes a topic, marks
 * one personal, sees what was filed as personal, and asks once for the
 * existing pages to be filed (with the cost shown first). Every move, rename,
 * merge and delete is kept as a correction the curator reads next time.
 * Sharing stays on /setup/people, whose preview lists the topic's pages.
 */

type Handler = (c: Context, me: Allowed, deps: ScreenDeps, store: TopicsStore) => Promise<Response>;
type Wrap = (handler: (c: Context, me: Allowed, deps: ScreenDeps) => Promise<Response>) => (c: Context) => Promise<Response>;

const TOPIC = /^[a-z][a-z0-9-]{0,39}$/;
const SCOPE = "topics";
const DEFAULT_RUN = 50;
const str = (v: unknown): string => (typeof v === "string" ? v : v === null || v === undefined ? "" : String(v));
const rows = (v: unknown): Row[] => (Array.isArray(v) ? (v as Row[]) : []);
const names = (v: unknown): string[] => (Array.isArray(v) ? v.map(String) : []);

const page = (c: Context, title: string, body: string, status: 200 | 400 = 200) =>
  sendPage(c, status, appLayout("setup", "/setup/topics", title, body));

function sharedText(t: Row): string {
  const who = names(t["shared_with"]);
  const all = t["sensitive"] === false ? ["every administrator"] : [];
  const list = [...all, ...who.map(esc)];
  return list.length === 0 ? "only you" : list.join(", ");
}

const isShared = (t: Row): boolean => t["sensitive"] === false || names(t["shared_with"]).length > 0;

function topicTable(topics: readonly Row[]): string {
  const body = topics.map((t) => `<tr><td><a href="/setup/topics/pages?topic=${esc(t["slug"])}">${esc(t["name"])}</a><br><code>${esc(t["slug"])}</code></td>
<td>${esc(t["description"])}</td><td>${esc(t["pages"] ?? 0)}${Number(t["private_pages"] ?? 0) > 0 ? `<br><span class="hint">${esc(t["private_pages"])} private</span>` : ""}</td><td>${sharedText(t)}</td><td>${t["created_by"] === "curator" ? "curator" : "you"}</td><td>${t["personal"] === true ? "personal" : ""}</td></tr>`).join("");
  return `<table><thead><tr><th>Topic</th><th>What belongs there</th><th>Pages</th><th>Shared with</th><th>Made by</th><th></th></tr></thead><tbody>${body}</tbody></table>`;
}

function backfillCard(cat: Row, csrf: string): string {
  const unfiled = Number(cat["unfiled"] ?? 0);
  const last = cat["backfill"] && typeof cat["backfill"] === "object" ? (cat["backfill"] as Row) : null;
  const status = last
    ? `<p class="hint">Last request ${esc(when(last["requested_at"]))}: ${last["finished_at"] ? `done, ${esc(last["filed"])} pages filed${last["error"] ? ` (${esc(last["error"])})` : ""}` : "waiting for the next curator run"}.</p>`
    : "";
  if (unfiled === 0) return card(`<h2>Pages from before</h2><p>Every page has been looked at.</p>${status}`);
  return card(`<h2>Pages from before</h2><p>${esc(unfiled)} pages have no topic yet. The curator can file them with its cheap model, a batch at a time. Only their topics change; the text never does.</p>
${postForm("/setup/topics/backfill", csrf, `<label for="limit">How many pages this time</label><input type="number" id="limit" name="limit" min="1" max="500" value="${Math.min(DEFAULT_RUN, unfiled)}">`, "Show the cost first")}${status}`);
}

const list: Handler = async (c, me, deps, store) => {
  const cat = await store.catalogue(me.email);
  const topics = rows(cat["topics"]);
  const csrf = deps.csrf.token(me.email, SCOPE);
  const intro = card(`<p>The curator files every new page under one or two of these topics by itself; there is nothing to approve. Pages built from private mail stay visible only to you, whatever their topics. A topic the curator makes is private: nobody else sees it until you share it on <a href="/setup/people">People and topics</a>, which shows you its pages first. Personal items (family, health, hobbies, your own job) only ever go under personal topics.</p>
<p>When you move a page or rename, merge or delete a topic, the curator learns from it. A deleted topic is never made again. The curator makes at most ${esc(cat["cap"] ?? 15)} topics (${esc(cat["curator_made"] ?? 0)} so far).</p>`);
  const keptOff = Number(cat["private_kept_off"] ?? 0);
  const keptNote = keptOff > 0
    ? card(`<p>${esc(keptOff)} private items could not update shared pages; change the source rule to non-private to let them.</p>`)
    : "";
  const links = card(`<ul><li><a href="/setup/topics/pages?topic=">Pages with no topic</a>: only you see them</li>
<li><a href="/setup/topics/pages?topic=*personal">Pages filed as personal</a>: ${esc(cat["personal_pages"] ?? 0)}</li></ul>`);
  return page(c, "Topics", intro + keptNote + card(topics.length ? topicTable(topics) : "<p>No topics yet.</p>") + links + backfillCard(cat, csrf));
};

function moveForm(p: Row, from: string, topics: readonly Row[], csrf: string): string {
  const options = [`<option value="">no topic</option>`, ...topics
    .filter((t) => str(t["slug"]) !== from)
    .map((t) => `<option value="${esc(t["slug"])}">${esc(t["name"])}${isShared(t) ? " (shared)" : ""}</option>`)].join("");
  return postForm("/setup/topics/move", csrf, `${hidden("page_id", str(p["id"]))}${hidden("from", from)}<label for="to-${esc(p["id"])}">Move to</label><select id="to-${esc(p["id"])}" name="to">${options}</select>`, "Move");
}

/** A private page: only you see it, whatever its topics; one explicit click lets its topics share it. */
function privateCell(p: Row, csrf: string): string {
  if (p["private"] !== true) return "";
  return `<br><span class="hint">private: only you see it, whatever its topics</span>${postForm("/setup/topics/private", csrf, hidden("page_id", str(p["id"])), "Let its topics share it")}`;
}

function manageCards(t: Row, topics: readonly Row[], csrf: string): string {
  const slug = str(t["slug"]);
  const others = topics.filter((o) => str(o["slug"]) !== slug).map((o) => `<option value="${esc(o["slug"])}">${esc(o["name"])}</option>`).join("");
  return card(`<h2>Change this topic</h2>
${postForm("/setup/topics/rename", csrf, `${hidden("topic", slug)}<label for="name">Name</label><input type="text" id="name" name="name" required maxlength="60" value="${esc(t["name"])}">
<label for="description">What belongs there</label><input type="text" id="description" name="description" maxlength="300" value="${esc(t["description"])}">`, "Save")}
${t["personal"] !== true && (isShared(t) || t["created_by"] !== "curator") ? '<p class="hint">Only a topic the curator made, that nobody else sees, can be personal.</p>' : postForm("/setup/topics/personal", csrf, `${hidden("topic", slug)}${hidden("personal", t["personal"] === true ? "no" : "yes")}`, t["personal"] === true ? "Make it a business topic" : "Make it a personal topic")}
${others ? postForm("/setup/topics/merge", csrf, `${hidden("topic", slug)}<label for="into">Merge into</label><select id="into" name="into">${others}</select>`, "Show what moves") : ""}
${postForm("/setup/topics/delete", csrf, `${hidden("topic", slug)}<label><input type="checkbox" name="confirm" value="yes" required> Delete this topic; its pages lose it. It will not be made again.</label>`, "Delete")}`);
}

const pages: Handler = async (c, me, deps, store) => {
  const want = c.req.query("topic") ?? "";
  if (want !== "" && want !== "*personal" && !TOPIC.test(want)) return sendMessage(c, "setup", 404, "Not found", "There is no such topic.");
  const [cat, found] = await Promise.all([store.catalogue(me.email), store.pages(me.email, want)]);
  const topics = rows(cat["topics"]);
  const topic = topics.find((t) => str(t["slug"]) === want) ?? null;
  const title = want === "" ? "Pages with no topic" : want === "*personal" ? "Pages filed as personal" : `Topic: ${str(topic?.["name"] ?? want)}`;
  const csrf = deps.csrf.token(me.email, SCOPE);
  const from = TOPIC.test(want) ? want : "";
  const body = found.map((p) => `<tr><td><a href="/app/pages/${esc(p["id"])}">${esc(p["title"])}</a>${privateCell(p, csrf)}</td><td>${esc(p["drawer"])}</td><td>${esc(names(p["topics"]).join(", "))}</td><td>${moveForm(p, from, topics, csrf)}</td></tr>`).join("");
  const table = found.length
    ? `<table><thead><tr><th>Page</th><th>Drawer</th><th>Topics</th><th></th></tr></thead><tbody>${body}</tbody></table>`
    : "<p>No pages.</p>";
  const head = topic ? card(`<p>${esc(topic["description"])}</p><p>Shared with: ${sharedText(topic)}.</p>`) : "";
  return page(c, title, head + card(table) + (topic ? manageCards(topic, topics, csrf) : "") + '<p><a href="/setup/topics">All topics</a></p>');
};

async function form(c: Context, me: Allowed, deps: ScreenDeps) {
  return readForm(c, deps, "setup", me.email, SCOPE);
}

const topicOr = (v: string | undefined): string | null => (v && TOPIC.test(v) ? v : null);

const move: Handler = async (c, me, deps, store) => {
  const sent = await form(c, me, deps);
  if (!sent.ok) return sent.response;
  const id = sent.form["page_id"] ?? "";
  if (!UUID.test(id)) return sendMessage(c, "setup", 400, "Not accepted", "Open the page list again.");
  const from = topicOr(sent.form["from"]);
  const to = topicOr(sent.form["to"]);
  const moved = await store.move(me.email, id, from, to);
  logger.info({ moved }, "app: page moved between topics");
  return sendMessage(c, "setup", 200, moved ? "Moved" : "Nothing changed", moved ? "The page is moved. The curator will file pages like it the same way." : "The page already had those topics.");
};

const rename: Handler = async (c, me, deps, store) => {
  const sent = await form(c, me, deps);
  if (!sent.ok) return sent.response;
  const topic = topicOr(sent.form["topic"]);
  const name = (sent.form["name"] ?? "").trim();
  const description = (sent.form["description"] ?? "").trim();
  if (!topic || name.length < 1 || name.length > 60 || description.length > 300) {
    return page(c, "Not saved", notice("error", "A name is 1 to 60 characters; a description at most 300."), 400);
  }
  await store.rename(me.email, topic, name, description);
  return sendMessage(c, "setup", 200, "Saved", `The topic is now called ${name}.`);
};

const setPersonal: Handler = async (c, me, deps, store) => {
  const sent = await form(c, me, deps);
  if (!sent.ok) return sent.response;
  const topic = topicOr(sent.form["topic"]);
  if (!topic) return sendMessage(c, "setup", 400, "Not accepted", "Choose a topic.");
  const personal = sent.form["personal"] === "yes";
  await store.setPersonal(me.email, topic, personal);
  return sendMessage(c, "setup", 200, "Saved", personal ? "Personal items may now be filed here, and business items never." : "Business items may now be filed here, and personal items never.");
};

/** Merge: the preview first (pages, private ones, who sees the target), then the confirmation code. */
const merge: Handler = async (c, me, deps, store) => {
  const sent = await form(c, me, deps);
  if (!sent.ok) return sent.response;
  const from = topicOr(sent.form["topic"]);
  const into = topicOr(sent.form["into"]);
  if (!from || !into || from === into) return sendMessage(c, "setup", 400, "Not accepted", "Choose two different topics.");
  const code = sent.form["confirm_code"];
  if (code !== undefined && !/^[0-9a-f]{32}$/.test(code)) return sendMessage(c, "setup", 400, "Not accepted", "Start the merge again.");
  const result = await store.merge(me.email, from, into, code);
  if (result.status === "applied") {
    logger.info({ merged: true }, "app: topics merged");
    return sendMessage(c, "setup", 200, "Merged", result.summary || "The topics are merged.");
  }
  const body = card(`<h2>Check this merge</h2><pre>${esc(result.preview)}</pre>`) +
    card(postForm("/setup/topics/merge", deps.csrf.token(me.email, SCOPE), `${hidden("topic", from)}${hidden("into", into)}${hidden("confirm_code", result.confirm_code)}`, "Yes, merge them") +
      '<p><a href="/setup/topics">No, go back</a></p><p class="hint">The confirmation works once, for this exact merge, for 10 minutes.</p>');
  return page(c, "Confirm", body);
};

const clearPrivate: Handler = async (c, me, deps, store) => {
  const sent = await form(c, me, deps);
  if (!sent.ok) return sent.response;
  const id = sent.form["page_id"] ?? "";
  if (!UUID.test(id)) return sendMessage(c, "setup", 400, "Not accepted", "Open the page list again.");
  const done = await store.clearPrivate(me.email, id);
  logger.info({ done }, "app: private page cleared");
  return sendMessage(c, "setup", 200, done ? "Done" : "Nothing changed", done ? "The page now follows its topics: people who hold them can read it." : "The page was not private.");
};

const remove: Handler = async (c, me, deps, store) => {
  const sent = await form(c, me, deps);
  if (!sent.ok) return sent.response;
  const topic = topicOr(sent.form["topic"]);
  if (!topic || sent.form["confirm"] !== "yes") return sendMessage(c, "setup", 400, "Not accepted", "Tick the box to delete the topic.");
  const n = await store.remove(me.email, topic);
  logger.info({ pages: n }, "app: topic deleted");
  return sendMessage(c, "setup", 200, "Deleted", `${n} pages lost the topic. The curator will not make it again.`);
};

/** Show the cost of filing existing pages; the explicit yes (confirm=yes) asks the curator to do it. */
const backfill: Handler = async (c, me, deps, store) => {
  const sent = await form(c, me, deps);
  if (!sent.ok) return sent.response;
  const limit = Number(sent.form["limit"] ?? "");
  if (!Number.isInteger(limit) || limit < 1 || limit > 500) return page(c, "Not accepted", notice("error", "File 1 to 500 pages at a time."), 400);
  if (sent.form["confirm"] === "yes") {
    await store.backfill(me.email, limit);
    logger.info({ limit }, "app: filing of existing pages asked for");
    return sendMessage(c, "setup", 200, "Asked", `The curator will file up to ${limit} pages on its next run. Only their topics change.`);
  }
  const cat = await store.catalogue(me.email);
  const pagesNow = Math.min(limit, Number(cat["unfiled"] ?? 0));
  const model = str(cat["triage_model"]) || DEFAULT_TRIAGE;
  const est = backfillEstimate(pagesNow, model, rows(cat["topics"]).length * 200);
  const usd = est.usd === null ? "unknown (no price for this model)" : `about $${est.usd.toFixed(4)}`;
  const body = card(`<h2>File ${esc(pagesNow)} pages?</h2>
<p>The curator reads each page's title, description and first 1,500 characters with ${esc(model)}, ten pages a call: ${esc(est.calls)} calls, up to ${esc(est.inputTokens)} input and ${esc(est.outputTokens)} output tokens. Cost: <strong>${esc(usd)}</strong> at most.</p>
<p>Only the pages' topics change, never their text. Each page gets one history entry. Nothing is shared: new topics stay yours alone.</p>
${postForm("/setup/topics/backfill", deps.csrf.token(me.email, SCOPE), `${hidden("limit", String(limit))}${hidden("confirm", "yes")}`, `Yes, file ${pagesNow} pages`)}
<p><a href="/setup/topics">No, go back</a></p>`);
  return page(c, "Confirm", body);
};

/** The routes, under /setup; `store` is the database unless a test passes its own. */
export function addTopicRoutes(app: Hono, wrap: Wrap, store: TopicsStore = liveTopicsStore): void {
  const w = (h: Handler) => wrap((c, me, deps) => h(c, me, deps, store));
  app.get("/topics", w(list));
  app.get("/topics/pages", w(pages));
  app.post("/topics/move", w(move));
  app.post("/topics/rename", w(rename));
  app.post("/topics/personal", w(setPersonal));
  app.post("/topics/merge", w(merge));
  app.post("/topics/private", w(clearPrivate));
  app.post("/topics/delete", w(remove));
  app.post("/topics/backfill", w(backfill));
}

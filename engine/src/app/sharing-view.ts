import { card, esc, hidden, notice, postForm, when } from "./html.js";
import { stoppedLine, tickList } from "./sharing-find-view.js";
import type { Row } from "./store.js";

/**
 * The Sharing screen (0113). Pure HTML builders; the handlers are in
 * sharing-routes.ts. Every name is escaped. No script.
 *
 * The rule on screen: your pages are yours. You share a topic with people.
 * Until you do, only you see it.
 */

export const SHARING_HOME = "/app/sharing";
export const SHARING_RULE = "Your pages are yours. You share a topic with people. Until you do, only you see it.";
export const SHARING_HELP =
  "A topic of your own holds only your pages. People you share it with read them; they cannot add to it. To put pages in it: pick it in a source rule (Sources) or file a page under it.";
export const SHARING_PAGE_SIZE = 25;
export const SHARING_SCOPE = "sharing";

const str = (v: unknown): string => (typeof v === "string" ? v : v === null || v === undefined ? "" : String(v));
const rowsOf = (v: unknown): Row[] => (Array.isArray(v) ? (v as Row[]).filter((r) => r && typeof r === "object") : []);
const num = (v: unknown): number => (Number.isFinite(Number(v)) ? Number(v) : 0);
const pages = (n: number): string => `${n} ${n === 1 ? "page" : "pages"}`;

const topicHref = (topic: string, tail = ""): string => `${SHARING_HOME}/${encodeURIComponent(topic)}${tail}`;

// ── the main screen ──────────────────────────────────────────────────────────────

function newTopicForm(csrf: string): string {
  return card(`<h2>New topic</h2>${postForm(`${SHARING_HOME}/new`, csrf,
    `<label for="name">Name</label><input id="name" name="name" maxlength="60" required>
<label for="description">What it is for (optional)</label><input id="description" name="description" maxlength="200">`, "Make the topic")}
<p class="hint">Only you see a new topic. Up to 50 topics, a name of 1 to 60 characters.</p>`);
}

function stopForm(topic: string, person: Row, csrf: string): string {
  return `<form method="post" action="${esc(topicHref(topic, "/stop"))}" class="inline">${hidden("csrf", csrf)}${hidden("person", str(person["id"]))}<span class="chip">${esc(person["name"])}</span> <button type="submit" class="secondary">Stop</button></form>`;
}

function topicCard(t: Row, csrf: string, canManage: boolean): string {
  const slug = str(t["topic"]);
  const shared = rowsOf(t["shared_with"]);
  const notShared = num(t["not_shared"]);
  const who = shared.length === 0
    ? '<span class="hint">Only you</span>'
    : `<span class="hint">Shared with:</span> ${canManage ? shared.map((p) => stopForm(slug, p, csrf)).join(" ") : shared.map((p) => `<span class="chip">${esc(p["name"])}</span>`).join(" ")}`;
  const warn = notShared > 0
    ? `<p class="hint">${esc(`${pages(notShared)} in this topic ${notShared === 1 ? "is" : "are"} not shared because ${notShared === 1 ? "it comes" : "they come"} from private mail or meetings, or from a source that is not in this topic.`)} <a href="${esc(topicHref(slug, "/not-shared"))}">See which</a></p>`
    : "";
  const stopped = stoppedLine(slug, num(t["stopped"]));
  const buttons = canManage
    ? `<p class="page-actions"><a class="button" href="${esc(topicHref(slug, "/share"))}">Share</a> <a class="button secondary" href="${esc(topicHref(slug, "/find"))}">Find pages for this topic</a> <a class="button secondary" href="${esc(topicHref(slug, "/rename"))}">Rename</a> <a class="button secondary" href="${esc(topicHref(slug, "/remove"))}">Remove</a></p>`
    : "";
  return card(`<h3>${esc(t["name"])}</h3>${t["description"] ? `<p class="hint">${esc(t["description"])}</p>` : ""}<p>${esc(pages(num(t["pages"])))}, ${num(t["shared"])} shared, ${num(t["waiting"])} waiting for your yes · ${who}</p>${warn}${stopped}${buttons}`);
}

function sharedWithMe(topics: readonly Row[]): string {
  const items = topics.length === 0
    ? '<p class="empty">Nothing is shared with you yet.</p>'
    : `<ul class="link-list">${topics
        .map((t) => {
          const slug = str(t["topic"]);
          const read = `/app/shared?owner=${encodeURIComponent(str(t["owner_handle"]))}&amp;topic=${encodeURIComponent(slug)}`;
          return `<li><a href="${read}">${esc(t["name"])}</a> <span class="hint">from ${esc(t["owner_name"])} · ${esc(pages(num(t["pages"])))}</span> <a class="button secondary" href="${esc(`${SHARING_HOME}/leave?topic=${encodeURIComponent(slug)}`)}">Leave</a></li>`;
        })
        .join("")}</ul>`;
  return card(`<h2>Shared with me</h2>${items}`);
}

export type SharingScreen = {
  readonly csrf: string;
  /** myTopics' answer; null on a database without 0113 or for a person with nothing to manage. */
  readonly mine: Row | null;
  readonly shared: readonly Row[];
  readonly flash?: string;
};

export function sharingHtml(s: SharingScreen): string {
  const canManage = s.mine?.["can_manage"] === true;
  const topics = rowsOf(s.mine?.["topics"]);
  const mine = s.mine === null
    ? ""
    : `<h2>My topics</h2>${canManage ? newTopicForm(s.csrf) : ""}${topics.length === 0
        ? `<p class="empty">${canManage ? "You have no topics of your own yet." : "You have no topics of your own."}</p>`
        : topics.map((t) => topicCard(t, s.csrf, canManage)).join("")}`;
  return `${s.flash ? notice("ok", s.flash) : ""}<p>${esc(SHARING_RULE)}</p><p class="hint">${esc(SHARING_HELP)}</p>${mine}${sharedWithMe(s.shared)}`;
}

// ── rename, remove ─────────────────────────────────────────────────────────────────────

export function renameHtml(t: Row, csrf: string): string {
  return card(`<h2>Rename "${esc(t["name"])}"</h2>${postForm(topicHref(str(t["topic"]), "/rename"), csrf,
    `<label for="name">Name</label><input id="name" name="name" maxlength="60" required value="${esc(t["name"])}">
<label for="description">What it is for (optional)</label><input id="description" name="description" maxlength="200" value="${esc(t["description"])}">`, "Save")}<p><a href="${SHARING_HOME}">Back to Sharing</a></p>`);
}

export function removeHtml(preview: Row, csrf: string): string {
  const shares = num(preview["shares"]);
  return card(`<h2>Remove "${esc(preview["name"])}"?</h2>
<ul>
<li>${shares === 0 ? "It is shared with nobody." : `Sharing stops for ${shares} ${shares === 1 ? "person" : "people"}.`}</li>
<li>${esc(pages(num(preview["pages"])))} lose this topic. The pages stay.</li>
<li>${num(preview["items"])} source ${num(preview["items"]) === 1 ? "item loses" : "items lose"} it.</li>
${num(preview["rules"]) > 0 ? `<li>${esc(`${num(preview["rules"])} source ${num(preview["rules"]) === 1 ? "rule names" : "rules name"} this topic and will stop filing. ${num(preview["rules"]) === 1 ? "It is" : "They are"} left as saved and show as needing a fix on the Sources screen.`)}</li>` : "<li>No source rule names this topic.</li>"}
</ul>
<p class="hint">Nothing else is deleted.</p>
${postForm(topicHref(str(preview["topic"]), "/remove"), csrf, hidden("confirm", "yes"), "Remove the topic")}<p><a href="${SHARING_HOME}">Keep it</a></p>`);
}

// ── paged lists ───────────────────────────────────────────────────────────────────────

function pager(href: (p: number) => string, total: number, pageNo: number): string {
  const last = Math.max(1, Math.ceil(total / SHARING_PAGE_SIZE));
  if (last === 1) return "";
  const prev = pageNo > 1 ? `<a href="${esc(href(pageNo - 1))}">Previous</a>` : "";
  const next = pageNo < last ? `<a href="${esc(href(pageNo + 1))}">Next</a>` : "";
  return `<p class="hint">Page ${pageNo} of ${last} ${prev} ${next}</p>`;
}

function pageRows(rows: readonly Row[], withReason: boolean): string {
  if (rows.length === 0) return '<p class="empty">None: nothing here needs your attention.</p>';
  return `<ul class="link-list">${rows
    .map((r) => `<li><a href="/app/pages/${esc(r["id"])}">${esc(r["title"])}</a> <span class="hint">${esc(r["drawer"])} · ${esc(when(r["updated_at"]))}${withReason && r["reason"] ? ` · ${esc(r["reason"])}` : ""}</span></li>`)
    .join("")}</ul>`;
}

export function notSharedHtml(t: Row, result: Row, pageNo: number, csrf = ""): string {
  const slug = str(t["topic"]);
  const total = num(result["total"]);
  return card(`<h2>Not shared in "${esc(t["name"])}"</h2><p class="hint">These pages carry the topic, but nobody who holds it can read them. To share some, tick them and review.</p>${csrf ? tickList(slug, csrf, rowsOf(result["rows"]).map((r) => ({ ...r, reason: r["reason"] })), null, false) : pageRows(rowsOf(result["rows"]), true)}${pager((p) => `${topicHref(slug, "/not-shared")}?p=${p}`, total, pageNo)}<p><a href="${SHARING_HOME}">Back to Sharing</a></p>`);
}

// ── share: pick a person, see everything, confirm ──────────────────────────────────────────

export function pickerHtml(t: Row, people: readonly Row[], holders: readonly string[]): string {
  const slug = str(t["topic"]);
  const options = people.filter((p) => !holders.includes(str(p["id"])));
  const select = options.length === 0
    ? '<p class="empty">There is nobody left to share this with.</p>'
    : `<form method="get" action="${esc(topicHref(slug, "/share"))}"><label for="person">Person</label><select id="person" name="person">${options
        .map((p) => `<option value="${esc(p["id"])}">${esc(p["name"])} (${esc(p["kind"])}${p["email"] ? `, ${esc(p["email"])}` : ""})</option>`)
        .join("")}</select><p><button type="submit">Show what they would read</button></p></form>`;
  return card(`<h2>Share "${esc(t["name"])}"</h2><p>You see everything first. Nothing is shared until you confirm.</p>${select}<p><a href="${SHARING_HOME}">Back to Sharing</a></p>`);
}

export type PreviewScreen = {
  readonly csrf: string;
  readonly topic: Row;
  readonly preview: Row;
  readonly list: "readable" | "blocked";
  readonly pageNo: number;
  readonly query: string;
  readonly search: Row | null;
  readonly changed: boolean;
};

export function previewHtml(s: PreviewScreen): string {
  const slug = str(s.topic["topic"]);
  const person = (s.preview["person"] ?? {}) as Row;
  const personId = str(person["id"]);
  const readable = num(s.preview["readable_total"]);
  const blocked = num(s.preview["blocked_total"]);
  const base = (extra: Record<string, string>): string => {
    const q = new URLSearchParams({ person: personId, ...(s.query ? { q: s.query } : {}), ...extra });
    return `${topicHref(slug, "/share")}?${q.toString()}`;
  };
  const tab = (name: "readable" | "blocked", label: string): string =>
    name === s.list ? `<strong>${esc(label)}</strong>` : `<a href="${esc(base({ list: name }))}">${esc(label)}</a>`;
  const total = s.list === "readable" ? readable : blocked;
  const heading = `<h2>Share "${esc(s.topic["name"])}" with ${esc(person["name"])} (${esc(person["kind"])})</h2>`;
  const intro = `<p>${esc(person["name"])} will be able to read <strong>${readable}</strong> of your ${readable === 1 ? "page" : "pages"} in this topic.${blocked > 0 ? ` ${blocked} of your ${blocked === 1 ? "page" : "pages"} in it will stay yours alone.` : ""}</p>`;
  const lists = `<p>${tab("readable", `They can read (${readable})`)} · ${tab("blocked", `They cannot read (${blocked})`)}</p>${pageRows(rowsOf(s.preview["rows"]), s.list === "blocked")}${pager((p) => base({ list: s.list, p: String(p) }), total, s.pageNo)}`;
  const searchBox = `<form method="get" action="${esc(topicHref(slug, "/share"))}">${hidden("person", personId)}<label for="q">Search as ${esc(person["name"])}</label><input id="q" name="q" maxlength="100" value="${esc(s.query)}"><button type="submit" class="secondary">Search</button></form>`;
  const found = s.search === null
    ? ""
    : `<p class="hint">A search for "${esc(s.query)}" by ${esc(person["name"])} would find ${num(s.search["total"])} of your ${num(s.search["total"]) === 1 ? "page" : "pages"} in this topic.</p>${pageRows(rowsOf(s.search["rows"]), false)}`;
  const already = s.preview["already"] === true;
  const confirm = already
    ? '<p class="hint">They already have this topic.</p>'
    : postForm(topicHref(slug, "/share"), s.csrf, `${hidden("person", personId)}${hidden("confirm", String(readable))}`, `Share with ${str(person["name"])}`);
  return `${s.changed ? notice("error", "What this would open changed since you looked. Check the list again.") : ""}${card(`${heading}${intro}${lists}`)}${card(`<h3>Search as this person</h3>${searchBox}${found}`)}${card(`${confirm}<p><a href="${SHARING_HOME}">Cancel</a></p>`)}`;
}

// ── leave ──────────────────────────────────────────────────────────────────────────────────

export function leaveHtml(t: Row, csrf: string): string {
  return card(`<h2>Leave "${esc(t["name"])}"?</h2><p>You stop reading ${esc(t["owner_name"])}'s pages in this topic. ${esc(t["owner_name"])} can share it with you again.</p>${postForm(`${SHARING_HOME}/leave`, csrf, hidden("topic", str(t["topic"])), "Leave the topic")}<p><a href="${SHARING_HOME}">Stay</a></p>`);
}

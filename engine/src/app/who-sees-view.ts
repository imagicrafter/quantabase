import { card, day, esc, hidden } from "./html.js";
import type { Row } from "./store.js";

/**
 * "Who sees what" (0114): the administrators' one screen for who can read which
 * topic. Pure HTML builders; the handlers are in who-sees-routes.ts. Every name
 * goes through esc(); there is no script.
 *
 * What a member's own topic shows an administrator: whose it is, who holds it
 * and since when. Never its name, a page title or a page count (the database
 * does not return them).
 */

export const WHO_SEES_HOME = "/setup/sharing";
/** The table is used only when it fits: at most this many people (agents are not columns) and this many topics. */
export const TABLE_UP_TO = 6;
export const TABLE_TOPICS_UP_TO = 12;
export const PAGE_SIZE = 25;
export const CHANGES_SIZE = 50;
export const SEE_AS_LIMIT = "Shows only pages you can open yourself too: a page you cannot read is never listed or counted here.";

const str = (v: unknown): string => (typeof v === "string" ? v : v === null || v === undefined ? "" : String(v));
const rowsOf = (v: unknown): Row[] => (Array.isArray(v) ? (v as Row[]).filter((r) => r && typeof r === "object") : []);
const num = (v: unknown): number => (Number.isFinite(Number(v)) ? Number(v) : 0);

export const personHref = (id: string): string => `${WHO_SEES_HOME}?person=${encodeURIComponent(id)}`;
export const topicHref = (slug: string, p = 1, q = ""): string =>
  `${WHO_SEES_HOME}?topic=${encodeURIComponent(slug)}${q ? `&q=${encodeURIComponent(q)}` : ""}${p > 1 ? `&p=${p}` : ""}`;

const VIA: Readonly<Record<string, string>> = {
  grant: "reads",
  administrator: "reads (administrator)",
  "engine owner": "reads (Engine owner)",
};
const viaText = (via: unknown): string => VIA[str(via)] ?? "reads";

/** "3 Dec 2026, 14:02" (UTC). */
export function dayTime(value: unknown): string {
  const s = str(value);
  const d = new Date(s);
  if (!s || Number.isNaN(d.getTime())) return "";
  return `${day(s)}, ${d.toISOString().slice(11, 16)}`;
}

// ── the two forms that move here from People: Stop and Share (their existing two steps) ───────────────

export function stopForm(csrf: string, email: string, topic: string, label = "Stop", from = "sharing"): string {
  return `<form method="post" action="/setup/people/change" class="inline">${hidden("csrf", csrf)}${hidden("action", "revoke")}${hidden("email", email)}${hidden("topic", topic)}${hidden("from", from)}<button type="submit" class="quiet">${esc(label)}</button></form>`;
}

/** One small Share. The second yes for a restricted topic is asked on the confirm step, not here. */
export function shareForm(csrf: string, email: string, topic: string, name = "", from = "sharing"): string {
  return `<form method="post" action="/setup/people/change" class="inline">${hidden("csrf", csrf)}${hidden("action", "grant")}${hidden("email", email)}${hidden("topic", topic)}${hidden("from", from)}${name ? hidden("person_name", name) : ""}<button type="submit" class="quiet">Share</button></form>`;
}

function pager(href: (p: number) => string, total: number, size: number, pageNo: number): string {
  const last = Math.max(1, Math.ceil(total / size));
  if (last === 1) return "";
  const prev = pageNo > 1 ? `<a href="${esc(href(pageNo - 1))}">Previous</a>` : "";
  const next = pageNo < last ? `<a href="${esc(href(pageNo + 1))}">Next</a>` : "";
  return `<p class="hint">Page ${pageNo} of ${last} ${prev} ${next}</p>`;
}

// ── team topics: a table for a small team, one line per topic for a large one ─────────────────────────

/** 0115: nobody reads a topic by default any more, so "Restricted" only means a second yes is needed to share it. */
const RESTRICTED = "Restricted: needs a second yes to share";
/** What a database from before 0115 still means by it: administrators do not read it by default. */
const RESTRICTED_OLD_RULE = "Restricted: administrators do not read this one by default";

/** The words for a database without 0115 (administrators still read every plain topic there). */
export const oldRuleWords = (html: string): string => html.split(RESTRICTED).join(RESTRICTED_OLD_RULE);
const restrictedNote = (t: Row): string => (t["sensitive"] === true ? ' <span class="badge">Restricted</span>' : "");

/** Labels that more than one team topic uses: only then is the slug put in a title attribute. */
function sharedLabels(topics: readonly Row[]): ReadonlySet<string> {
  const seen = new Set<string>();
  const twice = new Set<string>();
  for (const t of topics) {
    const l = str(t["label"]);
    if (seen.has(l)) twice.add(l);
    seen.add(l);
  }
  return twice;
}

/** A team topic by its label, never its slug. A repeated label carries the slug in a title only. */
function teamLabel(t: Row, twice: ReadonlySet<string> = new Set()): string {
  const label = str(t["label"]);
  if (!label) return esc(t["slug"]);
  return twice.has(label) ? `<span title="${esc(t["slug"])}">${esc(label)}</span>` : esc(label);
}

function cell(t: Row, p: Row, csrf: string): string {
  const h = rowsOf(t["holders"]).find((x) => str(x["id"]) === str(p["id"]));
  if (!h) return shareForm(csrf, str(p["email"]), str(t["slug"]), str(p["name"]));
  const text = esc(viaText(h["via"]));
  return str(h["via"]) === "grant" ? `${text} <span class="sep">·</span> ${stopForm(csrf, str(p["email"]), str(t["slug"]))}` : text;
}

function teamTable(topics: readonly Row[], people: readonly Row[], csrf: string, twice: ReadonlySet<string>): string {
  const head = people.map((p) => `<th><a href="${esc(personHref(str(p["id"])))}">${esc(p["name"])}</a></th>`).join("");
  const body = topics
    .map((t) => `<tr><th scope="row"><a href="${esc(topicHref(str(t["slug"])))}">${teamLabel(t, twice)}</a>${restrictedNote(t)}</th>${people.map((p) => `<td>${cell(t, p, csrf)}</td>`).join("")}</tr>`)
    .join("");
  return `<table><thead><tr><th>Topic</th>${head}</tr></thead><tbody>${body}</tbody></table>`;
}

function teamLines(topics: readonly Row[], twice: ReadonlySet<string>): string {
  const rows = topics
    .map((t) => {
      const shown = rowsOf(t["holders"]);
      const agentsShown = shown.filter((h) => str(h["kind"]) === "agent").length;
      const names = shown.filter((h) => str(h["kind"]) !== "agent").slice(0, 3).map((h) => esc(h["name"]));
      const count = Math.max(0, num(t["holders_total"]) - agentsShown);
      const href = esc(topicHref(str(t["slug"])));
      const more = count > names.length ? `, +${count - names.length} more` : "";
      const who = names.length === 0 ? '<span class="hint">nobody</span>' : `${names.join(", ")}${more}`;
      return `<tr><th scope="row"><a href="${href}">${teamLabel(t, twice)}</a>${restrictedNote(t)}</th><td class="num">${count} ${count === 1 ? "person" : "people"}</td><td>${who} <a href="${href}">open</a></td></tr>`;
    })
    .join("");
  return `<table class="topic-list"><thead><tr><th>Topic</th><th>People</th><th>First three, and open</th></tr></thead><tbody>${rows}</tbody></table>`;
}

/** Switched-off people who still hold a team topic (a closed part: no script). */
function switchedOff(topics: readonly Row[], csrf: string, twice: ReadonlySet<string>): string {
  const lines = topics
    .map((t) => ({ t, off: rowsOf(t["holders"]).filter((h) => h["active"] === false) }))
    .filter((x) => x.off.length > 0)
    .map((x) => `<li>${teamLabel(x.t, twice)}: ${x.off.map((h) => `${esc(h["name"])}${str(h["via"]) === "grant" ? ` ${stopForm(csrf, str(h["email"]), str(x.t["slug"]))}` : ""}`).join(", ")}</li>`);
  if (lines.length === 0) return "";
  return `<details><summary>Switched-off people who still hold a topic (${lines.length})</summary><ul>${lines.join("")}</ul></details>`;
}

export type TeamScreen = {
  readonly csrf: string;
  readonly team: Row;
  readonly pageNo: number;
  /** Topics found by name (?find=); the route has already filtered and paged them. */
  readonly find?: string;
};

export function teamHtml(s: TeamScreen): string {
  const all = rowsOf(s.team["topics"]);
  const personal = all.filter((t) => t["personal"] === true);
  const topics = all.filter((t) => t["personal"] !== true);
  const people = rowsOf(s.team["people"]).filter((p) => str(p["kind"]) !== "agent");
  const total = num(s.team["total"]);
  const find = (s.find ?? "").trim();
  const small = !find && num(s.team["people_total"]) <= TABLE_UP_TO && total - num(s.team["personal_total"]) <= TABLE_TOPICS_UP_TO;
  const twice = sharedLabels(topics);
  const active = topics.map((t) => ({ ...t, holders: rowsOf(t["holders"]).filter((h) => h["active"] !== false) }));
  const inner = topics.length === 0
    ? '<p class="empty">No team topics yet.</p>'
    : small ? teamTable(active, people, s.csrf, twice) : teamLines(active, twice);
  const search = small
    ? ""
    : `<form method="get" action="${WHO_SEES_HOME}"><label for="find_topic_name">Find a topic by name</label> <input id="find_topic_name" name="find" maxlength="100" value="${esc(find)}"> <button type="submit" class="secondary">Find</button>${find ? ` <a href="${WHO_SEES_HOME}">Show all</a>` : ""}</form>`;
  const empty = find && topics.length === 0 ? '<p class="empty">No team topic has that name.</p>' : "";
  const how = small
    ? "A cell says whether the person reads the topic. Stop takes it away; Share gives it."
    : `With more than ${TABLE_UP_TO} people or ${TABLE_TOPICS_UP_TO} topics, each topic is one line. Open a topic to see everyone and to Stop or Share.`;
  const restricted = topics.some((t) => t["sensitive"] === true) ? `<p class="hint">${RESTRICTED}.</p>` : "";
  const personalLine = personal.length === 0 ? "" : `<p class="hint">Personal topics are never shared: ${personal.map((t) => teamLabel(t)).join(", ")}.</p>`;
  const agents = '<p class="hint">Agents read topics too: see <a href="/setup/agents">Agents</a>.</p>';
  return card(`<h2>Team topics</h2><p class="hint">${esc(how)}</p>${restricted}${search}${find && topics.length === 0 ? empty : inner}${personalLine}${agents}${pager((p) => `${WHO_SEES_HOME}?${find ? `find=${encodeURIComponent(find)}&` : ""}tp=${p}`, total, PAGE_SIZE, s.pageNo)}${switchedOff(topics, s.csrf, twice)}`);
}

// ── topics that belong to a person ─────────────────────────────────────────────────────────────────────

export function personTopicsHtml(person: Row, csrf: string, pageNo: number): string {
  const topics = rowsOf(person["topics"]);
  const lines = topics
    .map((t) => {
      const holders = rowsOf(t["holders"]);
      const owner = str(t["owner_name"]) || "a member";
      const owners = holders.filter((h) => h["owner"] === true);
      const others = holders.filter((h) => h["owner"] !== true);
      const people = others.length === 0
        ? "shared with nobody"
        : `shared with ${others.map((h) => `${esc(h["name"])} ${stopForm(csrf, str(h["email"]), str(t["slug"]))}`).join(", ")}`;
      const since = owners[0] && owners[0]["since"] ? ` · since ${esc(day(owners[0]["since"]))}` : "";
      return `<li>A topic of ${esc(owner)} · ${people}${since}</li>`;
    })
    .join("");
  const body = topics.length === 0
    ? '<p class="empty">No member has made a topic of their own.</p>'
    : `<ul class="link-list">${lines}</ul>`;
  return card(`<h2>Topics that belong to a person</h2><p class="hint">You see whose a topic is and who holds it. Its name and its pages are private to the people who hold it. The owner keeps their own topic: it has no Stop.</p>${body}${pager((p) => `${WHO_SEES_HOME}?pp=${p}`, num(person["total"]), PAGE_SIZE, pageNo)}`);
}

// ── by person ────────────────────────────────────────────────────────────────────────────────────────────

export function personPicker(people: readonly Row[]): string {
  if (people.length === 0) return '<p class="hint">With this many people, open one from <a href="/setup/people">People</a> ("reads N topics").</p>';
  return `<form method="get" action="${WHO_SEES_HOME}"><label for="person">By person</label> <select id="person" name="person">${people
    .map((p) => `<option value="${esc(p["id"])}">${esc(p["name"])}</option>`)
    .join("")}</select> <button type="submit" class="secondary">What can they read?</button></form>`;
}

export type PersonScreen = {
  readonly csrf: string;
  readonly view: Row;
  readonly query: string;
  readonly found: Row | null;
  /** Topics by name (?t=), and the page of topics (?p=). */
  readonly topicQuery?: string;
  readonly pageNo?: number;
};

function personRow(t: Row, who: Row, csrf: string): string {
  const email = str(who["email"]);
  const slug = str(t["slug"]);
  const stop = str(t["via"]) === "grant" && t["own"] !== true ? stopForm(csrf, email, slug) : "";
  if (str(t["kind"]) === "person") {
    const since = t["since"] ? ` · since ${esc(day(t["since"]))}` : "";
    return `<li>${t["own"] === true ? "Their own topic" : `A topic of ${esc(t["owner_name"] ?? "a member")}`}${since} ${stop}</li>`;
  }
  return `<li>${teamLabel(t)}${restrictedNote(t)} <span class="hint">${esc(viaText(t["via"]))}</span> ${stop}</li>`;
}

export function personHtml(s: PersonScreen): string {
  const who = (s.view["person"] ?? {}) as Row;
  const topics = rowsOf(s.view["topics"]);
  const wanted = (s.topicQuery ?? "").trim().toLowerCase();
  const allTeam = topics.filter((t) => str(t["kind"]) === "team");
  const matching = wanted ? allTeam.filter((t) => str(t["label"]).toLowerCase().includes(wanted)) : allTeam;
  const pageNo = Math.max(1, s.pageNo ?? 1);
  const team = matching.slice((pageNo - 1) * PAGE_SIZE, pageNo * PAGE_SIZE);
  const id = str(who["id"]);
  const personHrefFor = (p: number): string => `${personHref(id)}${wanted ? `&t=${encodeURIComponent(s.topicQuery ?? "")}` : ""}${p > 1 ? `&p=${p}` : ""}`;
  const findTopic = `<form method="get" action="${WHO_SEES_HOME}">${hidden("person", id)}<label for="find_topic">Find a topic by name</label> <input id="find_topic" name="t" maxlength="100" value="${esc(s.topicQuery ?? "")}"> <button type="submit" class="secondary">Find</button>${wanted ? ` <a href="${esc(personHref(id))}">Show all</a>` : ""}</form>`;
  const ofPeople = topics.filter((t) => str(t["kind"]) === "person");
  const list = (rows: Row[], empty: string): string =>
    rows.length === 0 ? `<p class="empty">${empty}</p>` : `<ul class="link-list">${rows.map((t) => personRow(t, who, s.csrf)).join("")}</ul>`;
  const state = who["active"] === false ? ' <span class="badge">switched off</span>' : "";
  const found = s.found === null
    ? ""
    : `<p>A search for "${esc(s.query)}" by ${esc(who["name"])} finds ${num(s.found["total"])} ${num(s.found["total"]) === 1 ? "page" : "pages"} you can also read.</p>${seeAsRows(rowsOf(s.found["rows"]))}`;
  const seeAs = who["active"] === false
    ? ""
    : card(`<h3>See as this person</h3><form method="get" action="${WHO_SEES_HOME}">${hidden("person", str(who["id"]))}<label for="q">Search as ${esc(who["name"])}</label> <input id="q" name="q" maxlength="100" value="${esc(s.query)}"> <button type="submit" class="secondary">Search</button></form><p class="hint">${esc(SEE_AS_LIMIT)} Team topics only.</p>${found}`);
  return card(`<h2>${esc(who["name"])}${state}</h2><p class="hint">${esc(who["email"] ?? "")}</p><h3>Team topics</h3>${findTopic}${list(team, wanted ? "No team topic has that name." : "No team topic.")}${pager(personHrefFor, matching.length, PAGE_SIZE, pageNo)}<h3>Topics of other people</h3>${list(ofPeople, "None.")}<p><a href="${WHO_SEES_HOME}">Back to Who sees what</a></p>`) + seeAs;
}

function seeAsRows(rows: readonly Row[]): string {
  if (rows.length === 0) return "";
  return `<ul class="link-list">${rows.map((r) => `<li><a href="/app/pages/${esc(r["id"])}">${esc(r["title"])}</a> <span class="hint">${esc(r["drawer"])}</span></li>`).join("")}</ul>`;
}

// ── one topic: its holders (paged) and a way to share it ──────────────────────────────────────────────────

export function topicHtml(t: Row, csrf: string, pageNo: number, q = ""): string {
  const holders = rowsOf(t["holders"]);
  const slug = str(t["slug"]);
  const rows = holders
    .map((h) => `<li><a href="${esc(personHref(str(h["id"])))}">${esc(h["name"])}</a>${str(h["kind"]) === "agent" ? ' <span class="hint">agent</span>' : ""} <span class="hint">${esc(viaText(h["via"]))}${h["active"] === false ? ", switched off" : ""}</span> ${str(h["via"]) === "grant" ? stopForm(csrf, str(h["email"]), slug) : ""}</li>`)
    .join("");
  const total = num(t["holders_total"]);
  const find = `<form method="get" action="${WHO_SEES_HOME}">${hidden("topic", slug)}<label for="find_person">Find a person by name</label> <input id="find_person" name="q" maxlength="100" value="${esc(q)}"> <button type="submit" class="secondary">Find</button>${q ? ` <a href="${esc(topicHref(slug))}">Show everyone</a>` : ""}</form>`;
  const give = t["personal"] === true
    ? '<p class="hint">A Personal topic is never shared.</p>'
    : `<form method="post" action="/setup/people/change">${hidden("csrf", csrf)}${hidden("action", "grant")}${hidden("topic", slug)}${hidden("from", "sharing")}<label for="give_email">Give it to (email)</label> <input type="email" id="give_email" name="email" required maxlength="254"> <button type="submit" class="secondary">Share</button></form>`;
  const count = q ? `${total} ${total === 1 ? "person" : "people"} named like "${esc(q)}" read this topic.` : `${total} ${total === 1 ? "person reads" : "people read"} this topic.`;
  return card(`<h2>${teamLabel(t)}${restrictedNote(t)}</h2>${t["sensitive"] === true ? `<p class="hint">${RESTRICTED}.</p>` : ""}<p class="hint">${count}</p>${find}<ul class="link-list">${rows}</ul>${pager((p) => topicHref(slug, p, q), total, PAGE_SIZE, pageNo)}${give}<p><a href="${WHO_SEES_HOME}">Back to Who sees what</a></p>`);
}

// ── recent changes, as sentences ────────────────────────────────────────────────────────────────────────────

function topicPhrase(r: Row): string {
  if (str(r["topic_kind"]) === "person") {
    const owner = str(r["topic_owner"]);
    // The owner acting on their own topic: "shared a topic of their own".
    if (owner && owner === str(r["actor_name"])) return "a topic of their own";
    return owner ? `a topic of ${esc(owner)}` : "a member's topic (since removed)";
  }
  return esc(str(r["topic_label"]) || str(r["topic"]));
}

function actorPhrase(r: Row): string {
  const name = str(r["actor_name"]);
  if (name) return r["actor_admin"] === true ? `An administrator, ${esc(name)},` : esc(name);
  switch (str(r["reason"])) {
    case "config": return "The Engine's setup";
    case "person removed": return "Removing a person";
    default: return "A direct change in the database";
  }
}

/** One log row as a plain sentence (HTML-escaped). */
export function changeSentence(r: Row): string {
  const topic = topicPhrase(r);
  const person = esc(r["person_name"]);
  const at = dayTime(r["at"]);
  if (r["backfilled"] === true) {
    return `Before the log began, ${r["kind"] === "share" || r["kind"] === "stop" ? `${person} already held ${topic}` : `a page was put into ${topic}`}.`;
  }
  const when = at ? `, ${esc(at)}` : "";
  // 0115: the grant an administrator was given so that they kept reading what they read before.
  if (str(r["reason"]) === "kept when administrators began to read by grant") {
    return `${person} kept reading ${topic}, as administrators began to read by sharing${when}.`;
  }
  switch (str(r["kind"])) {
    case "share": return `${actorPhrase(r)} shared ${topic} with ${person}${when}.`;
    case "stop": return `${actorPhrase(r)} stopped ${person} reading ${topic}${when}.`;
    case "page_in": return `${actorPhrase(r)} put a page into ${topic}${when}.`;
    case "page_out": return `${actorPhrase(r)} took a page out of ${topic}${when}.`;
    default: return `${actorPhrase(r)} changed ${topic}${when}.`;
  }
}

export function changesHtml(changes: Row, pageNo: number): string {
  const rows = rowsOf(changes["rows"]);
  const list = rows.length === 0
    ? '<p class="empty">Nothing has been shared or stopped yet.</p>'
    : `<ul>${rows.map((r) => `<li>${changeSentence(r)}</li>`).join("")}</ul>`;
  return card(`<h2>Recent changes</h2>${list}${pager((p) => `${WHO_SEES_HOME}?c=${p}`, num(changes["total"]), CHANGES_SIZE, pageNo)}`);
}

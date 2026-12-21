import type { Context, Hono } from "hono";
import { UUID, type Allowed } from "./guard.js";
import { sendMessage } from "./html.js";
import { AppMissingFunctionError, type Row } from "./store.js";
import { page, type Handler, type SettingsDeps } from "./settings-routes.js";
import {
  CHANGES_SIZE, PAGE_SIZE, WHO_SEES_HOME, changesHtml, oldRuleWords, personHtml, personPicker, personTopicsHtml, teamHtml, topicHtml,
} from "./who-sees-view.js";
import { card } from "./html.js";

/**
 * Settings > Who sees what (0114), administrators only:
 *
 *   GET /setup/sharing                    team topics (a table for a small team, one line per topic otherwise),
 *                                         topics that belong to a person, the person picker, recent changes
 *   GET /setup/sharing?person=ID[&q=...][&t=NAME][&p=N]  everything one person can read (topics found by name with t, paged);
 *                                         "see as" (q: only pages the administrator can also read)
 *   GET /setup/sharing?topic=SLUG[&q=NAME][&p=N]  one team topic: its holders (found by name, paged), Stop on each, Share by email
 *
 * Stop and Share are the grant and revoke forms People had, moved here: they post to the SAME address
 * (/setup/people/change) with the same previews and confirmations.
 */

const TOPIC = /^[a-z][a-z0-9-]{0,39}$/;
const pageNumber = (raw: string | undefined): number => Math.max(1, Math.min(10_000, Math.floor(Number(raw ?? 1)) || 1));
const csrfFor = (me: Allowed, deps: SettingsDeps): string => deps.csrf.token(me.email, "people");

function methods(deps: SettingsDeps) {
  const { sharingMatrix, sharingPerson, sharingSeeAs, sharingChanges } = deps.store;
  if (!sharingMatrix || !sharingPerson || !sharingSeeAs || !sharingChanges) throw new AppMissingFunctionError("app_sharing_matrix");
  return { sharingMatrix, sharingPerson, sharingSeeAs, sharingChanges };
}

/** The screen's words follow the database's rule: a database from before 0115 keeps the words of the old rule. */
async function show(c: Context, deps: SettingsDeps, body: string): Promise<Response> {
  const byGrant = await (deps.store.adminReadsByGrant?.() ?? Promise.resolve(false)).catch(() => false);
  const lead = card('<p class="hint">Who sees what is for the whole team: every team topic and every person. The topics you made yourself, and the pages you put in them, are on <a href="/app/sharing">Sharing</a>.</p>');
  return page(c, WHO_SEES_HOME, "Who sees what", lead + (byGrant ? body : oldRuleWords(body)));
}

const notFound = (c: Context) => sendMessage(c, "setup", 404, "Not found", "There is no such person or topic.");

const personScreen: Handler = async (c, me, deps) => {
  const id = c.req.query("person") ?? "";
  if (!UUID.test(id)) return notFound(c);
  const m = methods(deps);
  const view = await m.sharingPerson(me.email, id);
  const query = (c.req.query("q") ?? "").trim().slice(0, 100);
  const who = (view["person"] ?? {}) as Row;
  const found = query && who["active"] !== false ? await m.sharingSeeAs(me.email, id, query) : null;
  const topicQuery = (c.req.query("t") ?? "").trim().slice(0, 100);
  return show(c, deps, personHtml({ csrf: csrfFor(me, deps), view, query, found, topicQuery, pageNo: pageNumber(c.req.query("p")) }));
};

const topicScreen: Handler = async (c, me, deps) => {
  const slug = c.req.query("topic") ?? "";
  if (!TOPIC.test(slug)) return notFound(c);
  const pageNo = pageNumber(c.req.query("p"));
  const m = methods(deps);
  const q = (c.req.query("q") ?? "").trim().slice(0, 100);
  const result = await m.sharingMatrix(me.email, "team", slug, PAGE_SIZE, (pageNo - 1) * PAGE_SIZE, q || undefined);
  const topic = (Array.isArray(result["topics"]) ? (result["topics"] as Row[]) : [])[0];
  if (!topic) return notFound(c);
  return show(c, deps, topicHtml(topic, csrfFor(me, deps), pageNo, q));
};

/** Topics found by name: filter the topics the database sent, then take this page of them. */
function byName(team: Row, find: string, pageNo: number): Row {
  const wanted = find.toLowerCase();
  const all = (Array.isArray(team["topics"]) ? (team["topics"] as Row[]) : []).filter((t) => String(t["label"] ?? t["slug"] ?? "").toLowerCase().includes(wanted));
  return { ...team, total: all.length, topics: all.slice((pageNo - 1) * PAGE_SIZE, pageNo * PAGE_SIZE) };
}

const home: Handler = async (c, me, deps) => {
  if (c.req.query("person") !== undefined) return personScreen(c, me, deps);
  if (c.req.query("topic") !== undefined) return topicScreen(c, me, deps);
  const m = methods(deps);
  const tp = pageNumber(c.req.query("tp"));
  const pp = pageNumber(c.req.query("pp"));
  const cp = pageNumber(c.req.query("c"));
  const find = (c.req.query("find") ?? "").trim().slice(0, 100);
  const [fetched, person, changes] = await Promise.all([
    find ? m.sharingMatrix(me.email, "team", null, 500, 0) : m.sharingMatrix(me.email, "team", null, PAGE_SIZE, (tp - 1) * PAGE_SIZE),
    m.sharingMatrix(me.email, "person", null, PAGE_SIZE, (pp - 1) * PAGE_SIZE),
    m.sharingChanges(me.email, CHANGES_SIZE, (cp - 1) * CHANGES_SIZE),
  ]);
  const team = find ? byName(fetched, find, tp) : fetched;
  const people = Array.isArray(team["people"]) ? (team["people"] as Row[]) : [];
  const body =
    card(personPicker(people)) +
    teamHtml({ csrf: csrfFor(me, deps), team, pageNo: tp, find }) +
    personTopicsHtml(person, csrfFor(me, deps), pp) +
    changesHtml(changes, cp);
  return show(c, deps, body);
};

export function addWhoSeesRoutes(app: Hono, h: (handler: Handler) => (c: Context) => Promise<Response>): void {
  app.get("/sharing", h(home));
}

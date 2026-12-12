import type { Context, Hono } from "hono";
import { logger } from "../log/logger.js";
import type { TwoStepResult } from "../tools/admin/rpc.js";
import { readForm, UUID, type Allowed, type ScreenDeps } from "./guard.js";
import { appLayout, esc, hidden, postForm, sendMessage, sendPage } from "./html.js";
import { liveRepairStore, type RepairStore } from "./repair-store.js";
import { confirmHtml, doneHtml, leftOutHtml, repairForms, rulesCard, type Prefill } from "./repair-view.js";

/**
 * /setup/repair (Phase 0, slice 5b): the owner fixes what the curator got
 * wrong, in the app, with the same database functions as the MCP tools:
 * rebuild an item, fetch a meeting again, delete or restore a page, see why
 * parts of an item were left out, and list, add and delete page rules. Every
 * change shows its preview first and needs a yes. A rebuild asks what was
 * wrong and where that applies; the database keeps it as a page rule.
 */

type Handler = (c: Context, me: Allowed, deps: ScreenDeps, store: RepairStore) => Promise<Response>;
type Wrap = (handler: (c: Context, me: Allowed, deps: ScreenDeps) => Promise<Response>) => (c: Context) => Promise<Response>;
type Form = Readonly<Record<string, string>>;

const SCOPE = "repair";
const HERE = "/setup/repair";
const CODE = /^[0-9a-f]{32}$/;
const RULE_SCOPE = /^(all|none|[a-z][a-z0-9-]{0,39})$/;
const MEETING = /^[A-Za-z0-9._:-]{1,128}$/;
const ANY_UUID = /[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/;

const page = (c: Context, title: string, body: string, status: 200 | 400 = 200) =>
  sendPage(c, status, appLayout("setup", HERE, title, body));
const refuse = (c: Context, text: string) => sendMessage(c, "setup", 400, "Not accepted", text);

/** The id in a pasted id or link, lower case; "" when there is none. */
export function idIn(raw: string | undefined): string {
  const found = ANY_UUID.exec(raw ?? "")?.[0]?.toLowerCase() ?? "";
  return UUID.test(found) ? found : "";
}

/** The code, absent, or false when it is not in the preview's shape. */
function codeOf(form: Form): string | undefined | false {
  const code = (form["confirm_code"] ?? "").trim();
  if (code === "") return undefined;
  return CODE.test(code) ? code : false;
}

type Teach = { readonly reason: string; readonly scope: string };

function teachOf(form: Form, noneOk: boolean): Teach | null {
  const reason = (form["reason"] ?? form["rule"] ?? "").trim();
  const scope = (form["rule_scope"] ?? "").trim();
  if (reason.length < 3 || reason.length > 300 || !RULE_SCOPE.test(scope) || (!noneOk && scope === "none")) return null;
  return { reason, scope };
}

/** A preview with its yes, or what was done. */
function answer(c: Context, me: Allowed, deps: ScreenDeps, action: string, fields: Form, result: TwoStepResult, extra = ""): Response {
  if (result.status === "applied") return page(c, "Done", doneHtml(result.summary, extra));
  return page(c, "Confirm", confirmHtml(action, deps.csrf.token(me.email, SCOPE), fields, result.preview, result.confirm_code));
}

const screen: Handler = async (c, me, deps, store) => {
  const rules = await store.rules(me.email);
  const csrf = deps.csrf.token(me.email, SCOPE);
  const meeting = c.req.query("meeting") ?? "";
  const pre: Prefill = { page: idIn(c.req.query("page")), item: idIn(c.req.query("item")), meeting: MEETING.test(meeting) ? meeting : "" };
  return page(c, "Repair", rulesCard(rules, csrf) + repairForms(csrf, pre));
};

async function sent(c: Context, me: Allowed, deps: ScreenDeps) {
  return readForm(c, deps, "setup", me.email, SCOPE);
}

const rebuildItem: Handler = async (c, me, deps, store) => {
  const s = await sent(c, me, deps);
  if (!s.ok) return s.response;
  const item = idIn(s.form["item_id"]);
  const teach = teachOf(s.form, true);
  const code = codeOf(s.form);
  if (!item || !teach || code === false) return refuse(c, "Give the item's id, what was wrong (3 to 300 characters) and where it applies (a drawer id, all or none).");
  const result = await store.rebuildItem(me.email, item, teach.reason, teach.scope, code);
  if (result.status === "applied") logger.info({ rule_scope: teach.scope }, "app: item rebuilt");
  return answer(c, me, deps, "/setup/repair/item", { item_id: item, reason: teach.reason, rule_scope: teach.scope }, result);
};

const refetchMeeting: Handler = async (c, me, deps, store) => {
  const s = await sent(c, me, deps);
  if (!s.ok) return s.response;
  const meeting = (s.form["meeting_id"] ?? "").trim();
  const rawAccount = (s.form["account_id"] ?? "").trim();
  const account = rawAccount ? idIn(rawAccount) : null;
  const teach = teachOf(s.form, true);
  const code = codeOf(s.form);
  if (!MEETING.test(meeting) || account === "" || !teach || code === false) {
    return refuse(c, "Give the meeting id as Fireflies gives it, what was wrong and where it applies (a drawer id, all or none).");
  }
  const result = await store.refetchMeeting(me.email, meeting, account, teach.reason, teach.scope, code);
  if (result.status === "applied") logger.info({ rule_scope: teach.scope }, "app: meeting fetched again");
  const fields = { meeting_id: meeting, account_id: account ?? "", reason: teach.reason, rule_scope: teach.scope };
  return answer(c, me, deps, "/setup/repair/meeting", fields, result,
    "<p>The fetch from Fireflies has started. The curator picks the meeting up on its next run.</p>");
};

function pageHandler(action: "delete" | "restore"): Handler {
  return async (c, me, deps, store) => {
    const s = await sent(c, me, deps);
    if (!s.ok) return s.response;
    const id = idIn(s.form["page_id"]);
    const code = codeOf(s.form);
    if (!id || code === false) return refuse(c, "Give the page's id or its link.");
    const result = action === "delete" ? await store.deletePage(me.email, id, code) : await store.restorePage(me.email, id, code);
    const undo = action === "delete"
      ? postForm("/setup/repair/page/restore", deps.csrf.token(me.email, SCOPE), hidden("page_id", id), "Bring it back")
      : `<p><a href="/app/pages/${esc(id)}">Open the page</a></p>`;
    return answer(c, me, deps, `/setup/repair/page/${action}`, { page_id: id }, result, undo);
  };
}

const addRule: Handler = async (c, me, deps, store) => {
  const s = await sent(c, me, deps);
  if (!s.ok) return s.response;
  const teach = teachOf(s.form, false);
  const code = codeOf(s.form);
  if (!teach || code === false) return refuse(c, "A rule is 3 to 300 characters, for a drawer id or all.");
  const result = await store.addRule(me.email, teach.reason, teach.scope, code);
  return answer(c, me, deps, "/setup/repair/rule/add", { rule: teach.reason, rule_scope: teach.scope }, result);
};

const deleteRule: Handler = async (c, me, deps, store) => {
  const s = await sent(c, me, deps);
  if (!s.ok) return s.response;
  const id = idIn(s.form["rule_id"]);
  const code = codeOf(s.form);
  if (!id || code === false) return refuse(c, "Open the Repair screen again.");
  return answer(c, me, deps, "/setup/repair/rule/delete", { rule_id: id }, await store.deleteRule(me.email, id, code));
};

const leftOut: Handler = async (c, me, _deps, store) => {
  const id = idIn(c.req.query("item"));
  if (!id) return refuse(c, "Give the item's id.");
  return page(c, "Left out", leftOutHtml(await store.leftOut(me.email, id)));
};

/** The routes, under /setup; `store` is the database unless a test passes its own. */
export function addRepairRoutes(app: Hono, wrap: Wrap, store: RepairStore = liveRepairStore): void {
  const w = (h: Handler) => wrap((c, me, deps) => h(c, me, deps, store));
  app.get("/repair", w(screen));
  app.get("/repair/left-out", w(leftOut));
  app.post("/repair/item", w(rebuildItem));
  app.post("/repair/meeting", w(refetchMeeting));
  app.post("/repair/page/delete", w(pageHandler("delete")));
  app.post("/repair/page/restore", w(pageHandler("restore")));
  app.post("/repair/rule/add", w(addRule));
  app.post("/repair/rule/delete", w(deleteRule));
}

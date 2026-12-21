import type { Context, Hono } from "hono";
import { logger } from "../log/logger.js";
import { isMcpAppError } from "../mcp/errors.js";
import { readForm, type Allowed, type ScreenDeps } from "./guard.js";
import { appLayout, sendMessage, sendPage } from "./html.js";
import { liveAgentStore, type AgentStore } from "./agents-store.js";
import { addPreviewBody, listBody, SCOPE, type AgentSharing } from "./agents-view.js";

/**
 * /setup/agents: every software agent that can reach this Engine (brief 9,
 * migration 0109). Administrators only. Switching one off or on is one
 * reversible click; adding one is previewed first.
 */

type Handler = (c: Context, me: Allowed, deps: ScreenDeps, store: AgentStore) => Promise<Response>;
type Wrap = (handler: (c: Context, me: Allowed, deps: ScreenDeps) => Promise<Response>) => (c: Context) => Promise<Response>;

const HANDLE = /^[a-z][a-z0-9-]{1,39}$/;
const CLIENT = /^[A-Za-z0-9]{16,64}\.access$/;
const here = "/setup/agents";
const page = (c: Context, title: string, body: string, status: 200 | 400 = 200) => sendPage(c, status, appLayout("setup", here, title, body));
const csrfFor = (deps: ScreenDeps, me: Allowed): string => deps.csrf.token(me.email, SCOPE);
const tz = (deps: ScreenDeps): string => deps.timeZone ?? "UTC";

/** The team topics an agent could be given (never a Personal one, never a member's own), with the token the Share and Stop forms need. */
async function sharingFor(deps: ScreenDeps, me: Allowed): Promise<AgentSharing | undefined> {
  const matrix = deps.store.sharingMatrix;
  if (!matrix) return undefined;
  try {
    const result = await matrix(me.email, "team", null, 100, 0);
    const topics = (Array.isArray(result["topics"]) ? (result["topics"] as Record<string, unknown>[]) : [])
      .filter((t) => t["personal"] !== true && typeof t["slug"] === "string")
      .map((t) => ({ slug: String(t["slug"]), label: typeof t["label"] === "string" && t["label"] !== "" ? t["label"] : String(t["slug"]) }));
    return { peopleCsrf: deps.csrf.token(me.email, "people"), topics };
  } catch {
    return undefined;
  }
}

async function show(c: Context, me: Allowed, deps: ScreenDeps, store: AgentStore, flash = "", errors: readonly string[] = [], typed?: Record<string, string>, status: 200 | 400 = 200) {
  const rows = await store.list(me.email);
  return page(c, "Agents", listBody(rows, csrfFor(deps, me), deps.now(), tz(deps), flash, errors, typed, await sharingFor(deps, me)), status);
}

const list: Handler = (c, me, deps, store) => show(c, me, deps, store);

const SWITCHED = { on: "It is on again, with the topics it had.", off: "It is off. Its next call is refused." } as const;

const change: Handler = async (c, me, deps, store) => {
  const sent = await readForm(c, deps, "setup", me.email, SCOPE);
  if (!sent.ok) return sent.response;
  const handle = sent.form["handle"] ?? "";
  const to = sent.form["to"];
  if (!HANDLE.test(handle) || (to !== "on" && to !== "off")) return sendMessage(c, "setup", 400, "Not accepted", "Open the Agents screen again.");
  const done = await store.setActive(me.email, handle, to === "on");
  logger.info({ handle, to, changed: done.changed }, "app: agent switched");
  return show(c, me, deps, store, `${handle}: ${done.changed ? SWITCHED[to] : `it was already ${to}.`}`);
};

const add: Handler = async (c, me, deps, store) => {
  const sent = await readForm(c, deps, "setup", me.email, SCOPE);
  if (!sent.ok) return sent.response;
  const form = { name: (sent.form["name"] ?? "").trim(), handle: (sent.form["handle"] ?? "").trim(), client_id: (sent.form["client_id"] ?? "").trim() };
  const problems = [
    ...(form.name.length < 1 || form.name.length > 120 ? ["A name is 1 to 120 characters."] : []),
    ...(HANDLE.test(form.handle) ? [] : ["A handle is 2 to 40 lower-case letters, digits or dashes, starting with a letter."]),
    ...(CLIENT.test(form.client_id) ? [] : ["That is not a client id. It ends in .access. Never paste the secret."]),
  ];
  if (problems.length > 0) return show(c, me, deps, store, "", problems, form, 400);
  const code = sent.form["confirm_code"];
  if (code !== undefined && !/^[0-9a-f]{32}$/.test(code)) return sendMessage(c, "setup", 400, "Not accepted", "Start again from the Agents screen.");
  try {
    const result = await store.add(me.email, form.handle, form.name, form.client_id, code);
    if (result.status === "applied") {
      logger.info({ handle: form.handle }, "app: agent added");
      return show(c, me, deps, store, `Added ${form.name}. It has no topics yet: give it some on Who sees what.`);
    }
    return page(c, "Check this agent", addPreviewBody(csrfFor(deps, me), form, result.preview, result.confirm_code));
  } catch (err) {
    if (isMcpAppError(err) && err.code !== "internal_error") return show(c, me, deps, store, "", [err.message], form, 400);
    throw err;
  }
};

export function addAgentRoutes(app: Hono, wrap: Wrap, store: AgentStore = liveAgentStore): void {
  const w = (h: Handler) => wrap((c, me, deps) => h(c, me, deps, store));
  app.get("/agents", w(list));
  app.post("/agents/switch", w(change));
  app.post("/agents/add", w(add));
}

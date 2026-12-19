import type { Context, Hono } from "hono";
import { logger } from "../log/logger.js";
import { applyOp, OPS, type Form } from "../entities/layout-ops.js";
import { layoutService, type LayoutFactory, type LayoutService } from "../entities/layout-service.js";
import { getLayout } from "../entities/layout-store.js";
import { overlaySchema, type Overlay } from "../entities/layout-schema.js";
import { readForm, type Allowed, type ScreenDeps } from "./guard.js";
import { appLayout, card, esc, sendMessage, sendPage } from "./html.js";
import { historyBody, listBody, newShelfBody, previewBody, restoreBody, typedForm } from "./layouts-pages.js";
import { SCOPE, shelfBody, type Failed } from "./layouts-shelf.js";
import { appLayoutRpc } from "./layouts-rpc.js";

/**
 * /setup/layouts: the Engine owner's layout (migration 0106, brief 13). One
 * job per page: the shelves; one shelf; Add a shelf; Preview; History. Every
 * change is a small form that comes back as a preview in people's words, then
 * one Apply that carries exactly the previewed content and the version it was
 * made against. Administrators who are not the owner can look and see no
 * buttons; the database refuses them anyway (42501).
 */

type Handler = (c: Context, me: Allowed, deps: ScreenDeps, svc: LayoutService) => Promise<Response>;
type Wrap = (handler: (c: Context, me: Allowed, deps: ScreenDeps) => Promise<Response>) => (c: Context) => Promise<Response>;

const ID = /^[a-z][a-z0-9-]{0,39}$/;
const page = (c: Context, title: string, body: string, status: 200 | 400 | 404 = 200) =>
  sendPage(c, status, appLayout("setup", "/setup/layouts", title, body));
const csrfFor = (deps: ScreenDeps, me: Allowed): string => deps.csrf.token(me.email, SCOPE);
const shipped = async () => (await getLayout()).shipped;

const list: Handler = async (c, me, deps, svc) => {
  const cur = await svc.current();
  return page(c, "Layouts", listBody(cur, await shipped(), csrfFor(deps, me)));
};

const newShelf: Handler = async (c, me, deps, svc) => {
  const cur = await svc.current();
  if (!cur.isOwner) return sendMessage(c, "setup", 403, "No access", "Only the Engine owner can change the layout.");
  return page(c, "Add a shelf", newShelfBody(csrfFor(deps, me)));
};

const shelf: Handler = async (c, me, deps, svc) => {
  const id = c.req.query("id") ?? "";
  const cur = await svc.current();
  const made = ID.test(id) ? shelfBody(cur, await shipped(), id, csrfFor(deps, me)) : null;
  return made === null ? sendMessage(c, "setup", 404, "No such shelf", "Open the list of shelves and pick one.") : page(c, made.title, made.html);
};

async function refused(c: Context, me: Allowed, deps: ScreenDeps, svc: LayoutService, failed: Failed, id: string): Promise<Response> {
  const cur = await svc.current();
  const csrf = csrfFor(deps, me);
  if (failed.op === "add-shelf") return page(c, "Add a shelf", newShelfBody(csrf, failed), 400);
  if (failed.op === "house-style") return page(c, "Not saved", listBody(cur, await shipped(), csrf, failed.errors, failed.form["house_style"]), 400);
  if (failed.op === "reset") return page(c, "Not saved", listBody(cur, await shipped(), csrf, failed.errors), 400);
  const made = shelfBody(cur, await shipped(), id, csrf, failed);
  return page(c, made?.title ?? "Not saved", made?.html ?? "", 400);
}

/** The house style note: the same preview, then Apply (the layout itself stays as it is). */
async function styleChange(c: Context, me: Allowed, deps: ScreenDeps, svc: LayoutService, overlay: Overlay, form: Form): Promise<Response> {
  const style = (form["house_style"] ?? "").replace(/\s+/g, " ").trim();
  const seen = await svc.preview(overlay, style);
  if (seen.problems.length > 0) return refused(c, me, deps, svc, { op: "house-style", form: { house_style: style }, errors: seen.problems }, "");
  return page(c, "Check this change", previewBody(seen, csrfFor(deps, me), "/setup/layouts", "", style));
}

const change: Handler = async (c, me, deps, svc) => {
  const sent = await readForm(c, deps, "setup", me.email, SCOPE);
  if (!sent.ok) return sent.response;
  const op = OPS.find((o) => o === sent.form["op"]);
  const id = sent.form["shelf"] ?? "";
  if (!op || (op !== "add-shelf" && op !== "reset" && op !== "house-style" && !ID.test(id))) return sendMessage(c, "setup", 400, "Not accepted", "Open the Layouts screen again.");
  const form: Form = typedForm(sent.form);
  const cur = await svc.current();
  if (!cur.isOwner) return sendMessage(c, "setup", 403, "No access", "Only the Engine owner can change the layout.");
  if (op === "house-style") return styleChange(c, me, deps, svc, cur.overlay, form);
  const made = applyOp(await shipped(), cur.overlay, op, id, form);
  if (!made.ok) return refused(c, me, deps, svc, { op, form, errors: made.errors }, id);
  const seen = await svc.preview(made.overlay);
  if (seen.problems.length > 0) return refused(c, me, deps, svc, { op, form, errors: seen.problems }, id);
  const back = op === "add-shelf" || op === "reset" ? "/setup/layouts" : `/setup/layouts/shelf?id=${encodeURIComponent(id)}`;
  return page(c, "Check this change", previewBody(seen, csrfFor(deps, me), back));
};

function lines(problems: readonly string[]): string {
  return `<ul>${problems.map((p) => `<li>${esc(p)}</li>`).join("")}</ul>`;
}

const apply: Handler = async (c, me, deps, svc) => {
  const sent = await readForm(c, deps, "setup", me.email, SCOPE);
  if (!sent.ok) return sent.response;
  const expected = Number(sent.form["expected"]);
  let layout: unknown;
  try {
    layout = JSON.parse(sent.form["layout"] ?? "");
  } catch {
    return sendMessage(c, "setup", 400, "Not accepted", "Open the Layouts screen again.");
  }
  if (!Number.isInteger(expected) || !overlaySchema.safeParse(layout).success) return sendMessage(c, "setup", 400, "Not accepted", "Open the Layouts screen again.");
  const style = "house_style" in sent.form ? sent.form["house_style"] : undefined;
  const done = await svc.apply(layout, expected, (sent.form["note"] ?? "").trim().slice(0, 200), style);
  if (!done.ok) return page(c, "Not saved", card(`<h2>Not saved. Nothing was changed.</h2>${lines(done.problems)}<p><a href="/setup/layouts">Open Layouts again</a></p>`), 400);
  logger.info({ version: done.version, changed: done.changed }, "app: layout applied");
  return sendMessage(c, "setup", 200, done.changed ? "Saved" : "Nothing changed", done.changed ? "The layout is saved. The reading room shows it from the next page. Open Layouts to keep going." : "That was already the layout.");
};

const history: Handler = async (c, me, deps, svc) => page(c, "History", historyBody(await svc.current()));

const restorePreview: Handler = async (c, me, deps, svc) => {
  const version = Number(c.req.query("version"));
  if (!Number.isInteger(version) || version < 1) return sendMessage(c, "setup", 404, "No such version", "Open the history and pick one.");
  const seen = await svc.previewVersion(version);
  const csrf = csrfFor(deps, me);
  return page(c, "Check this change", seen.problems.length > 0
    ? card(`<h2>This version cannot be brought back</h2>${lines(seen.problems)}<p><a href="/setup/layouts/history">Go back</a></p>`)
    : restoreBody(seen, version, csrf, seen.styleChanges));
};

const restore: Handler = async (c, me, deps, svc) => {
  const sent = await readForm(c, deps, "setup", me.email, SCOPE);
  if (!sent.ok) return sent.response;
  const version = Number(sent.form["version"]);
  const expected = Number(sent.form["expected"]);
  if (!Number.isInteger(version) || !Number.isInteger(expected)) return sendMessage(c, "setup", 400, "Not accepted", "Open the history again.");
  const done = await svc.restore(version, expected);
  if (!done.ok) return page(c, "Not saved", card(`<h2>Not saved. Nothing was changed.</h2>${lines(done.problems)}<p><a href="/setup/layouts/history">Go back</a></p>`), 400);
  logger.info({ version: done.version }, "app: layout restored");
  return sendMessage(c, "setup", 200, "Restored", `Version ${version} is now the layout (saved as version ${done.version}).`);
};

export const liveLayoutService: LayoutFactory = (email) => layoutService(appLayoutRpc(email));

export function addLayoutRoutes(app: Hono, wrap: Wrap, make: LayoutFactory = liveLayoutService): void {
  const w = (h: Handler) => wrap((c, me, deps) => h(c, me, deps, make(me.email)));
  app.get("/layouts", w(list));
  app.get("/layouts/new", w(newShelf));
  app.get("/layouts/shelf", w(shelf));
  app.post("/layouts/change", w(change));
  app.post("/layouts/apply", w(apply));
  app.get("/layouts/history", w(history));
  app.get("/layouts/restore", w(restorePreview));
  app.post("/layouts/restore", w(restore));
}


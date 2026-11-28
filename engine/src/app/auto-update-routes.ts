import type { Context } from "hono";
import { logger } from "../log/logger.js";
import { addMigrateJob, manualBlock, type Source } from "./auto-update-spec.js";
import { createDoApi, DoApiError, type FetchLike } from "./do-api.js";
import type { Allowed } from "./guard.js";
import { readForm } from "./guard.js";
import { appLayout, card, COPY_SCRIPT, esc, hidden, notice, postForm, sendPage, type PageStatus } from "./html.js";
import { hostFromInput, sessionPoolerUri } from "./pooler.js";
import type { Handler, SettingsDeps } from "./settings-routes.js";

/**
 * Automatic database updates, set up from the Database screen
 * (/setup/database, administrators only). Two ways:
 *
 *   SET IT UP FOR ME (POST /setup/database/auto-update): the administrator
 *   types a one-time DigitalOcean API token and the Supabase database
 *   password. The Engine builds the session pooler URI (project ref from
 *   SUPABASE_URL, pooler host kept by the Database screen, 0083), checks the
 *   password works, reads this app's live spec (APP_ID), adds the migrate-db
 *   PRE_DEPLOY job with the connection string as a SECRET and DB_AUTO_UPDATE=on
 *   (auto-update-spec.ts: every other field and EV[...] value sent back as
 *   it came), and writes it back. DigitalOcean encrypts the secret and
 *   deploys.
 *
 *   BY HAND: the same block for this app, with only the password left to
 *   fill in, to paste at the end of the App Spec.
 *
 * THE TOKEN AND THE PASSWORD are read from the form, used for this one
 * request and go nowhere else: not into a page, a log line or the database.
 * Neither is ever put back into a form.
 */

export type AutoSetupDeps = {
  /** This app's DigitalOcean id (APP_ID); null when the spec does not pass it. */
  readonly appId: string | null;
  readonly projectRef: string | null;
  /** The process fetch; api.digitalocean.com joins the allowlist when used. */
  readonly fetch: FetchLike;
  /** The pooler host the Database screen kept, or null. */
  readonly poolerHost: () => Promise<string | null>;
  /** One test login with the built URI; throws when it cannot log in. */
  readonly probe: (uri: string) => Promise<void>;
  /** owner/name of the repository Deploy-button Engines build from (QB_RELEASE_REPO). */
  readonly releaseRepo: string;
};

export const AUTO_SETUP_PATH = "/setup/database/auto-update";
const DO_TOKENS = "https://cloud.digitalocean.com/account/api/tokens";
const DO_APPS = "https://cloud.digitalocean.com/apps";
const PASSWORD_PLACEHOLDER = "[YOUR-PASSWORD]";
const HOST_PLACEHOLDER = "[YOUR-POOLER-HOST]";

const link = (href: string, text: string) => `<a href="${esc(href)}" target="_blank" rel="noopener noreferrer">${esc(text)}</a>`;

async function storedHost(auto: AutoSetupDeps): Promise<string | null> {
  try {
    return await auto.poolerHost();
  } catch {
    return null;
  }
}

/** The repository a Deploy-button Engine builds from; the person's own spec says if it differs. */
const defaultSource = (repo: string): Source => ({ git: { repo_clone_url: `https://github.com/${repo}.git`, branch: "stable" } });

function tokenSteps(): string {
  return `<ol>
<li>In DigitalOcean open ${link(DO_TOKENS, "API, then Tokens")} and choose <strong>Generate New Token</strong>. Name it <code>engine-auto-update</code> and pick the shortest expiry offered.</li>
<li>Under <strong>Scopes</strong> choose <strong>Custom Scopes</strong>, find <strong>app</strong>, and tick <strong>read</strong> and <strong>update</strong> only. (DigitalOcean cannot limit a token to one app: these two let it read and change every app in your team. That is why you delete it afterwards.)</li>
<li>Choose <strong>Generate Token</strong>, copy it and paste it below.</li>
<li>Your Supabase <strong>database password</strong>: the one you chose when you made the project. Forgot it? In Supabase, <strong>Project Settings &gt; Database &gt; Reset database password</strong> (anything else that uses the old one, such as your own <code>kbe</code> tooling, needs the new one too).</li>
</ol>`;
}

function setupForm(deps: SettingsDeps, me: Allowed, host: string | null, conflict: boolean): string {
  const hostField = host
    ? hidden("pooler_host", host)
    : `<label for="pooler_host">Session pooler host</label>
<input type="text" id="pooler_host" name="pooler_host" autocomplete="off" spellcheck="false" required maxlength="300">
<p class="hint">In Supabase click <strong>Connect</strong>, choose <strong>Session pooler</strong>, and copy the part after <code>@</code> and before <code>:5432</code> (it ends in <code>.pooler.supabase.com</code>). Pasting the whole URI also works.</p>`;
  const replace = conflict
    ? `<p><label><input type="checkbox" name="replace" value="yes" required> Replace the <code>migrate-db</code> job already in my App Spec</label></p>`
    : "";
  return postForm(
    AUTO_SETUP_PATH,
    deps.csrf.token(me.email, "auto-update"),
    `<label for="do_token">DigitalOcean API token</label>
<input type="password" id="do_token" name="do_token" autocomplete="off" spellcheck="false" required maxlength="200">
<label for="db_password">Supabase database password</label>
<input type="password" id="db_password" name="db_password" autocomplete="off" spellcheck="false" required maxlength="200">
${hostField}${replace}
<p class="hint">Both are used for this one request and are not saved, logged or shown. Delete the token in DigitalOcean afterwards.</p>`,
    "Set it up for me",
  );
}

function byHand(auto: AutoSetupDeps, host: string | null): string {
  const uri = sessionPoolerUri(auto.projectRef ?? "[YOUR-PROJECT-REF]", host ?? HOST_PLACEHOLDER, "PASSWORD").replace("PASSWORD", PASSWORD_PLACEHOLDER);
  const block = manualBlock(defaultSource(auto.releaseRepo), uri);
  const where = auto.appId ? `${DO_APPS}/${auto.appId}/settings` : DO_APPS;
  return `<details><summary>Or do it by hand</summary>
<ol>
<li>Copy the block below. <button type="button" class="copy" data-copy="${esc(block)}">Copy</button></li>
<li>Open ${link(where, "your app in DigitalOcean")}, then <strong>Settings &gt; App Spec &gt; Edit</strong>. Go to the very end, start a new line at the left edge and paste. If your web service builds from another repository than <code>${esc(auto.releaseRepo)}</code>, copy its <code>git:</code> (or <code>github:</code>) lines over the ones in the job.</li>
<li>Replace <code>${esc(PASSWORD_PLACEHOLDER)}</code> with your database password${host ? "" : ` and <code>${esc(HOST_PLACEHOLDER)}</code> with your session pooler host (Supabase, <strong>Connect &gt; Session pooler</strong>)`}. Keep the quotes. Click <strong>Save</strong>: DigitalOcean encrypts it and deploys.</li>
<li>Check it worked: the steps below "Done" in docs/operations.md, "Automatic database updates".</li>
</ol>
<pre>${esc(block)}</pre></details>`;
}

/** The card on the Database screen. */
export async function autoUpdateSetupCard(deps: SettingsDeps, me: Allowed, opts: { readonly conflict?: boolean } = {}): Promise<string> {
  const auto = deps.database?.autoSetup;
  if (!auto) return "";
  const on = deps.database?.autoUpdate === true;
  const host = await storedHost(auto);
  const intro = on
    ? `<h2 id="auto-update">Automatic database updates are on</h2><p>To give the job a new database password (after a reset in Supabase), run this again.</p>`
    : `<h2 id="auto-update">Turn on automatic updates</h2><p>Each new version then applies its own database update before it goes live, and you never paste a token here again. The Engine adds a small job (<code>migrate-db</code>) to your app in DigitalOcean that holds your database's connection string, encrypted by DigitalOcean. The web service never gets it.</p>`;
  const form = auto.appId
    ? `<h3>Set it up for me</h3>${tokenSteps()}${setupForm(deps, me, host, opts.conflict === true)}`
    : `<p>This app does not know its DigitalOcean id (APP_ID), so it cannot set this up itself. Do it by hand below.</p>`;
  return card(`${intro}${form}${byHand(auto, host)}`);
}

// ── the request ─────────────────────────────────────────────────────────────

let running = false;

function done(deploymentId: string | null, replaced: boolean, appId: string): string {
  const activity = `${DO_APPS}/${appId}/activity`;
  return card(`<h2>Done: DigitalOcean is deploying</h2>
<p>The <code>migrate-db</code> job was ${replaced ? "replaced" : "added"} and the database password is stored encrypted by DigitalOcean.${deploymentId ? ` Deployment <code>${esc(deploymentId)}</code> has started.` : ""} It takes a few minutes.</p>
<h3>Check it worked</h3>
<ol>
<li>In DigitalOcean open ${link(activity, "your app's Activity")}, the newest deployment, then the <strong>migrate-db</strong> log. It should say <code>database update: up to date</code> (or which files it applied).</li>
<li>When the deploy is done, <strong>Staff &amp; settings &gt; Health</strong> says <strong>Automatic database updates</strong>: OK, on.</li>
<li>Delete the token you made: ${link(DO_TOKENS, "API, then Tokens")}, its <strong>More</strong> menu, <strong>Delete</strong>.</li>
</ol>
<p>If the deploy fails, the old version keeps running; the migrate-db log names the reason.</p>`);
}

type Fail = (status: PageStatus, text: string, conflict?: boolean) => Promise<Response>;

export const autoUpdateSetup: Handler = async (c, me, deps) => {
  const sent = await readForm(c, deps, "setup", me.email, "auto-update");
  if (!sent.ok) return sent.response;
  const auto = deps.database?.autoSetup;
  const fail: Fail = async (status, text, conflict = false) =>
    sendPage(c, status, appLayout("setup", "/setup/database", "Database", notice("error", text) + (await autoUpdateSetupCard(deps, me, { conflict })) + COPY_SCRIPT), { script: true });
  if (!auto || !auto.appId || !auto.projectRef) return fail(400, "This app cannot set this up itself (its DigitalOcean id or Supabase project is not known). Do it by hand.");
  const form = sent.form;
  const token = String(form["do_token"] ?? "").trim();
  const password = String(form["db_password"] ?? "");
  const host = hostFromInput(String(form["pooler_host"] ?? "")) ?? (await storedHost(auto));
  if (!password || password.length > 200) return fail(400, "Type your Supabase database password.");
  if (!host) return fail(400, "That is not a Supabase session pooler host (it ends in .pooler.supabase.com).");
  let api;
  try {
    api = createDoApi(token, auto.appId, auto.fetch);
  } catch (err) {
    return fail(400, err instanceof DoApiError ? err.message : "That token was not accepted.");
  }
  if (running) return fail(409, "This is already running. Wait a minute, then open the Database screen again.");
  running = true;
  try {
    return await apply(c, auto, api, password, host, form["replace"] === "yes", fail);
  } finally {
    running = false;
  }
};

async function apply(
  c: Context,
  auto: AutoSetupDeps,
  api: ReturnType<typeof createDoApi>,
  password: string,
  host: string,
  replace: boolean,
  fail: Fail,
): Promise<Response> {
  const uri = sessionPoolerUri(auto.projectRef as string, host, password);
  try {
    await auto.probe(uri);
  } catch {
    return fail(422, "Supabase did not accept that database password (or the pooler host). Nothing was changed in DigitalOcean. Check the password, or reset it in Supabase, then try again.");
  }
  try {
    const spec = await api.getSpec();
    const next = addMigrateJob(spec, uri, { replace });
    if (!next.ok) {
      return next.reason === "conflict"
        ? fail(409, "Your App Spec already has a different job named migrate-db. Nothing was changed. Tick the box to replace it, type the token and password again, and send.", true)
        : fail(422, "Your App Spec does not look like an Engine's (no web service with a source). Nothing was changed. Do it by hand.");
    }
    const out = await api.putSpec(next.spec, [uri, password, encodeURIComponent(password)]);
    logger.info({ replaced: next.replaced, deployment: out.deploymentId }, "app: automatic database updates job added to the app spec");
    return sendPage(c, 200, appLayout("setup", "/setup/database", "Database", done(out.deploymentId, next.replaced, auto.appId as string)));
  } catch (err) {
    if (err instanceof DoApiError) {
      logger.warn({ status: err.status }, "app: automatic database updates setup refused by DigitalOcean");
      return fail(422, err.message);
    }
    logger.warn("app: automatic database updates setup failed");
    return fail(422, "Something went wrong talking to DigitalOcean. Nothing was changed. Try again, or do it by hand.");
  }
}


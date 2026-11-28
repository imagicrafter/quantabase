import { migrationsStep, SCHEMA, type SqlFiles, type SqlRunner } from "./db-setup.js";

/**
 * Automatic database updates: the DigitalOcean PRE_DEPLOY job
 * (.do/migrate-job.yaml, entrypoint migrate-job.ts) runs this before a new
 * version of the app goes live. A non-zero exit stops that deploy, and the
 * old version keeps serving.
 *
 * It applies the pending migration files with the Database screen's own step
 * (db-setup.ts migrationsStep): only files not yet recorded in kbe_migrations,
 * in order, each file and its record in one transaction, reworded.json
 * honoured, the first failure stops the run. The only difference is the road
 * in: a direct Postgres session (SUPABASE_DB_URL, the database owner) instead
 * of the Management API with a person's access token.
 *
 * SAFE TO RUN TWICE AT ONCE: a session advisory lock is held for the whole
 * run, so a second run waits, then gives up. That is why the transaction
 * pooler (port 6543) is refused: it does not keep one session.
 *
 * OPTIONAL: with SUPABASE_DB_URL unset it does nothing and succeeds, so an
 * Engine without the secret keeps the manual flow (/setup/database).
 *
 * NOT DONE HERE, on purpose:
 *   - first setup: an Engine with no kbe_migrations table is left to the
 *     first-run Database screen (it also claims the owner and makes keys);
 *   - exposing the schema to the Data API: that is a Management API setting,
 *     not SQL, and the first setup already did it. The job tells the Data
 *     API to reload its schema cache (notify pgrst), as the screen does.
 *
 * THE CONNECTION STRING AND PASSWORD are never logged: every message that
 * leaves this module has both cut out.
 */

export const AUTO_UPDATE_OFF = "auto-update off: SUPABASE_DB_URL not set; apply updates on the Database screen";

/** What .do/migrate-job.yaml ships in place of the connection string. */
export const AUTO_UPDATE_PLACEHOLDER = "PASTE_YOUR_SESSION_POOLER_URI_HERE";
const PLACEHOLDER_LEFT =
  "auto-update off: SUPABASE_DB_URL still holds the placeholder from .do/migrate-job.yaml. Paste your Supabase Session pooler URI (port 5432) in its place to turn it on.";

/** One fixed key pair for pg_try_advisory_lock: "kb" and the job's number. */
const LOCK = "27490, 1";
const DEFAULT_LOCK_WAIT_MS = 5 * 60_000;
const DEFAULT_LOCK_POLL_MS = 5_000;
/** Per statement; a migration that needs longer should be split. */
const STATEMENT_TIMEOUT = "15min";
/** Waiting for a table the running app holds; a deploy can be retried. */
const LOCK_TIMEOUT = "2min";

export type ConnectTarget = {
  readonly host: string;
  readonly port: number;
  readonly user: string;
  readonly password: string;
  readonly database: string;
  /** TLS on (Supabase); false only for sslmode=disable (a local test database). */
  readonly ssl: false | { readonly rejectUnauthorized: false };
};

type QueryResult = { readonly rows: ReadonlyArray<Record<string, unknown>> };
export type PgClientLike = {
  readonly query: (text: string, values?: unknown[]) => Promise<QueryResult | readonly QueryResult[]>;
  readonly end: () => Promise<void>;
};

export type AutoUpdateLog = {
  readonly info: (msg: string, extra?: object) => void;
  readonly error: (msg: string, extra?: object) => void;
};

export type AutoUpdateDeps = {
  readonly dbUrl: string | undefined;
  readonly kbSchema: string;
  readonly files: SqlFiles | null;
  readonly connect: (target: ConnectTarget) => Promise<PgClientLike>;
  readonly log: AutoUpdateLog;
  readonly sleep?: (ms: number) => Promise<void>;
  readonly lockWaitMs?: number;
  readonly lockPollMs?: number;
};

export type AutoUpdateOutcome = "off" | "not_set_up" | "up_to_date" | "applied" | "failed";
export type AutoUpdateResult = {
  readonly code: 0 | 1;
  readonly outcome: AutoUpdateOutcome;
  readonly applied: readonly string[];
  readonly failedFile?: string;
};

// ── the connection string ───────────────────────────────────────────────────

export type ParsedUrl = { readonly ok: true; readonly target: ConnectTarget } | { readonly ok: false; readonly reason: string };

const BAD_URL =
  "SUPABASE_DB_URL is not a Postgres connection string. Copy it from Supabase: Connect -> Session pooler (port 5432), with your database password in it.";

/** The parts of a postgres:// string. Reasons never repeat the string itself. */
export function parseDbUrl(raw: string): ParsedUrl {
  let u: URL;
  try {
    u = new URL(raw.trim());
  } catch {
    return { ok: false, reason: BAD_URL };
  }
  if (u.protocol !== "postgres:" && u.protocol !== "postgresql:") return { ok: false, reason: BAD_URL };
  if (!u.hostname || !u.username) return { ok: false, reason: BAD_URL };
  const port = u.port ? Number(u.port) : 5432;
  if (port === 6543) {
    return {
      ok: false,
      reason: "SUPABASE_DB_URL points at the transaction pooler (port 6543). Use the session pooler string instead (port 5432): the update holds one session for its lock.",
    };
  }
  let user: string;
  let password: string;
  try {
    user = decodeURIComponent(u.username);
    password = decodeURIComponent(u.password);
  } catch {
    return { ok: false, reason: BAD_URL };
  }
  const database = decodeURIComponent(u.pathname.replace(/^\//, "")) || "postgres";
  const ssl = u.searchParams.get("sslmode") === "disable" ? false : ({ rejectUnauthorized: false } as const);
  return { ok: true, target: { host: u.hostname, port, user, password, database, ssl } };
}

// ── a Postgres session that looks like the Management API's sql() ──────────

/** Rows as the Management API answers them: the last statement's, for a multi-statement query. */
export function pgSql(client: PgClientLike): SqlRunner {
  return {
    sql: async (query, parameters) => {
      const res = await client.query(query, parameters ? [...parameters] : undefined);
      const last = Array.isArray(res) ? res[res.length - 1] : res;
      return last && "rows" in last ? [...last.rows] : [];
    },
  };
}

// ── the run ─────────────────────────────────────────────────────────────────

function redactor(dbUrl: string, password: string): (text: string) => string {
  const secrets = [dbUrl.trim(), password, encodeURIComponent(password)].filter((s) => s.length >= 4);
  return (text) => secrets.reduce((t, s) => t.split(s).join("[redacted]"), text);
}

const message = (err: unknown): string => (err instanceof Error ? err.message : "unknown error");

const firstRow = (rows: unknown): Record<string, unknown> =>
  (Array.isArray(rows) ? (rows[0] as Record<string, unknown> | undefined) : undefined) ?? {};

async function takeLock(sql: SqlRunner, deps: AutoUpdateDeps): Promise<boolean> {
  const wait = deps.lockWaitMs ?? DEFAULT_LOCK_WAIT_MS;
  const poll = deps.lockPollMs ?? DEFAULT_LOCK_POLL_MS;
  const sleep = deps.sleep ?? ((ms: number) => new Promise<void>((r) => setTimeout(r, ms)));
  for (let waited = 0; ; waited += poll) {
    if (firstRow(await sql.sql(`select pg_try_advisory_lock(${LOCK}) as ok`))["ok"] === true) return true;
    if (waited >= wait) return false;
    if (waited === 0) deps.log.info("database update: waiting for another update to finish");
    await sleep(poll);
  }
}

async function appliedNames(sql: SqlRunner): Promise<Set<string>> {
  const rows = (await sql.sql(`select filename from ${SCHEMA}.kbe_migrations`)) as Array<Record<string, unknown>>;
  return new Set(rows.map((r) => String(r["filename"])));
}

const pendingOf = (files: SqlFiles, done: ReadonlySet<string>): string[] =>
  files.migrations().map((f) => f.name).filter((n) => !done.has(n));

type Fail = (msg: string, extra?: { applied?: readonly string[]; failedFile?: string }) => AutoUpdateResult;

/** Under the lock: check the Engine is set up, apply what is pending, reload the Data API. */
async function update(sql: SqlRunner, files: SqlFiles, deps: AutoUpdateDeps, fail: Fail): Promise<AutoUpdateResult> {
  await sql.sql(`set statement_timeout = '${STATEMENT_TIMEOUT}'; set lock_timeout = '${LOCK_TIMEOUT}';`);
  const tracked = firstRow(await sql.sql(`select to_regclass('${SCHEMA}.kbe_migrations') is not null as ok`))["ok"] === true;
  if (!tracked) {
    deps.log.info("database update: this Engine is not set up yet; nothing applied. Finish the first-run Database screen (/setup).");
    return { code: 0, outcome: "not_set_up", applied: [] };
  }
  const before = await appliedNames(sql);
  const pending = pendingOf(files, before);
  deps.log.info(`database update: ${pending.length} pending`, { pending });
  const out = await migrationsStep({ mgmt: sql, files });
  const after = await appliedNames(sql);
  const applied = pending.filter((n) => after.has(n));
  if (applied.length > 0) await sql.sql("notify pgrst, 'reload schema';");
  if (out.status === "failed") {
    const failedFile = pending.find((n) => !after.has(n));
    return fail(`database update failed${failedFile ? ` at ${failedFile}` : ""}: ${out.note ?? "no detail"}`, { applied, failedFile });
  }
  if (applied.length === 0) {
    deps.log.info("database update: up to date");
    return { code: 0, outcome: "up_to_date", applied };
  }
  deps.log.info(`database update: applied ${applied.length} file(s); the Data API was told to reload`, { applied });
  return { code: 0, outcome: "applied", applied };
}

/** The whole job. Never throws; the exit code is in the result. */
export async function runAutoUpdate(deps: AutoUpdateDeps): Promise<AutoUpdateResult> {
  const url = deps.dbUrl?.trim() ?? "";
  if (!url || url === AUTO_UPDATE_PLACEHOLDER) {
    deps.log.info(url ? PLACEHOLDER_LEFT : AUTO_UPDATE_OFF);
    return { code: 0, outcome: "off", applied: [] };
  }
  const parsed = parseDbUrl(url);
  const clean = redactor(url, parsed.ok ? parsed.target.password : "");
  const fail: Fail = (msg, extra = {}) => {
    deps.log.error(clean(msg), extra.failedFile ? { failed_file: extra.failedFile, applied: extra.applied ?? [] } : undefined);
    return { code: 1, outcome: "failed", applied: extra.applied ?? [], ...(extra.failedFile ? { failedFile: extra.failedFile } : {}) };
  };
  if (!parsed.ok) return fail(parsed.reason);
  if (deps.kbSchema !== SCHEMA) return fail(`automatic updates cover the default schema only. For KB_SCHEMA=${deps.kbSchema} use \`kbe db migrate\`.`);
  if (!deps.files) return fail("this image was built without supabase/migrations, so it has nothing to apply.");
  let client: PgClientLike;
  try {
    client = await deps.connect(parsed.target);
  } catch (err) {
    return fail(`could not connect to the database: ${message(err)}. Check SUPABASE_DB_URL (session pooler, port 5432, your database password).`);
  }
  const sql = pgSql(client);
  let locked = false;
  try {
    locked = await takeLock(sql, deps);
    if (!locked) return fail("another database update is running and did not finish in time. Deploy again once it is done.");
    return await update(sql, deps.files, deps, fail);
  } catch (err) {
    return fail(`database update stopped: ${message(err)}`);
  } finally {
    if (locked) await sql.sql(`select pg_advisory_unlock(${LOCK}) as ok`).catch(() => undefined);
    await client.end().catch(() => undefined);
  }
}

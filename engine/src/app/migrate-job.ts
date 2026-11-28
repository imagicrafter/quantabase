import { DEFAULT_KB_SCHEMA } from "../kb-schema.js";
import { runAutoUpdate, type AutoUpdateLog } from "./db-auto-update.js";
import { findRepoDir, repoSqlFiles } from "./db-setup.js";
import { connectPg } from "./pg-connect.js";

/**
 * The DigitalOcean PRE_DEPLOY job: `node engine/dist/app/migrate-job.js`
 * (.do/migrate-job.yaml). Exit 0 lets the deploy go on; exit 1 stops it and
 * the old version keeps running.
 *
 * It reads two variables and nothing else: SUPABASE_DB_URL (the database
 * owner's session pooler string; optional, see db-auto-update.ts) and
 * KB_SCHEMA. It does NOT load the service's env.ts or logger, which need the
 * service's own variables; the job is given only its own.
 *
 * One line of JSON per log entry, on stdout, so DigitalOcean's job log shows
 * them in order. The connection string never reaches a line.
 */

/** DigitalOcean gives a job no documented limit; the job sets its own. */
const JOB_TIMEOUT_MS = 25 * 60_000;

const line = (level: string, msg: string, extra?: object) =>
  process.stdout.write(`${JSON.stringify({ level, time: new Date().toISOString(), job: "migrate-db", msg, ...(extra ?? {}) })}\n`);

const log: AutoUpdateLog = {
  info: (msg, extra) => line("info", msg, extra),
  error: (msg, extra) => line("error", msg, extra),
};

async function main(): Promise<number> {
  const timer = setTimeout(() => {
    log.error(`database update: gave up after ${JOB_TIMEOUT_MS / 60_000} minutes; the deploy is stopped. Nothing half-applied is kept (each file is one transaction).`);
    process.exit(1);
  }, JOB_TIMEOUT_MS);
  timer.unref();
  const dir = findRepoDir();
  const result = await runAutoUpdate({
    dbUrl: process.env["SUPABASE_DB_URL"],
    kbSchema: process.env["KB_SCHEMA"]?.trim() || DEFAULT_KB_SCHEMA,
    files: dir ? repoSqlFiles(dir) : null,
    connect: connectPg,
    log,
  });
  return result.code;
}

main().then(
  (code) => process.exit(code),
  () => {
    log.error("database update: stopped unexpectedly");
    process.exit(1);
  },
);

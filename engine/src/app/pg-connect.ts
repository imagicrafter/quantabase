import pg from "pg";
import type { ConnectTarget, PgClientLike } from "./db-auto-update.js";

/**
 * One Postgres session for the pre-deploy job (db-auto-update.ts), from the
 * parts parseDbUrl() read. Kept apart from the job's entrypoint so the local
 * Postgres test can open the same kind of session.
 */

const CONNECT_TIMEOUT_MS = 20_000;

export async function connectPg(target: ConnectTarget): Promise<PgClientLike> {
  const client = new pg.Client({
    host: target.host,
    port: target.port,
    user: target.user,
    password: target.password,
    database: target.database,
    ssl: target.ssl === false ? false : { ...target.ssl },
    application_name: "kb-engine-migrate-job",
    connectionTimeoutMillis: CONNECT_TIMEOUT_MS,
  });
  await client.connect();
  return {
    query: async (text, values) => (await client.query(text, values)) as unknown as Awaited<ReturnType<PgClientLike["query"]>>,
    end: () => client.end(),
  };
}

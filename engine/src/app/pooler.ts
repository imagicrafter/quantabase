import { DEFAULT_KB_SCHEMA } from "../kb-schema.js";
import type { StepStatus } from "./db-setup.js";
import type { Mgmt } from "./mgmt.js";

/**
 * The project's Supabase session pooler, for automatic database updates.
 *
 * The migrate-db job connects through the session pooler (port 5432): it is
 * IPv4 (DigitalOcean has no IPv6 egress) and keeps one session for the
 * job's advisory lock. Its host cannot be worked out from the project ref,
 * so the Database screens ask the Management API once, while they hold an
 * access token, and keep the host (not a secret) in engine_settings (0083).
 * "Set it up for me" then needs only the database password.
 */

export function isPoolerHost(host: string): boolean {
  return /^[a-z0-9-]+\.pooler\.supabase\.com$/.test(host);
}

/** postgresql://postgres.<ref>:<password>@<host>:5432/postgres, the password percent-encoded. */
export function sessionPoolerUri(ref: string, host: string, password: string): string {
  return `postgresql://postgres.${ref}:${encodeURIComponent(password)}@${host}:5432/postgres`;
}

/** What a person pastes: a host, or a whole URI (its host is taken, nothing else). */
export function hostFromInput(raw: string): string | null {
  const text = raw.trim().toLowerCase();
  const at = text.lastIndexOf("@");
  const host = (at >= 0 ? text.slice(at + 1) : text).replace(/^[a-z]+:\/\//, "").split(/[:/?]/)[0] ?? "";
  return isPoolerHost(host) ? host : null;
}

/** The Database screens' step: read the pooler host and keep it. A warning, never a stop. */
export async function poolerStep({ mgmt }: { readonly mgmt: Mgmt }): Promise<{ readonly status: StepStatus; readonly note?: string }> {
  let host: string | null = null;
  try {
    const data = await mgmt.get("/config/database/pooler");
    const list = Array.isArray(data) ? (data as Array<Record<string, unknown>>) : [];
    const primary = list.find((p) => p["database_type"] === "PRIMARY") ?? list[0];
    const raw = primary?.["db_host"];
    host = typeof raw === "string" && isPoolerHost(raw.trim().toLowerCase()) ? raw.trim().toLowerCase() : null;
  } catch {
    host = null;
  }
  if (!host) {
    return { status: "warning", note: "Supabase did not give the session pooler address. Automatic updates still work; their setup will ask for it." };
  }
  await mgmt.sql(`update ${DEFAULT_KB_SCHEMA}.engine_settings set pooler_host = $1 where id`, [host]);
  return { status: "done" };
}

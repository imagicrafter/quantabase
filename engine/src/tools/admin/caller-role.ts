import { db } from "../../db.js";
import { logger } from "../../log/logger.js";

/**
 * What the MCP transport needs to know about the caller, from ONE database
 * call: whether to list the admin tools, and whether the caller is a Viewer
 * (read tools only). This is a courtesy for the tool list, not a guard: the
 * database refuses a Viewer's writes and a non-administrator's admin calls.
 *
 * FAIL CLOSED: when the answer cannot be read the caller is treated as a
 * Viewer, so nothing that writes or administers is listed. The answer is
 * remembered for a minute, so a change of kind shows up in the tool list
 * within a minute (and in the database guard at once).
 *
 * A database from before migration 0110 has no `engine_caller_role`: the
 * older `admin_is_administrator` answers instead (no Viewer can exist there).
 */
export type CallerRole = "administrator" | "member" | "viewer";

const TTL_MS = 60_000;
const MAX_ENTRIES = 500;
const NO_FUNCTION = new Set(["PGRST202", "42883"]);

type Entry = { readonly value: CallerRole; readonly at: number };

let cache: ReadonlyMap<string, Entry> = new Map();

/** For tests. */
export function clearCallerRoleCache(): void {
  cache = new Map();
}

function fromRole(data: unknown): CallerRole {
  if (data === "administrator") return "administrator";
  if (data === "viewer") return "viewer";
  // 'reader' (a Member), or the retired 'reviewer'. Anything else, or no
  // active person at all (null), is listed as little as possible.
  return data === "reader" || data === "reviewer" ? "member" : "viewer";
}

async function ask(email: string): Promise<CallerRole> {
  const res = await db().rpc("engine_caller_role", { p_email: email });
  if (!res.error) return fromRole(res.data);
  if (NO_FUNCTION.has(res.error.code ?? "")) {
    const old = await db().rpc("admin_is_administrator", { p_email: email });
    if (old.error) throw new Error(old.error.code ?? "unavailable");
    return old.data === true ? "administrator" : "member";
  }
  throw new Error(res.error.code ?? "unavailable");
}

export async function callerRole(email: string, now: number = Date.now()): Promise<CallerRole> {
  const key = email.trim().toLowerCase();
  const hit = cache.get(key);
  if (hit && now - hit.at < TTL_MS) return hit.value;
  let value: CallerRole;
  try {
    value = await ask(email);
  } catch (err) {
    logger.warn({ err: err instanceof Error ? err.message : String(err) }, "engine_caller_role unavailable");
    return "viewer";
  }
  const kept = cache.size >= MAX_ENTRIES ? [] : [...cache];
  cache = new Map([...kept, [key, { value, at: now }]]);
  return value;
}

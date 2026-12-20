import { db } from "../db.js";
import { logger } from "../log/logger.js";
import type { AuthContext } from "./middleware.js";

/**
 * Agent logins (Phase 1b, migration 0101). A software agent reaches /mcp with
 * a Cloudflare Access service token; its client id maps to an ACTIVE principal
 * of kind 'agent' (a reader, topics granted by the owner, never a writer).
 * Unknown or revoked: null, and the route answers 401.
 */

export type AgentRow = { readonly sub: string; readonly email: string };
export type AgentLookup = (clientId: string) => Promise<AgentRow | null>;

export const lookupAgent: AgentLookup = async (clientId) => {
  const { data, error } = await db().rpc("agent_for_client_id", { p_client_id: clientId });
  if (error) {
    logger.error({ code: error.code }, "agent_for_client_id failed");
    throw new Error("Agent lookup failed");
  }
  const row = Array.isArray(data) ? (data[0] as Partial<AgentRow> | undefined) : undefined;
  return row && typeof row.sub === "string" && typeof row.email === "string"
    ? { sub: row.sub, email: row.email }
    : null;
};

export async function agentContext(
  clientId: string,
  lookup: AgentLookup = lookupAgent,
): Promise<AuthContext | null> {
  const row = await lookup(clientId);
  return row ? { sub: row.sub, email: row.email, agent: true } : null;
}

import { runCallerTwoStep, type Caller, type TwoStepResult } from "../tools/admin/rpc.js";
import { appRpc } from "./store.js";

/**
 * The Agents screen's calls (migration 0109). The list and the switch are one
 * database call each; adding an agent is the same two steps as the MCP tool
 * (admin_agent_add, 0101) with the app caller shape. The database decides who
 * may do what.
 */

export type AgentRow = {
  readonly handle: string;
  readonly name: string;
  /** The last 6 characters of the client id before ".access". Never the whole id. */
  readonly clientTail: string;
  readonly active: boolean;
  readonly addedAt: string | null;
  readonly addedBy: string | null;
  readonly lastUsedAt: string | null;
  readonly topics: readonly string[];
  /** 0121: the agent's login address, the team topics it reads (to Stop), and how many member topics it reads (never named). */
  readonly email?: string;
  readonly teamTopics?: readonly { readonly slug: string; readonly label: string; readonly sensitive: boolean }[];
  readonly memberTopics?: number;
};

export type AgentStore = {
  readonly list: (email: string) => Promise<AgentRow[]>;
  readonly setActive: (email: string, handle: string, active: boolean) => Promise<{ readonly changed: boolean }>;
  readonly add: (email: string, handle: string, name: string, clientId: string, code?: string) => Promise<TwoStepResult>;
};

const text = (v: unknown): string | null => (typeof v === "string" && v !== "" ? v : null);
const app = (email: string): Caller => ({ kind: "app", principal: email });

export function parseAgents(data: unknown): AgentRow[] {
  if (!Array.isArray(data)) return [];
  return data.flatMap((raw): AgentRow[] => {
    const o = raw && typeof raw === "object" ? (raw as Record<string, unknown>) : {};
    const handle = text(o["handle"]);
    if (!handle) return [];
    return [{
      handle,
      name: text(o["name"]) ?? handle,
      clientTail: (text(o["client_tail"]) ?? "").slice(-6),
      active: o["active"] === true,
      addedAt: text(o["added_at"]),
      addedBy: text(o["added_by"]),
      lastUsedAt: text(o["last_used_at"]),
      topics: Array.isArray(o["topics"]) ? o["topics"].filter((t): t is string => typeof t === "string") : [],
      ...(text(o["email"]) ? { email: text(o["email"])! } : {}),
      ...(Array.isArray(o["team_topics"])
        ? {
            teamTopics: (o["team_topics"] as unknown[]).flatMap((x) => {
              const r = x && typeof x === "object" ? (x as Record<string, unknown>) : {};
              const slug = text(r["slug"]);
              return slug ? [{ slug, label: text(r["label"]) ?? slug, sensitive: r["sensitive"] === true }] : [];
            }),
          }
        : {}),
      ...(typeof o["member_topics"] === "number" ? { memberTopics: o["member_topics"] } : {}),
    }];
  });
}

export const liveAgentStore: AgentStore = {
  list: async (email) => parseAgents(await appRpc("app_agents_list", { p_email: email })),
  setActive: async (email, handle, active) => {
    const row = await appRpc("app_agent_set_active", { p_email: email, p_handle: handle, p_active: active });
    return { changed: !!row && typeof row === "object" && (row as Record<string, unknown>)["changed"] === true };
  },
  add: (email, handle, name, clientId, code) =>
    runCallerTwoStep(
      { fn: "admin_agent_add", args: { p_handle: handle, p_display_name: name, p_client_id: clientId }, ...(code ? { confirmCode: code } : {}) },
      app(email),
    ),
};

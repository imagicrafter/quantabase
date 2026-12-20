import { startLiveFetch, startAfterApply, type StartFetch } from "../tools/admin/repair.js";
import { callAsCaller, runCallerTwoStep, type Caller, type TwoStepResult } from "../tools/admin/rpc.js";
import type { Row } from "./store.js";

/**
 * The Repair screen's calls (Phase 0, slice 5b): the same database functions
 * as the MCP repair and rule tools (0095-0100), with the app caller shape
 * (the signed-in email). The database decides who may do what.
 */

export type RepairStore = {
  readonly rules: (email: string) => Promise<Row[]>;
  readonly addRule: (email: string, rule: string, scope: string, code?: string) => Promise<TwoStepResult>;
  readonly deleteRule: (email: string, ruleId: string, code?: string) => Promise<TwoStepResult>;
  readonly deletePage: (email: string, pageId: string, code?: string) => Promise<TwoStepResult>;
  readonly restorePage: (email: string, pageId: string, code?: string) => Promise<TwoStepResult>;
  readonly rebuildItem: (email: string, itemId: string, reason: string, scope: string, code?: string) => Promise<TwoStepResult>;
  /** After apply, the Fireflies fetch starts in the background. */
  readonly refetchMeeting: (
    email: string, meetingId: string, accountId: string | null, reason: string, scope: string, code?: string,
  ) => Promise<TwoStepResult>;
  readonly leftOut: (email: string, itemId: string) => Promise<Row>;
};

const app = (email: string): Caller => ({ kind: "app", principal: email });
const withCode = (code?: string) => (code ? { confirmCode: code } : {});
const rows = (data: unknown): Row[] => (Array.isArray(data) ? (data as Row[]) : []);
const obj = (data: unknown): Row => (data && typeof data === "object" && !Array.isArray(data) ? (data as Row) : {});

export function makeRepairStore(start: StartFetch = startLiveFetch): RepairStore {
  return {
    rules: async (email) => rows(await callAsCaller("admin_page_rules", app(email), {})),
    addRule: (email, rule, scope, code) =>
      runCallerTwoStep({ fn: "admin_page_rule_add", args: { p_rule: rule, p_rule_scope: scope }, ...withCode(code) }, app(email)),
    deleteRule: (email, ruleId, code) =>
      runCallerTwoStep({ fn: "admin_page_rule_delete", args: { p_rule_id: ruleId }, ...withCode(code) }, app(email)),
    deletePage: (email, pageId, code) =>
      runCallerTwoStep({ fn: "admin_page_delete", args: { p_page_id: pageId }, ...withCode(code) }, app(email)),
    restorePage: (email, pageId, code) =>
      runCallerTwoStep({ fn: "admin_page_restore", args: { p_page_id: pageId }, ...withCode(code) }, app(email)),
    rebuildItem: (email, itemId, reason, scope, code) =>
      runCallerTwoStep(
        { fn: "admin_item_recurate", args: { p_item_id: itemId, p_reason: reason, p_rule_scope: scope }, ...withCode(code) },
        app(email),
      ),
    refetchMeeting: (email, meetingId, accountId, reason, scope, code) =>
      runCallerTwoStep(
        {
          fn: "admin_meeting_refetch",
          args: { p_meeting_id: meetingId, p_account_id: accountId, p_reason: reason, p_rule_scope: scope },
          ...withCode(code),
        },
        app(email),
        startAfterApply(start),
      ),
    leftOut: async (email, itemId) => obj(await callAsCaller("admin_item_left_out", app(email), { p_item_id: itemId })),
  };
}

export const liveRepairStore: RepairStore = makeRepairStore();

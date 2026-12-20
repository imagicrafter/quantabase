import { z } from "zod";
import { logger } from "../../log/logger.js";
import { McpAppError } from "../../mcp/errors.js";
import type { ToolSpec } from "../../mcp/tool-helpers.js";
import { callAsCaller, runCallerTwoStep, type Caller } from "./rpc.js";
import { confirmCodeField, TWO_STEP_NOTE } from "./schemas.js";

/**
 * The owner repair tools (Phase 0): delete or restore a page, re-run the
 * curator on one item, fetch a delivered meeting again, and read why the
 * curator left parts of an item out. Each is one database function that
 * takes the caller shape; the caller is always the signed-in MCP subject,
 * never a tool argument. The database decides who may do what.
 */

export const uuidField = z.string().trim().toLowerCase().uuid();

/** The same rule as the database (0098): a Fireflies meeting id. */
const meetingIdField = z
  .string()
  .trim()
  .regex(/^[A-Za-z0-9._:-]{1,128}$/, "use the meeting id exactly as Fireflies gives it");

export const mcpCaller = (sub: string): Caller => ({ kind: "mcp", principal: sub });

/** "What was wrong?": the database keeps it as a page rule unless the scope is none (0099). */
export const reasonField = z.string().trim().min(3).max(300);

/** Where the lesson applies: a drawer id, all pages, or none (the input was bad). */
export const ruleScopeField = z
  .string()
  .trim()
  .regex(/^(all|none|[a-z][a-z0-9-]{0,39})$/, "use a drawer id, all or none");

const TEACH_NOTE =
  "Before the preview, ask the person what was wrong (reason, in their words) and where that lesson applies (rule_scope): a drawer id such as project or person, all for every page, or none when the input was bad rather than the curator. Unless rule_scope is none, the reason is saved as a page rule the curator follows on every later build.";

// ── page delete / restore ────────────────────────────────────────────────────

const pageSchema = z.object({ page_id: uuidField, confirm_code: confirmCodeField }).strict();

function pageTool(name: string, fn: string, what: string): ToolSpec {
  return {
    name,
    description: `${what} ${TWO_STEP_NOTE}`,
    shape: pageSchema.shape,
    run: async (params, ctx) => {
      const input = pageSchema.parse(params);
      return runCallerTwoStep(
        { fn, args: { p_page_id: input.page_id }, confirmCode: input.confirm_code },
        mcpCaller(ctx.sub),
      );
    },
  };
}

export const deletePageTool = pageTool(
  "admin_delete_page",
  "admin_page_delete",
  "Soft-delete one page by its id: it leaves search and lists at once and can be brought back with admin_restore_page.",
);

export const restorePageTool = pageTool(
  "admin_restore_page",
  "admin_page_restore",
  "Bring back a page that was soft-deleted, by its id. Refused if another live page now holds the same key.",
);

// ── item recurate ────────────────────────────────────────────────────────────

const itemSchema = z
  .object({ item_id: uuidField, reason: reasonField, rule_scope: ruleScopeField, confirm_code: confirmCodeField })
  .strict();

export const recurateItemTool: ToolSpec = {
  name: "admin_recurate_item",
  description: `Re-run the curator on one source item, replacing what it wrote instead of stacking: lines it added that are still there word for word come off, lines someone edited stay and are named, a page it made that nothing else wrote to is deleted (restorable), then the latest version goes back to the curator. Covers every version of the item. ${TEACH_NOTE} ${TWO_STEP_NOTE}`,
  shape: itemSchema.shape,
  run: async (params, ctx) => {
    const input = itemSchema.parse(params);
    return runCallerTwoStep(
      {
        fn: "admin_item_recurate",
        args: { p_item_id: input.item_id, p_reason: input.reason, p_rule_scope: input.rule_scope },
        confirmCode: input.confirm_code,
      },
      mcpCaller(ctx.sub),
    );
  },
};

// ── meeting refetch ──────────────────────────────────────────────────────────

const refetchSchema = z
  .object({
    meeting_id: meetingIdField,
    account_id: uuidField.optional(),
    reason: reasonField,
    rule_scope: ruleScopeField,
    confirm_code: confirmCodeField,
  })
  .strict();

/** Starts the Fireflies fetch after the database has reset the meeting. Never awaited. */
export type StartFetch = (accountId: string, meetingId: string) => void;

export const startLiveFetch: StartFetch = (accountId, meetingId) => {
  const work = (async () => {
    const [{ liveHookDeps }, { fetchBegun }] = await Promise.all([
      import("../../fireflies/defaults.js"),
      import("../../fireflies/fetch.js"),
    ]);
    await fetchBegun(liveHookDeps(), accountId, meetingId, "Owner refetch");
  })();
  work.catch((err: unknown) =>
    logger.warn({ error: err instanceof Error ? err.name : "error" }, "refetch: background fetch failed"),
  );
};

export function fetchTarget(row: Record<string, unknown>): { accountId: string; meetingId: string } {
  const accountId = row["account_id"];
  const meetingId = row["meeting_id"];
  if (typeof accountId !== "string" || typeof meetingId !== "string" || !accountId || !meetingId) {
    throw new McpAppError("internal_error", "The admin request failed");
  }
  return { accountId, meetingId };
}

/** After a refetch is applied: start the fetch for the meeting the database reset. */
export const startAfterApply = (start: StartFetch) => (row: Record<string, unknown>): { fetch_started: true } => {
  const target = fetchTarget(row);
  start(target.accountId, target.meetingId);
  return { fetch_started: true };
};

export function makeRefetchMeetingTool(start: StartFetch = startLiveFetch): ToolSpec {
  return {
    name: "admin_refetch_meeting",
    description: `Fetch a delivered Fireflies meeting again, without stacking: first undo what every part and version of it wrote (as admin_recurate_item does), then fetch it fresh from Fireflies and hand it to the curator. Give account_id only when the preview says the meeting reached more than one account. Refused while the meeting is being fetched. ${TEACH_NOTE} ${TWO_STEP_NOTE}`,
    shape: refetchSchema.shape,
    run: async (params, ctx) => {
      const input = refetchSchema.parse(params);
      return runCallerTwoStep(
        {
          fn: "admin_meeting_refetch",
          args: {
            p_meeting_id: input.meeting_id,
            p_account_id: input.account_id ?? null,
            p_reason: input.reason,
            p_rule_scope: input.rule_scope,
          },
          confirmCode: input.confirm_code,
        },
        mcpCaller(ctx.sub),
        startAfterApply(start),
      );
    },
  };
}

// ── item left-out reasons (read only) ────────────────────────────────────────

const leftOutSchema = z.object({ item_id: uuidField }).strict();

export const itemLeftOutTool: ToolSpec = {
  name: "admin_item_left_out",
  description:
    "Administrators only. Read only. Why the curator left parts of one source item out on its latest run: the item's outcome and reason, the lines it left out, the lines it repaired, and its uncertain decisions.",
  shape: leftOutSchema.shape,
  run: async (params, ctx) => {
    const input = leftOutSchema.parse(params);
    return callAsCaller("admin_item_left_out", mcpCaller(ctx.sub), { p_item_id: input.item_id });
  },
};

export const repairTools: readonly ToolSpec[] = [
  deletePageTool,
  restorePageTool,
  recurateItemTool,
  makeRefetchMeetingTool(),
  itemLeftOutTool,
];

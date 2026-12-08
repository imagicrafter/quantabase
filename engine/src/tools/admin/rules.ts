import { z } from "zod";
import type { ToolSpec } from "../../mcp/tool-helpers.js";
import { mcpCaller, reasonField, ruleScopeField, uuidField } from "./repair.js";
import { callAsCaller, runCallerTwoStep } from "./rpc.js";
import { confirmCodeField, TWO_STEP_NOTE } from "./schemas.js";

/**
 * The owner's page rules (Phase 0, slice 6c; 0099): how the owner wants
 * pages built, in their words. The curator's writer follows them on every
 * build and the Publisher checks them (owner-rules.ts). List, add and
 * delete; the caller is always the signed-in MCP subject.
 */

const listSchema = z.object({}).strict();

export const listPageRulesTool: ToolSpec = {
  name: "admin_list_page_rules",
  description:
    "Administrators only. Read only. The owner's page rules: how they want pages built, each with its id, the drawer it covers (null for all pages), where it came from (a rebuild or added by hand) and whether its first change has had the owner's yes.",
  shape: listSchema.shape,
  run: async (params, ctx) => {
    listSchema.parse(params);
    return { rules: await callAsCaller("admin_page_rules", mcpCaller(ctx.sub), {}) };
  },
};

/** A rule covers a drawer or all pages; "none" is only for a rebuild. */
const addScopeField = ruleScopeField.refine((s) => s !== "none", "use a drawer id or all");

const addSchema = z.object({ rule: reasonField, rule_scope: addScopeField, confirm_code: confirmCodeField }).strict();

export const addPageRuleTool: ToolSpec = {
  name: "admin_add_page_rule",
  description: `Add a page rule in the owner's words, such as "never stack the same bullet twice", for one drawer (rule_scope: a drawer id such as projects) or all pages (all). The curator follows it on every later build; the first change under it waits for the owner's yes. ${TWO_STEP_NOTE}`,
  shape: addSchema.shape,
  run: async (params, ctx) => {
    const input = addSchema.parse(params);
    return runCallerTwoStep(
      { fn: "admin_page_rule_add", args: { p_rule: input.rule, p_rule_scope: input.rule_scope }, confirmCode: input.confirm_code },
      mcpCaller(ctx.sub),
    );
  },
};

const deleteSchema = z.object({ rule_id: uuidField, confirm_code: confirmCodeField }).strict();

export const deletePageRuleTool: ToolSpec = {
  name: "admin_delete_page_rule",
  description: `Delete one page rule by its id (from admin_list_page_rules): the curator stops following it. Pages already written stay as they are. ${TWO_STEP_NOTE}`,
  shape: deleteSchema.shape,
  run: async (params, ctx) => {
    const input = deleteSchema.parse(params);
    return runCallerTwoStep(
      { fn: "admin_page_rule_delete", args: { p_rule_id: input.rule_id }, confirmCode: input.confirm_code },
      mcpCaller(ctx.sub),
    );
  },
};

export const ruleTools: readonly ToolSpec[] = [listPageRulesTool, addPageRuleTool, deletePageRuleTool];

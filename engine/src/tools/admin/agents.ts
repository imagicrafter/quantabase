import { z } from "zod";
import type { ToolSpec } from "../../mcp/tool-helpers.js";
import { mcpCaller } from "./repair.js";
import { runCallerTwoStep } from "./rpc.js";
import { confirmCodeField, TWO_STEP_NOTE } from "./schemas.js";

/**
 * Agent logins (Phase 1b; 0101). A software agent reaches this Engine with a
 * Cloudflare Access service token. Adding one makes a reader with no topics
 * that can never write; topics and revoking use the person tools on its
 * <handle>@agent.invalid address.
 */

const addSchema = z
  .object({
    handle: z.string().trim().regex(/^[a-z][a-z0-9-]{1,39}$/, "2 to 40 lowercase letters, digits or dashes"),
    display_name: z.string().trim().min(1).max(120),
    cf_client_id: z.string().trim().regex(/^[A-Za-z0-9]{16,64}\.access$/, "a service token client id ends in .access"),
    confirm_code: confirmCodeField,
  })
  .strict();

export const addAgentTool: ToolSpec = {
  name: "admin_add_agent",
  description: `Administrators only. Add an agent login for a software agent (for example a support or build agent) that reaches this Engine with a Cloudflare Access service token: pass its handle, a display name and the token's CLIENT ID (ends in .access; never the secret). It can search and read only the topics granted to it, starting with none, and can never write pages or source items. Grant topics with admin_grant_topic to <handle>@agent.invalid; revoke it with admin_deactivate_person. ${TWO_STEP_NOTE}`,
  shape: addSchema.shape,
  run: async (params, ctx) => {
    const input = addSchema.parse(params);
    return runCallerTwoStep(
      {
        fn: "admin_agent_add",
        args: { p_handle: input.handle, p_display_name: input.display_name, p_client_id: input.cf_client_id },
        confirmCode: input.confirm_code,
      },
      mcpCaller(ctx.sub),
    );
  },
};

export const agentTools: readonly ToolSpec[] = [addAgentTool];

import { z } from "zod";
import type { ToolSpec } from "../../mcp/tool-helpers.js";
import { runTwoStep, type TwoStepResult } from "./rpc.js";
import { confirmCodeField, emailField, ROLES, TWO_STEP_NOTE } from "./schemas.js";

export const changeRoleSchema = z
  .object({
    person_email: emailField,
    role: z.enum(ROLES),
    admin_ack: z.boolean().default(false),
    confirm_code: confirmCodeField,
  })
  .strict();

export type ChangeRoleInput = z.infer<typeof changeRoleSchema>;

export async function changeRole(input: ChangeRoleInput, email: string): Promise<TwoStepResult> {
  return runTwoStep(
    {
      fn: "admin_role_change",
      args: { p_person_email: input.person_email, p_role: input.role, p_admin_ack: input.admin_ack },
      confirmCode: input.confirm_code,
    },
    email,
  );
}

export const changeRoleTool: ToolSpec = {
  name: "admin_change_role",
  description: `Change a person's kind: reader (a Member, who writes pages and adds sources), viewer (reads only what is shared with them) or administrator. Nothing is deleted: a Member who becomes a Viewer keeps their pages exactly as shared before, and the preview says how many pages and sources are affected. Not allowed: yourself, the Engine owner, an agent login, or the last active administrator. Making someone an administrator needs admin_ack=true on BOTH calls, and only after the person asking has said they want a new administrator. ${TWO_STEP_NOTE}`,
  shape: changeRoleSchema.shape,
  run: async (params, ctx) => changeRole(changeRoleSchema.parse(params), ctx.email),
};

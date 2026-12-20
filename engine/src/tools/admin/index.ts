import type { ToolSpec } from "../../mcp/tool-helpers.js";
import { addPersonTool } from "./add-person.js";
import { changeRoleTool } from "./change-role.js";
import { deactivatePersonTool } from "./deactivate-person.js";
import { grantTopicTool } from "./grant-topic.js";
import { layoutTools } from "./layout.js";
import { listIssuesTool } from "./list-issues.js";
import { listPeopleTool } from "./list-people.js";
import { reactivatePersonTool } from "./reactivate-person.js";
import { repairTools } from "./repair.js";
import { revokeTopicTool } from "./revoke-topic.js";
import { ruleTools } from "./rules.js";
import { agentTools } from "./agents.js";
import { addTicketNoteTool, getTicketTool, listTicketsTool } from "./tickets.js";

/** Listed only for administrators (see mcp/server.ts and is-admin.ts). */
export const adminTools: readonly ToolSpec[] = [
  listPeopleTool,
  addPersonTool,
  grantTopicTool,
  revokeTopicTool,
  changeRoleTool,
  deactivatePersonTool,
  reactivatePersonTool,
  listIssuesTool,
  listTicketsTool,
  getTicketTool,
  addTicketNoteTool,
  ...repairTools,
  ...ruleTools,
  ...agentTools,
  ...layoutTools,
];

export { isAdministrator } from "./is-admin.js";
export { callerRole, type CallerRole } from "./caller-role.js";

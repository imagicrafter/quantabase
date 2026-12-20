import { z } from "zod";
import { db } from "../../db.js";
import { logger } from "../../log/logger.js";
import { effectiveLayout, ownShelfIds } from "../../entities/layout.js";
import { overlaySchema } from "../../entities/layout-schema.js";
import { layoutService, type LayoutRpc } from "../../entities/layout-service.js";
import { getLayout } from "../../entities/layout-store.js";
import { McpAppError } from "../../mcp/errors.js";
import type { ToolSpec } from "../../mcp/tool-helpers.js";
import { mapDbError } from "../db-error.js";
import { mcpCaller } from "./repair.js";

/**
 * The owner's layout for the owner's Claude (migrations 0106, 0107; brief
 * 13b): the same service and the same database rules as the Layouts screen.
 * Anyone who is an administrator may read; only the Engine owner may change
 * (the database decides, 42501 otherwise). Preview first, then apply with the
 * version the preview returned.
 */

const DENIED = "Only the Engine owner can change the layout.";
const FAILED = "The layout request failed";
const NEEDS_UPDATE = "A database update is needed before layouts work.";
const MISSING_FUNCTION = "PGRST202";

const FUNCTION_OF = { get: "admin_layout_get", version: "admin_layout_version_get", apply: "admin_layout_apply", restore: "admin_layout_restore" } as const;

function argsOf(call: keyof typeof FUNCTION_OF, a: Readonly<Record<string, unknown>>): Record<string, unknown> {
  switch (call) {
    case "get": return {};
    case "version": return { p_version: a["version"] };
    case "apply": return { p_layout: a["layout"], p_house_style: a["house_style"], p_expected_version: a["expected_version"], p_note: a["note"] };
    case "restore": return { p_version: a["version"], p_expected_version: a["expected_version"] };
  }
}

/** The calls of one signed-in sub, with the database's refusals as tool errors. */
export const mcpLayoutRpc = (sub: string): LayoutRpc => async (call, a) => {
  const fn = call === "usage" ? "engine_layout_usage" : FUNCTION_OF[call];
  const args = call === "usage" ? {} : { p_caller: mcpCaller(sub), ...argsOf(call, a) };
  const { data, error } = await db().rpc(fn, args);
  if (error) {
    logger.warn({ fn, code: error.code }, "layout RPC failed");
    if (error.code === MISSING_FUNCTION) throw new McpAppError("not_found", NEEDS_UPDATE);
    throw mapDbError(error, DENIED, FAILED);
  }
  return data;
};

const service = (sub: string) => layoutService(mcpLayoutRpc(sub));

const layoutField = overlaySchema.describe("The owner's changes on top of the shipped templates: {shelves:[...], edits:{<shelf id>:{...}}}. Send the WHOLE layout you want, not only the change; start from admin_layout_get's layout.");
const versionField = z.number().int().min(0).describe("The version the preview returned.");
const noteField = z.string().trim().max(200).optional();
const styleField = z.string().max(600).optional().describe("The house style note: a few plain words about tone and form the page writer follows (up to 600 characters). Omit to leave it as it is; an empty string removes it. It never changes the rules on privacy, sources or fact checking.");

// ── get ─────────────────────────────────────────────────────────────────────

export const getLayoutTool: ToolSpec = {
  name: "admin_layout_get",
  description: "Administrators only. Read only. The Engine's layout: its current version, the owner's changes, every shelf with its fields and sections, and the history. Only the Engine owner can change it.",
  shape: z.object({}).strict().shape,
  run: async (_params, ctx) => {
    const cur = await service(ctx.sub).current();
    const layout = await getLayout();
    const own = ownShelfIds(cur.overlay);
    const shelves = effectiveLayout(layout.shipped, cur.overlay).drawers.map((d) => ({
      id: d.id, label: d.label, own: own.has(d.id), fixed: d.key_rule.kind === "source_id",
      fields: d.fields.map((f) => ({ name: f.name, kind: f.kind, ...(f.label ? { label: f.label } : {}) })), sections: d.sections,
    }));
    return { version: cur.version, is_owner: cur.isOwner, layout: cur.overlay, house_style: cur.houseStyle, shelves, history: cur.history };
  },
};

// ── preview ─────────────────────────────────────────────────────────────────

const previewShape = { layout: layoutField.optional(), house_style: styleField, restore_version: z.number().int().min(1).optional() };
const previewSchema = z.object(previewShape).strict()
  .refine((v) => (v.restore_version === undefined ? v.layout !== undefined || v.house_style !== undefined : v.layout === undefined && v.house_style === undefined), { message: "send layout and/or house_style, or restore_version alone" });

export const previewLayoutTool: ToolSpec = {
  name: "admin_layout_preview",
  description: "Administrators only. Changes nothing. Checks a whole layout and/or the house style note (or an earlier version to restore) and says what would change, in plain words, and why it would be refused. Show the changes to the person, then call admin_layout_apply with the version returned. Only the Engine owner can apply.",
  shape: z.object(previewShape).strict().shape,
  run: async (params, ctx) => {
    const input = previewSchema.parse(params);
    const svc = service(ctx.sub);
    const seen = input.restore_version !== undefined ? await svc.previewVersion(input.restore_version) : await svc.preview(input.layout ?? (await svc.current()).overlay, input.house_style);
    return {
      version: seen.version, can_apply: seen.isOwner && seen.problems.length === 0 && seen.changes.length > 0,
      is_owner: seen.isOwner, problems: seen.problems, changes: seen.changes,
      next_step: seen.problems.length > 0
        ? "Nothing was saved. Fix the problems and preview again."
        : seen.changes.length === 0 ? "Nothing would change." : "Show the changes to the person. After a clear yes, call admin_layout_apply (or admin_layout_restore) with this version.",
    };
  },
};

// ── apply and restore ───────────────────────────────────────────────────────

const applySchema = z.object({ layout: layoutField.optional(), house_style: styleField, expected_version: versionField, note: noteField }).strict()
  .refine((v) => v.layout !== undefined || v.house_style !== undefined, { message: "send layout and/or house_style" });

export const applyLayoutTool: ToolSpec = {
  name: "admin_layout_apply",
  description: "Administrators only; changes are the Engine owner's. Saves a whole layout and/or the house style note as a new version. Preview it first with admin_layout_preview and send the version it returned; a newer version is refused.",
  shape: z.object({ layout: layoutField.optional(), house_style: styleField, expected_version: versionField, note: noteField }).strict().shape,
  run: async (params, ctx) => {
    const input = applySchema.parse(params);
    const svc = service(ctx.sub);
    const done = await svc.apply(input.layout ?? (await svc.current()).overlay, input.expected_version, input.note, input.house_style);
    if (!done.ok) throw new McpAppError("invalid_argument", `Nothing was saved.\n${done.problems.join("\n")}`);
    return { status: "applied", version: done.version, changed: done.changed };
  },
};

const restoreSchema = z.object({ version: z.number().int().min(1), expected_version: versionField }).strict();

export const restoreLayoutTool: ToolSpec = {
  name: "admin_layout_restore",
  description: "Administrators only; changes are the Engine owner's. Brings an earlier version back as a new version. Preview it first with admin_layout_preview (restore_version) and send the version it returned.",
  shape: restoreSchema.shape,
  run: async (params, ctx) => {
    const input = restoreSchema.parse(params);
    const done = await service(ctx.sub).restore(input.version, input.expected_version);
    if (!done.ok) throw new McpAppError("invalid_argument", `Nothing was saved.\n${done.problems.join("\n")}`);
    return { status: "applied", version: done.version, changed: done.changed };
  },
};

export const layoutTools: readonly ToolSpec[] = [getLayoutTool, previewLayoutTool, applyLayoutTool, restoreLayoutTool];

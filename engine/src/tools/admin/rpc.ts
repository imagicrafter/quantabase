import { db } from "../../db.js";
import { McpAppError } from "../../mcp/errors.js";
import { logger } from "../../log/logger.js";
import { mapDbError } from "../db-error.js";

const ADMINS_ONLY = "Administrators only";
const FAILED = "The admin request failed";

export const NEXT_STEP =
  "NOTHING HAS CHANGED YET. Show the preview text to the person exactly as written and ask whether to go ahead. Only after they answer with an explicit yes, call this tool again with the SAME arguments plus this confirm_code. If they say anything else, stop. The code works once, for this exact change, for 10 minutes. Never invent, guess, alter or reuse a code.";

export type RpcArgs = Readonly<Record<string, string | boolean | null>>;

export type PreviewResult = {
  readonly status: "confirmation_required";
  readonly preview: string;
  readonly confirm_code: string;
  readonly expires_at: string;
  readonly next_step: string;
};

export type AppliedResult = {
  readonly status: "applied";
  readonly summary: string;
};

export type TwoStepResult = PreviewResult | AppliedResult;

export type TwoStepSpec = {
  /** Database function prefix, e.g. `admin_grant` -> `_preview` / `_apply`. */
  readonly fn: string;
  /** Arguments shared by both steps (without `p_email` and `p_code`). */
  readonly args: RpcArgs;
  readonly confirmCode?: string;
};

function asRecord(data: unknown): Record<string, unknown> {
  if (data !== null && typeof data === "object" && !Array.isArray(data)) {
    return data as Record<string, unknown>;
  }
  throw new McpAppError("internal_error", FAILED);
}

/** How the two steps reach the database: one function name, its arguments. */
type Call = (fn: string, args: RpcArgs) => Promise<unknown>;

/** Who is calling, in the one shape the newer admin functions take (0095). */
export type Caller = {
  readonly kind: "mcp" | "app" | "cli";
  readonly principal: string;
};

async function rpcOrThrow(fn: string, args: Record<string, unknown>): Promise<unknown> {
  const { data, error } = await db().rpc(fn, args);
  if (error) {
    logger.warn({ fn, code: error.code }, "admin RPC failed");
    throw mapDbError(error, ADMINS_ONLY, FAILED);
  }
  return data;
}

/**
 * Call one admin function as the verified caller. The database re-checks
 * that `email` is an active administrator on every call; nothing here does.
 */
export async function callAdmin(
  fn: string,
  email: string,
  args: RpcArgs = {},
): Promise<unknown> {
  return rpcOrThrow(fn, { p_email: email, ...args });
}

/**
 * Call one admin function that takes the caller shape. The database resolves
 * `caller` to an active administrator on every call (_caller_admin).
 */
export async function callAsCaller(
  fn: string,
  caller: Caller,
  args: RpcArgs = {},
): Promise<unknown> {
  return rpcOrThrow(fn, { p_caller: caller, ...args });
}

async function preview(spec: TwoStepSpec, call: Call): Promise<PreviewResult> {
  const row = asRecord(await call(`${spec.fn}_preview`, spec.args));
  const text = row["preview"];
  const code = row["confirm_code"];
  if (typeof text !== "string" || typeof code !== "string" || !code) {
    throw new McpAppError("internal_error", FAILED);
  }
  return {
    status: "confirmation_required",
    preview: text,
    confirm_code: code,
    expires_at: String(row["expires_at"] ?? ""),
    next_step: NEXT_STEP,
  };
}

/** Apply, and return the whole answer (some functions add fields to it). */
async function applyRow(
  spec: TwoStepSpec,
  call: Call,
  code: string,
): Promise<Record<string, unknown>> {
  const row = asRecord(await call(`${spec.fn}_apply`, { ...spec.args, p_code: code }));
  if (row["applied"] !== true) {
    throw new McpAppError("internal_error", FAILED);
  }
  return row;
}

function applied(row: Record<string, unknown>): AppliedResult {
  return { status: "applied", summary: String(row["summary"] ?? "") };
}

/** Without a code: preview. With one: apply. Never both in one call. */
export async function runTwoStep(
  spec: TwoStepSpec,
  email: string,
): Promise<TwoStepResult> {
  const call: Call = (fn, args) => callAdmin(fn, email, args);
  return spec.confirmCode === undefined
    ? preview(spec, call)
    : applied(await applyRow(spec, call, spec.confirmCode));
}

/**
 * The same two steps for a function that takes the caller shape. `onApplied`
 * sees the whole apply answer and may add to the result (a re-fetch starts
 * the Fireflies fetch there); it never runs for a preview.
 */
export async function runCallerTwoStep(
  spec: TwoStepSpec,
  caller: Caller,
  onApplied: (row: Record<string, unknown>) => Record<string, unknown> = () => ({}),
): Promise<TwoStepResult | (AppliedResult & Record<string, unknown>)> {
  const call: Call = (fn, args) => callAsCaller(fn, caller, args);
  if (spec.confirmCode === undefined) return preview(spec, call);
  const row = await applyRow(spec, call, spec.confirmCode);
  return { ...applied(row), ...onApplied(row) };
}

import { esc, when } from "./html.js";
import type { Row } from "./store.js";

/**
 * When the curator is on but its last run stopped on an error (the run's
 * stats.error, or a 'failed' run), or no model key is saved at all. Runs
 * that stopped on a missing key were once stored as 'ok', so the error text
 * decides, not only the status. Read on Pipeline, Timer and Health.
 *
 * The input is a small view: curator_on, last_run (with its stats) and
 * has_model_key (true, false, or absent when the screen does not know).
 */

export type RunStop = { readonly keyMissing: boolean; readonly error: string };

const MODEL_HREF = "/setup/model";
const TIMER_HREF = "/setup/timer";
const REASON_MAX = 80;
const KEY_ERROR = /no model key|kbe_model_key/i;
const FAILED = "the run failed";

const object = (v: unknown): Row => (v && typeof v === "object" && !Array.isArray(v) ? (v as Row) : {});

/** The error a run recorded, or null when it ran. */
export function runError(run: Row): string | null {
  const error = object(run["stats"])["error"];
  if (typeof error === "string" && error.trim() !== "") return error.trim();
  return run["status"] === "failed" ? FAILED : null;
}

/** Why the curator is stopped, or null when it is off (the off banner says so) or fine. */
export function runStop(view: Row): RunStop | null {
  if (view["curator_on"] !== true) return null;
  const error = runError(object(view["last_run"]));
  if (view["has_model_key"] === false) return { keyMissing: true, error: error ?? "no model key is saved" };
  if (error === null) return null;
  return { keyMissing: KEY_ERROR.test(error), error };
}

/** A few words for a card: "no model key", or the error's first line. */
export function shortReason(stop: RunStop): string {
  if (stop.keyMissing) return "no model key";
  const line = (stop.error.split("\n")[0] ?? "").trim();
  return line.length > REASON_MAX ? `${line.slice(0, REASON_MAX)}…` : line;
}

/** "2026-11-28 20:49 UTC (ok)", or "(stopped: no model key)" for a run that stopped. Plain text. */
export function lastRunText(run: Row): string {
  if (!run["started_at"]) return "never";
  const error = runError(run);
  const state = error === null ? String(run["status"] ?? "") : `stopped: ${shortReason({ keyMissing: KEY_ERROR.test(error), error })}`;
  return `${when(run["started_at"])} (${state})`;
}

/** The red banner at the top of a screen, or "". */
export function runStopBanner(view: Row): string {
  const stop = runStop(view);
  if (!stop) return "";
  const body = stop.keyMissing
    ? `<strong>The curator cannot run: no model key is saved.</strong> Add your DigitalOcean model access key on the <a href="${MODEL_HREF}">Model</a> screen.`
    : `<strong>The curator's last run stopped:</strong> ${esc(stop.error)}. Open <a href="${TIMER_HREF}">Timer</a> and press “Test the timer now” after you fix it.`;
  return `<div class="card errors curator-off run-stopped" role="alert"><p>${body}</p></div>`;
}

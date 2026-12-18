import { day, esc } from "./html.js";
import { AppDeniedError, type AppStore, type Row } from "./store.js";

/**
 * A light for the nightly page backup (backup/run.ts), from the state the
 * Backup screen already reads (app_backup_get, 0056). The backup belongs to
 * the Engine OWNER: the database refuses everyone else, so only the owner
 * ever sees these lines. Pure functions; the one store call is `readBackupLight`.
 */

export type Light = "ok" | "warn" | "bad" | "off";
export type BackupLight = { readonly light: Light; readonly text: string };

/** A good run older than this is a warning. */
export const STALE_AFTER_MS = 48 * 60 * 60 * 1000;

const BACKUP_HREF = "/setup/backup";
const isOn = (b: Row): boolean => b["enabled"] === true && b["has_token"] === true && typeof b["repo"] === "string" && b["repo"] !== "";
const ms = (v: unknown): number => (typeof v === "string" ? new Date(v).getTime() : Number.NaN);

export function backupLight(b: Row, nowMs: number, timeZone?: string): BackupLight {
  if (!isOn(b)) return { light: "off", text: "Page backup is off." };
  const status = b["last_status"];
  const finished = b["last_finished_at"] ?? b["last_started_at"];
  if (status === "failed") return { light: "bad", text: `The last page backup failed on ${day(finished, timeZone) || "an unknown day"}.` };
  const goodAt = status === "done" || status === "unchanged" ? ms(b["last_finished_at"]) : Number.NaN;
  if (Number.isNaN(goodAt)) {
    // Switched on but no good run yet (never run, or still running the first time).
    return { light: "warn", text: "No page backup yet." };
  }
  const when = day(b["last_finished_at"], timeZone);
  return nowMs - goodAt > STALE_AFTER_MS
    ? { light: "warn", text: `No page backup since ${when}.` }
    : { light: "ok", text: `Pages backed up on ${when}.` };
}

/** What a screen shows: nothing (not the owner, or not readable on Home), the light, or "could not be read". */
export type BackupRead =
  | { readonly kind: "none" }
  | { readonly kind: "light"; readonly light: BackupLight }
  | { readonly kind: "unreadable" };

/** One read of the backup state. A refusal (not the owner) is "nothing to show"; any other failure is "unreadable". */
export async function readBackupLight(store: Pick<AppStore, "backup">, email: string, nowMs: number, timeZone?: string): Promise<BackupRead> {
  try {
    return { kind: "light", light: backupLight(await store.backup(email), nowMs, timeZone) };
  } catch (err) {
    return err instanceof AppDeniedError ? { kind: "none" } : { kind: "unreadable" };
  }
}

const link = `<a href="${BACKUP_HREF}">Open Backups</a>`;

/** The line inside the Home "Needs you" card; nothing when all is well. */
export function homeBackupLine(r: BackupRead): string {
  if (r.kind !== "light" || r.light.light === "ok") return "";
  return `<li><a href="${BACKUP_HREF}">${esc(r.light.text)}</a></li>`;
}

/** The line above the update steps: always shown to the owner; a reminder when not ok. */
export function updatesBackupLine(r: BackupRead): string {
  if (r.kind === "none") return "";
  if (r.kind === "unreadable") return '<div class="card"><p>Backup state could not be read.</p></div>';
  const { light, text } = r.light;
  const remind = light === "ok" ? "" : ` Run a backup before you update. ${link}.`;
  return `<div class="card${light === "ok" ? "" : " warnings"}"><p><span class="light ${light}" role="img" aria-label="${light}"></span> ${esc(text)}${remind}</p></div>`;
}

/** The row for the Health list: [name, ok, text]; null when nothing is shown. */
export function healthBackupRow(r: BackupRead): [string, boolean, string] | null {
  if (r.kind === "none") return null;
  if (r.kind === "unreadable") return ["Page backup", false, "Backup state could not be read."];
  return ["Page backup", r.light.light === "ok", `${esc(r.light.text)}${r.light.light === "ok" ? "" : ` · <a href="${BACKUP_HREF}">Backups</a>`}`];
}

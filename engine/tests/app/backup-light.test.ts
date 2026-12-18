import { describe, it, expect } from "vitest";
import { Hono } from "hono";
import { backupLight, healthBackupRow, homeBackupLine, readBackupLight, STALE_AFTER_MS, updatesBackupLine } from "../../src/app/backup-light.js";
import { makeOwnerRoutes } from "../../src/app/owner-routes.js";
import { makeSettingsRoutes } from "../../src/app/settings-routes.js";
import { makeUpdatesRoutes } from "../../src/app/updates-routes.js";
import { AppStoreError, type Row } from "../../src/app/store.js";
import { ASSERT, client, createScreens } from "./fakes.js";

// Synthetic data only. The fake clock (fakes.ts now) is 2027-01-15 (ms 1_800_000_000_000).
const NOW = Date.parse("2027-01-15T12:00:00Z");
const ON: Row = { repo: "acme/backup", branch: "main", enabled: true, has_token: true };
const done = (finished: string, status = "done"): Row => ({ ...ON, last_status: status, last_finished_at: finished });

describe("backupLight", () => {
  it("off: not set up, no token, no repository, or switched off", () => {
    for (const b of [{}, { ...ON, enabled: false }, { ...ON, has_token: false }, { ...ON, repo: null }]) {
      expect(backupLight(b, NOW)).toEqual({ light: "off", text: "Page backup is off." });
    }
  });

  it("bad: the last run failed, with its day", () => {
    expect(backupLight({ ...ON, last_status: "failed", last_finished_at: "2027-01-13T03:00:00Z" }, NOW))
      .toEqual({ light: "bad", text: "The last page backup failed on 13 Jan 2027." });
  });

  it("ok: a good run (done or unchanged) within 48 hours", () => {
    expect(backupLight(done("2027-01-14T03:00:00Z"), NOW)).toEqual({ light: "ok", text: "Pages backed up on 14 Jan 2027." });
    expect(backupLight(done("2027-01-14T03:00:00Z", "unchanged"), NOW).light).toBe("ok");
  });

  it("the 48-hour edge: exactly 48 hours is still ok, one second more is a warning", () => {
    const edge = new Date(NOW - STALE_AFTER_MS).toISOString();
    expect(backupLight(done(edge), NOW).light).toBe("ok");
    const over = new Date(NOW - STALE_AFTER_MS - 1000).toISOString();
    expect(backupLight(done(over), NOW)).toEqual({ light: "warn", text: `No page backup since ${over.slice(8, 10).replace(/^0/, "")} Jan 2027.` });
  });

  it("warn: switched on but never run, or only running so far", () => {
    expect(backupLight(ON, NOW)).toEqual({ light: "warn", text: "No page backup yet." });
    expect(backupLight({ ...ON, last_status: "running", last_started_at: "2027-01-15T11:00:00Z" }, NOW).light).toBe("warn");
  });

  it("a running backup after a good one keeps the good one's age", () => {
    expect(backupLight({ ...done("2027-01-14T03:00:00Z"), last_status: "running" }, NOW).light).toBe("warn");
  });

  it("uses the Engine's time zone for the day", () => {
    expect(backupLight(done("2027-01-15T02:00:00Z"), NOW, "America/Chicago").text).toBe("Pages backed up on 14 Jan 2027.");
  });
});

describe("the lines", () => {
  const read = (b: Row) => ({ kind: "light" as const, light: backupLight(b, NOW) });
  it("Home: a line only when not ok, linking to Backups", () => {
    expect(homeBackupLine(read(done("2027-01-14T03:00:00Z")))).toBe("");
    expect(homeBackupLine(read({}))).toBe('<li><a href="/setup/backup">Page backup is off.</a></li>');
    expect(homeBackupLine({ kind: "unreadable" })).toBe("");
    expect(homeBackupLine({ kind: "none" })).toBe("");
  });
  it("Updates: always a line; a reminder when not ok", () => {
    expect(updatesBackupLine(read(done("2027-01-14T03:00:00Z")))).toContain("Pages backed up on 14 Jan 2027.");
    expect(updatesBackupLine(read(done("2027-01-14T03:00:00Z")))).not.toContain("Run a backup before you update.");
    expect(updatesBackupLine(read({}))).toContain('Run a backup before you update. <a href="/setup/backup">Open Backups</a>.');
    expect(updatesBackupLine({ kind: "unreadable" })).toContain("Backup state could not be read.");
    expect(updatesBackupLine({ kind: "none" })).toBe("");
  });
  it("Health: one row, none for a non-owner", () => {
    expect(healthBackupRow(read(done("2027-01-14T03:00:00Z")))).toEqual(["Page backup", true, "Pages backed up on 14 Jan 2027."]);
    expect(healthBackupRow({ kind: "none" })).toBeNull();
    expect(healthBackupRow({ kind: "unreadable" })?.[2]).toBe("Backup state could not be read.");
  });
});

function world(backup: (e: string) => Promise<Row>, owner = true) {
  const screens = createScreens();
  const deps = screens.deps as { store: Record<string, unknown> };
  deps.store = { ...screens.fake.store, backup };
  if (!owner) deps.store["whoami"] = async () => ({ role: "administrator", pending_reviews: 0, flagged: 0, pages: 0 });
  const app = new Hono();
  app.route("/app", makeOwnerRoutes(() => screens.deps));
  app.route("/setup", makeSettingsRoutes(() => screens.deps));
  app.route("/setup", makeUpdatesRoutes(() => screens.deps));
  return { ...screens, http: client(app) };
}
const MENTION = /page backup|backup state|run a backup|backed up/i;
const html = async (w: ReturnType<typeof world>, path: string, who: string = ASSERT.owner) => (await w.http.get(path, who)).text();

describe("where the owner sees it", () => {
  const failing = async (): Promise<Row> => ({ ...ON, last_status: "failed", last_finished_at: "2027-01-12T03:00:00Z" });

  it("Home, Updates and Health show the line to the owner", async () => {
    const w = world(failing);
    expect(await html(w, "/app")).toContain('<a href="/setup/backup">The last page backup failed on 12 Jan 2027.</a>');
    const up = await html(w, "/setup/updates");
    expect(up).toContain("The last page backup failed on 12 Jan 2027.");
    expect(up).toContain("Run a backup before you update.");
    expect(up.indexOf("Run a backup")).toBeLessThan(up.indexOf("How to update"));
    expect(await html(w, "/setup/health")).toMatch(/<td>Needs work<\/td><td>Page backup<\/td><td>The last page backup failed/);
  });

  it("an administrator who is not the owner sees no backup line, and Home never reads the backup", async () => {
    const calls: string[] = [];
    const w = world(async (e) => { calls.push(e); throw new (await import("../../src/app/store.js")).AppDeniedError("not allowed"); }, false);
    const home = await html(w, "/app");
    expect(home).not.toMatch(MENTION);
    expect(calls).toEqual([]);
    expect(await html(w, "/setup/updates")).not.toMatch(MENTION);
    expect(await html(w, "/setup/health")).not.toContain("Page backup");
  });

  it("a reader sees no line and causes no read", async () => {
    const calls: string[] = [];
    const w = world(async (e) => { calls.push(e); return ON; });
    expect(await html(w, "/app", ASSERT.reader)).not.toMatch(MENTION);
    expect(calls).toEqual([]);
  });

  it("a failed read: nothing on Home, a plain sentence on the two setup screens, no page fails", async () => {
    const w = world(async () => { throw new AppStoreError("database error"); });
    const home = await w.http.get("/app", ASSERT.owner);
    expect(home.status).toBe(200);
    expect(await home.text()).not.toMatch(MENTION);
    const up = await w.http.get("/setup/updates", ASSERT.owner);
    expect(up.status).toBe(200);
    expect(await up.text()).toContain("Backup state could not be read.");
    const health = await w.http.get("/setup/health", ASSERT.owner);
    expect(health.status).toBe(200);
    expect(await health.text()).toContain("Backup state could not be read.");
  });

  it("readBackupLight: a refusal is nothing to show, any other failure is unreadable", async () => {
    const { AppDeniedError } = await import("../../src/app/store.js");
    expect((await readBackupLight({ backup: async () => { throw new AppDeniedError("x"); } }, "a@example.com", NOW)).kind).toBe("none");
    expect((await readBackupLight({ backup: async () => { throw new Error("x"); } }, "a@example.com", NOW)).kind).toBe("unreadable");
  });
});

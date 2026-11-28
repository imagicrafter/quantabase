import { createHash } from "node:crypto";
import { describe, it, expect, beforeAll, afterAll } from "vitest";
import { parseDbUrl, pgSql, runAutoUpdate, type AutoUpdateDeps, type PgClientLike } from "../../src/app/db-auto-update.js";
import { findRepoDir, migrationsStep, repoSqlFiles, type SqlFiles } from "../../src/app/db-setup.js";
import { connectPg } from "../../src/app/pg-connect.js";

/**
 * The pre-deploy job against a real, throwaway Postgres with the Supabase
 * roles. Skipped unless KB_TEST_DATABASE_URL is set; supabase/tests/auto_update_local.sh
 * starts the container, sets it and runs this file.
 */

const DB_URL = process.env["KB_TEST_DATABASE_URL"];
const run = DB_URL ? describe : describe.skip;

const dir = findRepoDir(new URL("../../../", import.meta.url));
const all = dir ? repoSqlFiles(dir) : null;
const sha = (s: string) => createHash("sha256").update(Buffer.from(s, "utf8")).digest("hex");

const filesOf = (list: ReturnType<SqlFiles["migrations"]>): SqlFiles => ({ migrations: () => list, embedSource: () => "" });

async function session(): Promise<PgClientLike> {
  const p = parseDbUrl(DB_URL as string);
  if (!p.ok) throw new Error(p.reason);
  return connectPg(p.target);
}

function deps(files: SqlFiles, over: Partial<AutoUpdateDeps> = {}): AutoUpdateDeps & { lines: string[] } {
  const lines: string[] = [];
  return {
    dbUrl: DB_URL,
    kbSchema: "workspace",
    files,
    connect: connectPg,
    log: { info: (m) => lines.push(m), error: (m) => lines.push(`ERROR ${m}`) },
    lockWaitMs: 0,
    lines,
    ...over,
  };
}

run("the pre-deploy job on a real Postgres", () => {
  let admin: PgClientLike;
  const list = all?.migrations() ?? [];
  const HOLD_BACK = 3;

  beforeAll(async () => {
    expect(list.length).toBeGreaterThan(HOLD_BACK);
    admin = await session();
  });
  afterAll(async () => {
    await admin?.end();
  });

  it("leaves a database that was never set up alone", async () => {
    const r = await runAutoUpdate(deps(filesOf(list)));
    expect(r.outcome).toBe("not_set_up");
    const t = await pgSql(admin).sql("select to_regclass('workspace.kbe_migrations') is not null as ok");
    expect((t as Array<Record<string, unknown>>)[0]?.["ok"]).toBe(false);
  });

  it("applies the files an older app left pending, exactly as the screen would record them", async () => {
    // An Engine set up by an older app: everything but the newest files.
    const first = await migrationsStep({ mgmt: pgSql(admin), files: filesOf(list.slice(0, -HOLD_BACK)) });
    expect(first.status).toBe("done");
    const r = await runAutoUpdate(deps(filesOf(list)));
    expect(r).toMatchObject({ code: 0, outcome: "applied", applied: list.slice(-HOLD_BACK).map((f) => f.name) });
    const rows = (await pgSql(admin).sql("select filename, checksum, kb_schema from workspace.kbe_migrations order by 1")) as Array<Record<string, unknown>>;
    expect(rows.map((x) => x["filename"])).toEqual(list.map((f) => f.name));
    for (const f of list) {
      const row = rows.find((x) => x["filename"] === f.name);
      expect([sha(f.sql), ...(f.earlier ?? [])]).toContain(row?.["checksum"]);
      expect(row?.["kb_schema"]).toBe("workspace");
    }
  });

  it("the service's own list function sees them (engine_migrations_applied)", async () => {
    const rows = (await pgSql(admin).sql("select workspace.engine_migrations_applied() as names")) as Array<Record<string, unknown>>;
    expect(rows[0]?.["names"]).toEqual(list.map((f) => f.name));
  });

  it("is up to date on the next run and changes nothing", async () => {
    expect(await runAutoUpdate(deps(filesOf(list)))).toMatchObject({ code: 0, outcome: "up_to_date" });
  });

  it("does not run while another update holds the lock", async () => {
    const other = await session();
    try {
      await other.query("select pg_advisory_lock(27490, 1)");
      const d = deps(filesOf(list));
      const r = await runAutoUpdate(d);
      expect(r).toMatchObject({ code: 1, outcome: "failed" });
      expect(d.lines.join("\n")).toMatch(/another database update is running/);
    } finally {
      await other.end();
    }
  });

  it("stops at a failing file, keeps nothing from it, records nothing for it, and names it", async () => {
    const good = { name: "9998_synthetic_ok.sql", sql: "create table workspace.zz_auto_ok (id int);" };
    const bad = { name: "9999_synthetic_broken.sql", sql: "create table workspace.zz_auto_bad (id int);\nselect 1/0;" };
    const d = deps(filesOf([...list, good, bad]));
    const r = await runAutoUpdate(d);
    expect(r).toMatchObject({ code: 1, outcome: "failed", applied: [good.name], failedFile: bad.name });
    expect(d.lines.join("\n")).toContain("9999_synthetic_broken.sql");
    const q = (await pgSql(admin).sql(
      "select to_regclass('workspace.zz_auto_ok') is not null as ok, to_regclass('workspace.zz_auto_bad') is not null as bad, " +
        "exists (select 1 from workspace.kbe_migrations where filename = '9999_synthetic_broken.sql') as recorded",
    )) as Array<Record<string, unknown>>;
    expect(q[0]).toEqual({ ok: true, bad: false, recorded: false });
    const parsed = parseDbUrl(DB_URL as string);
    expect(parsed.ok).toBe(true);
    if (parsed.ok) expect(d.lines.join("\n")).not.toContain(parsed.target.password);
  });
});

import { createHash } from "node:crypto";
import { describe, it, expect } from "vitest";
import {
  AUTO_UPDATE_OFF,
  AUTO_UPDATE_PLACEHOLDER,
  parseDbUrl,
  pgSql,
  runAutoUpdate,
  type AutoUpdateDeps,
  type ConnectTarget,
  type PgClientLike,
} from "../../src/app/db-auto-update.js";
import type { SqlFiles } from "../../src/app/db-setup.js";

// Synthetic values only. The password is long enough to be spotted if it
// leaks, and built from pieces so secret scanners do not flag this file.
const PASSWORD = ["not", "a", "real", "one", "kb", "test"].join("-");
const URL_OK = `postgresql://postgres.abcdefghijklmnopqrst:${PASSWORD}@aws-0-us-east-1.pooler.supabase.com:5432/postgres`;

const sha = (s: string) => createHash("sha256").update(Buffer.from(s, "utf8")).digest("hex");

type File = { name: string; sql: string; earlier?: readonly string[] };

const FILES = (list: readonly File[]): SqlFiles => ({ migrations: () => list, embedSource: () => "" });

const SHIPPED: File[] = [
  { name: "0000_prelude.sql", sql: "select 0;" },
  { name: "0001_tables.sql", sql: "select 1;" },
  { name: "0002_more.sql", sql: "select 2;" },
];

/** A tiny database: the tracking table, the advisory lock, and what was run. */
function fakeDb(opts: { tracked?: Record<string, string> | null; lockFree?: boolean[]; failOn?: string } = {}) {
  let tracking: Map<string, string> | null = opts.tracked === null ? null : new Map(Object.entries(opts.tracked ?? {}));
  const lockAnswers = [...(opts.lockFree ?? [true])];
  const ran: string[] = [];
  let ended = false;
  let unlocked = false;
  let notified = false;
  const client: PgClientLike = {
    query: async (text: string) => {
      ran.push(text);
      if (/pg_try_advisory_lock/.test(text)) return { rows: [{ ok: lockAnswers.length > 1 ? lockAnswers.shift() : lockAnswers[0] }] };
      if (/pg_advisory_unlock/.test(text)) {
        unlocked = true;
        return { rows: [{ ok: true }] };
      }
      if (/to_regclass/.test(text)) return { rows: [{ ok: tracking !== null }] };
      if (/create table if not exists workspace\.kbe_migrations/.test(text)) {
        tracking = tracking ?? new Map();
        return [{ rows: [] }, { rows: [] }];
      }
      if (/^select filename(, checksum)? from workspace\.kbe_migrations/.test(text)) {
        return { rows: [...(tracking ?? new Map()).entries()].map(([filename, checksum]) => ({ filename, checksum })) };
      }
      if (/notify pgrst/.test(text)) {
        notified = true;
        return { rows: [] };
      }
      const m = /insert into workspace\.kbe_migrations \(filename, checksum, kb_schema\) values \('([^']+)', '([0-9a-f]+)'/.exec(text);
      if (m) {
        if (opts.failOn && m[1] === opts.failOn) throw new Error(`relation "x" already exists (password ${PASSWORD})`);
        tracking?.set(m[1] as string, m[2] as string);
        return [{ rows: [] }, { rows: [] }];
      }
      return { rows: [] };
    },
    end: async () => {
      ended = true;
    },
  };
  return {
    client,
    ran,
    tracked: () => (tracking ? Object.fromEntries(tracking) : null),
    ended: () => ended,
    unlocked: () => unlocked,
    notified: () => notified,
  };
}

function deps(db: ReturnType<typeof fakeDb> | null, over: Partial<AutoUpdateDeps> = {}) {
  const lines: Array<{ level: string; msg: string; extra?: object }> = [];
  const targets: ConnectTarget[] = [];
  const d: AutoUpdateDeps = {
    dbUrl: URL_OK,
    kbSchema: "workspace",
    files: FILES(SHIPPED),
    connect: async (t) => {
      targets.push(t);
      if (!db) throw new Error(`connect ECONNREFUSED ${URL_OK}`);
      return db.client;
    },
    log: {
      info: (msg, extra) => lines.push({ level: "info", msg, extra }),
      error: (msg, extra) => lines.push({ level: "error", msg, extra }),
    },
    sleep: async () => undefined,
    lockWaitMs: 15_000,
    lockPollMs: 5_000,
    ...over,
  };
  return { d, lines, targets, text: () => JSON.stringify(lines) };
}

const allTracked = Object.fromEntries(SHIPPED.map((f) => [f.name, sha(f.sql)]));

describe("parseDbUrl", () => {
  it("reads the session pooler string into parts, TLS on", () => {
    const p = parseDbUrl(URL_OK);
    expect(p.ok).toBe(true);
    if (!p.ok) return;
    expect(p.target).toMatchObject({
      host: "aws-0-us-east-1.pooler.supabase.com",
      port: 5432,
      user: "postgres.abcdefghijklmnopqrst",
      password: PASSWORD,
      database: "postgres",
      ssl: { rejectUnauthorized: false },
    });
  });

  it("decodes a percent-encoded password and honours sslmode=disable (a local test database)", () => {
    const p = parseDbUrl("postgres://postgres:p%40ss%2Fw0rd@127.0.0.1:55432/postgres?sslmode=disable");
    expect(p.ok && p.target.password).toBe("p@ss/w0rd");
    expect(p.ok && p.target.ssl).toBe(false);
    expect(p.ok && p.target.port).toBe(55432);
  });

  it("refuses the transaction pooler (port 6543): the advisory lock needs one session", () => {
    const p = parseDbUrl(URL_OK.replace(":5432/", ":6543/"));
    expect(p.ok).toBe(false);
    expect(!p.ok && p.reason).toMatch(/6543.*session pooler.*5432/s);
  });

  it.each(["https://example.com", "not a url", "postgresql://@host/db", "postgresql://u:p@/db"])("refuses %j without echoing it", (v) => {
    const p = parseDbUrl(v);
    expect(p.ok).toBe(false);
    expect(!p.ok && p.reason).not.toContain(v);
  });
});

describe("runAutoUpdate", () => {
  it("is off, and succeeds, when SUPABASE_DB_URL is unset or blank", async () => {
    for (const dbUrl of [undefined, "", "   "]) {
      const w = deps(null, { dbUrl });
      const r = await runAutoUpdate(w.d);
      expect(r).toMatchObject({ code: 0, outcome: "off" });
      expect(w.targets).toEqual([]);
      expect(w.lines[0]?.msg).toBe(AUTO_UPDATE_OFF);
    }
    expect(AUTO_UPDATE_OFF).toBe("auto-update off: SUPABASE_DB_URL not set; apply updates on the Database screen");
  });

  it("treats the snippet's placeholder as not set yet: off, with a line saying what to paste", async () => {
    expect(AUTO_UPDATE_PLACEHOLDER).toBe("PASTE_YOUR_SESSION_POOLER_URI_HERE");
    const w = deps(null, { dbUrl: ` ${AUTO_UPDATE_PLACEHOLDER} ` });
    const r = await runAutoUpdate(w.d);
    expect(r).toMatchObject({ code: 0, outcome: "off" });
    expect(w.targets).toEqual([]);
    expect(w.lines[0]?.msg).toMatch(/^auto-update off: SUPABASE_DB_URL still holds the placeholder/);
  });

  it("applies only the pending files, in order, records them, and reloads the Data API", async () => {
    const db = fakeDb({ tracked: { "0000_prelude.sql": sha("select 0;") } });
    const w = deps(db);
    const r = await runAutoUpdate(w.d);
    expect(r).toMatchObject({ code: 0, outcome: "applied", applied: ["0001_tables.sql", "0002_more.sql"] });
    expect(db.tracked()).toEqual(allTracked);
    expect(db.ran.some((q) => q.startsWith("select 0;"))).toBe(false);
    const order = db.ran.filter((q) => /^select [12];/.test(q)).map((q) => q.slice(0, 9));
    expect(order).toEqual(["select 1;", "select 2;"]);
    expect(db.notified()).toBe(true);
    expect(db.unlocked()).toBe(true);
    expect(db.ended()).toBe(true);
    expect(w.text()).toContain("0001_tables.sql");
  });

  it("takes the advisory lock before reading or changing anything", async () => {
    const db = fakeDb({ tracked: {} });
    await runAutoUpdate(deps(db).d);
    const lockAt = db.ran.findIndex((q) => /pg_try_advisory_lock/.test(q));
    const firstRead = db.ran.findIndex((q) => /to_regclass|kbe_migrations/.test(q));
    expect(lockAt).toBeGreaterThanOrEqual(0);
    expect(lockAt).toBeLessThan(firstRead);
  });

  it("sets statement and lock timeouts on its session", async () => {
    const db = fakeDb({ tracked: allTracked });
    await runAutoUpdate(deps(db).d);
    expect(db.ran.some((q) => /statement_timeout/.test(q))).toBe(true);
    expect(db.ran.some((q) => /lock_timeout/.test(q))).toBe(true);
  });

  it("waits for another run's lock, then gives up with a clear failure", async () => {
    const db = fakeDb({ tracked: allTracked, lockFree: [false] });
    const w = deps(db);
    const r = await runAutoUpdate(w.d);
    expect(r).toMatchObject({ code: 1, outcome: "failed" });
    expect(w.text()).toMatch(/another database update is running/i);
    expect(db.ran.filter((q) => /pg_try_advisory_lock/.test(q)).length).toBe(4); // 0, 5, 10, 15 s
    expect(db.ended()).toBe(true);
  });

  it("goes on once the other run lets go", async () => {
    const db = fakeDb({ tracked: { "0000_prelude.sql": sha("select 0;") }, lockFree: [false, false, true] });
    const r = await runAutoUpdate(deps(db).d);
    expect(r.outcome).toBe("applied");
  });

  it("says up to date and changes nothing when nothing is pending", async () => {
    const db = fakeDb({ tracked: allTracked });
    const w = deps(db);
    const r = await runAutoUpdate(w.d);
    expect(r).toMatchObject({ code: 0, outcome: "up_to_date", applied: [] });
    expect(db.ran.some((q) => /^select [0-2];/.test(q))).toBe(false);
    expect(db.notified()).toBe(false);
  });

  it("leaves an Engine that was never set up alone: the first-run Database screen does that", async () => {
    const db = fakeDb({ tracked: null });
    const w = deps(db);
    const r = await runAutoUpdate(w.d);
    expect(r).toMatchObject({ code: 0, outcome: "not_set_up" });
    expect(db.tracked()).toBeNull();
    expect(w.text()).toMatch(/not set up yet/i);
  });

  it("stops at the first failure, names the file, keeps what applied before it, and exits non-zero", async () => {
    const db = fakeDb({ tracked: { "0000_prelude.sql": sha("select 0;") }, failOn: "0002_more.sql" });
    const w = deps(db);
    const r = await runAutoUpdate(w.d);
    expect(r).toMatchObject({ code: 1, outcome: "failed", applied: ["0001_tables.sql"], failedFile: "0002_more.sql" });
    expect(db.tracked()).toEqual({ "0000_prelude.sql": sha("select 0;"), "0001_tables.sql": sha("select 1;") });
    const err = w.lines.find((l) => l.level === "error");
    expect(err?.msg).toContain("0002_more.sql");
    expect(db.notified()).toBe(true); // what did apply is made visible
    expect(db.unlocked()).toBe(true);
  });

  it("honours reworded.json: a file applied under its earlier checksum is not pending", async () => {
    const reworded = [{ ...SHIPPED[0]!, sql: "-- reworded\nselect 0;", earlier: [sha("select 0;")] }, SHIPPED[1]!, SHIPPED[2]!];
    const db = fakeDb({ tracked: { "0000_prelude.sql": sha("select 0;"), "0001_tables.sql": sha("select 1;"), "0002_more.sql": sha("select 2;") } });
    const r = await runAutoUpdate(deps(db, { files: FILES(reworded) }).d);
    expect(r).toMatchObject({ code: 0, outcome: "up_to_date" });
  });

  it("refuses a file applied with other contents, as the Database screen does", async () => {
    const db = fakeDb({ tracked: { "0000_prelude.sql": "0".repeat(64) } });
    const w = deps(db);
    const r = await runAutoUpdate(w.d);
    expect(r).toMatchObject({ code: 1, outcome: "failed" });
    expect(w.text()).toContain("0000_prelude.sql was applied with different contents");
  });

  it("never logs the connection string or the password, even from a driver error", async () => {
    const failing = deps(null);
    const r1 = await runAutoUpdate(failing.d);
    expect(r1).toMatchObject({ code: 1, outcome: "failed" });
    const db = fakeDb({ tracked: { "0000_prelude.sql": sha("select 0;") }, failOn: "0001_tables.sql" });
    const w = deps(db);
    await runAutoUpdate(w.d);
    for (const text of [failing.text(), w.text()]) {
      expect(text).not.toContain(PASSWORD);
      expect(text).not.toContain(URL_OK);
    }
  });

  it("refuses a non-default KB_SCHEMA and an image without SQL files", async () => {
    const a = deps(fakeDb(), { kbSchema: "kb_acme" });
    expect(await runAutoUpdate(a.d)).toMatchObject({ code: 1, outcome: "failed" });
    expect(a.text()).toContain("qbe db migrate");
    const b = deps(fakeDb(), { files: null });
    expect(await runAutoUpdate(b.d)).toMatchObject({ code: 1, outcome: "failed" });
  });

  it("refuses a bad connection string before connecting", async () => {
    const w = deps(fakeDb(), { dbUrl: URL_OK.replace(":5432/", ":6543/") });
    expect(await runAutoUpdate(w.d)).toMatchObject({ code: 1, outcome: "failed" });
    expect(w.targets).toEqual([]);
  });
});

describe("pgSql", () => {
  it("answers rows like the Management API: the last statement's rows for a multi-statement query", async () => {
    const one: PgClientLike = { query: async () => ({ rows: [{ a: 1 }] }), end: async () => undefined };
    const many: PgClientLike = { query: async () => [{ rows: [] }, { rows: [{ b: 2 }] }], end: async () => undefined };
    expect(await pgSql(one).sql("select 1 as a")).toEqual([{ a: 1 }]);
    expect(await pgSql(many).sql("select 1; select 2 as b")).toEqual([{ b: 2 }]);
  });

  it("passes bound parameters through", async () => {
    const seen: unknown[] = [];
    const c: PgClientLike = {
      query: async (_t, v) => {
        seen.push(v);
        return { rows: [] };
      },
      end: async () => undefined,
    };
    await pgSql(c).sql("select $1", ["x"]);
    expect(seen).toEqual([["x"]]);
  });
});

import { describe, it, expect } from "vitest";
import { Hono } from "hono";
import { makeDatabaseRoutes } from "../../src/app/database-routes.js";
import type { AutoSetupDeps } from "../../src/app/auto-update-routes.js";
import { LIST_MIGRATION, type DatabaseDeps } from "../../src/app/db-update.js";
import { makeSettingsRoutes } from "../../src/app/settings-routes.js";
import { _captureLogsForTests } from "../../src/log/logger.js";
import { ASSERT, client, createScreens, csrfIn } from "./fakes.js";

// Synthetic values only, built from pieces so secret scanners do not flag them.
const FAKE_TOKEN = ["dop", "v1", "e".repeat(64)].join("_");
const FAKE_PW = ["not", "the", "real", "pw", "x9"].join("-");
const APP_ID = "0f1e2d3c-4b5a-4968-8776-655443322110";
const REF = "abcdefghij0123456789";
const HOST = "aws-0-us-east-1.pooler.supabase.com";
const EV1 = "EV[1:abcDEF+/=:ghiJKL0123456789+/==]";
const EV2 = "EV[1:zzzYYY+/=:xxxWWW9876543210+/==]";

const SHIPPED = [LIST_MIGRATION].map((name) => ({ name, sql: "select 1;" }));

function liveSpec(extra: Record<string, unknown> = {}) {
  return {
    name: "qb-engine",
    region: "nyc",
    alerts: [{ rule: "DEPLOYMENT_FAILED" }],
    domains: [{ domain: "engine.example.com", type: "PRIMARY" }],
    services: [
      {
        name: "web",
        git: { repo_clone_url: "https://github.com/imagicrafter/quantabase.git", branch: "stable" },
        dockerfile_path: "Dockerfile",
        http_port: 8080,
        envs: [
          { key: "SUPABASE_URL", scope: "RUN_TIME", value: `https://${REF}.supabase.co` },
          { key: "SUPABASE_JWT_SECRET", scope: "RUN_TIME", type: "SECRET", value: EV1 },
          { key: "SUPABASE_ANON_KEY", scope: "RUN_TIME", type: "SECRET", value: EV2 },
        ],
      },
    ],
    ...extra,
  };
}

type DoCall = { method: string; url: string; body: string };

function world(over: { spec?: Record<string, unknown>; doStatus?: number; probeFails?: boolean; appId?: string | null; host?: string | null; on?: boolean } = {}) {
  const calls: DoCall[] = [];
  const probed: string[] = [];
  const spec = over.spec ?? liveSpec();
  const autoSetup: AutoSetupDeps = {
    appId: over.appId === undefined ? APP_ID : over.appId,
    projectRef: REF,
    fetch: async (url, init) => {
      calls.push({ method: init.method ?? "GET", url, body: typeof init.body === "string" ? init.body : "" });
      if (over.doStatus) return new Response(JSON.stringify({ id: "x", message: `nope ${FAKE_TOKEN}` }), { status: over.doStatus });
      return init.method === "PUT"
        ? new Response(JSON.stringify({ app: { id: APP_ID, pending_deployment: { id: "dep-42" } } }), { status: 200 })
        : new Response(JSON.stringify({ app: { id: APP_ID, spec } }), { status: 200 });
    },
    poolerHost: async () => (over.host === undefined ? HOST : over.host),
    probe: async (uri) => {
      probed.push(uri);
      if (over.probeFails) throw new Error(`password authentication failed for ${uri}`);
    },
    releaseRepo: "imagicrafter/quantabase",
  };
  const database: DatabaseDeps = {
    projectRef: REF,
    kbSchema: "workspace",
    files: () => ({ migrations: () => SHIPPED, embedSource: () => "" }),
    fetch: async () => new Response("", { status: 500 }),
    applied: async () => SHIPPED.map((f) => f.name),
    ...(over.on ? { autoUpdate: true } : {}),
    autoSetup,
  };
  const screens = createScreens({ database });
  const app = new Hono();
  app.route("/setup", makeDatabaseRoutes(() => screens.deps));
  app.route("/setup", makeSettingsRoutes(() => screens.deps));
  return { http: client(app), calls, probed, spec };
}

async function post(w: ReturnType<typeof world>, fields: Record<string, string> = {}) {
  const page = await (await w.http.get("/setup/database", ASSERT.owner)).text();
  const csrf = csrfIn(page.slice(page.indexOf('action="/setup/database/auto-update"') - 60));
  return w.http.post("/setup/database/auto-update", { csrf, do_token: FAKE_TOKEN, db_password: FAKE_PW, pooler_host: HOST, ...fields }, ASSERT.owner);
}

const putSpec = (w: ReturnType<typeof world>) => JSON.parse(w.calls.find((c) => c.method === "PUT")?.body ?? "{}").spec as Record<string, unknown>;

describe("the Database screen offers automatic updates", () => {
  it("shows Set it up for me with the token steps, and the by-hand block for this app", async () => {
    const html = await (await world().http.get("/setup/database", ASSERT.owner)).text();
    expect(html).toContain('id="auto-update"');
    expect(html).toContain("Set it up for me");
    expect(html).toContain('name="do_token"');
    expect(html).toContain('name="db_password"');
    expect(html).toMatch(/Custom Scopes.*app.*read.*update/s);
    expect(html).toContain("https://cloud.digitalocean.com/account/api/tokens");
    // The pooler host is known: no box for it; the block is pre-filled but for the password.
    expect(html).not.toContain('id="pooler_host"');
    expect(html).toContain(`postgres.${REF}:[YOUR-PASSWORD]@${HOST}:5432/postgres`);
    expect(html).toContain("https://github.com/imagicrafter/quantabase.git");
    expect(html).toContain('data-copy="envs:');
    expect(html).toContain("Settings &gt; App Spec &gt; Edit");
  });

  it("asks for the pooler host when the Database screen never stored it", async () => {
    const html = await (await world({ host: null }).http.get("/setup/database", ASSERT.owner)).text();
    expect(html).toContain('id="pooler_host"');
    expect(html).toContain("[YOUR-POOLER-HOST]");
  });

  it("without APP_ID, offers the by-hand block only", async () => {
    const html = await (await world({ appId: null }).http.get("/setup/database", ASSERT.owner)).text();
    expect(html).not.toContain('name="do_token"');
    expect(html).toContain("Or do it by hand");
  });

  it("Health links to it while automatic updates are off", async () => {
    const html = await (await world().http.get("/setup/health", ASSERT.owner)).text();
    expect(html).toContain('href="/setup/database#auto-update"');
  });
});

describe("Set it up for me", () => {
  it("tests the password, reads the live spec, adds only the job and the flag, and DigitalOcean deploys", async () => {
    const w = world();
    const logs = _captureLogsForTests();
    let html: string;
    try {
      const res = await post(w);
      expect(res.status).toBe(200);
      html = await res.text();
      const logged = logs.lines().join("\n");
      for (const secret of [FAKE_TOKEN, FAKE_PW, EV1]) expect(logged).not.toContain(secret);
      expect(logged).toContain("automatic database updates job added");
    } finally {
      logs.stop();
    }
    expect(w.probed).toEqual([`postgresql://postgres.${REF}:${FAKE_PW}@${HOST}:5432/postgres`]);
    expect(w.calls.map((c) => [c.method, c.url])).toEqual([
      ["GET", `https://api.digitalocean.com/v2/apps/${APP_ID}`],
      ["PUT", `https://api.digitalocean.com/v2/apps/${APP_ID}`],
    ]);
    const sent = putSpec(w);
    // Every field of the live spec goes back exactly as it came, EV[...] values included.
    for (const key of Object.keys(w.spec)) expect(JSON.stringify(sent[key])).toBe(JSON.stringify((w.spec as Record<string, unknown>)[key]));
    expect(sent["envs"]).toEqual([{ key: "DB_AUTO_UPDATE", scope: "RUN_TIME", value: "on" }]);
    const job = (sent["jobs"] as Array<Record<string, unknown>>)[0];
    expect(job).toMatchObject({ name: "migrate-db", kind: "PRE_DEPLOY" });
    expect(job?.["envs"]).toEqual([{ key: "SUPABASE_DB_URL", scope: "RUN_TIME", type: "SECRET", value: w.probed[0] }]);
    expect(html).toContain("Done: DigitalOcean is deploying");
    expect(html).toContain("dep-42");
    expect(html).toContain("migrate-db");
    for (const secret of [FAKE_TOKEN, FAKE_PW]) expect(html).not.toContain(secret);
  });

  it("a wrong database password changes nothing in DigitalOcean", async () => {
    const w = world({ probeFails: true });
    const res = await post(w);
    expect(res.status).toBe(422);
    const html = await res.text();
    expect(html).toContain("did not accept that database password");
    expect(w.calls).toHaveLength(0);
    for (const secret of [FAKE_TOKEN, FAKE_PW]) expect(html).not.toContain(secret);
  });

  it.each([
    [401, "refused the token"],
    [403, "app:read and app:update"],
    [404, "no app with this id"],
    [422, "did not accept the change"],
    [500, "HTTP 500"],
  ])("DigitalOcean HTTP %i is explained plainly, never with the secrets", async (status, text) => {
    const w = world({ doStatus: status });
    const res = await post(w);
    expect(res.status).toBe(422);
    const html = await res.text();
    expect(html).toContain(text);
    for (const secret of [FAKE_TOKEN, FAKE_PW]) expect(html).not.toContain(secret);
  });

  it("refuses to overwrite a different migrate-db job until the box is ticked", async () => {
    const w = world({ spec: liveSpec({ jobs: [{ name: "migrate-db", kind: "POST_DEPLOY", run_command: "echo mine" }] }) });
    const res = await post(w);
    expect(res.status).toBe(409);
    const html = await res.text();
    expect(html).toContain("already has a different job named migrate-db");
    expect(html).toContain('name="replace"');
    expect(w.calls.filter((c) => c.method === "PUT")).toHaveLength(0);
    const again = await post(w, { replace: "yes" });
    expect(again.status).toBe(200);
    expect((putSpec(w)["jobs"] as Array<Record<string, unknown>>).map((j) => j["kind"])).toEqual(["PRE_DEPLOY"]);
  });

  it("refuses a pooler host that is not Supabase's, and a malformed token, before calling anyone", async () => {
    const w = world({ host: null });
    expect((await post(w, { pooler_host: "evil.example.com" })).status).toBe(400);
    expect((await post(w, { do_token: "short" })).status).toBe(400);
    expect(w.calls).toHaveLength(0);
    expect(w.probed).toHaveLength(0);
  });

  it("needs the page's form token", async () => {
    const w = world();
    const res = await w.http.post("/setup/database/auto-update", { csrf: "nope", do_token: FAKE_TOKEN, db_password: FAKE_PW }, ASSERT.owner);
    expect(res.status).toBe(403);
    expect(w.calls).toHaveLength(0);
  });

  it("is for administrators only", async () => {
    const w = world();
    expect((await w.http.post("/setup/database/auto-update", { do_token: FAKE_TOKEN }, ASSERT.reader)).status).toBe(403);
    expect(w.calls).toHaveLength(0);
  });
});

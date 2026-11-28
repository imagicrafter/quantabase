import { readFileSync } from "node:fs";
import { describe, it, expect } from "vitest";
import { parse } from "yaml";
import {
  addMigrateJob,
  JOB_NAME,
  manualBlock,
  migrateJobFor,
  MIGRATE_JOB_TEMPLATE,
} from "../../src/app/auto-update-spec.js";

// Synthetic values only. EV[...] strings stand for DigitalOcean's encrypted values.
const DB_URL = ["postgresql://postgres.abcdefghij0123456789:", "not-a-real-pw", "@aws-0-us-east-1.pooler.supabase.com:5432/postgres"].join("");
const EV1 = "EV[1:abcDEF+/=:ghiJKL0123456789+/==]";
const EV2 = "EV[1:zzzYYY+/=:xxxWWW9876543210+/==]";

/** A live spec as GET /v2/apps/{id} answers it: odd fields, order and encrypted values included. */
function liveSpec(): Record<string, unknown> {
  return {
    name: "qb-engine",
    region: "nyc",
    alerts: [{ rule: "DEPLOYMENT_FAILED" }, { rule: "DOMAIN_FAILED" }],
    ingress: { rules: [{ component: { name: "web" }, match: { path: { prefix: "/" } } }] },
    domains: [{ domain: "engine.example.com", type: "PRIMARY", zone: "example.com" }],
    features: ["buildpack-stack=ubuntu-22"],
    services: [
      {
        name: "web",
        git: { repo_clone_url: "https://github.com/acme/quantabase-fork.git", branch: "stable" },
        dockerfile_path: "Dockerfile",
        source_dir: "/",
        http_port: 8080,
        instance_count: 1,
        instance_size_slug: "apps-s-1vcpu-0.5gb",
        health_check: { http_path: "/health", initial_delay_seconds: 10 },
        envs: [
          { key: "SUPABASE_URL", scope: "RUN_TIME", value: "https://abcdefghij0123456789.supabase.co" },
          { key: "SUPABASE_JWT_SECRET", scope: "RUN_TIME", type: "SECRET", value: EV1 },
          { key: "SUPABASE_ANON_KEY", scope: "RUN_TIME", type: "SECRET", value: EV2 },
          { key: "APP_ID", scope: "RUN_TIME", value: "${APP_ID}" },
        ],
      },
    ],
  };
}

const jobOf = (spec: Record<string, unknown>) =>
  ((spec["jobs"] as Array<Record<string, unknown>>) ?? []).find((j) => j["name"] === JOB_NAME);

describe("the job template", () => {
  it("is exactly .do/migrate-job.yaml (the hand-paste snippet), repository aside", () => {
    const file = parse(readFileSync(new URL("../../../.do/migrate-job.yaml", import.meta.url), "utf8")) as {
      envs: unknown[];
      jobs: Array<Record<string, unknown>>;
    };
    const rest = { ...(file.jobs[0] ?? {}) };
    delete rest["git"];
    expect(MIGRATE_JOB_TEMPLATE.job).toEqual(rest);
    expect(MIGRATE_JOB_TEMPLATE.appEnvs).toEqual(file.envs);
  });
});

describe("addMigrateJob", () => {
  it("adds the job and the flag, and changes nothing else, byte for byte (EV[...] values included)", () => {
    const before = liveSpec();
    const beforeJson = JSON.stringify(before);
    const r = addMigrateJob(before, DB_URL);
    expect(r.ok).toBe(true);
    if (!r.ok) return;
    expect(JSON.stringify(before)).toBe(beforeJson); // the input is not touched
    const { jobs, envs, ...rest } = r.spec as Record<string, unknown>;
    const restBefore: Record<string, unknown> = { ...before };
    delete restBefore["jobs"];
    delete restBefore["envs"];
    expect(JSON.stringify(rest)).toBe(JSON.stringify(restBefore));
    expect(JSON.stringify(r.spec["services"])).toContain(EV1);
    expect(JSON.stringify(r.spec["services"])).toContain(EV2);
    expect(envs).toEqual([{ key: "DB_AUTO_UPDATE", scope: "RUN_TIME", value: "on" }]);
    const job = jobOf(r.spec);
    expect(job).toMatchObject({ name: "migrate-db", kind: "PRE_DEPLOY", run_command: "node engine/dist/app/migrate-job.js" });
    // Built from the running web service's own source, not a guessed repository.
    expect(job?.["git"]).toEqual({ repo_clone_url: "https://github.com/acme/quantabase-fork.git", branch: "stable" });
    expect(job?.["envs"]).toEqual([{ key: "SUPABASE_DB_URL", scope: "RUN_TIME", type: "SECRET", value: DB_URL }]);
    expect(jobs).toHaveLength(1);
  });

  it("keeps other jobs and app-level variables as they are, in order", () => {
    const before = {
      ...liveSpec(),
      envs: [{ key: "OTHER", scope: "RUN_AND_BUILD_TIME", type: "SECRET", value: EV1 }],
      jobs: [{ name: "pull-drive", kind: "SCHEDULED", envs: [{ key: "X", type: "SECRET", value: EV2 }] }],
    };
    const r = addMigrateJob(before, DB_URL);
    expect(r.ok).toBe(true);
    if (!r.ok) return;
    expect((r.spec["envs"] as unknown[])[0]).toEqual(before.envs[0]);
    expect((r.spec["jobs"] as unknown[])[0]).toEqual(before.jobs[0]);
    expect((r.spec["jobs"] as Array<Record<string, unknown>>).map((j) => j["name"])).toEqual(["pull-drive", "migrate-db"]);
  });

  it("an app that builds from GitHub's integration (github: block) gets the same block", () => {
    const spec = liveSpec();
    const web = (spec["services"] as Array<Record<string, unknown>>)[0] as Record<string, unknown>;
    delete web["git"];
    web["github"] = { repo: "acme/quantabase-fork", branch: "stable", deploy_on_push: false };
    const r = addMigrateJob(spec, DB_URL);
    expect(r.ok && jobOf(r.spec)?.["github"]).toEqual({ repo: "acme/quantabase-fork", branch: "stable", deploy_on_push: false });
  });

  it("refuses a spec that already has a different migrate-db job, unless told to replace it", () => {
    const spec = { ...liveSpec(), jobs: [{ name: "migrate-db", kind: "POST_DEPLOY", run_command: "echo hi" }] };
    const r = addMigrateJob(spec, DB_URL);
    expect(r).toMatchObject({ ok: false, reason: "conflict" });
    const forced = addMigrateJob(spec, DB_URL, { replace: true });
    expect(forced.ok).toBe(true);
    if (forced.ok) {
      expect((forced.spec["jobs"] as unknown[])).toHaveLength(1);
      expect(jobOf(forced.spec)?.["kind"]).toBe("PRE_DEPLOY");
    }
  });

  it("our own job already there: only its connection string changes (a new password)", () => {
    const first = addMigrateJob(liveSpec(), DB_URL);
    if (!first.ok) throw new Error("setup");
    const encrypted = JSON.parse(JSON.stringify(first.spec).replace(DB_URL, EV1)) as Record<string, unknown>;
    const again = addMigrateJob(encrypted, DB_URL.replace("not-a-real-pw", "another-fake"));
    expect(again.ok).toBe(true);
    if (again.ok) {
      expect((again.spec["jobs"] as unknown[])).toHaveLength(1);
      expect(JSON.stringify(again.spec)).toContain("another-fake");
      expect((again.spec["envs"] as unknown[])).toHaveLength(1);
    }
  });

  it("turns an existing DB_AUTO_UPDATE on in place", () => {
    const spec = { ...liveSpec(), envs: [{ key: "DB_AUTO_UPDATE", scope: "RUN_TIME", value: "off" }] };
    const r = addMigrateJob(spec, DB_URL);
    expect(r.ok && r.spec["envs"]).toEqual([{ key: "DB_AUTO_UPDATE", scope: "RUN_TIME", value: "on" }]);
  });

  it.each([null, {}, { services: [] }, { services: [{ name: "web" }] }, "text"])("refuses a spec it cannot read: %j", (spec) => {
    expect(addMigrateJob(spec, DB_URL)).toMatchObject({ ok: false, reason: "unreadable" });
  });
});

describe("migrateJobFor and manualBlock", () => {
  it("the hand-paste block for this app: repository from the given source, the URI with only the password left out", () => {
    const text = manualBlock(
      { git: { repo_clone_url: "https://github.com/imagicrafter/quantabase.git", branch: "stable" } },
      "postgresql://postgres.abcdefghij0123456789:[YOUR-PASSWORD]@aws-0-us-east-1.pooler.supabase.com:5432/postgres",
    );
    const parsed = parse(text) as { envs: unknown[]; jobs: Array<Record<string, unknown>> };
    expect(parsed.envs).toEqual(MIGRATE_JOB_TEMPLATE.appEnvs);
    expect(parsed.jobs[0]).toEqual(
      migrateJobFor(
        { git: { repo_clone_url: "https://github.com/imagicrafter/quantabase.git", branch: "stable" } },
        "postgresql://postgres.abcdefghij0123456789:[YOUR-PASSWORD]@aws-0-us-east-1.pooler.supabase.com:5432/postgres",
      ),
    );
    expect(text).toMatch(/^envs:\n/);
    expect(text).toContain("[YOUR-PASSWORD]");
  });
});

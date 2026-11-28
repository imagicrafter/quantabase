import { afterEach, describe, expect, it, vi } from "vitest";

async function loadEnv(vars: Record<string, string | undefined>) {
  vi.resetModules();
  for (const [k, v] of Object.entries(vars)) vi.stubEnv(k, v as string);
  return import("../src/env.js");
}

describe("the Updates screen's variables at boot", () => {
  afterEach(() => {
    vi.unstubAllEnvs();
    vi.resetModules();
  });

  it("QB_RELEASE_REPO defaults to the public repository when unset or empty", async () => {
    expect((await loadEnv({ QB_RELEASE_REPO: undefined })).env.QB_RELEASE_REPO).toBe("imagicrafter/quantabase");
    expect((await loadEnv({ QB_RELEASE_REPO: "" })).env.QB_RELEASE_REPO).toBe("imagicrafter/quantabase");
    expect((await loadEnv({ QB_RELEASE_REPO: "acme/qb-fork" })).env.QB_RELEASE_REPO).toBe("acme/qb-fork");
  });

  it.each(["https://evil.example/x", "acme", "acme/../x", "a/b/c"])("refuses QB_RELEASE_REPO %j", async (v) => {
    await expect(loadEnv({ QB_RELEASE_REPO: v })).rejects.toThrow(/QB_RELEASE_REPO/);
  });

  it("APP_ID is kept only as a UUID; a template or junk reads as unset", async () => {
    const id = "0f1e2d3c-4b5a-4968-8776-655443322110";
    expect((await loadEnv({ APP_ID: id })).env.APP_ID).toBe(id);
    expect((await loadEnv({ APP_ID: "${APP_ID}" })).env.APP_ID).toBeUndefined();
    expect((await loadEnv({ APP_ID: "" })).env.APP_ID).toBeUndefined();
    expect((await loadEnv({ APP_ID: "nope" })).env.APP_ID).toBeUndefined();
  });

  it("DB_AUTO_UPDATE is on only when it says on; unset, empty or anything else is off", async () => {
    expect((await loadEnv({ DB_AUTO_UPDATE: undefined })).env.DB_AUTO_UPDATE).toBe(false);
    expect((await loadEnv({ DB_AUTO_UPDATE: "" })).env.DB_AUTO_UPDATE).toBe(false);
    expect((await loadEnv({ DB_AUTO_UPDATE: "off" })).env.DB_AUTO_UPDATE).toBe(false);
    expect((await loadEnv({ DB_AUTO_UPDATE: "on" })).env.DB_AUTO_UPDATE).toBe(true);
    expect((await loadEnv({ DB_AUTO_UPDATE: " ON " })).env.DB_AUTO_UPDATE).toBe(true);
    expect((await loadEnv({ DB_AUTO_UPDATE: "yes please" })).env.DB_AUTO_UPDATE).toBe(false);
  });

  it("the service never reads SUPABASE_DB_URL: it belongs to the migrate-db job alone", async () => {
    const { readFileSync, readdirSync } = await import("node:fs");
    const walk = (dir: string): string[] =>
      readdirSync(dir, { withFileTypes: true }).flatMap((e) => (e.isDirectory() ? walk(`${dir}/${e.name}`) : [`${dir}/${e.name}`]));
    const readers = walk(new URL("../src", import.meta.url).pathname)
      .filter((f) => f.endsWith(".ts") && readFileSync(f, "utf8").includes("SUPABASE_DB_URL"))
      .map((f) => f.replace(/^.*\/src\//, ""));
    // auto-update-spec.ts only writes the name into the job's part of the App
    // Spec ("Set it up for me"); it reads no environment at all.
    expect(readers.sort()).toEqual(["app/auto-update-spec.ts", "app/db-auto-update.ts", "app/migrate-job.ts"]);
    expect(readFileSync(new URL("../src/app/auto-update-spec.ts", import.meta.url), "utf8")).not.toMatch(/process\.env|from "\.\.\/env\.js"/);
  });
});

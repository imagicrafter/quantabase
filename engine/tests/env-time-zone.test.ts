import { afterEach, describe, expect, it, vi } from "vitest";
import { timeZoneWarning } from "../src/entities/views.js";

async function loadEnv(vars: Record<string, string | undefined>) {
  vi.resetModules();
  for (const [k, v] of Object.entries(vars)) vi.stubEnv(k, v as string);
  return import("../src/env.js");
}

describe("ENGINE_TIME_ZONE at boot", () => {
  afterEach(() => {
    vi.unstubAllEnvs();
    vi.resetModules();
  });

  it("unset or empty is UTC", async () => {
    expect((await loadEnv({ ENGINE_TIME_ZONE: undefined })).env.ENGINE_TIME_ZONE).toEqual({ zone: "UTC", rejected: null });
    expect((await loadEnv({ ENGINE_TIME_ZONE: "  " })).env.ENGINE_TIME_ZONE).toEqual({ zone: "UTC", rejected: null });
  });

  it("a real zone is used", async () => {
    expect((await loadEnv({ ENGINE_TIME_ZONE: " America/Chicago " })).env.ENGINE_TIME_ZONE).toEqual({ zone: "America/Chicago", rejected: null });
  });

  it("a zone that is not real never stops the boot: UTC is used and the value is kept for the warning", async () => {
    const loaded = await loadEnv({ ENGINE_TIME_ZONE: "Mars/Base" });
    expect(loaded.env.ENGINE_TIME_ZONE).toEqual({ zone: "UTC", rejected: "Mars/Base" });
  });

  it("the warning names the bad value, and there is none when the zone is fine", () => {
    expect(timeZoneWarning({ zone: "UTC", rejected: "Mars/Base" })).toBe("ENGINE_TIME_ZONE 'Mars/Base' is not a real time zone; using UTC");
    expect(timeZoneWarning({ zone: "UTC", rejected: null })).toBeNull();
  });
});

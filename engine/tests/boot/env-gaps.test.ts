import { describe, it, expect } from "vitest";
import { envGaps, almostTherePage, PLACEHOLDERS, makeAlmostThereHandler } from "../../src/boot/env-gaps.js";

const good = {
  SUPABASE_URL: "https://abcdefghij0123456789.supabase.co",
  SUPABASE_ANON_KEY: "a".repeat(40),
  SUPABASE_JWT_SECRET: "b".repeat(40),
};

describe("envGaps", () => {
  it("is empty when the three values are real", () => {
    expect(envGaps(good)).toEqual([]);
  });

  it("names a missing or empty value", () => {
    expect(envGaps({ ...good, SUPABASE_URL: undefined }).map((g) => g.key)).toEqual(["SUPABASE_URL"]);
    expect(envGaps({ ...good, SUPABASE_ANON_KEY: "  " }).map((g) => g.key)).toEqual(["SUPABASE_ANON_KEY"]);
  });

  it("names every value still holding the Deploy button's placeholder", () => {
    const gaps = envGaps({ ...PLACEHOLDERS });
    expect(gaps.map((g) => g.key)).toEqual(["SUPABASE_URL", "SUPABASE_ANON_KEY", "SUPABASE_JWT_SECRET"]);
    expect(gaps.every((g) => g.problem === "placeholder")).toBe(true);
  });

  it("names a value that cannot be right (not a URL, too short)", () => {
    expect(envGaps({ ...good, SUPABASE_URL: "abc" })).toEqual([expect.objectContaining({ key: "SUPABASE_URL", problem: "invalid" })]);
    expect(envGaps({ ...good, SUPABASE_JWT_SECRET: "short" })).toEqual([expect.objectContaining({ key: "SUPABASE_JWT_SECRET", problem: "invalid" })]);
  });

  it("every placeholder is plainly a placeholder", () => {
    for (const v of Object.values(PLACEHOLDERS)) expect(v).toMatch(/^PASTE_[A-Z_]+_HERE$/);
  });
});

describe("the Almost there page", () => {
  it("names each value, where to find it, and where to add it", () => {
    const html = almostTherePage(envGaps({ ...PLACEHOLDERS }));
    expect(html).toContain("Almost there");
    expect(html).toContain("Settings");
    expect(html).toContain("Environment Variables");
    expect(html).toContain("redeploy");
    for (const k of Object.keys(PLACEHOLDERS)) expect(html).toContain(k);
    expect(html).toContain("Project URL");
    expect(html).toContain("JWT");
  });

  it("never echoes the value it was given", () => {
    const html = almostTherePage(envGaps({ ...good, SUPABASE_JWT_SECRET: "<script>x</script>" }));
    expect(html).not.toContain("<script>x");
  });

  it("answers /health with 200 so the platform does not restart the app, and the page elsewhere", () => {
    const handle = makeAlmostThereHandler(envGaps({ ...PLACEHOLDERS }));
    const health = handle("GET", "/health");
    expect(health.status).toBe(200);
    expect(JSON.parse(health.body)).toMatchObject({ ok: true, setup: "env_missing" });
    const page = handle("GET", "/setup");
    expect(page.status).toBe(503);
    expect(page.type).toContain("text/html");
    expect(page.body).toContain("Almost there");
  });
});

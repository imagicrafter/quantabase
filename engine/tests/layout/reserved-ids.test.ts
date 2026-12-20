import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { shippedNames } from "../../src/entities/layout-check.js";
import { RESERVED_IDS } from "../../src/entities/layout-schema.js";

/** A shelf id must never collide with an address the app uses (/app/<word>). */

describe("reserved shelf ids", () => {
  it("cover every first word of the app's routes, and the names the brief lists", () => {
    const src = readFileSync(new URL("../../src/app/owner-routes.ts", import.meta.url), "utf8");
    const words = [...src.matchAll(/app\.(?:get|post)\("\/([a-z-]+)/g)].map((m) => m[1] as string);
    expect(words.length).toBeGreaterThan(5);
    for (const w of new Set(words)) expect(RESERVED_IDS.has(w), `"${w}" is an address the app uses`).toBe(true);
    for (const w of ["pages", "new", "search", "topics", "settings", "admin", "api", "files"]) expect(RESERVED_IDS.has(w)).toBe(true);
  });

  it("cover the setup screens' words", () => {
    const nav = readFileSync(new URL("../../src/app/shell.ts", import.meta.url), "utf8");
    const words = [...nav.matchAll(/href: "\/setup\/([a-z-]+)"/g)].map((m) => m[1] as string);
    for (const w of new Set(words)) expect(RESERVED_IDS.has(w) || shippedNames().has(w), `"${w}" is a setup screen`).toBe(true);
  });
});

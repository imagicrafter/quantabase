import { describe, it, expect } from "vitest";
import { noAccessText, accessLogoutUrl } from "../../src/auth/access/hint.js";
import { requireAdministrator, type GuardDeps } from "../../src/setup/guard.js";
import type { AccessSettings } from "../../src/config/settings.js";

const TEAM = "https://acme.cloudflareaccess.com";

describe("the stale-session hint on No access pages", () => {
  it("builds the team's logout address", () => {
    expect(accessLogoutUrl(TEAM)).toBe("https://acme.cloudflareaccess.com/cdn-cgi/access/logout");
    expect(accessLogoutUrl(`${TEAM}/`)).toBe("https://acme.cloudflareaccess.com/cdn-cgi/access/logout");
    expect(accessLogoutUrl("not a url")).toBeNull();
  });

  it("names who is signed in, a private window and the logout address", () => {
    const text = noAccessText("This page is only for the Engine's administrators.", TEAM, "old@example.com");
    expect(text).toContain("This page is only for the Engine's administrators.");
    expect(text).toContain("old@example.com");
    expect(text).toContain("private window");
    expect(text).toContain("https://acme.cloudflareaccess.com/cdn-cgi/access/logout");
  });

  it("still helps without a team domain", () => {
    const text = noAccessText("No.", undefined, undefined);
    expect(text).toContain("private window");
    expect(text).toContain("<team>.cloudflareaccess.com/cdn-cgi/access/logout");
  });

  it("the setup page's No access carries it", async () => {
    const deps: GuardDeps = {
      verify: async () => ({ email: "old@example.com" }),
      isAdmin: async () => false,
      statusAudience: async () => "status-aud",
      assertEmailAllowed: () => undefined,
    };
    const access = { teamDomain: TEAM, aud: "mcp-aud" } as unknown as AccessSettings;
    const r = await requireAdministrator(deps, access, "assertion");
    expect(r.ok).toBe(false);
    if (r.ok) return;
    expect(r.status).toBe(403);
    expect(r.message).toContain("old@example.com");
    expect(r.message).toContain("cdn-cgi/access/logout");
  });
});

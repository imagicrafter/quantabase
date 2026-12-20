import { describe, it, expect } from "vitest";
import { createHostLog, hostMismatch, isPlatformHost, renameWarning } from "../../src/app/host-rename.js";

describe("host rename detection", () => {
  it("knows the platform's own and local hosts", () => {
    expect(isPlatformHost("kb-engine-abc12.ondigitalocean.app")).toBe(true);
    expect(isPlatformHost("localhost")).toBe(true);
    expect(isPlatformHost("127.0.0.1")).toBe(true);
    expect(isPlatformHost("kb.example.com")).toBe(false);
  });

  it("remembers recent foreign hosts, newest first, bounded, and forgets old ones", () => {
    let t = 0;
    const log = createHostLog(() => t);
    log.note("new.example.com");
    log.note("kb-x.ondigitalocean.app"); // the platform's: not a rename
    log.note("not a host!");
    t = 1000;
    log.note("other.example.com");
    log.note("new.example.com");
    expect(log.recent()).toEqual(["new.example.com", "other.example.com"]);
    for (let i = 0; i < 20; i++) log.note(`h${i}.example.com`);
    expect(log.recent().length).toBeLessThanOrEqual(5);
    t = 1000 + 25 * 3600_000;
    expect(log.recent()).toEqual([]);
  });

  it("finds a mismatch from the config, the connector address or a request", () => {
    const stored = "old.example.com";
    expect(hostMismatch(stored, { seen: [] })).toBeNull();
    expect(hostMismatch(stored, { configured: "old.example.com", resourceUrl: "https://old.example.com/mcp", seen: [] })).toBeNull();
    expect(hostMismatch(stored, { configured: "New.Example.com", seen: [] })).toBe("new.example.com");
    expect(hostMismatch(stored, { resourceUrl: "https://new.example.com/mcp", seen: [] })).toBe("new.example.com");
    expect(hostMismatch(stored, { seen: ["new.example.com"] })).toBe("new.example.com");
    expect(hostMismatch(stored, { seen: ["old.example.com"] })).toBeNull();
  });

  it("the warning names both hosts and the exact fix steps", () => {
    const html = renameWarning("old.example.com", "new.example.com");
    expect(html).toContain("old.example.com");
    expect(html).toContain("new.example.com");
    expect(html).toContain("qbe access reopen --clipboard");
    expect(html).toContain("SETUP_CODE");
    expect(html).toContain("qbe access setup --host new.example.com");
    expect(html).toContain("Domains");
  });

  it("escapes what it shows", () => {
    expect(renameWarning("old.example.com", "<b>x")).not.toContain("<b>x");
  });
});

import { Hono } from "hono";
import { wrongHost } from "../../src/app/not-found.js";
import { hostLog } from "../../src/app/host-rename.js";

describe("the wrong-host page", () => {
  const app = new Hono();
  app.get("*", (c) => wrongHost(c, "old.example.com", c.req.header("host")?.split(":")[0] ?? ""));

  it("on the platform's hostname, still says the Engine moved", async () => {
    const res = await app.request("/setup", { headers: { host: "kb-x.ondigitalocean.app", accept: "text/html" } });
    expect(res.status).toBe(421);
    const html = await res.text();
    expect(html).toContain("has moved");
    expect(html).not.toContain("qbe access reopen");
  });

  it("on another real hostname, explains the rename and records it for Health", async () => {
    const res = await app.request("/setup", { headers: { host: "renamed.example.com", accept: "text/html" } });
    expect(res.status).toBe(421);
    const html = await res.text();
    expect(html).toContain("renamed.example.com");
    expect(html).toContain("qbe access reopen --clipboard");
    expect(hostLog.recent()).toContain("renamed.example.com");
  });
});

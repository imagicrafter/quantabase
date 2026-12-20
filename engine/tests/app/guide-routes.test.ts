import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { afterAll, describe, expect, it } from "vitest";
import { Hono } from "hono";
import { guideBody, guideFile, NO_GUIDE, plainOtherLinks, readGuide } from "../../src/app/guide-routes.js";
import { makeOwnerRoutes } from "../../src/app/owner-routes.js";
import { ASSERT, client, createScreens } from "./fakes.js";

function world() {
  const screens = createScreens();
  const app = new Hono();
  app.route("/app", makeOwnerRoutes(() => screens.deps));
  return { ...screens, http: client(app) };
}

const scratch = mkdtempSync(join(tmpdir(), "guide-"));
afterAll(() => rmSync(scratch, { recursive: true, force: true }));

describe("the Guide page", () => {
  it("shows the guide file, rendered, with the menu link and no script", async () => {
    const res = await world().http.get("/app/guide", ASSERT.reader);
    expect(res.status).toBe(200);
    const html = await res.text();
    expect(html).toContain("<h1>Guide</h1>");
    expect(html).toContain("Using your Quantabase");
    expect(html).toContain('<a class="nav-item active" href="/app/guide"');
    expect(html).not.toMatch(/<script/i);
    expect(html).not.toMatch(/\sstyle=/i);
  });

  it("is behind sign-in like the other app pages", async () => {
    const w = world();
    expect((await w.http.get("/app/guide")).status).toBe(401);
    expect((await w.http.get("/app/guide", ASSERT.stranger)).status).toBe(403);
  });

  it("reads one fixed file and ignores anything in the address", async () => {
    expect(guideFile().replace(/\\/g, "/")).toMatch(/\/docs\/guide\.md$/);
    const w = world();
    const plain = await (await w.http.get("/app/guide", ASSERT.reader)).text();
    const tricky = await (await w.http.get("/app/guide?file=../../.env&path=/etc/passwd", ASSERT.reader)).text();
    expect(tricky).toBe(plain);
    expect((await w.http.get("/app/guide/..%2F..%2Fpackage.json", ASSERT.reader)).status).toBe(404);
  });

  it("escapes raw HTML in the file and shows links to other docs as plain words", () => {
    const html = guideBody("# Hello\n\n<script>alert(1)</script>\n\n<img src=x onerror=alert(1)>\n\nSee [the manual](manual.md) and [Acme](https://example.com/a).");
    expect(html).not.toContain("<script>");
    expect(html).not.toContain("<img");
    expect(html).toContain("&lt;script&gt;");
    expect(html).not.toContain('href="manual.md"');
    expect(html).toContain("the manual");
    expect(html).toContain('href="https://example.com/a"');
  });

  it("only links that stay outside the Engine are kept as links", () => {
    expect(plainOtherLinks("[a](b.md) [c](https://example.com) [d](mailto:alice@example.com)")).toBe("a [c](https://example.com) [d](mailto:alice@example.com)");
  });

  it("reads a file as text, and gives null when it is not there", () => {
    const file = join(scratch, "guide.md");
    writeFileSync(file, "# Sample\n");
    expect(readGuide(file)).toBe("# Sample\n");
    expect(readGuide(join(scratch, "nope.md"))).toBeNull();
    expect(guideFile(pathToFileURL(file))).toBe(file);
  });

  it("says plainly that there is no guide when the file is missing", () => {
    const html = guideBody(null);
    expect(html).toContain(NO_GUIDE);
    expect(html).not.toContain('class="markdown"');
  });
});

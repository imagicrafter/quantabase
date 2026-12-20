import { describe, expect, it, vi } from "vitest";
import { Hono } from "hono";

vi.mock("node:fs", async (importOriginal) => ({ ...(await importOriginal<typeof import("node:fs")>()), existsSync: () => false }));

const { makeOwnerRoutes } = await import("../../src/app/owner-routes.js");
const { NO_GUIDE } = await import("../../src/app/guide-routes.js");
const { ASSERT, client, createScreens } = await import("./fakes.js");

describe("the Guide page when the image does not carry the file", () => {
  it("answers 200 with one plain line, and the rest of the app is unaffected", async () => {
    const screens = createScreens();
    const app = new Hono();
    app.route("/app", makeOwnerRoutes(() => screens.deps));
    const http = client(app);
    const res = await http.get("/app/guide", ASSERT.reader);
    expect(res.status).toBe(200);
    expect(await res.text()).toContain(NO_GUIDE);
    expect((await http.get("/app", ASSERT.reader)).status).toBe(200);
  });
});

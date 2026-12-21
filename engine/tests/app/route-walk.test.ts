import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { Hono } from "hono";
import { makeBackupRoutes } from "../../src/app/backup-routes.js";
import { makeDatabaseRoutes } from "../../src/app/database-routes.js";
import { makeIndexingRoutes } from "../../src/app/indexing-routes.js";
import { makeOwnerRoutes } from "../../src/app/owner-routes.js";
import { makePipelineRoutes } from "../../src/app/pipeline-routes.js";
import { makeSettingsRoutes } from "../../src/app/settings-routes.js";
import { makeUpdatesRoutes } from "../../src/app/updates-routes.js";
import { viewerMayOpen } from "../../src/app/viewer-gate.js";
import type { AppStore } from "../../src/app/store.js";
import { client, createScreens, READER } from "./fakes.js";

/**
 * The route walk: every GET address under /app and /setup, as a Viewer, as a Member and as a switched-off person, against a
 * store whose every answer carries a marker the screen must not show to that person.
 *
 *   - a Member on a /setup screen (administrators only): refused, and the store is never asked;
 *   - a Viewer on an /app screen the Viewer gate does not list: refused, and the store is asked at most who they are;
 *   - a switched-off person on any screen: refused, and the store is asked at most who they are.
 *
 * The list of addresses comes from the router (app.routes), not from a hand list. A route group that index.ts mounts and
 * this test does not is a failure, so a new group cannot hide from the walk.
 */

const MARK = "ZQMSTOREMARKER";
const VIC = "viewer@example.com";
const OFF = "off@example.com";
const VIEWER = "assert.viewer";
const SWITCHED_OFF = "assert.off";
const UUID = "11111111-1111-4111-8111-111111111111";

/** Every store call answers with the marker, in the shape of a row, a list and a count; calls are recorded. */
function markerStore(base: AppStore, calls: string[]): AppStore {
  const answer = { title: MARK, name: MARK, label: MARK, body: MARK, owner_name: MARK, topic: MARK, rows: [{ title: MARK }], role: "reader" };
  return new Proxy(base, {
    get: (target, prop: string) => {
      if (prop === "whoami") {
        return async (email: string) => {
          calls.push("whoami");
          if (email === VIC) return { role: "viewer", pending_reviews: 0, flagged: 0, pages: 0 };
          if (email === OFF) return null;
          return target.whoami(email);
        };
      }
      return async () => {
        calls.push(prop);
        return [answer];
      };
    },
  });
}

function world() {
  const base = createScreens();
  const calls: string[] = [];
  const deps = {
    ...base.deps,
    store: markerStore(base.deps.store, calls),
    guard: {
      ...base.deps.guard,
      verify: async (assertion: string, audience: string, team: string) =>
        assertion === VIEWER ? { email: VIC } : assertion === SWITCHED_OFF ? { email: OFF } : base.deps.guard.verify(assertion, audience, team),
    },
  } as typeof base.deps;
  const use = () => deps;
  const app = new Hono();
  app.route("/setup", makeDatabaseRoutes(use));
  app.route("/setup", makeUpdatesRoutes(use));
  app.route("/setup", makeSettingsRoutes(use));
  app.route("/setup", makeIndexingRoutes(use));
  app.route("/setup", makePipelineRoutes(use));
  app.route("/setup", makeBackupRoutes(use));
  app.route("/app", makeOwnerRoutes(use));
  return { app, calls, http: client(app) };
}

/** A real address for a route pattern: ids become a uuid, anything else a plain word. */
const fill = (path: string): string => path.replace(/:([A-Za-z_]+)(\{[^}]*\})?\??/g, (_m, name: string) => (/id$/i.test(name) ? UUID : "x1"));

/** A refusal (4xx/5xx) or a redirect to another address: neither shows a screen. */
const refusedOrMoved = (status: number): boolean => status >= 400 || [301, 302, 303, 307, 308].includes(status);

function getRoutes(app: Hono): string[] {
  const seen = new Set<string>();
  for (const r of app.routes) {
    if (r.method !== "GET") continue;
    if (!(r.path === "/app" || r.path === "/setup" || r.path.startsWith("/app/") || r.path.startsWith("/setup/"))) continue;
    seen.add(r.path);
  }
  return [...seen].sort();
}

describe("the route walk", () => {
  it("takes its list from the router, and finds the screens", () => {
    const routes = getRoutes(world().app);
    expect(routes.length).toBeGreaterThan(40);
    for (const must of ["/app", "/app/sharing", "/app/pages/:id", "/setup/sharing", "/setup/people"]) {
      expect(routes, must).toContain(must);
    }
    expect(routes.some((r) => r.startsWith("/setup/"))).toBe(true);
    expect(routes.some((r) => r.startsWith("/app/"))).toBe(true);
  });

  it("covers every route group index.ts mounts under /app and /setup, or names why not", () => {
    const index = readFileSync(new URL("../../src/index.ts", import.meta.url), "utf8");
    const mounted = [...index.matchAll(/app\.route\("\/(app|setup)", (make\w+)\(/g)].map((m) => m[2]!).sort();
    const walked = ["makeBackupRoutes", "makeDatabaseRoutes", "makeIndexingRoutes", "makeOwnerRoutes", "makePipelineRoutes", "makeSettingsRoutes", "makeUpdatesRoutes"];
    // The first-run screens and the one-time setup page answer before any person exists; the setup code guards them, not a role.
    const notWalked = ["makeFirstRunRoutes", "makeSetupRoutes"];
    expect(mounted).toEqual([...walked, ...notWalked].sort());
  });

  it("refuses a Member on every /setup screen, and never asks the store", async () => {
    const w = world();
    for (const path of getRoutes(w.app).filter((r) => r.startsWith("/setup"))) {
      w.calls.length = 0;
      const res = await w.http.get(fill(path), "assert.reader");
      const text = await res.text();
      expect(refusedOrMoved(res.status), `${path} gave ${res.status}`).toBe(true);
      expect(text, `${path} shows the marker`).not.toContain(MARK);
      expect(w.calls, `${path} asked the store`).toEqual([]);
    }
  });

  it("refuses a Viewer on every /app screen the Viewer gate does not list, asking the store at most who they are", async () => {
    const w = world();
    let refused = 0;
    for (const path of getRoutes(w.app).filter((r) => r === "/app" || r.startsWith("/app/"))) {
      const url = fill(path);
      if (viewerMayOpen("GET", url)) continue;
      w.calls.length = 0;
      const res = await w.http.get(url, VIEWER);
      const text = await res.text();
      expect(refusedOrMoved(res.status), `${path} for a Viewer gave ${res.status}`).toBe(true);
      expect(text, `${path} shows the marker to a Viewer`).not.toContain(MARK);
      expect(w.calls.filter((c) => c !== "whoami"), `${path} asked the store for data for a Viewer`).toEqual([]);
      refused += 1;
    }
    expect(refused).toBeGreaterThan(10);
  });

  it("refuses a Viewer on every /setup screen, and never asks the store", async () => {
    const w = world();
    for (const path of getRoutes(w.app).filter((r) => r.startsWith("/setup"))) {
      w.calls.length = 0;
      const res = await w.http.get(fill(path), VIEWER);
      expect(refusedOrMoved(res.status), `${path} for a Viewer gave ${res.status}`).toBe(true);
      expect(await res.text(), `${path}`).not.toContain(MARK);
      expect(w.calls, `${path} asked the store`).toEqual([]);
    }
  });

  it("refuses a switched-off person on every screen, asking the store at most who they are", async () => {
    const w = world();
    const all = getRoutes(w.app);
    for (const path of all) {
      w.calls.length = 0;
      const res = await w.http.get(fill(path), SWITCHED_OFF);
      expect(refusedOrMoved(res.status), `${path} for a switched-off person gave ${res.status}`).toBe(true);
      expect(await res.text(), `${path}`).not.toContain(MARK);
      expect(w.calls.filter((c) => c !== "whoami"), `${path} asked the store for data`).toEqual([]);
    }
    expect(all.length).toBeGreaterThan(40);
  });

  it("leaves the Member's own screens open, so the refusals above are not a broken walk", async () => {
    const w = world();
    const res = await w.http.get("/app/sharing", "assert.reader");
    expect(res.status).toBe(200);
    expect(READER).toBe("reader@example.com");
  });
});

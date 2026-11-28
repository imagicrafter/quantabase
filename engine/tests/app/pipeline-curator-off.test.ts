import { describe, it, expect } from "vitest";
import { Hono } from "hono";
import { makePipelineRoutes } from "../../src/app/pipeline-routes.js";
import { makeSettingsRoutes } from "../../src/app/settings-routes.js";
import { AppDeniedError, type Row } from "../../src/app/store.js";
import { ASSERT, OWNER, client, createScreens } from "./fakes.js";

// Synthetic data only.
const BASE: Row = {
  is_owner: true,
  settings: { author: "best", desk_editor: "normal", archivist_bar: "normal", publisher_ask: "never", stale_days: 90, summary_length: "standard", paused_until: null },
  curator_on: true,
  changes: {},
  last_run: { started_at: "2026-11-22T10:00:00Z", status: "ok" },
  items_waiting: 3, items_flagged: 0, items_in_month: 40, skipped_month: 12, reviews_pending: 0, duplicates_open: 0, pages: 120, pages_stale: 0,
  summaries_pending: 0,
};
const OFF: Row = { ...BASE, curator_on: false, last_run: {}, items_waiting: 41, summaries_pending: 387 };

function world(pipeline: Row = BASE, health?: Row) {
  const screens = createScreens();
  const deps = screens.deps as { store: typeof screens.fake.store };
  deps.store = {
    ...screens.fake.store,
    pipeline: async (email: string) => {
      if (email !== OWNER) throw new AppDeniedError("not allowed");
      return pipeline;
    },
    tickets: async () => [],
    ...(health ? { health: async () => health } : {}),
  };
  const app = new Hono();
  app.route("/setup", makePipelineRoutes(() => screens.deps));
  app.route("/setup", makeSettingsRoutes(() => screens.deps));
  return { ...screens, http: client(app) };
}

const alertCard = (html: string): string =>
  [...html.matchAll(/<li class="step[^"]*">.*?<\/li>/gs)].map((m) => m[0]).find((c) => c.includes("New mail alert")) ?? "";
const turnOnToken = (html: string): string =>
  /action="\/setup\/pipeline\/curator-on"><input type="hidden" name="csrf" value="([^"]+)"/.exec(html)?.[1] ?? "";

describe("Pipeline: the curator is off", () => {
  it("card 3 says Off with a Needs you badge, a plain sentence and a turn-on button, not Running", async () => {
    const html = await (await world(OFF).http.get("/setup/pipeline", ASSERT.owner)).text();
    const card = alertCard(html);
    expect(card).toContain("Curator: Off");
    expect(card).toContain('class="needs-you"');
    expect(card).toContain("The curator is off, so nothing new is read, written or summarised.");
    expect(card).toContain('action="/setup/pipeline/curator-on"');
    expect(card).toContain("Turn the curator on");
    expect(card).not.toContain("Running.");
    expect(card).not.toContain("Pause for 24 hours");
  });

  it("shows a red banner at the top with the same turn-on button", async () => {
    const html = await (await world(OFF).http.get("/setup/pipeline", ASSERT.owner)).text();
    const banner = /<div class="card errors curator-off"[^>]*>.*?<\/div>/s.exec(html)?.[0] ?? "";
    expect(banner).toContain("The curator is off");
    expect(banner).toContain('action="/setup/pipeline/curator-on"');
    expect(html.indexOf("curator-off")).toBeLessThan(html.indexOf("pipeline-intro"));
  });

  it("an administrator who is not the owner sees Off but no button", async () => {
    const html = await (await world({ ...OFF, is_owner: false }).http.get("/setup/pipeline", ASSERT.owner)).text();
    expect(alertCard(html)).toContain("Curator: Off");
    expect(html).not.toContain('action="/setup/pipeline/curator-on"');
    expect(html).toContain("Ask the Engine owner to turn it on");
  });

  it("with the curator on and running, shows Running and no banner", async () => {
    const html = await (await world().http.get("/setup/pipeline", ASSERT.owner)).text();
    expect(alertCard(html)).toContain("Running.");
    expect(alertCard(html)).toContain("Pause for 24 hours");
    expect(html).not.toContain("curator-off");
    expect(html).not.toContain("Curator: Off");
  });

  it("on but never run with work waiting: a banner that points to the timer test", async () => {
    const html = await (await world({ ...OFF, curator_on: true }).http.get("/setup/pipeline", ASSERT.owner)).text();
    const banner = /<div class="card errors curator-off"[^>]*>.*?<\/div>/s.exec(html)?.[0] ?? "";
    expect(banner).toContain("has not run yet");
    expect(banner).toContain('href="/setup/timer"');
    expect(alertCard(html)).toContain("Running.");
  });

  it("on and paused keeps the paused switch", async () => {
    const paused = { ...BASE, settings: { ...(BASE["settings"] as Row), paused_until: "2026-11-29T10:00:00Z" } };
    const card = alertCard(await (await world(paused).http.get("/setup/pipeline", ASSERT.owner)).text());
    expect(card).toContain("Paused until");
    expect(card).toContain("Resume now");
    expect(card).not.toContain("Curator: Off");
  });
});

describe("POST /setup/pipeline/curator-on", () => {
  it("turns the curator on with setTimer(..., true) and comes back with a notice", async () => {
    const w = world(OFF);
    const csrf = turnOnToken(await (await w.http.get("/setup/pipeline", ASSERT.owner)).text());
    expect(csrf).not.toBe("");
    const res = await w.http.post("/setup/pipeline/curator-on", { csrf }, ASSERT.owner);
    expect(res.status).toBe(303);
    expect(res.headers.get("location")).toBe("/setup/pipeline?curator=on");
    const calls = w.fake.calls.filter((c) => c.fn === "setTimer");
    expect(calls).toHaveLength(1);
    expect(calls[0]?.args[0]).toBe(OWNER);
    expect(calls[0]?.args[2]).toBe(true);
    const back = await (await w.http.get("/setup/pipeline?curator=on", ASSERT.owner)).text();
    expect(back).toContain("The curator is on");
    expect(back).toContain('href="/setup/timer"');
    expect(back).toContain("Test the timer now");
  });

  it("needs the form token, the same site and the owner", async () => {
    const w = world(OFF);
    const csrf = turnOnToken(await (await w.http.get("/setup/pipeline", ASSERT.owner)).text());
    expect((await w.http.post("/setup/pipeline/curator-on", {}, ASSERT.owner)).status).toBe(403);
    expect((await w.http.post("/setup/pipeline/curator-on", { csrf }, ASSERT.owner, { "sec-fetch-site": "cross-site" })).status).toBe(403);
    expect((await w.http.post("/setup/pipeline/curator-on", { csrf }, ASSERT.reader)).status).toBe(403);
    expect(w.fake.calls.filter((c) => c.fn === "setTimer")).toHaveLength(0);
  });

  it("refuses an administrator who is not the owner", async () => {
    const w = world(OFF);
    const csrf = turnOnToken(await (await w.http.get("/setup/pipeline", ASSERT.owner)).text());
    const notOwner = world({ ...OFF, is_owner: false });
    const res = await notOwner.http.post("/setup/pipeline/curator-on", { csrf }, ASSERT.owner);
    expect(res.status).toBe(403);
    expect(notOwner.fake.calls.filter((c) => c.fn === "setTimer")).toHaveLength(0);
  });
});

describe("Health: the Timer row tells the truth when the curator is off", () => {
  it("says the curator is off even when the hourly job still exists", async () => {
    const health: Row = {
      migrations: { count: 80, latest: "0080" }, administrators: 1, people: 2, topics: 3, templates: [], has_model_key: true,
      timer: { job: { schedule: "0 * * * *", active: true }, enabled: false }, pending_reviews: 0, flagged: 0,
    };
    const html = await (await world(BASE, health).http.get("/setup/health", ASSERT.owner)).text();
    const row = /<tr><td>[^<]*<\/td><td>Timer<\/td><td>.*?<\/tr>/.exec(html)?.[0] ?? "";
    expect(row).toContain("Needs work");
    expect(row).toContain("off: the curator is off");
    expect(row).not.toContain("on: new items");
  });
});

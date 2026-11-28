import { describe, it, expect } from "vitest";
import { Hono } from "hono";
import { makePipelineRoutes } from "../../src/app/pipeline-routes.js";
import { makeSettingsRoutes } from "../../src/app/settings-routes.js";
import { runStop, shortReason } from "../../src/app/run-error-view.js";
import { AppDeniedError, type Row } from "../../src/app/store.js";
import { ASSERT, OWNER, client, createScreens } from "./fakes.js";

// Synthetic data only. The live bug: every run stops at once on a missing
// model key but was stored as 'ok', so every card said "(ok)".
const NO_KEY = "no model key in the vault (kbe_model_key)";
const BASE: Row = {
  is_owner: true,
  settings: { author: "best", desk_editor: "normal", archivist_bar: "normal", publisher_ask: "never", stale_days: 90, summary_length: "standard", paused_until: null },
  curator_on: true,
  changes: {},
  last_run: { started_at: "2026-11-28T20:49:00Z", status: "ok" },
  items_waiting: 41, items_flagged: 0, items_in_month: 40, skipped_month: 0, reviews_pending: 0, duplicates_open: 0, pages: 400, pages_stale: 0,
  summaries_pending: 387,
};

type Indexing = { readonly lastRun: Row; readonly hasKey: boolean };
const OK_RUN: Indexing = { lastRun: { started_at: "2026-11-28T20:49:00Z", status: "ok", stats: { items: 2 } }, hasKey: true };
const KEYLESS_RUN: Indexing = { lastRun: { started_at: "2026-11-28T20:49:00Z", status: "ok", stats: { error: NO_KEY, enabled: true } }, hasKey: false };

function world(run: Indexing, pipeline: Row = BASE, timer?: Row) {
  const screens = createScreens();
  const deps = screens.deps as { store: typeof screens.fake.store };
  const base = screens.fake.store;
  deps.store = {
    ...base,
    pipeline: async (email: string) => {
      if (email !== OWNER) throw new AppDeniedError("not allowed");
      return pipeline;
    },
    tickets: async () => [],
    indexing: async (email: string) => ({ ...(await base.indexing(email)), last_run: run.lastRun, has_model_key: run.hasKey }),
    ...(timer
      ? {
        timer: async () => timer,
        health: async (email: string) => ({ ...(await base.health(email)), has_model_key: run.hasKey, timer }),
      }
      : {}),
  };
  const app = new Hono();
  app.route("/setup", makePipelineRoutes(() => screens.deps));
  app.route("/setup", makeSettingsRoutes(() => screens.deps));
  return client(app);
}

const banner = (html: string): string => /<div class="card errors curator-off run-stopped"[^>]*>.*?<\/div>/s.exec(html)?.[0] ?? "";
const alertCard = (html: string): string =>
  [...html.matchAll(/<li class="step[^"]*">.*?<\/li>/gs)].map((m) => m[0]).find((c) => c.includes("New mail alert")) ?? "";

describe("Pipeline: the last run stopped on an error", () => {
  it("no model key: a red banner at the top with the fix and a link to /setup/model", async () => {
    const html = await (await world(KEYLESS_RUN).get("/setup/pipeline", ASSERT.owner)).text();
    const b = banner(html);
    expect(b).toContain("The curator cannot run: no model key is saved.");
    expect(b).toContain("Add your DigitalOcean model access key on the");
    expect(b).toContain('href="/setup/model"');
    expect(html.indexOf("run-stopped")).toBeLessThan(html.indexOf("pipeline-intro"));
  });

  it("no card says (ok); the cards say stopped", async () => {
    const html = await (await world(KEYLESS_RUN).get("/setup/pipeline", ASSERT.owner)).text();
    expect(html).not.toContain("(ok)");
    expect(html).toContain("Last run: 2026-11-28 20:49 UTC (stopped: no model key)");
  });

  it("card 3 says On, but stopped, with a Needs you badge, not Running.", async () => {
    const card = alertCard(await (await world(KEYLESS_RUN).get("/setup/pipeline", ASSERT.owner)).text());
    expect(card).toContain("On, but stopped: no model key");
    expect(card).toContain('class="needs-you"');
    expect(card).not.toContain("Running.");
  });

  it("no key saved and no run yet: the same banner", async () => {
    const none: Indexing = { lastRun: {}, hasKey: false };
    const html = await (await world(none, { ...BASE, last_run: null }).get("/setup/pipeline", ASSERT.owner)).text();
    expect(banner(html)).toContain('href="/setup/model"');
    expect(html).not.toContain("The curator is on but has not run yet");
  });

  it("another run error: the error text, escaped, and a link to /setup/timer", async () => {
    const other: Indexing = { lastRun: { started_at: "2026-11-28T20:49:00Z", status: "failed", stats: { error: "db <down>" } }, hasKey: true };
    const html = await (await world(other).get("/setup/pipeline", ASSERT.owner)).text();
    const b = banner(html);
    expect(b).toContain("db &lt;down&gt;");
    expect(b).not.toContain("db <down>");
    expect(b).toContain('href="/setup/timer"');
    expect(html).toContain("(stopped: db &lt;down&gt;)");
  });

  it("a normal ok run: no banner, (ok), Running.", async () => {
    const html = await (await world(OK_RUN).get("/setup/pipeline", ASSERT.owner)).text();
    expect(html).not.toContain("run-stopped");
    expect(html).toContain("(ok)");
    expect(alertCard(html)).toContain("Running.");
  });

  it("the curator off still shows only the off banner", async () => {
    const html = await (await world(KEYLESS_RUN, { ...BASE, curator_on: false }).get("/setup/pipeline", ASSERT.owner)).text();
    expect(html).not.toContain("run-stopped");
    expect(html).toContain("The curator is off");
  });
});

describe("Health and Timer: the same truth", () => {
  const timer: Row = {
    cron_available: true, net_available: true, vault_available: true, enabled: true, tick_secret_set: true,
    job: { schedule: "0 * * * *", active: true },
    last_run: { started_at: "2026-11-28T20:49:00Z", status: "ok", stats: { error: NO_KEY } },
  };

  it("Health: Timer row Needs work, stopped, and the banner", async () => {
    const html = await (await world(KEYLESS_RUN, BASE, timer).get("/setup/health", ASSERT.owner)).text();
    const row = /<tr><td>[^<]*<\/td><td>Timer<\/td><td>.*?<\/tr>/.exec(html)?.[0] ?? "";
    expect(row).toContain("Needs work");
    expect(row).toContain("on, but stopped: no model key");
    expect(banner(html)).toContain('href="/setup/model"');
  });

  it("Timer: Last run says stopped, not ok, and the banner", async () => {
    const html = await (await world(KEYLESS_RUN, BASE, timer).get("/setup/timer", ASSERT.owner)).text();
    const row = /<tr><td>Last run<\/td><td>.*?<\/tr>/.exec(html)?.[0] ?? "";
    expect(row).toContain("stopped: no model key");
    expect(row).not.toMatch(/>ok,/);
    expect(banner(html)).toContain('href="/setup/model"');
  });
});

describe("runStop", () => {
  it("is null for an ok run with a key, or when the curator is off", () => {
    expect(runStop({ curator_on: true, has_model_key: true, last_run: { status: "ok", stats: {} } })).toBeNull();
    expect(runStop({ curator_on: false, has_model_key: false, last_run: { status: "ok", stats: { error: NO_KEY } } })).toBeNull();
  });

  it("names a missing key, and a failed run without an error text", () => {
    expect(runStop({ curator_on: true, last_run: { status: "ok", stats: { error: NO_KEY } } })).toEqual({ keyMissing: true, error: NO_KEY });
    expect(runStop({ curator_on: true, last_run: { status: "failed" } })?.error).toBe("the run failed");
  });

  it("keeps the short reason to the first line, cut to 80 characters", () => {
    expect(shortReason({ keyMissing: false, error: `${"x".repeat(100)}\nmore` })).toHaveLength(81);
  });
});

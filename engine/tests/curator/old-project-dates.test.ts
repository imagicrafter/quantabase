import { describe, expect, it } from "vitest";
import { curateItem } from "../../src/curator/curate.js";
import { entitySchema } from "../../src/entities/templates.js";
import { PILOT, fakeStore, item, modelSaying, page } from "./fixtures.js";

/**
 * Projects lost start_date and due_date (they have next_date now). Pages made
 * before that still hold the two values, and a model reply may still send them.
 */

const schema = entitySchema(["consulting"]);
const NOW = () => new Date("2026-11-19T12:00:00Z");
const deps = (model: ReturnType<typeof modelSaying>, store = fakeStore().store) => ({ store, model, modelName: "openai-gpt-oss-120b", schema, now: NOW });

const OLD = page({
  ...PILOT,
  key: "project:old-pilot",
  fields: { status: "active", start_date: "2026-09-01", due_date: "2026-12-01", next_step: "Install map pack" },
});

const reply = (key: string, fields: Record<string, string | number>) => ({
  updates: [{ key, patches: [{ op: "append-bullet", section: "Timeline", text: "2026-11-19: map pack installed on all six tablets." }], fields }],
  new_pages: [],
});

describe("a project page made before start_date and due_date went", () => {
  it("is updated by the curator without failing, and keeps its stored dates", async () => {
    const f = fakeStore([OLD]);
    const r = await curateItem(item(), deps(modelSaying(reply(OLD.key, { status: "done" })), f.store));
    expect(r.outcome).toBe("applied");
    expect(f.saves[0]!.page["fields"]).toMatchObject({ status: "done", start_date: "2026-09-01", due_date: "2026-12-01" });
  });

  it("a reply that still sends start_date: the run is applied, the unknown field is left out, the page keeps its own value", async () => {
    const f = fakeStore([OLD]);
    const r = await curateItem(item(), deps(modelSaying(reply(OLD.key, { status: "done", start_date: "2026-12-05", next_date: "2026-12-10" })), f.store));
    expect(r.outcome).toBe("applied");
    expect(r.queued).toBe(0);
    const saved = f.saves[0]!.page["fields"] as Record<string, unknown>;
    expect(saved["start_date"]).toBe("2026-09-01");
    expect(saved["next_date"]).toBe("2026-12-10");
    expect(saved["status"]).toBe("done");
  });

  it("a reply that makes a NEW project with start_date and due_date: the page is made without them", async () => {
    const f = fakeStore();
    const model = modelSaying({
      updates: [],
      new_pages: [{
        drawer: "projects", key: "project:brand-new", title: "Brand new", description: "A new project.",
        fields: { status: "proposed", start_date: "2026-12-01", due_date: "2027-01-31", next_date: "2026-11-25" },
        sections: [{ heading: "Summary", text: "A new project." }, { heading: "Timeline", text: "- 2026-11-19: asked for a quote." }],
      }],
    });
    const r = await curateItem(item(), deps(model, f.store));
    expect(r.outcome).toBe("applied");
    const fields = f.saves[0]!.page["fields"] as Record<string, unknown>;
    expect(fields).toEqual({ status: "proposed", next_date: "2026-11-25" });
  });
});

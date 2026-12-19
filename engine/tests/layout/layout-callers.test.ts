import { beforeEach, describe, expect, it, vi } from "vitest";

const rpcMock = vi.fn();
vi.mock("../../src/supabase.js", () => ({
  embedText: vi.fn().mockResolvedValue(Array(384).fill(0.1)),
  supabase: { schema: () => ({ rpc: rpcMock }) },
}));

const layoutStore = await import("../../src/entities/layout-store.js");
const { pageTools } = await import("../../src/tools/pages/index.js");
const { appDrawers } = await import("../../src/app/knowledge.js");
const { drawerIcon } = await import("../../src/app/icons.js");
const { curateItem } = await import("../../src/curator/curate.js");
const { effectiveLayout } = await import("../../src/entities/layout.js");
const { entitySchema } = await import("../../src/entities/templates.js");
const { layoutLabels } = await import("../../src/backup/run.js");
const { fakeStore, item, modelSaying } = await import("../curator/fixtures.js");

/** Every reader of templates sees the owner's shelf. Fiction only. */

const CTX = { sub: "sub-ann", email: "ann@example.com" };
const RISK = {
  shelves: [{ id: "risk", label: "Risks", icon: "flag", when: "A thing that could go wrong.", fields: [{ name: "impact", kind: "enum", values: ["low", "high"] }], sections: ["Summary", "Mitigation"], list_views: [] }],
};
const tool = (n: string) => pageTools.find((t) => t.name === n)!;

beforeEach(() => {
  rpcMock.mockReset();
  layoutStore._setLayoutForTests();
  rpcMock.mockImplementation(async (fn: string) => {
    if (fn === "engine_layout_get") return { data: { templates: [], version: 1, overlay: RISK, house_style: "" }, error: null };
    if (fn === "page_save") return { data: [{ id: "p1", key: "risk:vendor", content_hash: "h", created: true, changed: true, updated_at: "t" }], error: null };
    if (fn === "entity_list_rows") return { data: { rows: [], truncated: false }, error: null };
    return { data: [], error: null };
  });
});

describe("tools", () => {
  it("save_page accepts a page on the owner's shelf and checks its fields", async () => {
    const ok = (await tool("save_page").run({ drawer: "risk", key: "risk:vendor", title: "Vendor delay", body: "x", topics: ["clients"], fields: { impact: "high" } }, CTX)) as Record<string, unknown>;
    expect(ok["created"]).toBe(true);
    await expect(tool("save_page").run({ drawer: "risk", key: "risk:vendor", title: "Vendor delay", body: "x", topics: ["clients"], fields: { impact: "enormous" } }, CTX)).rejects.toThrow(/do not fit the risk drawer/);
  });

  it("save_page still refuses a shelf nobody made", async () => {
    await expect(tool("save_page").run({ drawer: "nope", key: "nope:a", title: "A", body: "x", topics: ["clients"] }, CTX)).rejects.toThrow(/Unknown drawer/);
  });

  it("list_entities accepts the shelf", async () => {
    const out = await tool("list_entities").run({ drawer: "risk" }, CTX);
    expect(out).toBeDefined();
    const calls = rpcMock.mock.calls.filter((c) => c[0] === "entity_list_rows");
    expect(calls[0]?.[1]).toMatchObject({ p_drawer: "risk" });
  });

  it("get_entity_schema shows the shelf, and for named templates too", async () => {
    const out = (await tool("get_entity_schema").run({}, CTX)) as { drawers: { id: string }[] };
    expect(out.drawers.map((d) => d.id)).toContain("risk");
    const named = (await tool("get_entity_schema").run({ templates: ["consulting"] }, CTX)) as { drawers: { id: string }[] };
    expect(named.drawers.map((d) => d.id)).toContain("risk");
  });
});

describe("the app", () => {
  it("lists the shelf, and a store without a layout still answers with the chosen templates", async () => {
    const drawers = await appDrawers({ templates: async () => [], layout: layoutStore.getLayout });
    expect(drawers.map((d) => d.id)).toContain("risk");
    const old = await appDrawers({ templates: async () => ["consulting"] });
    expect(old.map((d) => d.id)).toEqual(entitySchema(["consulting"]).drawers.map((d) => d.id));
  });

  it("a cold process draws a folder, never throws; after the layout is read the shelf has its icon", async () => {
    layoutStore._setLayoutForTests();
    expect(drawerIcon("risk")).toBe("folder");
    await appDrawers({ templates: async () => [], layout: layoutStore.getLayout });
    expect(drawerIcon("risk")).toBe("flag");
    expect(drawerIcon("never-heard-of")).toBe("folder");
  });

  it("shipped shelves keep their icons whatever the layout says", () => {
    expect(drawerIcon("people")).toBe("user");
  });
});

describe("the curator", () => {
  it("files an item on the owner's shelf and checks its key", async () => {
    const schema = effectiveLayout(entitySchema(["consulting"]), RISK);
    const f = fakeStore([]);
    const model = modelSaying({
      updates: [],
      new_pages: [{ drawer: "risk", key: "risk:vendor-delay", title: "Vendor delay", description: "The vendor is late.",
        fields: { impact: "high" }, sections: [{ heading: "Summary", text: "The vendor is two weeks late." }] }],
    });
    const r = await curateItem(item({ topics: ["clients"], body: "The vendor will be two weeks late on the oven delivery." }), { store: f.store, model, modelName: "m", schema, now: () => new Date("2026-12-18T12:00:00Z") });
    expect(r.outcome).toBe("applied");
    expect(f.saves[0]?.page["drawer"]).toBe("risk");
    expect(f.saves[0]?.page["key"]).toBe("risk:vendor-delay");
    const prompt = model.complete.mock.calls[0]![1] as string;
    expect(prompt).toContain("- risk: key \"risk:<name>\"");
    expect(prompt).toContain("make one when: A thing that could go wrong.");
  });
});

describe("backups", () => {
  it("name the owner's shelf and the owner's new names", async () => {
    rpcMock.mockImplementation(async () => ({ data: { templates: [], version: 2, overlay: { ...RISK, edits: { projects: { label: "Jobs" } } }, house_style: "" }, error: null }));
    const labels = await layoutLabels();
    expect(labels["risk"]).toBe("Risks");
    expect(labels["projects"]).toBe("Jobs");
    expect(labels["people"]).toBe("People");
  });

  it("fall back to the shipped names when the layout cannot be read", async () => {
    rpcMock.mockImplementation(async () => ({ data: null, error: { code: "XX000", message: "boom" } }));
    const labels = await layoutLabels();
    expect(labels["people"]).toBe("People");
    expect(labels["risk"]).toBeUndefined();
  });
});

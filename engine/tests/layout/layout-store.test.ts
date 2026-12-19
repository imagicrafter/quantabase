import { beforeEach, describe, expect, it, vi } from "vitest";

const rpcMock = vi.fn();
vi.mock("../../src/supabase.js", () => ({
  embedText: vi.fn().mockResolvedValue(Array(384).fill(0.1)),
  supabase: { schema: () => ({ rpc: rpcMock }) },
}));

const store = await import("../../src/entities/layout-store.js");
const { chosenSchema, chosenTemplates } = await import("../../src/entities/chosen.js");
const { entitySchema } = await import("../../src/entities/templates.js");

const RISK = { shelves: [{ id: "risk", label: "Risks", icon: "flag", fields: [], sections: ["Summary"], list_views: [] }] };
const row = (over: Record<string, unknown> = {}) => ({ data: { templates: ["consulting"], version: 3, overlay: RISK, house_style: "", ...over }, error: null });

let now = 1_000_000;
beforeEach(() => {
  rpcMock.mockReset();
  now = 1_000_000;
  store._setLayoutForTests({ now: () => now });
});

describe("the cached layout", () => {
  it("makes one database call for the first read and none for the common request after it", async () => {
    rpcMock.mockResolvedValue(row());
    const a = await store.getLayout();
    for (let i = 0; i < 20; i++) await store.getLayout();
    expect(rpcMock).toHaveBeenCalledTimes(1);
    expect(rpcMock).toHaveBeenCalledWith("engine_layout_get");
    expect(a.schema.drawers.some((d) => d.id === "risk")).toBe(true);
    expect(a.templates).toEqual(["consulting"]);
    expect(a.version).toBe(3);
  });

  it("reads again after 30 seconds, so a second instance catches up after an apply", async () => {
    rpcMock.mockResolvedValueOnce(row({ version: 3 })).mockResolvedValueOnce(row({ version: 4, overlay: {} }));
    expect((await store.getLayout()).version).toBe(3);
    now += store.LAYOUT_TTL_MS - 1;
    expect((await store.getLayout()).version).toBe(3);
    now += 2;
    const fresh = await store.getLayout();
    expect(fresh.version).toBe(4);
    expect(fresh.schema.drawers.some((d) => d.id === "risk")).toBe(false);
    expect(rpcMock).toHaveBeenCalledTimes(2);
  });

  it("is dropped at once when this process applies a layout or changes the templates", async () => {
    rpcMock.mockResolvedValueOnce(row({ version: 3 })).mockResolvedValueOnce(row({ version: 4 }));
    await store.getLayout();
    store.dropLayoutCache();
    expect((await store.getLayout()).version).toBe(4);
  });

  it("gives callers that miss together one read", async () => {
    let release: (v: unknown) => void = () => undefined;
    rpcMock.mockReturnValue(new Promise((r) => (release = r)));
    const all = Promise.all([store.getLayout(), store.getLayout(), chosenSchema(), chosenTemplates()]);
    release(row());
    await all;
    expect(rpcMock).toHaveBeenCalledTimes(1);
  });

  it("a read that fails is an error, never an empty layout, and is not cached", async () => {
    rpcMock.mockResolvedValueOnce({ data: null, error: { code: "XX000", message: "boom" } }).mockResolvedValueOnce(row());
    await expect(store.getLayout()).rejects.toThrow(/could not be read/);
    expect((await store.getLayout()).version).toBe(3);
  });

  it("before 0106 runs the shipped templates exactly as before", async () => {
    rpcMock.mockImplementation(async (fn: string) =>
      fn === "engine_layout_get" ? { data: null, error: { code: "PGRST202", message: "not found" } } : { data: ["consulting"], error: null },
    );
    const layout = await store.getLayout();
    expect(layout.supported).toBe(false);
    expect(layout.version).toBe(0);
    expect(layout.schema).toEqual(entitySchema(["consulting"]));
  });

  it("an overlay that no longer fits the schema is ignored, not trusted", async () => {
    rpcMock.mockResolvedValue(row({ overlay: { shelves: [{ id: "BAD" }] } }));
    const layout = await store.getLayout();
    expect(layout.schema).toEqual(entitySchema(["consulting"]));
  });

  it("an unknown template name is skipped, as before", async () => {
    rpcMock.mockResolvedValue(row({ templates: ["no-such-template", "consulting"], overlay: {} }));
    expect((await store.getLayout()).schema).toEqual(entitySchema(["consulting"]));
  });

  it("remembers the last layout for code that cannot wait, and says nothing before the first read", async () => {
    expect(store.lastLayout()).toBeNull();
    rpcMock.mockResolvedValue(row());
    await store.getLayout();
    expect(store.lastLayout()?.icons.get("risk")).toBe("flag");
  });
});

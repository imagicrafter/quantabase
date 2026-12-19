import { beforeEach, describe, expect, it, vi } from "vitest";

const rpcMock = vi.fn();
vi.mock("../../src/supabase.js", () => ({ embedText: vi.fn(), supabase: { schema: () => ({ rpc: rpcMock }) } }));

const { runTick } = await import("../../src/curator/run.js");
const { store } = await import("../../src/curator/store.js");
const { fakeStore, item, modelSaying } = await import("../curator/fixtures.js");

/** The curator run reads the owner's layout once and writes with it. Fiction only. */

const RISK = { shelves: [{ id: "risk", label: "Risks", when: "A thing that could go wrong.", fields: [], sections: ["Summary"], list_views: [] }] };
const embed = vi.fn().mockResolvedValue(Array(384).fill(0.01));

async function run(layout: unknown) {
  const f = fakeStore();
  const model = modelSaying({ updates: [], new_pages: [] });
  f.store.settings.mockResolvedValue({ enabled: true, model: "m", templates: [], batchSize: 10, hasModelKey: true });
  f.store.claim.mockResolvedValueOnce([item({ topics: ["clients"] })]).mockResolvedValue([]);
  Object.assign(f.store, { layout: vi.fn().mockResolvedValue(layout) });
  await runTick("tick", { store: f.store, embed, makeModel: vi.fn().mockReturnValue(model), now: () => new Date("2026-12-18T12:00:00Z") });
  return { f, model };
}

describe("runTick and the owner's layout", () => {
  it("tells the writer about the owner's shelf", async () => {
    const { model, f } = await run({ overlay: RISK, houseStyle: "" });
    expect(model.complete).toHaveBeenCalled();
    expect(model.complete.mock.calls[0]!.join("\n")).toContain("- risk: key");
    expect((f.store as unknown as { layout: ReturnType<typeof vi.fn> }).layout).toHaveBeenCalledTimes(1);
  });

  it("a tick carries the owner's house style note to the page writer, and before 0106 there is none", async () => {
    const { model } = await run({ overlay: {}, houseStyle: "Short sentences." });
    expect(String(model.complete.mock.calls[0]![0])).toContain("<<<HOUSE_STYLE\nShort sentences.\nHOUSE_STYLE>>>");
    const old = await run(null);
    expect(String(old.model.complete.mock.calls[0]![0])).not.toContain("HOUSE_STYLE");
  });

  it("before 0106 (no layout) it is the shipped templates", async () => {
    const { model } = await run(null);
    expect(model.complete.mock.calls[0]!.join("\n")).not.toContain("- risk: key");
  });
});

describe("curator store: layout()", () => {
  beforeEach(() => rpcMock.mockReset());

  it("returns the overlay and the house style, and null before 0106", async () => {
    rpcMock.mockResolvedValueOnce({ data: { templates: [], version: 2, overlay: RISK, house_style: "Short." }, error: null });
    const row = await store.layout();
    expect(row?.houseStyle).toBe("Short.");
    expect(row?.overlay.shelves?.[0]?.id).toBe("risk");
    rpcMock.mockResolvedValueOnce({ data: null, error: { code: "PGRST202", message: "not found" } });
    expect(await store.layout()).toBeNull();
    rpcMock.mockResolvedValueOnce({ data: null, error: { code: "XX000", message: "down" } });
    await expect(store.layout()).rejects.toThrow();
  });
});

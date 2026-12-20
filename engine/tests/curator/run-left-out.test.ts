import { describe, expect, it, vi } from "vitest";

// curateItem is replaced so the test controls what the curator left out.
const curateItem = vi.fn();
vi.mock("../../src/curator/curate.js", async (importOriginal) => {
  const real = await importOriginal<typeof import("../../src/curator/curate.js")>();
  return { ...real, curateItem: (...args: unknown[]) => curateItem(...args) };
});

const { runTick } = await import("../../src/curator/run.js");
const { StoreError } = await import("../../src/curator/store.js");
const { fakeStore, item, modelSaying } = await import("./fixtures.js");

const embed = vi.fn().mockResolvedValue(Array(384).fill(0.01));

function setup() {
  const f = fakeStore();
  const makeModel = vi.fn().mockReturnValue(modelSaying({ updates: [], new_pages: [] }));
  return { f, deps: { store: f.store, embed, makeModel, now: () => new Date("2026-11-19T12:00:00Z") } };
}

describe("runTick: the curator's left-out reasons are kept per item", () => {
  it("stores every left-out and repaired line for the item", async () => {
    const { f, deps } = setup();
    curateItem.mockResolvedValueOnce({
      outcome: "applied", pages: [], queued: 0,
      dropped: ['new page "org:northwind": left out: bulk or marketing mail makes no new page'],
      repaired: ['append-bullet in "Timeline": the sending clause was dropped'],
    });
    f.store.claim.mockResolvedValueOnce([item({ id: "item-acme" })]);
    const stats = await runTick("tick", deps);
    expect(f.store.leftOut).toHaveBeenCalledWith(
      "item-acme",
      ['new page "org:northwind": left out: bulk or marketing mail makes no new page'],
      ['append-bullet in "Timeline": the sending clause was dropped'],
    );
    expect(stats).toMatchObject({ reply_parts_dropped: 1, reply_parts_repaired: 1 });
  });

  it("records empty lists when nothing was left out, so an old run's reasons do not linger", async () => {
    const { f, deps } = setup();
    curateItem.mockResolvedValueOnce({ outcome: "applied", pages: [], queued: 0 });
    f.store.claim.mockResolvedValueOnce([item({ id: "item-clean" })]);
    await runTick("tick", deps);
    expect(f.store.leftOut).toHaveBeenCalledWith("item-clean", [], []);
  });

  it("a failure to store the reasons never fails the item", async () => {
    const { f, deps } = setup();
    curateItem.mockResolvedValueOnce({ outcome: "applied", pages: [], queued: 0, dropped: ["x"] });
    f.store.leftOut.mockRejectedValueOnce(new StoreError("curator_left_out_record", "XX000", "boom"));
    f.store.claim.mockResolvedValueOnce([item({ id: "item-a" })]);
    const stats = await runTick("tick", deps);
    expect(stats).toMatchObject({ items: 1, applied: 1 });
    expect(stats?.["failed"]).toBeUndefined();
    expect(f.store.done).not.toHaveBeenCalledWith("item-a", "failed", expect.anything(), expect.anything());
  });
});

import { beforeEach, describe, expect, it, vi } from "vitest";

const rpcMock = vi.fn();

vi.mock("../../src/db.js", () => ({
  db: () => ({ rpc: (fn: string, args: unknown) => ({ abortSignal: () => rpcMock(fn, args) }) }),
}));

const { liveStore, AppMissingFunctionError } = await import("../../src/app/store.js");

const QUERY = { drawer: "people", query: null, topic: null, sort: "updated", desc: true, offset: 0, limit: 50, unchecked: false } as const;

beforeEach(() => rpcMock.mockReset());

describe("the shelf list call", () => {
  it("sends the same eight named arguments as before when the filter is off", async () => {
    rpcMock.mockResolvedValue({ data: { total: 0, rows: [] }, error: null });
    await liveStore.drawerPages("a@example.com", QUERY);
    const args = rpcMock.mock.calls[0]?.[1] as Record<string, unknown>;
    expect(Object.keys(args).sort()).toEqual(["p_desc", "p_drawer", "p_email", "p_limit", "p_offset", "p_query", "p_sort", "p_topic"]);
    expect(args).not.toHaveProperty("p_unchecked");
  });

  it("sends p_unchecked only when the filter is on", async () => {
    rpcMock.mockResolvedValue({ data: { total: 0, rows: [] }, error: null });
    await liveStore.drawerPages("a@example.com", { ...QUERY, unchecked: true });
    expect(rpcMock.mock.calls[0]?.[1]).toMatchObject({ p_unchecked: true });
  });

  it("an old database (function unknown) with the filter on is a missing-function error", async () => {
    rpcMock.mockResolvedValue({ data: null, error: { code: "PGRST202", message: "Could not find the function" } });
    await expect(liveStore.drawerPages("a@example.com", { ...QUERY, unchecked: true })).rejects.toBeInstanceOf(AppMissingFunctionError);
  });
});

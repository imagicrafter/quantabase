import { describe, it, expect, vi, beforeEach } from "vitest";

const rpcMock = vi.fn();

vi.mock("../../../src/supabase.js", () => ({
  supabase: { schema: () => ({ rpc: rpcMock }) },
}));

const { callerRole, clearCallerRoleCache } = await import("../../../src/tools/admin/caller-role.js");

beforeEach(() => {
  rpcMock.mockReset();
  clearCallerRoleCache();
});

describe("callerRole (the tool list, from one database call)", () => {
  it("asks once and tells administrator, member and viewer apart", async () => {
    for (const [answer, expected] of [
      ["administrator", "administrator"],
      ["reader", "member"],
      ["reviewer", "member"],
      ["viewer", "viewer"],
    ] as const) {
      clearCallerRoleCache();
      rpcMock.mockReset();
      rpcMock.mockResolvedValue({ data: answer, error: null });
      expect(await callerRole("a@example.com")).toBe(expected);
      expect(rpcMock).toHaveBeenCalledTimes(1);
      expect(rpcMock).toHaveBeenCalledWith("engine_caller_role", { p_email: "a@example.com" });
    }
  });

  it("remembers the answer for a minute, per address, then asks again", async () => {
    rpcMock.mockResolvedValue({ data: "viewer", error: null });
    expect(await callerRole("A@example.com", 1_000)).toBe("viewer");
    expect(await callerRole("a@example.com", 30_000)).toBe("viewer");
    expect(rpcMock).toHaveBeenCalledTimes(1);
    rpcMock.mockResolvedValue({ data: "reader", error: null });
    expect(await callerRole("a@example.com", 61_001)).toBe("member");
    expect(rpcMock).toHaveBeenCalledTimes(2);
  });

  it("fails closed: no answer, an error or nobody means the smallest tool list", async () => {
    rpcMock.mockResolvedValue({ data: null, error: { code: "08006", message: "down" } });
    expect(await callerRole("a@example.com")).toBe("viewer");
    rpcMock.mockRejectedValue(new Error("network"));
    expect(await callerRole("b@example.com")).toBe("viewer");
    rpcMock.mockResolvedValue({ data: null, error: null });
    expect(await callerRole("c@example.com")).toBe("viewer");
  });

  it("an old database (before 0110) answers through admin_is_administrator, and has no viewers", async () => {
    rpcMock.mockImplementation(async (fn: string) =>
      fn === "engine_caller_role"
        ? { data: null, error: { code: "PGRST202", message: "Could not find the function" } }
        : { data: true, error: null },
    );
    expect(await callerRole("a@example.com")).toBe("administrator");
    clearCallerRoleCache();
    rpcMock.mockImplementation(async (fn: string) =>
      fn === "engine_caller_role"
        ? { data: null, error: { code: "42883", message: "function does not exist" } }
        : { data: false, error: null },
    );
    expect(await callerRole("b@example.com")).toBe("member");
  });
});

import { beforeEach, describe, expect, it, vi } from "vitest";

const rpcMock = vi.fn();

vi.mock("../../../src/supabase.js", () => ({
  supabase: { schema: () => ({ rpc: rpcMock }) },
}));

const { addAgentTool } = await import("../../../src/tools/admin/agents.js");

const CTX = { sub: "sub-admin", email: "admin-a@example.com" };
const CALLER = { kind: "mcp", principal: "sub-admin" };
const CODE = "0123456789abcdef0123456789abcdef";
const CLIENT = "0123456789abcdef0123456789abcdef.access";
const ARGS = { handle: "craft", display_name: "Craft agent", cf_client_id: CLIENT };
const RPC_ARGS = { p_caller: CALLER, p_handle: "craft", p_display_name: "Craft agent", p_client_id: CLIENT };

beforeEach(() => rpcMock.mockReset());

describe("admin_add_agent", () => {
  it("is administrators only and says what an agent can and cannot do", () => {
    expect(addAgentTool.name).toBe("admin_add_agent");
    expect(addAgentTool.description).toContain("Administrators only");
    expect(addAgentTool.description).toContain("never write");
  });

  it("previews without a code, applies with one, as the MCP caller", async () => {
    rpcMock.mockResolvedValueOnce({ data: { preview: "Add the agent login.", confirm_code: CODE }, error: null });
    expect(await addAgentTool.run(ARGS, CTX)).toMatchObject({ status: "confirmation_required", confirm_code: CODE });
    expect(rpcMock).toHaveBeenCalledWith("admin_agent_add_preview", RPC_ARGS);

    rpcMock.mockResolvedValueOnce({ data: { applied: true, summary: "Added." }, error: null });
    expect(await addAgentTool.run({ ...ARGS, confirm_code: CODE }, CTX)).toMatchObject({ status: "applied" });
    expect(rpcMock).toHaveBeenLastCalledWith("admin_agent_add_apply", { ...RPC_ARGS, p_code: CODE });
  });

  it("refuses a bad handle or client id before the database", async () => {
    await expect(addAgentTool.run({ ...ARGS, handle: "Craft Agent" }, CTX)).rejects.toThrow();
    await expect(addAgentTool.run({ ...ARGS, cf_client_id: "secret-value" }, CTX)).rejects.toThrow();
    expect(rpcMock).not.toHaveBeenCalled();
  });
});

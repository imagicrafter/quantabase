import { beforeEach, describe, expect, it, vi } from "vitest";

const rpcMock = vi.fn();

vi.mock("../../../src/supabase.js", () => ({
  supabase: { schema: () => ({ rpc: rpcMock }) },
}));

const { ruleTools } = await import("../../../src/tools/admin/rules.js");

const CTX = { sub: "sub-admin", email: "admin-a@example.com" };
const CALLER = { kind: "mcp", principal: "sub-admin" };
const CODE = "0123456789abcdef0123456789abcdef";
const RULE = "00000000-0000-4000-8000-0000000000f1";

function tool(name: string) {
  const found = ruleTools.find((t) => t.name === name);
  if (!found) throw new Error(`no tool ${name}`);
  return found;
}

beforeEach(() => rpcMock.mockReset());

describe("page rule tools: the set", () => {
  it("is three administrators-only tools", () => {
    expect(ruleTools.map((t) => t.name)).toEqual(["admin_list_page_rules", "admin_add_page_rule", "admin_delete_page_rule"]);
    for (const t of ruleTools) expect(t.description).toContain("Administrators only");
  });
});

describe("admin_list_page_rules", () => {
  it("reads the rules as the signed-in MCP caller", async () => {
    const rules = [{ id: RULE, drawer: null, rule: "Short bullets", origin: "owner", held: false }];
    rpcMock.mockResolvedValue({ data: rules, error: null });
    expect(await tool("admin_list_page_rules").run({}, CTX)).toEqual({ rules });
    expect(rpcMock).toHaveBeenCalledWith("admin_page_rules", { p_caller: CALLER });
  });

  it("refuses arguments, so the caller cannot be set by the model", async () => {
    await expect(tool("admin_list_page_rules").run({ p_caller: { kind: "app" } }, CTX)).rejects.toThrow();
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("maps 42501 to forbidden", async () => {
    rpcMock.mockResolvedValue({ data: null, error: { code: "42501", message: "permission denied" } });
    await expect(tool("admin_list_page_rules").run({}, CTX)).rejects.toMatchObject({ code: "forbidden" });
  });
});

describe("admin_add_page_rule", () => {
  it("previews without a code, applies with one, as the MCP caller", async () => {
    rpcMock.mockResolvedValueOnce({ data: { preview: "Will remember.", confirm_code: CODE }, error: null });
    expect(await tool("admin_add_page_rule").run({ rule: " Short bullets ", rule_scope: "projects" }, CTX))
      .toMatchObject({ status: "confirmation_required", confirm_code: CODE });
    expect(rpcMock).toHaveBeenCalledWith("admin_page_rule_add_preview", { p_caller: CALLER, p_rule: "Short bullets", p_rule_scope: "projects" });

    rpcMock.mockResolvedValueOnce({ data: { applied: true, summary: "Saved." }, error: null });
    expect(await tool("admin_add_page_rule").run({ rule: "Short bullets", rule_scope: "projects", confirm_code: CODE }, CTX))
      .toMatchObject({ status: "applied", summary: "Saved." });
    expect(rpcMock).toHaveBeenLastCalledWith("admin_page_rule_add_apply", { p_caller: CALLER, p_rule: "Short bullets", p_rule_scope: "projects", p_code: CODE });
  });

  it.each([
    [{ rule: "ab", rule_scope: "all" }],
    [{ rule: "x".repeat(301), rule_scope: "all" }],
    [{ rule: "Short bullets", rule_scope: "none" }],
    [{ rule: "Short bullets", rule_scope: "Not A Drawer" }],
    [{ rule: "Short bullets" }],
    [{ rule: "Short bullets", rule_scope: "all", confirm_code: "yes" }],
  ])("refuses %j before any database call", async (input) => {
    await expect(tool("admin_add_page_rule").run(input, CTX)).rejects.toThrow();
    expect(rpcMock).not.toHaveBeenCalled();
  });
});

describe("admin_delete_page_rule", () => {
  it("previews and applies by rule id", async () => {
    rpcMock.mockResolvedValueOnce({ data: { preview: "Will forget.", confirm_code: CODE }, error: null });
    await tool("admin_delete_page_rule").run({ rule_id: RULE }, CTX);
    expect(rpcMock).toHaveBeenCalledWith("admin_page_rule_delete_preview", { p_caller: CALLER, p_rule_id: RULE });
    rpcMock.mockResolvedValueOnce({ data: { applied: true, summary: "Gone." }, error: null });
    await tool("admin_delete_page_rule").run({ rule_id: RULE, confirm_code: CODE }, CTX);
    expect(rpcMock).toHaveBeenLastCalledWith("admin_page_rule_delete_apply", { p_caller: CALLER, p_rule_id: RULE, p_code: CODE });
  });

  it("refuses a rule id that is not a uuid", async () => {
    await expect(tool("admin_delete_page_rule").run({ rule_id: "1; drop" }, CTX)).rejects.toThrow();
    expect(rpcMock).not.toHaveBeenCalled();
  });
});

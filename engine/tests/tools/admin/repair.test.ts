import { describe, it, expect, vi, beforeEach } from "vitest";

const rpcMock = vi.fn();

vi.mock("../../../src/supabase.js", () => ({
  supabase: { schema: () => ({ rpc: rpcMock }) },
}));

const { repairTools, makeRefetchMeetingTool } = await import(
  "../../../src/tools/admin/repair.js"
);
const { NEXT_STEP } = await import("../../../src/tools/admin/rpc.js");

const CTX = { sub: "sub-admin", email: "admin-a@example.com" };
const CALLER = { kind: "mcp", principal: "sub-admin" };
const CODE = "0123456789abcdef0123456789abcdef";
const PAGE = "00000000-0000-4000-8000-0000000000d1";
const ITEM = "00000000-0000-4000-8000-0000000000e1";
const ACCOUNT = "00000000-0000-4000-8000-0000000000a1";

function tool(name: string) {
  const found = repairTools.find((t) => t.name === name);
  if (!found) throw new Error(`no tool ${name}`);
  return found;
}

type Case = {
  name: string;
  fn: string;
  input: Record<string, unknown>;
  args: Record<string, unknown>;
};

const CASES: Case[] = [
  {
    name: "admin_delete_page",
    fn: "admin_page_delete",
    input: { page_id: PAGE },
    args: { p_page_id: PAGE },
  },
  {
    name: "admin_restore_page",
    fn: "admin_page_restore",
    input: { page_id: PAGE },
    args: { p_page_id: PAGE },
  },
  {
    name: "admin_recurate_item",
    fn: "admin_item_recurate",
    input: { item_id: ITEM, reason: " Bullets stacked ", rule_scope: "project" },
    args: { p_item_id: ITEM, p_reason: "Bullets stacked", p_rule_scope: "project" },
  },
  {
    name: "admin_refetch_meeting",
    fn: "admin_meeting_refetch",
    input: { meeting_id: "mtg-7", reason: "Transcript was half done", rule_scope: "none" },
    args: {
      p_meeting_id: "mtg-7",
      p_account_id: null,
      p_reason: "Transcript was half done",
      p_rule_scope: "none",
    },
  },
];

describe("repair tools: the set", () => {
  it("is five tools, each marked administrators only", () => {
    expect(repairTools.map((t) => t.name)).toEqual([
      "admin_delete_page",
      "admin_restore_page",
      "admin_recurate_item",
      "admin_refetch_meeting",
      "admin_item_left_out",
    ]);
    for (const t of repairTools) {
      expect(t.description).toContain("Administrators only");
    }
  });

  it("every changing tool tells the model never to invent or reuse a code", () => {
    for (const c of CASES) {
      expect(tool(c.name).description).toContain(
        "Never invent, guess or reuse a confirmation code",
      );
      expect(Object.keys(tool(c.name).shape)).toContain("confirm_code");
    }
  });
});

describe.each(CASES)("$name", ({ name, fn, input, args }) => {
  beforeEach(() => rpcMock.mockReset());

  it("without a code: previews as the signed-in MCP caller", async () => {
    rpcMock.mockResolvedValue({
      data: { preview: "What will change.", confirm_code: CODE },
      error: null,
    });
    const result = await tool(name).run(input, CTX);

    expect(rpcMock).toHaveBeenCalledTimes(1);
    expect(rpcMock).toHaveBeenCalledWith(`${fn}_preview`, {
      p_caller: CALLER,
      ...args,
    });
    expect(result).toMatchObject({
      status: "confirmation_required",
      preview: "What will change.",
      confirm_code: CODE,
      next_step: NEXT_STEP,
    });
  });

  it("with a code: applies with the same arguments plus the code", async () => {
    rpcMock.mockResolvedValue({
      data: {
        applied: true,
        summary: "Done.",
        account_id: ACCOUNT,
        meeting_id: "mtg-7",
      },
      error: null,
    });
    const run =
      name === "admin_refetch_meeting"
        ? makeRefetchMeetingTool(() => undefined).run
        : tool(name).run;
    const result = await run({ ...input, confirm_code: CODE }, CTX);

    expect(rpcMock).toHaveBeenCalledTimes(1);
    expect(rpcMock).toHaveBeenCalledWith(`${fn}_apply`, {
      p_caller: CALLER,
      ...args,
      p_code: CODE,
    });
    expect(result).toMatchObject({ status: "applied", summary: "Done." });
  });

  it("maps 42501 to forbidden without passing on database text", async () => {
    rpcMock.mockResolvedValue({
      data: null,
      error: { code: "42501", message: "permission denied for function x" },
    });
    await expect(tool(name).run(input, CTX)).rejects.toMatchObject({
      code: "forbidden",
      message: "Administrators only",
    });
  });

  it("passes on a guard's message", async () => {
    rpcMock.mockResolvedValue({
      data: null,
      error: { code: "KB001", message: "this meeting is being fetched now" },
    });
    await expect(tool(name).run(input, CTX)).rejects.toMatchObject({
      code: "forbidden",
      message: "this meeting is being fetched now",
    });
  });

  it("refuses unknown arguments, so the caller cannot be set by the model", async () => {
    await expect(
      tool(name).run({ ...input, p_caller: { kind: "app" } }, CTX),
    ).rejects.toThrow();
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("refuses a code that is not in the preview's shape", async () => {
    await expect(
      tool(name).run({ ...input, confirm_code: "yes" }, CTX),
    ).rejects.toThrow();
    expect(rpcMock).not.toHaveBeenCalled();
  });
});

describe("ids are checked before any database call", () => {
  beforeEach(() => rpcMock.mockReset());

  it.each([
    ["admin_delete_page", { page_id: "not-a-uuid" }],
    ["admin_recurate_item", { item_id: "1; drop table x" }],
    ["admin_item_left_out", { item_id: "" }],
    ["admin_refetch_meeting", { meeting_id: "bad id!", reason: "abc", rule_scope: "none" }],
    ["admin_refetch_meeting", { meeting_id: "mtg-7", account_id: "acct", reason: "abc", rule_scope: "none" }],
    ["admin_recurate_item", { item_id: ITEM, rule_scope: "none" }],
    ["admin_recurate_item", { item_id: ITEM, reason: "ab", rule_scope: "none" }],
    ["admin_recurate_item", { item_id: ITEM, reason: "x".repeat(301), rule_scope: "none" }],
    ["admin_recurate_item", { item_id: ITEM, reason: "bullets stacked" }],
    ["admin_recurate_item", { item_id: ITEM, reason: "bullets stacked", rule_scope: "Not A Drawer" }],
  ])("%s refuses %j", async (name, input) => {
    await expect(tool(name).run(input, CTX)).rejects.toThrow();
    expect(rpcMock).not.toHaveBeenCalled();
  });
});

describe("admin_refetch_meeting", () => {
  beforeEach(() => rpcMock.mockReset());

  it("passes the account when given", async () => {
    rpcMock.mockResolvedValue({
      data: { preview: "x", confirm_code: CODE },
      error: null,
    });
    await tool("admin_refetch_meeting").run(
      { meeting_id: "mtg-8", account_id: ACCOUNT, reason: "abc", rule_scope: "all" },
      CTX,
    );
    expect(rpcMock).toHaveBeenCalledWith("admin_meeting_refetch_preview", {
      p_caller: CALLER,
      p_meeting_id: "mtg-8",
      p_account_id: ACCOUNT,
      p_reason: "abc",
      p_rule_scope: "all",
    });
  });

  it("after apply, starts the fetch for the account and meeting the database returned", async () => {
    rpcMock.mockResolvedValue({
      data: {
        applied: true,
        summary: "Done.",
        account_id: ACCOUNT,
        meeting_id: "mtg-8",
      },
      error: null,
    });
    const start = vi.fn();
    const result = await makeRefetchMeetingTool(start).run(
      { meeting_id: "mtg-8", reason: "abc", rule_scope: "none", confirm_code: CODE },
      CTX,
    );
    expect(start).toHaveBeenCalledTimes(1);
    expect(start).toHaveBeenCalledWith(ACCOUNT, "mtg-8");
    expect(result).toMatchObject({ status: "applied", fetch_started: true });
  });

  it("a preview never starts a fetch", async () => {
    rpcMock.mockResolvedValue({
      data: { preview: "x", confirm_code: CODE },
      error: null,
    });
    const start = vi.fn();
    await makeRefetchMeetingTool(start).run(
      { meeting_id: "mtg-8", reason: "abc", rule_scope: "none" },
      CTX,
    );
    expect(start).not.toHaveBeenCalled();
  });

  it("fails closed when apply does not say which meeting to fetch", async () => {
    rpcMock.mockResolvedValue({
      data: { applied: true, summary: "Done." },
      error: null,
    });
    const start = vi.fn();
    await expect(
      makeRefetchMeetingTool(start).run(
        { meeting_id: "mtg-8", reason: "abc", rule_scope: "none", confirm_code: CODE },
        CTX,
      ),
    ).rejects.toMatchObject({ code: "internal_error" });
    expect(start).not.toHaveBeenCalled();
  });
});

describe("admin_item_left_out", () => {
  beforeEach(() => rpcMock.mockReset());

  it("reads the curator's reasons as the signed-in MCP caller", async () => {
    const answer = {
      item: { id: ITEM, outcome: "applied" },
      left_out: ["a line"],
      repaired: [],
      uncertain: [],
    };
    rpcMock.mockResolvedValue({ data: answer, error: null });
    const result = await tool("admin_item_left_out").run(
      { item_id: ITEM },
      CTX,
    );
    expect(rpcMock).toHaveBeenCalledWith("admin_item_left_out", {
      p_caller: CALLER,
      p_item_id: ITEM,
    });
    expect(result).toEqual(answer);
  });
});

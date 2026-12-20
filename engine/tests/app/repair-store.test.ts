import { beforeEach, describe, expect, it, vi } from "vitest";

const rpcMock = vi.fn();

vi.mock("../../src/supabase.js", () => ({
  supabase: { schema: () => ({ rpc: rpcMock }) },
}));

const { makeRepairStore } = await import("../../src/app/repair-store.js");

const OWNER = "owner@example.com";
const APP = { kind: "app", principal: OWNER };
const CODE = "0123456789abcdef0123456789abcdef";
const ITEM = "00000000-0000-4000-8000-0000000000e1";
const ACCOUNT = "00000000-0000-4000-8000-0000000000a1";

beforeEach(() => rpcMock.mockReset());

describe("the Repair screen's store", () => {
  it("calls as the signed-in app user", async () => {
    rpcMock.mockResolvedValue({ data: [], error: null });
    await makeRepairStore(vi.fn()).rules(OWNER);
    expect(rpcMock).toHaveBeenCalledWith("admin_page_rules", { p_caller: APP });
    rpcMock.mockResolvedValue({ data: { preview: "x", confirm_code: CODE }, error: null });
    await makeRepairStore(vi.fn()).rebuildItem(OWNER, ITEM, "Bullets stacked", "all");
    expect(rpcMock).toHaveBeenLastCalledWith("admin_item_recurate_preview", { p_caller: APP, p_item_id: ITEM, p_reason: "Bullets stacked", p_rule_scope: "all" });
  });

  it("starts the Fireflies fetch only after a refetch is applied", async () => {
    const start = vi.fn();
    const store = makeRepairStore(start);
    rpcMock.mockResolvedValue({ data: { preview: "x", confirm_code: CODE }, error: null });
    await store.refetchMeeting(OWNER, "mtg-7", null, "Half done", "none");
    expect(start).not.toHaveBeenCalled();
    rpcMock.mockResolvedValue({ data: { applied: true, summary: "Reset.", account_id: ACCOUNT, meeting_id: "mtg-7" }, error: null });
    await store.refetchMeeting(OWNER, "mtg-7", null, "Half done", "none", CODE);
    expect(start).toHaveBeenCalledWith(ACCOUNT, "mtg-7");
  });
});

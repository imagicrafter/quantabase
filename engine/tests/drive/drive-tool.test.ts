import { beforeEach, describe, expect, it, vi } from "vitest";

const rpcMock = vi.fn();
vi.mock("../../src/supabase.js", () => ({
  embedText: vi.fn().mockResolvedValue(Array(384).fill(0.1)),
  supabase: { schema: () => ({ rpc: rpcMock }) },
}));
const { pageTools } = await import("../../src/tools/pages/index.js");
const CTX = { sub: "sub-ann", email: "ann@example.com" };
const tool = (n: string) => pageTools.find((t) => t.name === n)!;
const CARD = { kind: "drive-file", file_id: "FILEID00001", name: "Plan.docx", folders: ["Clients"], modified: "2026-12-10T09:00:00Z", owner: "alice@example.com" };

beforeEach(() => {
  rpcMock.mockReset();
  rpcMock.mockResolvedValue({ data: { id: "s1", version: 1, status: "new" }, error: null });
});

describe("record_source_item with a Drive card", () => {
  it("accepts a card with no body, and stores the rendered line and the card", async () => {
    await tool("record_source_item").run({ source: "drive", source_id: "FILEID00001", card: CARD }, CTX);
    const sent = rpcMock.mock.calls[0]![1].p_item;
    expect(sent.title).toBe("Plan.docx");
    expect(sent.body).toBe("Drive file: Plan.docx | Clients | modified 2026-12-10 | https://drive.google.com/open?id=FILEID00001");
    expect(sent.metadata.card.file_id).toBe("FILEID00001");
    expect(sent.card).toBeUndefined();
  });

  it("ignores any body sent with a card", async () => {
    await tool("record_source_item").run({ source: "drive", source_id: "FILEID00001", body: "WHOLE FILE TEXT", card: CARD }, CTX);
    expect(JSON.stringify(rpcMock.mock.calls[0]![1])).not.toContain("WHOLE FILE TEXT");
  });

  it("refuses a card for any source but Drive", async () => {
    await expect(tool("record_source_item").run({ source: "gmail", source_id: "m", card: CARD }, CTX)).rejects.toThrow(/Drive/);
  });

  it("refuses a bad file id", async () => {
    await expect(tool("record_source_item").run({ source: "drive", source_id: "x", card: { ...CARD, file_id: "../x" } }, CTX)).rejects.toThrow();
  });

  it("does not return text, only id, version and status", async () => {
    const out = await tool("record_source_item").run({ source: "drive", source_id: "FILEID00001", card: CARD }, CTX);
    expect(out).toEqual({ id: "s1", version: 1, status: "new" });
  });
});

describe("an old plugin (Drive body, no card) against this Engine", () => {
  it("still records, with its own body and no card in metadata", async () => {
    const out = await tool("record_source_item").run({ source: "drive", source_id: "FILEID00001", title: "Plan", body: "the file text" }, CTX);
    expect(out).toEqual({ id: "s1", version: 1, status: "new" });
    const sent = rpcMock.mock.calls[0]![1].p_item;
    expect(sent.body).toBe("the file text");
    expect(sent.metadata?.card).toBeUndefined();
  });

  it("describes the card path in plain words", () => {
    expect(tool("record_source_item").description).toMatch(/For Drive, send `card` and no file text/);
    const field = (tool("record_source_item").shape as Record<string, { description?: string }>)["card"];
    expect(field?.description).toMatch(/no file text/i);
  });
});

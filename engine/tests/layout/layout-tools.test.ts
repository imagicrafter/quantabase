import { beforeEach, describe, expect, it, vi } from "vitest";

const rpcMock = vi.fn();
vi.mock("../../src/supabase.js", () => ({ embedText: vi.fn(), supabase: { schema: () => ({ rpc: rpcMock }) } }));

const { layoutTools } = await import("../../src/tools/admin/layout.js");
const { _setLayoutForTests } = await import("../../src/entities/layout-store.js");
const { fakeLayoutDb } = await import("./fake-db.js");
const { describeChanges } = await import("../../src/entities/layout-diff.js");
const { entitySchema } = await import("../../src/entities/templates.js");

/** The owner's tools call the same service as the screen. Fiction only. */

const CTX = { sub: "sub-ona", email: "ona@quillhaven.example" };
const tool = (n: string) => layoutTools.find((t) => t.name === n)!;
const RISKS = { shelves: [{ id: "risks", label: "Risks", fields: [], sections: ["Summary"], list_views: [] }] };

let db = fakeLayoutDb();
beforeEach(() => {
  rpcMock.mockReset();
  db = fakeLayoutDb();
  _setLayoutForTests({ reader: async () => ({ templates: [], version: 0, overlay: {}, houseStyle: "", supported: true }) });
  // The database answers as the fake does, whoever asks; the identity is the sub.
  rpcMock.mockImplementation(async (fn: string, args: Record<string, unknown>) => {
    const call = ({ admin_layout_get: "get", engine_layout_usage: "usage", admin_layout_version_get: "version", admin_layout_apply: "apply", admin_layout_restore: "restore" } as Record<string, "get">)[fn]!;
    if (fn !== "engine_layout_usage") expect(args["p_caller"]).toEqual({ kind: "mcp", principal: "sub-ona" });
    try {
      return { data: await db.rpc(call, { layout: args["p_layout"], house_style: args["p_house_style"], expected_version: args["p_expected_version"], note: args["p_note"], version: args["p_version"] }), error: null };
    } catch (e) {
      const m = e instanceof Error ? e.message : "";
      return { data: null, error: { code: e.constructor.name === "AppDeniedError" ? "42501" : "22023", message: m } };
    }
  });
});

describe("the layout tools", () => {
  it("are four, each for administrators and saying changes are the owner's", () => {
    expect(layoutTools.map((t) => t.name)).toEqual(["admin_layout_get", "admin_layout_preview", "admin_layout_apply", "admin_layout_restore"]);
    for (const t of layoutTools) expect(t.description).toContain("Administrators only");
    expect(tool("admin_layout_apply").description).toContain("Engine owner");
    expect(tool("admin_layout_preview").description).toContain("Changes nothing");
  });

  it("get lists every shelf with its fields and sections, and the history", async () => {
    const out = (await tool("admin_layout_get").run({}, CTX)) as { version: number; is_owner: boolean; shelves: { id: string; fields: unknown[] }[] };
    expect(out.version).toBe(0);
    expect(out.is_owner).toBe(true);
    expect(out.shelves.map((s) => s.id)).toContain("projects");
  });

  it("preview changes nothing and says what would change in plain words", async () => {
    const out = (await tool("admin_layout_preview").run({ layout: RISKS }, CTX)) as { version: number; can_apply: boolean; changes: string[]; problems: string[] };
    expect(out).toMatchObject({ version: 0, can_apply: true, changes: ["New shelf: Risks"], problems: [] });
    expect(db.versions).toEqual([]);
    const bad = (await tool("admin_layout_preview").run({ layout: { shelves: [{ ...RISKS.shelves[0], id: "pages" }] } }, CTX)) as { can_apply: boolean; problems: string[] };
    expect(bad.can_apply).toBe(false);
    expect(bad.problems[0]).toContain("a word the app uses");
    await expect(tool("admin_layout_preview").run({}, CTX)).rejects.toThrow();
    await expect(tool("admin_layout_preview").run({ layout: RISKS, restore_version: 1 }, CTX)).rejects.toThrow();
  });

  it("apply needs the version the preview returned; a stale one is refused", async () => {
    expect(await tool("admin_layout_apply").run({ layout: RISKS, expected_version: 0, note: "first" }, CTX)).toEqual({ status: "applied", version: 1, changed: true });
    await expect(tool("admin_layout_apply").run({ layout: {}, expected_version: 0 }, CTX)).rejects.toMatchObject({ code: "invalid_argument", message: expect.stringContaining("changed since you opened it") });
    await expect(tool("admin_layout_apply").run({ layout: RISKS }, CTX)).rejects.toThrow();
  });

  it("apply refuses a layout the checks refuse, saying why, and stores nothing", async () => {
    const bad = { shelves: [{ ...RISKS.shelves[0], id: "people" }] };
    await expect(tool("admin_layout_apply").run({ layout: bad, expected_version: 0 }, CTX)).rejects.toMatchObject({ code: "invalid_argument", message: expect.stringContaining("already a shelf or a key prefix") });
    expect(db.versions).toEqual([]);
  });

  it("a person who is not the owner is refused by the database (forbidden)", async () => {
    db.state.owner = false;
    await expect(tool("admin_layout_apply").run({ layout: RISKS, expected_version: 0 }, CTX)).rejects.toMatchObject({ code: "forbidden", message: "Only the Engine owner can change the layout." });
    const seen = (await tool("admin_layout_preview").run({ layout: RISKS }, CTX)) as { can_apply: boolean };
    expect(seen.can_apply).toBe(false);
  });

  it("restore previews and brings back an earlier version as a new one", async () => {
    await tool("admin_layout_apply").run({ layout: RISKS, expected_version: 0 }, CTX);
    await tool("admin_layout_apply").run({ layout: {}, expected_version: 1 }, CTX);
    const seen = (await tool("admin_layout_preview").run({ restore_version: 1 }, CTX)) as { version: number; changes: string[] };
    expect(seen).toMatchObject({ version: 2, changes: ["New shelf: Risks"] });
    expect(await tool("admin_layout_restore").run({ version: 1, expected_version: 2 }, CTX)).toMatchObject({ status: "applied", version: 3 });
  });

  it("a call that changes only the house style note works, and get returns the note", async () => {
    const seen = (await tool("admin_layout_preview").run({ house_style: "Short sentences. Plain words." }, CTX)) as { version: number; can_apply: boolean; changes: string[] };
    expect(seen).toMatchObject({ version: 0, can_apply: true, changes: ["New house style note"] });
    expect(db.versions).toEqual([]);
    expect(await tool("admin_layout_apply").run({ house_style: "Short sentences. Plain words.", expected_version: 0 }, CTX)).toEqual({ status: "applied", version: 1, changed: true });
    expect(db.versions[0]).toMatchObject({ layout: {}, house_style: "Short sentences. Plain words.", note: "house style note" });
    const got = (await tool("admin_layout_get").run({}, CTX)) as { house_style: string };
    expect(got.house_style).toBe("Short sentences. Plain words.");
    // A later layout change keeps the note; an empty string removes it.
    await tool("admin_layout_apply").run({ layout: RISKS, expected_version: 1 }, CTX);
    expect(db.versions[1]?.house_style).toBe("Short sentences. Plain words.");
    await tool("admin_layout_apply").run({ house_style: "", expected_version: 2 }, CTX);
    expect(db.versions[2]?.house_style).toBe("");
  });

  it("refuses a note that is too long or has markup, and one call with nothing to change", async () => {
    const bad = (await tool("admin_layout_preview").run({ house_style: "x".repeat(601) }, CTX).catch((e: Error) => e)) as Error | { problems: string[] };
    expect(bad).toBeInstanceOf(Error);
    const markup = (await tool("admin_layout_preview").run({ house_style: "<b>hi" }, CTX)) as { problems: string[]; can_apply: boolean };
    expect(markup.can_apply).toBe(false);
    expect(markup.problems[0]).toContain("plain words");
    await expect(tool("admin_layout_apply").run({ expected_version: 0 }, CTX)).rejects.toThrow();
  });

  it("before 0106/0107 it says a database update is needed", async () => {
    rpcMock.mockResolvedValue({ data: null, error: { code: "PGRST202", message: "not found" } });
    await expect(tool("admin_layout_get").run({}, CTX)).rejects.toMatchObject({ message: "A database update is needed before layouts work." });
  });
});

describe("describeChanges, in people's words", () => {
  const shipped = entitySchema([]);
  it("names each kind of change", () => {
    const after = {
      shelves: RISKS.shelves,
      edits: { projects: { label: "Jobs", add_fields: [{ name: "budget", kind: "number" as const, label: "Budget" }], hide_sections: ["Scope"], add_sections: [{ name: "Risks" }], field_labels: { next_step: "What next" } } },
    };
    expect(describeChanges(shipped, {}, after)).toEqual([
      "New shelf: Risks",
      "Projects: now called Jobs",
      "Jobs: new field Budget",
      'Jobs: the field Next step now shows as "What next"',
      "Jobs: new section Risks",
      "Jobs: Scope hidden from new writing",
    ]);
    expect(describeChanges(shipped, after, {})).toContain("Shelf removed: Risks");
    expect(describeChanges(shipped, after, after)).toEqual([]);
  });
});

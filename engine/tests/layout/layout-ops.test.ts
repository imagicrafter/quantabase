import { describe, expect, it } from "vitest";
import { effectiveLayout } from "../../src/entities/layout.js";
import { layoutProblems, NO_USAGE } from "../../src/entities/layout-check.js";
import { applyOp, slugOf, type Op, type OpResult } from "../../src/entities/layout-ops.js";
import type { Overlay } from "../../src/entities/layout-schema.js";
import { entitySchema } from "../../src/entities/templates.js";
import { ICON_NAMES } from "../../src/app/icons.js";

/** One form at a time, turned into the next layout. Fiction only. */

const shipped = entitySchema([]);
const run = (overlay: Overlay, op: Op, shelf: string, form: Record<string, string> = {}): OpResult => applyOp(shipped, overlay, op, shelf, form);
const ok = (r: OpResult): Overlay => {
  if (!r.ok) throw new Error(r.errors.join("; "));
  return r.overlay;
};
const problems = (next: Overlay, previous: Overlay = {}) => layoutProblems({ shipped, previous, next, usage: NO_USAGE, icons: ICON_NAMES });
const SHELF = { id: "risks", label: "Risks", when: "Something that could go wrong.", sections: "Summary\nMitigation", icon: "flag" };

describe("slugOf", () => {
  it("makes a stored name from what a person typed", () => {
    expect(slugOf("Project budget")).toBe("project_budget");
    expect(slugOf("  Impact! ")).toBe("impact");
    expect(slugOf("2024 plan")).toBe("");
    expect(slugOf("***")).toBe("");
  });
});

describe("a new shelf", () => {
  it("is added with its sections, one per line, and passes every check", () => {
    const next = ok(run({}, "add-shelf", "", SHELF));
    expect(next.shelves?.[0]).toMatchObject({ id: "risks", label: "Risks", icon: "flag", when: "Something that could go wrong.", sections: ["Summary", "Mitigation"], fields: [], list_views: [] });
    expect(problems(next)).toEqual([]);
  });

  it("says in plain words what is wrong, and never half-builds", () => {
    expect(run({}, "add-shelf", "", { ...SHELF, id: "Risk 2" })).toMatchObject({ ok: false, errors: [expect.stringContaining("lower-case letters or hyphens")] });
    expect(run({}, "add-shelf", "", { ...SHELF, label: "" })).toMatchObject({ ok: false });
    expect(run({}, "add-shelf", "", { ...SHELF, label: "<b>Risks</b>" })).toMatchObject({ ok: false });
    expect(run({}, "add-shelf", "", { ...SHELF, sections: "" })).toMatchObject({ ok: false, errors: ["A shelf needs at least one section."] });
    expect(run({}, "add-shelf", "", { ...SHELF, when: "x".repeat(201) })).toMatchObject({ ok: false });
  });

  it("is refused by the check when the id is taken, with the reason", () => {
    expect(problems(ok(run({}, "add-shelf", "", { ...SHELF, id: "people" })))[0]).toContain("already a shelf or a key prefix");
    expect(problems(ok(run({}, "add-shelf", "", { ...SHELF, id: "pages" })))[0]).toContain("a word the app uses");
  });

  it("can be removed, and then it and its changes are gone", () => {
    const made = ok(run({}, "add-shelf", "", SHELF));
    const more = ok(run(made, "add-field", "risks", { label: "Impact", kind: "text" }));
    expect(ok(run(more, "remove-shelf", "risks"))).toEqual({});
    expect(run({}, "remove-shelf", "people")).toMatchObject({ ok: false });
  });
});

describe("names and the when line", () => {
  it("rename a shipped shelf with an edit, and a shelf of your own in place", () => {
    expect(ok(run({}, "names", "projects", { label: "Jobs", when: "" }))).toEqual({ edits: { projects: { label: "Jobs" } } });
    const own = ok(run({}, "add-shelf", "", SHELF));
    expect(ok(run(own, "names", "risks", { label: "Danger", when: "" })).shelves?.[0]).toMatchObject({ label: "Danger" });
    expect(ok(run(own, "names", "risks", { label: "Danger", when: "" })).shelves?.[0]).not.toHaveProperty("when");
  });

  it("clearing a name goes back to the shipped one, and leaves no empty edit behind", () => {
    const named = ok(run({}, "names", "projects", { label: "Jobs", when: "" }));
    expect(ok(run(named, "names", "projects", { label: "", when: "" }))).toEqual({});
  });
});

describe("fields", () => {
  it("adds a field with a stored name made from what was typed, and a choice field with its choices", () => {
    const next = ok(run({}, "add-field", "projects", { label: "Budget", kind: "number", auto: "1" }));
    expect(next.edits?.["projects"]).toMatchObject({ add_fields: [{ name: "budget", kind: "number", label: "Budget" }], curator_auto: ["budget"] });
    const pick = ok(run(next, "add-field", "projects", { label: "Risk level", kind: "enum", choices: "low, high" }));
    expect(pick.edits?.["projects"]?.add_fields?.[1]).toEqual({ name: "risk_level", kind: "enum", label: "Risk level", values: ["low", "high"] });
    expect(problems(pick)).toEqual([]);
  });

  it("gives plain errors for a field that cannot be made", () => {
    expect(run({}, "add-field", "projects", { label: "", kind: "text" })).toMatchObject({ ok: false });
    expect(run({}, "add-field", "projects", { label: "Level", kind: "enum", choices: "" })).toMatchObject({ ok: false, errors: ["A choice field needs its choices, separated by commas."] });
    expect(run({}, "add-field", "projects", { label: "Level", kind: "wild" })).toMatchObject({ ok: false });
    expect(run({}, "add-field", "projects", { label: "2024", kind: "text" })).toMatchObject({ ok: false });
  });

  it("is refused by the check when the field is already there", () => {
    expect(problems(ok(run({}, "add-field", "projects", { label: "Status", kind: "text" })))[0]).toContain("already exists");
  });

  it("hides and shows again; an added field that is hidden really leaves the shelf", () => {
    const added = ok(run({}, "add-field", "projects", { label: "Budget", kind: "number" }));
    const hidden = ok(run(added, "hide-field", "projects", { name: "budget" }));
    expect(effectiveLayout(shipped, hidden).drawers.find((d) => d.id === "projects")?.fields.map((f) => f.name)).not.toContain("budget");
    expect(effectiveLayout(shipped, ok(run(hidden, "show-field", "projects", { name: "budget" }))).drawers.find((d) => d.id === "projects")?.fields.map((f) => f.name)).toContain("budget");
    expect(problems(ok(run({}, "hide-field", "projects", { name: "status" })))[0]).toContain("cannot be hidden");
    expect(problems(ok(run({}, "hide-field", "projects", { name: "organisation" })))[0]).toContain("cannot be hidden");
  });

  it("renames what people see, for a shipped field and for an added one", () => {
    const added = ok(run({}, "add-field", "projects", { label: "Budget", kind: "number" }));
    const next = ok(run(added, "labels", "projects", { "field.next_step": "What next", "field.budget": "Money", "field.status": "Stage" }));
    expect(next.edits?.["projects"]?.field_labels).toEqual({ next_step: "What next" });
    expect(next.edits?.["projects"]?.add_fields?.[0]?.label).toBe("Money");
    const back = ok(run(next, "labels", "projects", { "field.next_step": "" }));
    expect(back.edits?.["projects"]?.field_labels).toBeUndefined();
  });

  it("refuses a name with markup", () => {
    expect(run({}, "labels", "projects", { "field.next_step": "<script>" })).toMatchObject({ ok: false });
  });
});

describe("sections", () => {
  it("adds one after another, moves it, and hides a shipped one", () => {
    const next = ok(run({}, "add-section", "projects", { name: "Risks", after: "Scope" }));
    const sections = (o: Overlay) => effectiveLayout(shipped, o).drawers.find((d) => d.id === "projects")?.sections;
    expect(sections(next)?.slice(0, 3)).toEqual(["Summary", "Scope", "Risks"]);
    expect(sections(ok(run(next, "section-up", "projects", { name: "Risks" })))?.slice(0, 3)).toEqual(["Summary", "Risks", "Scope"]);
    expect(sections(ok(run(next, "section-down", "projects", { name: "Risks" })))?.slice(0, 4)).toEqual(["Summary", "Scope", "Deliverables", "Risks"]);
    expect(sections(ok(run({}, "section-up", "projects", { name: "Summary" })))?.[0]).toBe("Summary");
    expect(sections(ok(run({}, "hide-section", "projects", { name: "Scope" })))).not.toContain("Scope");
    expect(problems(next)).toEqual([]);
  });

  it("hiding a section you added takes it away; hiding Timeline is refused with the reason", () => {
    const next = ok(run({}, "add-section", "projects", { name: "Risks" }));
    expect(ok(run(next, "hide-section", "projects", { name: "Risks" }))).toEqual({});
    expect(problems(ok(run({}, "hide-section", "projects", { name: "Timeline" })))[0]).toContain("cannot be hidden");
    const hid = ok(run({}, "hide-section", "projects", { name: "Scope" }));
    expect(ok(run(hid, "show-section", "projects", { name: "Scope" }))).toEqual({});
  });

  it("gives a plain error for a bad section name", () => {
    expect(run({}, "add-section", "projects", { name: "" })).toMatchObject({ ok: false });
    expect(run({}, "add-section", "projects", { name: "a<b" })).toMatchObject({ ok: false });
  });
});

describe("lists and the way back", () => {
  it("adds a list, which the check accepts when it uses real fields", () => {
    const next = ok(run({}, "add-view", "projects", { label: "By budget", filter: "", sort: "next_date", desc: "1" }));
    expect(next.edits?.["projects"]?.add_views).toEqual([{ name: "by_budget", label: "By budget", sort: "next_date", desc: true }]);
    expect(problems(next)).toEqual([]);
    expect(problems(ok(run({}, "add-view", "projects", { label: "Odd", sort: "nope" })))[0]).toContain("not a field here");
  });

  it("'reset' is the empty layout, and meetings keep their shape (only names change)", () => {
    expect(ok(run({ edits: { projects: { label: "Jobs" } } }, "reset", ""))).toEqual({});
    expect(problems(ok(run({}, "add-section", "meetings", { name: "Extra" })))[0]).toContain("page shape is fixed");
    expect(problems(ok(run({}, "names", "meetings", { label: "Calls", when: "" })))).toEqual([]);
  });
});

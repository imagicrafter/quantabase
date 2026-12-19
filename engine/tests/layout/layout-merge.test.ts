import { describe, expect, it } from "vitest";
import { effectiveLayout, shelfKeyText } from "../../src/entities/layout.js";
import { EMPTY_OVERLAY, type Overlay } from "../../src/entities/layout-schema.js";
import { TEMPLATE_NAMES, entitySchema, keyPrefix } from "../../src/entities/templates.js";
import { keyProblem } from "../../src/curator/output.js";

/** The merge: shipped templates plus the owner's overlay. Fiction only. */

const RISK: Overlay = {
  shelves: [
    {
      id: "risk", label: "Risks", icon: "flag", when: "A thing that could go wrong on a project.",
      fields: [{ name: "impact", kind: "enum", values: ["low", "high"] }, { name: "owner_name", kind: "text", label: "Owner" }],
      sections: ["Summary", "Mitigation"], list_views: [{ name: "by_impact", filter: "impact", label: "By impact" }],
      curator_auto: ["owner_name"],
    },
  ],
};

describe("with an empty overlay nothing changes", () => {
  it("is the shipped schema itself, for every template alone and all together", () => {
    const sets: string[][] = [[], ...TEMPLATE_NAMES.map((n) => [n]), [...TEMPLATE_NAMES]];
    for (const names of sets) {
      const shipped = entitySchema(names);
      expect(effectiveLayout(shipped, EMPTY_OVERLAY)).toEqual(shipped);
      expect(effectiveLayout(shipped, { shelves: [], edits: {} })).toEqual(shipped);
    }
  });
});

describe("an owner shelf", () => {
  const shipped = entitySchema(["consulting"]);
  const out = effectiveLayout(shipped, RISK);
  const risk = out.drawers.find((d) => d.id === "risk")!;

  it("is added after the shipped shelves and the shipped ones are untouched", () => {
    expect(out.drawers.slice(0, shipped.drawers.length)).toEqual(shipped.drawers);
    expect(out.drawers.at(-1)?.id).toBe("risk");
  });

  it("has a slug key made by code, with no identities, anchor, fallback or sources", () => {
    expect(risk.key_rule).toEqual({ kind: "slug", text: shelfKeyText("risk") });
    expect(keyPrefix(risk)).toBe("risk");
    expect(keyProblem(risk, "risk:vendor-delay")).toBeNull();
    expect(keyProblem(risk, "vendor-delay")).not.toBeNull();
  });

  it("is made by the writer on its own, with its fields waiting for a yes unless the owner said auto", () => {
    expect(risk.curator).toEqual({ new_page: "auto" });
    expect(risk.update_rules).toEqual({ auto: ["owner_name"], needs_yes: ["impact"] });
    expect(risk.signals).toEqual(["A thing that could go wrong on a project."]);
    expect(risk.icon).toBe("flag");
  });

  it("does not change what it was given", () => {
    const before = JSON.stringify(RISK);
    effectiveLayout(shipped, RISK);
    expect(JSON.stringify(RISK)).toBe(before);
  });
});

describe("edits to a shipped shelf", () => {
  const shipped = entitySchema([]);
  const projects = (o: Overlay) => effectiveLayout(shipped, o).drawers.find((d) => d.id === "projects")!;

  it("renames the shelf, a field and a view for people, and keeps names", () => {
    const d = projects({ edits: { projects: { label: "Jobs", field_labels: { status: "Where it is" }, view_labels: { by_stage: "By step" } } } });
    expect(d.label).toBe("Jobs");
    expect(d.fields.find((f) => f.name === "status")).toMatchObject({ name: "status", kind: "enum", label: "Where it is" });
    expect(d.list_views.find((v) => v.name === "by_stage")?.label).toBe("By step");
  });

  it("adds a field (waiting for a yes by default), a view and sections in place, and reorders", () => {
    const d = projects({
      edits: {
        projects: {
          add_fields: [{ name: "budget", kind: "number", label: "Budget" }],
          add_sections: [{ name: "Risks", after: "Scope" }, { name: "Budget notes" }],
          section_order: ["Summary", "Risks"],
          add_views: [{ name: "by_budget", sort: "budget", desc: true }],
        },
      },
    });
    expect(d.fields.at(-1)).toEqual({ name: "budget", kind: "number", label: "Budget" });
    expect(d.update_rules.needs_yes).toContain("budget");
    expect(d.sections.slice(0, 2)).toEqual(["Summary", "Risks"]);
    expect(d.sections).toContain("Budget notes");
    expect(d.sections.indexOf("Scope")).toBeGreaterThan(1);
    expect(d.list_views.map((v) => v.name)).toContain("by_budget");
  });

  it("hides a field and a section from new writing, and its rule lines go with it", () => {
    const d = projects({ edits: { projects: { hide_fields: ["next_step"], hide_sections: ["Deliverables"] } } });
    expect(d.fields.map((f) => f.name)).not.toContain("next_step");
    expect(d.update_rules.auto).not.toContain("next_step");
    expect(d.sections).not.toContain("Deliverables");
  });

  it("skips an edit for a shelf that is not there, and leaves other shelves alone", () => {
    const out = effectiveLayout(shipped, { edits: { gone: { label: "x" } } });
    expect(out.drawers).toEqual(shipped.drawers);
  });
});

import { describe, it, expect } from "vitest";
import { entitySchema, TEMPLATE_NAMES } from "../../src/entities/templates.js";
import { fieldLabel } from "../../src/app/labels.js";
import { day } from "../../src/app/html.js";

describe("fieldLabel", () => {
  it("turns a field name into plain words", () => {
    expect(fieldLabel("next_step")).toBe("Next step");
    expect(fieldLabel("stage")).toBe("Stage");
    expect(fieldLabel("last-contact")).toBe("Last contact");
  });

  it("uses the template's own label where the shelf has one", () => {
    const fields = [{ name: "next_date", label: "Follow up on" }, { name: "next_step" }];
    expect(fieldLabel("next_date", fields)).toBe("Follow up on");
    expect(fieldLabel("next_step", fields)).toBe("Next step");
    expect(fieldLabel("start_date", fields)).toBe("Start date");
    expect(fieldLabel("next_date")).toBe("Next date");
  });

  it("every shipped template names its follow-up, last-contact and next-step fields", () => {
    const labels = new Map<string, Set<string | undefined>>();
    for (const d of entitySchema(TEMPLATE_NAMES).drawers) {
      for (const f of d.fields.filter((x) => ["next_date", "last_contact", "next_step"].includes(x.name))) {
        labels.set(f.name, (labels.get(f.name) ?? new Set()).add(f.label));
      }
    }
    expect(Object.fromEntries([...labels].map(([n, set]) => [n, [...set]]))).toEqual({
      next_date: ["Follow up on"], last_contact: ["Last contact"], next_step: ["Next step"],
    });
  });
});

describe("day", () => {
  it("shows a timestamp as a plain date", () => {
    expect(day("2026-12-16T10:30:00Z")).toBe("16 Dec 2026");
  });

  it("shows a plain date as that same calendar day, in any zone", () => {
    expect(day("2026-12-16")).toBe("16 Dec 2026");
    expect(day("2026-12-16", "America/Los_Angeles")).toBe("16 Dec 2026");
    expect(day("2026-12-16", "Pacific/Auckland")).toBe("16 Dec 2026");
  });

  it("moves a timestamp into the given zone", () => {
    expect(day("2026-12-16T02:00:00Z", "America/Chicago")).toBe("15 Dec 2026");
  });

  it("gives back anything that is not a date as it was", () => {
    expect(day("soon")).toBe("soon");
    expect(day("2026-02-30")).toBe("2026-02-30");
    expect(day("12/05/2026")).toBe("12/05/2026");
    expect(day(null)).toBe("");
    expect(day(undefined)).toBe("");
    expect(day(42)).toBe("42");
  });
});

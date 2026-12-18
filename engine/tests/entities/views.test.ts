import { describe, it, expect } from "vitest";
import { entitySchema } from "../../src/entities/templates.js";
import {
  addDays,
  compareValues,
  fieldMatches,
  isOverdue,
  parseDay,
  parseNumber,
  runView,
  validTimeZone,
  todayIso,
  viewLabel,
  viewPlan,
  viewPlans,
} from "../../src/entities/views.js";

const drawers = entitySchema(["consulting"]).drawers;
const def = (id: string) => drawers.find((d) => d.id === id)!;
const TODAY = "2027-01-15";

type R = { readonly id: string; readonly fields: Readonly<Record<string, unknown>> };
const r = (id: string, fields: Record<string, unknown>): R => ({ id, fields });
const ids = (rows: readonly R[]) => rows.map((x) => x.id);

describe("view labels and plans", () => {
  it("labels are plain English from the view name", () => {
    expect(viewLabel("recent_contact")).toBe("Recent contact");
    expect(viewLabel("follow_up")).toBe("Follow up");
    expect(viewLabel("by-value")).toBe("By value");
  });

  it("people: recent contact (date, newest first) and follow up (dates due, oldest first)", () => {
    const plans = viewPlans(def("people"));
    expect(plans.map((p) => p.name)).toEqual(["recent_contact", "follow_up"]);
    expect(plans[0]).toMatchObject({ label: "Recent contact", sort: "last_contact", desc: true, sortKind: "date", dueOnly: false });
    expect(plans[1]).toMatchObject({ label: "Follow up", sort: "next_date", desc: false, sortKind: "date", dueOnly: true });
    expect(plans[1]!.group).toBeUndefined();
  });

  it("deals pipeline groups by stage in enum order with won and lost closed", () => {
    const plan = viewPlan(def("deals"), "pipeline")!;
    expect(plan.group).toEqual({
      field: "stage",
      label: "Stage",
      order: ["lead", "qualified", "proposal", "negotiation", "won", "lost"],
      closed: ["won", "lost"],
    });
    expect(plan).toMatchObject({ sort: "next_date", desc: false, dueOnly: false });
  });

  it("a view's own label wins, else its name in plain words", () => {
    expect(viewPlans(def("deals")).map((p) => p.label)).toEqual(["Pipeline", "By value"]);
    expect(viewPlans(def("projects")).map((p) => [p.name, p.label])).toEqual([["by_stage", "By stage"]]);
    const unlabelled = { ...def("deals"), list_views: [{ name: "late_ones", sort: "next_date" }] };
    expect(viewPlans(unlabelled)[0]?.label).toBe("Late ones");
  });

  it("the empty group is named after the field's own label, in lower case", () => {
    expect(viewPlan(def("projects"), "by_stage")!.group?.label).toBe("Stage");
    const relabelled = { ...def("deals"), fields: def("deals").fields.map((f) => (f.name === "stage" ? { ...f, label: "Where it stands" } : f)) };
    const groups = runView([r("n", {})], viewPlan(relabelled, "pipeline")!, (x) => x.fields);
    expect(groups[0]!.label).toBe("No where it stands set");
  });

  it("an unknown view name is undefined", () => {
    expect(viewPlan(def("people"), "nope")).toBeUndefined();
  });
});

describe("dates", () => {
  it("today from a clock and day arithmetic across a month", () => {
    expect(todayIso(Date.UTC(2027, 0, 15, 23, 59))).toBe(TODAY);
    expect(addDays("2027-01-28", 7)).toBe("2027-02-04");
    expect(addDays("2027-01-02", -3)).toBe("2026-12-30");
  });

  it("overdue only for a date before today", () => {
    expect(isOverdue("2027-01-14", TODAY)).toBe(true);
    expect(isOverdue("2027-01-15", TODAY)).toBe(false);
    expect(isOverdue("", TODAY)).toBe(false);
    expect(isOverdue(undefined, TODAY)).toBe(false);
  });
});

describe("sorting puts empty values last", () => {
  it("both directions", () => {
    const vals = ["2027-01-03", null, "2027-01-01", "", undefined, "2027-01-02"];
    expect([...vals].sort((a, b) => compareValues(a, b, false))).toEqual(["2027-01-01", "2027-01-02", "2027-01-03", null, "", undefined]);
    expect([...vals].sort((a, b) => compareValues(a, b, true)).slice(0, 3)).toEqual(["2027-01-03", "2027-01-02", "2027-01-01"]);
    expect([3, 10, 2].sort((a, b) => compareValues(a, b, false))).toEqual([2, 3, 10]);
  });
});

describe("field filters", () => {
  it("exact values match as before", () => {
    expect(fieldMatches("won", "won", TODAY)).toBe(true);
    expect(fieldMatches("lost", "won", TODAY)).toBe(false);
    expect(fieldMatches(5, 5, TODAY)).toBe(true);
  });

  it("date ranges, with today and today+N", () => {
    expect(fieldMatches("2026-12-01", { lte: "2026-12-01" }, TODAY)).toBe(true);
    expect(fieldMatches("2026-12-02", { lte: "2026-12-01" }, TODAY)).toBe(false);
    expect(fieldMatches("2027-01-20", { gte: "today", lte: "today+7" }, TODAY)).toBe(true);
    expect(fieldMatches("2027-01-23", { lte: "today+7" }, TODAY)).toBe(false);
    expect(fieldMatches("2027-01-14", { lt: "today" }, TODAY)).toBe(true);
    expect(fieldMatches("2027-01-10", { gt: "today-3" }, TODAY)).toBe(false);
  });

  it("number ranges compare as numbers, not text", () => {
    expect(fieldMatches(9000, { gte: 10000 }, TODAY)).toBe(false);
    expect(fieldMatches(12000, { gte: 10000, lt: 20000 }, TODAY)).toBe(true);
    expect(fieldMatches("12000", { gte: 10000 }, TODAY)).toBe(true);
    expect(fieldMatches("lots", { gte: 1 }, TODAY)).toBe(false);
  });

  it("an empty value never matches a range; exists checks presence", () => {
    expect(fieldMatches(undefined, { lte: "today" }, TODAY)).toBe(false);
    expect(fieldMatches("", { lte: "today" }, TODAY)).toBe(false);
    expect(fieldMatches(undefined, { exists: false }, TODAY)).toBe(true);
    expect(fieldMatches("2027-01-01", { exists: true }, TODAY)).toBe(true);
    expect(fieldMatches(null, { exists: true }, TODAY)).toBe(false);
  });
});

describe("runView", () => {
  const fieldsOf = (x: R) => x.fields;

  it("follow up: only rows with next_date, oldest first", () => {
    const rows = [
      r("none", {}),
      r("late", { next_date: "2027-01-02" }),
      r("soon", { next_date: "2027-01-20" }),
      r("blank", { next_date: "" }),
      r("first", { next_date: "2026-12-30" }),
    ];
    const groups = runView(rows, viewPlan(def("people"), "follow_up")!, fieldsOf);
    expect(groups).toHaveLength(1);
    expect(ids(groups[0]!.rows)).toEqual(["first", "late", "soon"]);
  });

  it("recent contact keeps empty last_contact at the end", () => {
    const rows = [r("a", {}), r("b", { last_contact: "2027-01-01" }), r("c", { last_contact: "2027-01-10" })];
    const groups = runView(rows, viewPlan(def("people"), "recent_contact")!, fieldsOf);
    expect(ids(groups[0]!.rows)).toEqual(["c", "b", "a"]);
  });

  it("pipeline: stage groups in enum order, empty groups left out, unknown stage and none at the end, closed last", () => {
    const rows = [
      r("w", { stage: "won", next_date: "2027-01-01" }),
      r("p2", { stage: "proposal", next_date: "2027-02-01" }),
      r("l", { stage: "lead" }),
      r("p1", { stage: "proposal", next_date: "2027-01-05" }),
      r("x", { stage: "paused" }),
      r("n", {}),
      r("lo", { stage: "lost" }),
    ];
    const groups = runView(rows, viewPlan(def("deals"), "pipeline")!, fieldsOf);
    expect(groups.map((g) => [g.value, g.closed])).toEqual([
      ["lead", false],
      ["proposal", false],
      ["paused", false],
      [null, true],
      ["won", true],
      ["lost", true],
    ]);
    expect(ids(groups[1]!.rows)).toEqual(["p1", "p2"]);
    expect(groups[0]!.label).toBe("Lead");
    expect(groups[3]!.label).toBe("No stage set");
  });
});

describe("dates are parsed, never compared as text", () => {
  it("parseDay accepts only real YYYY-MM-DD dates (or a timestamp starting with one)", () => {
    expect(parseDay("2026-12-05")).toBe("2026-12-05");
    expect(parseDay("2026-12-05T10:00:00Z")).toBe("2026-12-05");
    expect(parseDay(" 2026-12-05 ")).toBe("2026-12-05");
    for (const bad of ["12/05/2026", "2026-12-1", "Dec 5", "2026-02-30", "", null, undefined, 20261205]) {
      expect(parseDay(bad)).toBeNull();
    }
  });

  it("a date that will not parse is never due or overdue", () => {
    expect(isOverdue("12/05/2026", TODAY)).toBe(false);
    expect(isOverdue("2026-12-1", TODAY)).toBe(false);
    expect(fieldMatches("12/05/2026", { lte: "today+7" }, TODAY)).toBe(false);
    // As text "2026-12-1" <= "2026-12-31"; as a date it is not a date.
    expect(fieldMatches("2026-12-1", { lte: "2026-12-31" }, TODAY)).toBe(false);
    expect(fieldMatches("Dec 5", { gte: "2026-01-01" }, TODAY)).toBe(false);
    expect(fieldMatches("2026-12-05T09:00:00Z", { lte: "2026-12-05" }, TODAY)).toBe(true);
  });

  it("an unparseable date sorts last on a date field, in either direction", () => {
    const vals = ["Dec 5", "2027-01-03", "12/05/2026", "2027-01-01"];
    expect([...vals].sort((a, b) => compareValues(a, b, false, "date"))).toEqual(["2027-01-01", "2027-01-03", "Dec 5", "12/05/2026"]);
    expect([...vals].sort((a, b) => compareValues(a, b, true, "date")).slice(0, 2)).toEqual(["2027-01-03", "2027-01-01"]);
  });

  it("follow up keeps a bad date, shown as-is, last and not flagged", () => {
    const rows = [r("bad", { next_date: "12/05/2026" }), r("ok", { next_date: "2027-01-02" })];
    const groups = runView(rows, viewPlan(def("people"), "follow_up")!, (x: R) => x.fields);
    expect(ids(groups[0]!.rows)).toEqual(["ok", "bad"]);
  });
});

describe("numbers stored as text", () => {
  it("sort as numbers on a number field", () => {
    const vals = ["900", 12000, "10000", "USD 2,500", "lots", ""];
    expect([...vals].sort((a, b) => compareValues(a, b, false, "number"))).toEqual(["900", "USD 2,500", "10000", 12000, "lots", ""]);
    expect([...vals].sort((a, b) => compareValues(a, b, true, "number")).slice(0, 4)).toEqual([12000, "10000", "USD 2,500", "900"]);
  });
});

describe("today in the Engine's time zone", () => {
  const LATE_UTC = Date.UTC(2027, 0, 16, 3, 0); // 2027-01-16 03:00 UTC
  it("defaults to UTC and follows a named zone", () => {
    expect(todayIso(LATE_UTC)).toBe("2027-01-16");
    expect(todayIso(LATE_UTC, "UTC")).toBe("2027-01-16");
    expect(todayIso(LATE_UTC, "America/New_York")).toBe("2027-01-15");
    expect(todayIso(Date.UTC(2027, 0, 15, 20, 0), "Asia/Tokyo")).toBe("2027-01-16");
  });

  it("a zone that is not real is refused", () => {
    expect(validTimeZone("America/Chicago")).toBe(true);
    expect(validTimeZone("UTC")).toBe(true);
    expect(validTimeZone("Mars/Base")).toBe(false);
    expect(validTimeZone("")).toBe(false);
  });
});

describe("parseNumber", () => {
  it("reads decimal numbers, with currency and thousands separators", () => {
    expect(parseNumber(12000)).toBe(12000);
    expect(parseNumber("12000")).toBe(12000);
    expect(parseNumber("$12,000")).toBe(12000);
    expect(parseNumber("USD 2,500.50")).toBe(2500.5);
    expect(parseNumber("-3")).toBe(-3);
  });

  it("refuses hex and other non-decimal forms", () => {
    for (const bad of ["0x10", "0b11", "0o7", "1e3", "Infinity", "NaN", "12 000 apples", "lots", "", null, undefined, true]) {
      expect(parseNumber(bad)).toBeNull();
    }
  });

  it("number ranges use it: $12,000 is at least 10000, 0x10 is never a number", () => {
    expect(fieldMatches("$12,000", { gte: 10000 }, TODAY)).toBe(true);
    expect(fieldMatches("0x10", { gte: 1 }, TODAY)).toBe(false);
    expect(fieldMatches("1e3", { gte: 1 }, TODAY)).toBe(false);
  });
});

describe("parseDay timestamps", () => {
  it("needs a real time after T", () => {
    for (const ok of ["2026-12-05T15:00", "2026-12-05T15:00:59", "2026-12-05T15:00:00.123Z", "2026-12-05T23:59:59+05:30", "2026-12-05T00:00-08:00"]) {
      expect(parseDay(ok)).toBe("2026-12-05");
    }
    for (const bad of ["2026-12-05T", "2026-12-05Tlunch", "2026-12-05T25:00", "2026-12-05T12:60", "2026-12-05T12:00:61", "2026-12-05T12:00Zjunk", "2026-12-05T12:00+5"]) {
      expect(parseDay(bad)).toBeNull();
    }
  });
});

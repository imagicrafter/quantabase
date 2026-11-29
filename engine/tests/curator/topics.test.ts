import { describe, expect, it } from "vitest";
import {
  PERSONAL_SKIP, buildFilingPrompt, buildPagesPrompt, correctionLines, parseFiling, parsePagesFiling, readCatalogue,
  withPersonalSkip, type Catalogue,
} from "../../src/curator/topics.js";
import { backfillEstimate } from "../../src/curator/topic-filing.js";
import { item } from "./fixtures.js";

const CAT: Catalogue = readCatalogue({
  topics: [
    { slug: "client-work", name: "Client Work", description: "Projects for clients.", personal: false, pages: 12, examples: ["Larkspur Mills", "Ostrander Co", "Pellbrook", "extra"] },
    { slug: "personal", name: "Personal", description: "Family, health, hobbies.", personal: true, pages: 3, examples: [] },
    { slug: "chess-club", name: "Chess Club", description: "The owner's chess club.", personal: true, pages: 1, examples: ["Spring tournament"] },
  ],
  corrections: [
    { kind: "move", page_title: "Pellbrook renewal", from: "Personal", to: "Client Work" },
    { kind: "delete", page_title: null, from: "Misc", to: null },
    { kind: "merge", page_title: null, from: "Clients", to: "Client Work" },
    { kind: "rename", page_title: null, from: "Work", to: "Client Work" },
    { kind: "bogus", page_title: "x", from: "a", to: "b" },
  ],
  curator_made: 2,
  cap: 15,
});
const SLUGS = new Set(CAT.topics.map((t) => t.slug));

describe("reading the catalogue", () => {
  it("keeps topics, at most three examples, and only known correction kinds", () => {
    expect(CAT.topics[0]!.examples).toEqual(["Larkspur Mills", "Ostrander Co", "Pellbrook"]);
    expect(CAT.corrections.map((c) => c.kind)).toEqual(["move", "delete", "merge", "rename"]);
    expect(readCatalogue(null).topics).toEqual([]);
  });

  it("turns the owner's corrections into rules for the model", () => {
    expect(correctionLines(CAT)).toEqual([
      '- The owner filed pages like "Pellbrook renewal" under Client Work, not Personal.',
      "- The owner deleted the topic Misc: never propose it again.",
      "- The owner merged Clients into Client Work: use Client Work.",
      "- The owner renamed the topic Work to Client Work.",
    ]);
  });
});

describe("the filing prompt", () => {
  it("shows each topic with its description, page count, latest titles and personal mark, and the corrections", () => {
    const p = buildFilingPrompt(item({ title: "Quarterly review", body: "Body" }), CAT, "abcdef01");
    expect(p).toContain('- client-work | Client Work | Projects for clients. | 12 pages | e.g. "Larkspur Mills", "Ostrander Co", "Pellbrook"');
    expect(p).toContain("- chess-club | Chess Club [personal] | The owner's chess club.");
    expect(p).toContain("THE OWNER'S CORRECTIONS (follow these)");
    expect(p).toContain("under Client Work, not Personal.");
    expect(p).toContain('When you are not sure, answer "whole".');
    expect(p).not.toContain("The topic list is full");
  });

  it("reads at most 3000 characters of the item, as quoted data", () => {
    const p = buildFilingPrompt(item({ body: `${"a".repeat(3000)}TAIL` }), CAT, "abcdef01");
    expect(p).not.toContain("TAIL");
    expect(p).toContain("abcdef01");
  });

  it("says new_topic must be null when the curator's topics are at the cap", () => {
    const full = { ...CAT, curatorMade: 15 };
    expect(buildFilingPrompt(item({}), full, "abcdef01")).toContain("The topic list is full: new_topic must be null.");
  });

  it("batches pages with title, drawer, description and their text", () => {
    const p = buildPagesPrompt([{ id: "1", drawer: "organisations", title: "Larkspur Mills", description: "A mill.", text: "Text" }], CAT, "abcdef01");
    expect(p).toContain("PAGE 1\nTitle: Larkspur Mills\nDrawer: organisations\nDescription: A mill.\nText");
  });
});

describe("reading a filing reply", () => {
  it("keeps known topics (at most two) and the new topic", () => {
    const f = parseFiling(JSON.stringify({
      personal: "none", reason: "client call", topics: ["client-work", "nope", "Chess-Club", "personal"],
      new_topic: { name: "  Supplier Contracts ", description: "Contracts with suppliers." },
    }), SLUGS);
    expect(f).toEqual({
      personal: "none", reason: "client call", topics: ["client-work", "chess-club"],
      newTopic: { name: "Supplier Contracts", description: "Contracts with suppliers." },
    });
  });

  it("treats an unclear personal answer as personal", () => {
    expect(parseFiling('{"personal": "maybe", "topics": []}', SLUGS)?.personal).toBe("whole");
    expect(parseFiling('{"topics": ["client-work"]}', SLUGS)?.personal).toBe("whole");
    expect(parseFiling('{"personal": "mixed"}', SLUGS)?.personal).toBe("mixed");
  });

  it("is null for a reply that is not one", () => {
    expect(parseFiling("I think client work.", SLUGS)).toBeNull();
    expect(parseFiling('{"topics": "client-work"}', SLUGS)).toBeNull();
  });

  it("reads one filing per page number in a batch", () => {
    const m = parsePagesFiling(JSON.stringify({ pages: [
      { n: 1, personal: "none", topics: ["client-work"] },
      { n: 1, personal: "whole", topics: [] },
      { n: 3, personal: "whole", topics: ["chess-club"] },
      { n: 9, personal: "none", topics: [] },
    ] }), 3, SLUGS);
    expect([...m.keys()]).toEqual([1, 3]);
    expect(m.get(1)?.topics).toEqual(["client-work"]);
    expect(m.get(3)?.personal).toBe("whole");
  });
});

describe("the writer's skip block", () => {
  it("is added only for a mixed item", () => {
    expect(withPersonalSkip("PROMPT", "mixed")).toBe(`PROMPT\n\n${PERSONAL_SKIP}`);
    expect(withPersonalSkip("PROMPT", "none")).toBe("PROMPT");
    expect(withPersonalSkip("PROMPT", "whole")).toBe("PROMPT");
    expect(withPersonalSkip("PROMPT", undefined)).toBe("PROMPT");
    expect(PERSONAL_SKIP).toMatch(/Write only the business facts/);
  });
});

describe("the cost of filing existing pages", () => {
  it("follows the formula: ten pages a call, 1700 characters a page, 60 output tokens a page", () => {
    const e = backfillEstimate(410, "openai-gpt-oss-120b", 3000);
    expect(e.calls).toBe(41);
    expect(e.outputTokens).toBe(410 * 60);
    expect(e.inputTokens).toBeGreaterThan(41 * Math.ceil(3000 / 4) + 410 * 425);
    expect(e.usd).toBeCloseTo((e.inputTokens * 0.1 + e.outputTokens * 0.7) / 1e6, 10);
    expect(e.usd!).toBeLessThan(0.1);
  });

  it("is zero for no pages and unknown for a model with no price", () => {
    expect(backfillEstimate(0, "openai-gpt-oss-120b", 0)).toMatchObject({ calls: 0, inputTokens: 0, usd: 0 });
    expect(backfillEstimate(10, "made-up-model", 0).usd).toBeNull();
  });
});

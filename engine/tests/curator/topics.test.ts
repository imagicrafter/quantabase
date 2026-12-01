import { describe, expect, it } from "vitest";
import {
  PERSONAL_SKIP, buildFilingPrompt, correctionLines, parseFiling, readCatalogue, withPersonalSkip, type Catalogue,
} from "../../src/curator/topics.js";
import { refileEstimate } from "../../src/curator/topic-filing.js";
import { item } from "./fixtures.js";

const CAT: Catalogue = readCatalogue({
  topics: [
    { slug: "client-work", name: "Client Work", description: "Projects for clients.", personal: false, pages: 12, examples: ["Larkspur Mills", "Ostrander Co", "Pellbrook", "extra"], kept: true, weight: 4.56 },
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
  min_pages: 4,
});
const SLUGS = new Set(CAT.topics.map((t) => t.slug));

describe("reading the catalogue", () => {
  it("keeps topics, at most three examples, and only known correction kinds", () => {
    expect(CAT.topics[0]!.examples).toEqual(["Larkspur Mills", "Ostrander Co", "Pellbrook"]);
    expect(CAT.corrections.map((c) => c.kind)).toEqual(["move", "delete", "merge", "rename"]);
    expect(readCatalogue(null).topics).toEqual([]);
  });

  it("reads the owner's keep mark, the weight and the min pages for a new topic (0090)", () => {
    expect(CAT.topics[0]).toMatchObject({ kept: true, weight: 4.56 });
    expect(CAT.topics[1]).toMatchObject({ kept: false, weight: 0 });
    expect(CAT.minPages).toBe(4);
    expect(readCatalogue({}).minPages).toBe(3);
    expect(readCatalogue({ min_pages: 99 }).minPages).toBe(20);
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
    expect(p).toContain('- client-work | Client Work [kept] | Projects for clients. | 12 pages | e.g. "Larkspur Mills", "Ostrander Co", "Pellbrook"');
    expect(p).toContain("- chess-club | Chess Club [personal] | The owner's chess club.");
    expect(p).toContain("THE OWNER'S CORRECTIONS (follow these)");
    expect(p).toContain("under Client Work, not Personal.");
    expect(p).toContain('When you are not sure, answer "whole".');
    expect(p).not.toContain("The topic list is full");
  });

  it("counts the owner's own job and career as personal, but not a passing mention of a past employer", () => {
    const p = buildFilingPrompt(item({ title: "Catch-up with Pat Example", body: "Talked about leaving Acme Plumbing for a new job." }), CAT, "abcdef01");
    expect(p).toContain("their own job and career");
    expect(p).toContain("their employer (its history, news or hiring), their pay or contract, a job search, a move");
    expect(p).toContain("A business meeting that only mentions where someone (the owner included) used to");
    expect(p).toContain('When you are not sure, answer "whole".');
  });

  it("reads at most 3000 characters of the item, as quoted data", () => {
    const p = buildFilingPrompt(item({ body: `${"a".repeat(3000)}TAIL` }), CAT, "abcdef01");
    expect(p).not.toContain("TAIL");
    expect(p).toContain("abcdef01");
  });

  it("allows no topic, files by the item's own subject, and never asks for a new topic by name (0090)", () => {
    const p = buildFilingPrompt(item({}), CAT, "abcdef01");
    expect(p).toContain("Pick 0, 1 or 2 topic slugs");
    expect(p).toContain("[] is a good answer");
    expect(p).toContain("A passing mention of a client");
    expect(p).toContain("prefer the one marked [kept]");
    expect(p).not.toContain("new_topic");
  });
});

describe("reading a filing reply", () => {
  it("keeps known topics (at most two); a new topic in the reply is ignored", () => {
    const f = parseFiling(JSON.stringify({
      personal: "none", reason: "client call", topics: ["client-work", "nope", "Chess-Club", "personal"],
      new_topic: { name: "Supplier Contracts", description: "Contracts with suppliers." },
    }), SLUGS);
    expect(f).toEqual({ personal: "none", reason: "client call", topics: ["client-work", "chess-club"] });
    expect(parseFiling('{"personal": "none", "topics": []}', SLUGS)?.topics).toEqual([]);
  });

  it("never guesses personal: only an explicit none, whole or mixed (trimmed, any case) files the item; else unclear", () => {
    const unclear = { personal: "unclear", reason: "", topics: [] };
    expect(parseFiling('{"personal": "maybe", "topics": []}', SLUGS)).toEqual(unclear);
    expect(parseFiling('{"personal": "business", "topics": ["client-work"]}', SLUGS)).toEqual(unclear);
    expect(parseFiling('{"personal": "None.", "topics": ["client-work"]}', SLUGS)).toEqual(unclear);
    expect(parseFiling('{"topics": ["client-work"]}', SLUGS)).toEqual(unclear);
    expect(parseFiling('{"personal": " None ", "topics": ["client-work"]}', SLUGS)?.personal).toBe("none");
    expect(parseFiling('{"personal": "WHOLE"}', SLUGS)?.personal).toBe("whole");
    expect(parseFiling('{"personal": "mixed"}', SLUGS)?.personal).toBe("mixed");
  });

  it("is null for a reply that is not one", () => {
    expect(parseFiling("I think client work.", SLUGS)).toBeNull();
    expect(parseFiling('{"topics": "client-work"}', SLUGS)).toBeNull();
  });

});

describe("the writer's skip block", () => {
  it("is added only for a mixed item", () => {
    expect(withPersonalSkip("PROMPT", "mixed")).toBe(`PROMPT\n\n${PERSONAL_SKIP}`);
    expect(withPersonalSkip("PROMPT", "none")).toBe("PROMPT");
    expect(withPersonalSkip("PROMPT", "whole")).toBe("PROMPT");
    expect(withPersonalSkip("PROMPT", "unclear")).toBe(`PROMPT\n\n${PERSONAL_SKIP}`);
    expect(withPersonalSkip("PROMPT", undefined)).toBe("PROMPT");
    expect(PERSONAL_SKIP).toMatch(/Write only the business facts/);
  });
});

describe("the cost of a filing request (0090)", () => {
  it("follows the formula: one taxonomy call per 300 pages, 25 pages a filing call", () => {
    const e = refileEstimate(410, "openai-gpt-oss-120b", 3000);
    expect(e.calls).toBe(2 + 17);
    expect(e.outputTokens).toBe(2 * 2500 + 17 * (40 * 25 + 1500));
    expect(e.inputTokens).toBeGreaterThan(Math.ceil(410 * 260 / 4) + Math.ceil(410 * 520 / 4));
    expect(e.usd).toBeCloseTo((e.inputTokens * 0.1 + e.outputTokens * 0.7) / 1e6, 6);
  });

  it("stays near $0.10 or under for about 400 pages on either cheap model", () => {
    for (const model of ["openai-gpt-oss-120b", "anthropic-claude-5.5-haiku"]) {
      const e = refileEstimate(400, model, 12 * 200);
      expect(e.usd!, model).toBeLessThan(0.1);
    }
    const e = refileEstimate(400, "openai-gpt-oss-120b", 12 * 200);
    // For the record: about 103k input and 47k output tokens, about $0.04 (an upper bound).
    expect(e.inputTokens).toBeLessThan(110_000);
    expect(e.outputTokens).toBeLessThan(50_000);
    expect(e.usd!).toBeLessThan(0.05);
  });

  it("sizes the taxonomy from the whole corpus it reads, not only the pages to file", () => {
    const small = refileEstimate(50, "openai-gpt-oss-120b", 0);
    const big = refileEstimate(50, "openai-gpt-oss-120b", 0, 900);
    expect(big.calls).toBe(small.calls + 2);
    expect(big.inputTokens).toBeGreaterThan(small.inputTokens + Math.ceil(850 * 260 / 4) - 10);
  });

  it("is zero for no pages and unknown for a model with no price", () => {
    expect(refileEstimate(0, "openai-gpt-oss-120b", 0)).toMatchObject({ calls: 0, inputTokens: 0, usd: 0 });
    expect(refileEstimate(10, "made-up-model", 0).usd).toBeNull();
  });
});

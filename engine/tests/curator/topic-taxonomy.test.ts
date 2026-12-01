import { describe, expect, it } from "vitest";
import { buildPagesPrompt, parsePagesReply } from "../../src/curator/topic-pages.js";
import { buildGapPrompt, buildTaxonomyPrompt, parseGroups, parseThemes, themeRoom, topicNorm, topicSame } from "../../src/curator/topic-taxonomy.js";
import { readCatalogue } from "../../src/curator/topics.js";

// Fiction only: Acme Plumbing and invented pages.
const CAT = readCatalogue({
  topics: [
    { slug: "client-crm", name: "Client CRM", description: "Clients, deals and contacts.", personal: false, pages: 9, kept: true, weight: 4.3 },
    { slug: "personal", name: "Personal", description: "Family and hobbies.", personal: true, pages: 2 },
  ],
  curator_made: 1,
  cap: 15,
  min_pages: 3,
});
const PAGE = { id: "p1", drawer: "concepts", title: "Job runner retry settings", description: "", text: "Retries back off.", private: false };

describe("the page filing prompt (0090)", () => {
  it("files each page by its own title and summary, may give none, and lists new themes by id", () => {
    const p = buildPagesPrompt([PAGE], CAT, [{ id: "t1", name: "Infrastructure", description: "Servers and job runners." }], "abcdef01");
    expect(p).toContain("PAGE 1\nTitle: Job runner retry settings\nDrawer: concepts\nAbout: Retries back off.");
    expect(p).toContain("- t1 | Infrastructure | Servers and job runners.");
    expect(p).toContain("- client-crm | Client CRM [kept] |");
    expect(p).toContain('"topics": [] when nothing clearly fits');
    expect(p).toContain("does not belong in a client topic because a client was on the call");
  });

  it("reads one decision per page: known slugs and theme ids only, at most two, a personal page never takes a theme", () => {
    const m = parsePagesReply(JSON.stringify({ pages: [
      { n: 1, personal: "none", topics: ["Client-CRM", "nope", "t1", "t2"] },
      { n: 1, personal: "whole", topics: [] },
      { n: 2, personal: "whole", topics: ["t1", "personal"] },
      { n: 3, personal: "none", topics: [] },
      { n: 9, personal: "none", topics: ["client-crm"] },
    ] }), 3, new Set(["client-crm", "personal"]), new Set(["t1", "t2"]));
    expect([...m.keys()]).toEqual([1, 2, 3]);
    expect(m.get(1)).toEqual({ personal: "none", topics: ["client-crm"], themes: ["t1"] });
    expect(m.get(2)).toEqual({ personal: "whole", topics: ["personal"], themes: [] });
    expect(m.get(3)).toEqual({ personal: "none", topics: [], themes: [] });
    expect(parsePagesReply("not json", 3, new Set()).size).toBe(0);
    // An unclear personal answer files nothing: the page is tried again later.
    const unclear = parsePagesReply(JSON.stringify({ pages: [
      { n: 1, personal: "business", topics: ["client-crm"] }, { n: 2, topics: ["client-crm"] }, { n: 3, personal: " None ", topics: ["client-crm"] },
    ] }), 3, new Set(["client-crm"]));
    expect([...unclear.keys()]).toEqual([3]);
    expect(unclear.get(3)?.personal).toBe("none");
  });
});

describe("themes (0090)", () => {
  it("compares names loosely, as the database does", () => {
    expect(topicNorm("Client Deals")).toBe(topicNorm("client-deal"));
    expect(topicNorm("Sales & Marketing")).toBe(topicNorm("sales and marketing"));
    expect(topicNorm("Utilities")).toBe("utility");
  });

  it("treats a name whose words sit inside another's as the same topic (stop words aside)", () => {
    expect(topicSame("Acme", "Acme Plumbing")).toBe(true);
    expect(topicSame("Client CRM", "the client crm")).toBe(true);
    expect(topicSame("Client Onboarding", "Client CRM")).toBe(false);
    expect(topicSame("The Garden", "The Kiln")).toBe(false);
    const cat = readCatalogue({ topics: [{ slug: "acme-plumbing", name: "Acme Plumbing", description: "", pages: 3 }] });
    expect(parseThemes(JSON.stringify({ themes: [{ name: "Acme" }, { name: "Acme Plumbing Invoices" }, { name: "Hiring" }] }), 5, cat).map((t) => t.name))
      .toEqual(["Hiring"]);
    // N-b: "personal" in a business theme never matches the Personal topic.
    const withPersonal = readCatalogue({ topics: [{ slug: "personal", name: "Personal", description: "", personal: true, pages: 1 }] });
    expect(parseThemes(JSON.stringify({ themes: [{ name: "Personal Training Sales" }, { name: "personal" }] }), 5, withPersonal).map((t) => t.name))
      .toEqual(["Personal Training Sales"]);
  });

  it("leaves room for about 12 business topics, within the curator's cap", () => {
    expect(themeRoom(CAT)).toBe(11);
    expect(themeRoom({ ...CAT, curatorMade: 13 })).toBe(2);
    expect(themeRoom({ ...CAT, curatorMade: 15 })).toBe(0);
  });

  it("asks for at most the room left, over titles and short summaries, never personal themes", () => {
    const p = buildTaxonomyPrompt([{ title: "Acme Plumbing renewal", drawer: "deals", text: "Renewal due in May." }], CAT, 4, "abcdef01");
    expect(p).toContain("propose at most 4 NEW themes");
    expect(p).toContain("with the 1 business topics already there");
    expect(p).toContain("1. [deals] Acme Plumbing renewal: Renewal due in May.");
    expect(p).toContain("never the owner's private life");
  });

  it("keeps new, named, distinct themes within the room", () => {
    const reply = JSON.stringify({ themes: [
      { name: "Infrastructure", description: "Servers and job runners." },
      { name: "client crm", description: "same as an existing topic" },
      { name: "Infrastructures", description: "a repeat" },
      { name: "", description: "no name" },
      { name: "Hiring", description: "Recruiting." },
      { name: "Marketing", description: "Too many." },
    ] });
    expect(parseThemes(reply, 2, CAT).map((t) => t.name)).toEqual(["Infrastructure", "Hiring"]);
    expect(parseThemes(reply, 5, CAT, [{ name: "Hiring", description: "" }]).map((t) => t.name)).toEqual(["Hiring", "Infrastructure", "Marketing"]);
    expect(parseThemes("nope", 5, CAT)).toEqual([]);
  });

  it("reads gap groups: at least the min pages each, a page in one group only", () => {
    const p = buildGapPrompt([{ id: "a", title: "Kiln wiring", drawer: "concepts", text: "x" }], CAT, 3, 2, "abcdef01");
    expect(p).toContain("groups of at least 3 pages");
    const reply = JSON.stringify({ groups: [
      { name: "Kiln Care", description: "Kilns.", pages: [1, 2, 3, 3] },
      { name: "Boats", description: "", pages: [3, 4, 5] },
      { name: "Tea", description: "", pages: [4, 5, 6, 99] },
      { name: "More", description: "", pages: [7, 8, 9] },
    ] });
    expect(parseGroups(reply, 9, 3, 2)).toEqual([
      { name: "Kiln Care", description: "Kilns.", pages: [1, 2, 3] },
      { name: "Tea", description: "", pages: [4, 5, 6] },
    ]);
  });
});

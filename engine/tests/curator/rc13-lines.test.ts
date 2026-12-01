import { describe, expect, it } from "vitest";
import { activityGuard, factLine } from "../../src/curator/activity.js";
import { newPage, updatedPage } from "../../src/curator/apply.js";
import { checkReply } from "../../src/curator/output.js";
import { buildWriterPrompt } from "../../src/curator/prompt.js";
import { bulletText, withoutDoubledBullets } from "../../src/entities/bullets.js";
import { applyPatches } from "../../src/entities/sections.js";
import { entitySchema } from "../../src/entities/templates.js";
import { item, page } from "./fixtures.js";

/** Fiction only: invented people (Pat Example, Sam Sample), an invented client, example.com. */

const schema = entitySchema(["consulting"]);
const REF = { item: "item-1", source: "gmail", source_id: "t-1", version: 1 };
const GEN = { by: "curator" as const, model: "m", at: "2026-11-24T12:00:00Z" };

const PAT = page({
  key: "pat@acme.example", drawer: "people", title: "Pat Example",
  body: "# Pat Example\n\n## Summary\nPat runs operations at Acme Plumbing.\n\n## Key Interactions\n- **2026-11-02:** Pat approved the support plan.\n- **2026-11-10:** Pat set the review day to Friday.\n",
});

describe("contact pages get one bullet per activity line (rc.13 fix C1)", () => {
  it("adds the marker once when the model's text already starts with '- '", () => {
    const body = applyPatches(PAT.body, [{ op: "append-bullet", section: "Key Interactions", text: "- **2026-11-24:** Pat moved the review to Mondays." }]);
    expect(body).toContain("\n- **2026-11-24:** Pat moved the review to Mondays.");
    expect(body).not.toContain("- - ");
  });

  it("does not double the marker when the list's form is mixed (no restyle) either", () => {
    const mixed = page({ ...PAT, body: "# Pat Example\n\n## Key Interactions\n- **2026-11-02:** Approved.\n- 2026-11-10 Set Friday.\n" });
    const out = updatedPage(mixed, { patches: [{ op: "append-bullet", section: "Key Interactions", text: "- **2026-11-24** Pat moved the review." }], fields: {} }, REF, GEN);
    expect(String(out["body"])).toContain("\n- **2026-11-24** Pat moved the review.");
    expect(String(out["body"])).not.toContain("- - ");
  });

  it("mends '- - ' lines already on a page when it is saved, and saving twice changes nothing more", () => {
    const broken = page({ ...PAT, body: `${PAT.body}- - **2026-11-20:** Pat agreed the quote.\n` });
    const once = String(updatedPage(broken, { patches: [], fields: {} }, REF, GEN)["body"]);
    expect(once).toContain("\n- **2026-11-20:** Pat agreed the quote.");
    expect(withoutDoubledBullets(once)).toBe(once);
  });

  it("never touches a thematic break, a real nested list, a code block or a lone marker", () => {
    const body = [
      "# Notes", "", "- - -", "---", "* * *", "- Parent", "  - Child item", "-", "- -", "```", "- - kept in code", "```", "- -5 degrees overnight", "",
    ].join("\n");
    expect(withoutDoubledBullets(body)).toBe(body);
  });

  it("mends only a doubled line whose text is a dated or bold entry; an intentional '- - item' is left (review item 6)", () => {
    expect(withoutDoubledBullets("- - 2026-11-20 Pat agreed.")).toBe("- 2026-11-20 Pat agreed.");
    expect(withoutDoubledBullets("- - **Pat** agreed.")).toBe("- **Pat** agreed.");
    expect(withoutDoubledBullets("- - item one")).toBe("- - item one");
  });

  it("tracks the fence's character and length, and skips four-space code (review item 6)", () => {
    const body = [
      "````", "```", "- - **2026-11-20:** inside the outer fence", "````",
      "~~~", "```", "- - **2026-11-20:** inside a tilde fence", "~~~",
      "    - - **2026-11-20:** four-space code",
      "\t- - **2026-11-20:** tab code",
      "- - **2026-11-21:** mended",
    ].join("\n");
    const out = withoutDoubledBullets(body).split("\n");
    expect(out.slice(0, 10)).toEqual(body.split("\n").slice(0, 10));
    expect(out[10]).toBe("- **2026-11-21:** mended");
  });

  it("bulletText takes off one '- ' or '* ' the model sent, nothing else (never '+ ': review item 7)", () => {
    expect(bulletText("- **2026-11-24:** Fact.")).toBe("**2026-11-24:** Fact.");
    expect(bulletText("* Fact.")).toBe("Fact.");
    expect(bulletText("+ 2 more depots")).toBe("+ 2 more depots");
    expect(bulletText("-5% on the next invoice")).toBe("-5% on the next invoice");
    expect(bulletText("**2026-11-24:** Fact.")).toBe("**2026-11-24:** Fact.");
  });

  it("a new page's list is written with one marker per line", () => {
    const out = newPage(
      { drawer: "people", key: "sam@acme.example", title: "Sam Sample", fields: {}, related: [], sections: [{ heading: "Key Interactions", text: "- - **2026-11-24:** Sam joined the support review." }] },
      ["Summary", "Key Interactions"], ["clients"], REF, GEN,
    );
    expect(String(out["body"])).toContain("\n- **2026-11-24:** Sam joined the support review.");
  });

  it("shows the writer the list's form without a '- ' to copy", () => {
    const u = buildWriterPrompt({ item: item(), pages: [PAT], index: [], schema, source: "x", excerpted: false });
    expect(u).toContain('"**2026-11-10:** Pat set the review day to Friday."');
    expect(u).not.toContain('"- **2026-11-10:**');
  });
});

describe("an activity-log line reads as a fact or is left out (rc.13 fix C2)", () => {
  it("leaves out '<Person> sent the <thing> to <Person>' with nothing else in it", () => {
    expect(factLine("**2026-11-24:** Pat Example sent the link to Sam Sample.")).toEqual({ drop: true });
    expect(factLine("2026-11-24: Pat sent the Zoom link to Sam.")).toEqual({ drop: true });
  });

  it("keeps the fact after the clause when one stands alone", () => {
    expect(factLine("**2026-11-24:** Pat sent the notes to Sam: the review moves to Mondays from December."))
      .toEqual({ text: "**2026-11-24:** The review moves to Mondays from December." });
  });

  it("sees through a '- ' the model left on the line (the doubled-bullet case)", () => {
    expect(factLine("- **2026-11-24:** Pat Example sent the link to Sam Sample.")).toEqual({ drop: true });
  });

  it("keeps lines that carry a fact or are not a sending clause, exactly as written", () => {
    for (const line of [
      "2026-11-24: Pat sent the signed contract to Sam.",
      "2026-11-24: Pat sent the invoice to Acme Plumbing.",
      "2026-11-24: Pat sent the link to Sam for the 2026-12-04 review.",
      "2026-11-24: Pat forwarded the county notice that the permit is revoked.",
      "2026-11-24: Pat sent the team home early because of the storm.",
      "2026-11-24: Acme Plumbing shared that it will not renew in 2027.",
      "2026-11-24: Pat sent the link to the whole team.",
    ]) expect(factLine(line)).toBeNull();
  });

  it("an append-paragraph in a dated list keeps its '- ' marker when its line is cut to the fact (review item 8)", () => {
    const rule = { sections: ["Key Interactions"], updatesHeading: "Updates" };
    const out = activityGuard([{ op: "append-paragraph", section: "Key Interactions", text: "- **2026-11-24:** Pat sent the notes to Sam: the review moves to Mondays from December." }], rule);
    expect(out.patches[0]).toMatchObject({ text: "- **2026-11-24:** The review moves to Mondays from December." });
    const bullet = activityGuard([{ op: "append-bullet", section: "Key Interactions", text: "- **2026-11-24:** Pat sent the notes to Sam: the review moves to Mondays from December." }], rule);
    expect(bullet.patches[0]).toMatchObject({ text: "**2026-11-24:** The review moves to Mondays from December." });
  });

  it("in a reply: the activity line is left out and the page is not changed", () => {
    const reply = JSON.stringify({
      updates: [{ key: PAT.key, patches: [{ op: "append-bullet", section: "Key Interactions", text: "- **2026-11-24:** Pat Example sent the link to Sam Sample." }] }],
      new_pages: [],
    });
    const r = checkReply(reply, { shortlist: [PAT], schema, sourceText: "Pat Example sent the link to Sam Sample." });
    expect(r.ok && r.plan.updates.flatMap((u) => u.patches)).toEqual([]);
  });
});

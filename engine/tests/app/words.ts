import { expect } from "vitest";

/** What a person reads on a screen: the words, no markup, no script. Used by the "no retired words" checks. */
export function visibleText(html: string): string {
  return html
    .replace(/<(script|style)[\s\S]*?<\/\1>/gi, " ")
    .replace(/<[^>]*>/g, " ")
    .replace(/&#64;/g, "@")
    .replace(/&amp;/g, "&").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/&#39;/g, "'")
    .replace(/\s+/g, " ")
    .trim();
}

/** Words the sharing screens do not use any more (a mail domain and a shelf name as a hint are fine). */
const RETIRED = /\b(grants?|principals?|sensitive|reviewers?|via tags?|share by tag)\b/i;
const SLUG = /\bt-[0-9a-f]{12}\b/;
const DRAWER_WORD = /\bdrawers?\b/i;

/** Every retired word or slug in the visible text, each with a bit of what is around it. */
export function wordProblems(html: string): string[] {
  const text = visibleText(html);
  const out: string[] = [];
  for (const re of [RETIRED, SLUG, DRAWER_WORD]) {
    const g = new RegExp(re.source, re.flags.includes("i") ? "gi" : "g");
    for (const m of text.matchAll(g)) out.push(`${m[0]}: …${text.slice(Math.max(0, (m.index ?? 0) - 30), (m.index ?? 0) + 40)}…`);
  }
  return out;
}

/** Fails, naming the screen, when a retired word or a t- slug shows in what a person reads. */
export function expectNoRetiredWords(html: string, where: string): void {
  expect(wordProblems(html), `retired word or slug on ${where}`).toEqual([]);
}

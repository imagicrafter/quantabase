import type { Patch } from "../entities/sections.js";
import type { Plan, PlannedNewPage, PlannedUpdate } from "./output.js";

/**
 * Links in page text name pages by title, the wiki's own convention
 * ("[[Northwind Route Planner Pilot]]"; the database resolves a link by key,
 * title or alias, 0051). A model sometimes writes the key instead
 * ("[[meeting:01abc...]]"), which reads as noise. A key-form link whose key
 * is a page the owner has (the shortlist, the index, this reply's new pages,
 * or one lookup of the rest) is rewritten to that page's title. Anything
 * else, a key the Engine does not know included, is left exactly as written:
 * only the link itself is ever replaced, never text around it.
 */

const LINK = /\[\[([^\]|#]+)([|#][^\]]*)?\]\]/g;
const PREFIXED = /^[a-z][a-z0-9-]*:\S+$/;
const EMAIL = /^[^\s@]+@[a-z0-9.-]+\.[a-z]{2,}$/;
const DOMAIN = /^(?!www\.)[a-z0-9-]+(\.[a-z0-9-]+)+$/;

/** A link target written as a key (prefix:slug, an address, a domain), not a title. */
export function isKeyForm(target: string): boolean {
  const t = target.trim();
  return t === t.toLowerCase() && (PREFIXED.test(t) || EMAIL.test(t) || DOMAIN.test(t));
}

/** The key-form link targets in a text, lower case. */
export function keyLinks(text: string): string[] {
  return [...text.matchAll(LINK)].map((m) => (m[1] ?? "").trim()).filter(isKeyForm).map((k) => k.toLowerCase());
}

/** The text with every key-form link to a known page named by its title; everything else as written. */
export function titleLinks(text: string, titleOf: (key: string) => string | undefined): string {
  if (!text.includes("[[")) return text;
  return text.replace(LINK, (whole, target: string, rest: string | undefined) => {
    if (!isKeyForm(target)) return whole;
    const title = titleOf(target.trim().toLowerCase())?.replace(/[[\]|#]/g, " ").replace(/\s+/g, " ").trim();
    // A section anchor and a shown name are kept: [[acme.example#Notes|their notes]] -> [[Acme#Notes|their notes]].
    return title ? `[[${title}${rest ?? ""}]]` : whole;
  });
}

function patchTexts(p: Patch): string[] {
  switch (p.op) {
    case "append-bullet":
    case "append-paragraph":
      return [p.text];
    case "replace-line":
      return [p.new];
    case "new-section-after":
      return [p.text ?? ""];
  }
}

/** Every key-form link target in the text a plan adds. */
export function planKeyLinks(plan: Plan): string[] {
  const texts = [
    ...plan.updates.flatMap((u) => u.patches.flatMap(patchTexts)),
    ...plan.newPages.flatMap((n) => n.sections.map((s) => s.text)),
  ];
  return [...new Set(texts.flatMap(keyLinks))];
}

function patchLinks(p: Patch, titleOf: (key: string) => string | undefined): Patch {
  switch (p.op) {
    case "append-bullet":
    case "append-paragraph":
      return { ...p, text: titleLinks(p.text, titleOf) };
    case "replace-line":
      return { ...p, new: titleLinks(p.new, titleOf) };
    case "new-section-after":
      return p.text === undefined ? p : { ...p, text: titleLinks(p.text, titleOf) };
  }
}

/** The plan with key-form links to known pages named by title. `titles` maps lower-case key to title. */
export function planTitleLinks(plan: Plan, titles: ReadonlyMap<string, string>): Plan {
  const titleOf = (key: string): string | undefined => titles.get(key);
  const updates: PlannedUpdate[] = plan.updates.map((u) => ({ ...u, patches: u.patches.map((p) => patchLinks(p, titleOf)) }));
  const newPages: PlannedNewPage[] = plan.newPages.map((n) => ({
    ...n, sections: n.sections.map((s) => ({ ...s, text: titleLinks(s.text, titleOf) })),
  }));
  return { ...plan, updates, newPages };
}

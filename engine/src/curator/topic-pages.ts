import { z } from "zod";
import { DATA_NOTICE, inline, newBlockId, wrap } from "./guard.js";
import type { TopicPage } from "./store.js";
import {
  FIT_RULES, MAX_TOPICS, PERSONAL_RULES, catalogueBlock, decode, knownSlugs, personalOf, type Catalogue, type Personal,
} from "./topics.js";

/**
 * Filing wiki pages (0090): each page by its OWN title and short summary,
 * a batch at a time, against the owner's topics and, during a filing
 * request, the new themes the taxonomy pass proposed (ids t1, t2, ...).
 * A page that fits nothing gets no topic and is looked at again later.
 */

/** Pages in one filing call. */
export const PAGE_BATCH = 25;
/** Characters of a page's summary (or body start) the model reads; curator_topic_pages cuts at 400. */
export const PAGE_TEXT_CHARS = 400;

/** A theme the taxonomy pass proposed, not a topic yet. */
export type Theme = { readonly id: string; readonly name: string; readonly description: string };

export type PageDecision = {
  readonly personal: Personal;
  /** Existing topic slugs. */
  readonly topics: readonly string[];
  /** Proposed theme ids. */
  readonly themes: readonly string[];
};

/** Output tokens for one call: the JSON per page, plus room for a reasoning model's thinking. */
export const pagesOutputTokens = (n: number): number => 40 * n + 1_500;

const OUTPUT = `OUTPUT (one JSON object, nothing else)
{"pages": [{"n": <page number>, "personal": "none"|"whole"|"mixed", "topics": ["<slug or theme id>"]}]}
One entry for every page, by its number. "topics": [] when nothing clearly fits.`;

function themeLines(themes: readonly Theme[]): string[] {
  if (themes.length === 0) return [];
  return [
    "NEW THEMES (id | name | description): not topics yet. Use a theme id like a slug when it fits a page better than every topic.",
    ...themes.map((t) => `- ${t.id} | ${inline(t.name, 60)} | ${inline(t.description || "(no description)", 200)}`),
    "",
  ];
}

export function buildPagesPrompt(pages: readonly TopicPage[], cat: Catalogue, themes: readonly Theme[] = [], blockId: string = newBlockId()): string {
  const body = pages.map((p, i) =>
    `PAGE ${i + 1}\nTitle: ${inline(p.title, 200)}\nDrawer: ${inline(p.drawer, 40)}\nAbout: ${inline(p.text || p.description || "(nothing)", PAGE_TEXT_CHARS)}`,
  ).join("\n\n");
  return [
    "TASK",
    "File each of these wiki pages under the owner's topics by what the page itself is about, and say whether each is personal.",
    "",
    PERSONAL_RULES, "",
    ...catalogueBlock(cat),
    ...themeLines(themes),
    `RULES\nPick 0, 1 or ${MAX_TOPICS} per page. A "whole" personal page takes only topics marked [personal] and never a theme; a business page never takes a [personal] topic.\n${FIT_RULES}`,
    "",
    OUTPUT, "",
    DATA_NOTICE,
    wrap(body, blockId),
  ].join("\n");
}

const Entry = z.object({
  n: z.number().int(),
  personal: z.string().max(20).optional(),
  topics: z.array(z.string().max(80)).max(20).optional(),
}).passthrough();

/**
 * Read a pages reply: one decision per page number given; pages left out,
 * or with a personal answer that is not explicit, get none (and are not
 * filed: tried again later). Unknown slugs and theme ids are dropped; a
 * personal page never keeps a theme. At most MAX_TOPICS in all.
 */
export function parsePagesReply(
  text: string, count: number, slugs: ReadonlySet<string>, themeIds: ReadonlySet<string> = new Set(),
): ReadonlyMap<number, PageDecision> {
  const r = z.object({ pages: z.array(Entry).max(200) }).passthrough().safeParse(decode(text));
  const out = new Map<number, PageDecision>();
  if (!r.success) return out;
  for (const p of r.data.pages) {
    if (p.n < 1 || p.n > count || out.has(p.n)) continue;
    // An unclear personal answer files nothing: the page is tried again later.
    const personal = personalOf(p.personal);
    if (!personal) continue;
    const topics = knownSlugs(p.topics, slugs);
    const themes = personal === "whole" ? [] : knownSlugs(p.topics, themeIds).slice(0, MAX_TOPICS - topics.length);
    out.set(p.n, { personal, topics, themes });
  }
  return out;
}

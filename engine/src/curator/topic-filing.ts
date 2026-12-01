import { logger } from "../log/logger.js";
import type { ModelBackend } from "./model.js";
import { costOf } from "./prices.js";
import type { ClaimedItem, Store } from "./store.js";
import { PAGE_BATCH, PAGE_TEXT_CHARS, buildPagesPrompt, pagesOutputTokens } from "./topic-pages.js";
import { TAXONOMY_BATCH, THEMES_MAX, THEME_OUTPUT_TOKENS, buildTaxonomyPrompt } from "./topic-taxonomy.js";
import { FILING_SYSTEM, buildFilingPrompt, parseFiling, readCatalogue, type Catalogue } from "./topics.js";
import { addUsage, emptyUsage, mergeUsage, type Usage } from "./usage.js";

/**
 * Automatic topics in the curator run (0089, 0090):
 *
 *   makeFiler       files each new item before it is curated, by meaning,
 *                   under 0 to 2 existing topics. Only items with no rule
 *                   topics; the database keeps the rest of the rules. A
 *                   failed call or an unreadable reply leaves the item
 *                   unfiled: owner-only, as before. The item's topics decide
 *                   which pages it may update; its NEW pages are filed on
 *                   their own (topic-refile.ts), never by the item's topics.
 *   refileEstimate  what a filing request may cost, shown before the owner
 *                   says yes.
 */

/** Output tokens the filing model may use for one item. */
const ITEM_OUTPUT_TOKENS = 400;

export type FiledResult = {
  readonly item: ClaimedItem;
  readonly usage: Usage;
  readonly filed: boolean;
  /** A private item filed under a shared topic: kept off its shared pages (0089). */
  readonly keptOffShared?: boolean;
};
export type Filer = (item: ClaimedItem) => Promise<FiledResult>;

type FilingStore = Pick<Store, "topicCatalogue" | "fileItem"> & Partial<Pick<Store, "itemFileLater" | "itemFileDue">>;

const failed = (err: unknown) => (err instanceof Error ? err.message : "error");

/** A filer for one run: the catalogue is read once, on the first item that needs it. */
/** Put an item back for a filing retry (0090); a database without it is left alone. */
async function later(store: FilingStore, item: ClaimedItem, why: string): Promise<void> {
  logger.warn({ item: item.id }, `curator: ${why}; item stays unfiled and is tried again later`);
  if (typeof store.itemFileLater !== "function") return;
  await store.itemFileLater(item.id).catch((err: unknown) => logger.warn({ item: item.id, error: failed(err) }, "curator: filing retry not recorded"));
}

/** File one item against a catalogue. A failed call or an unusable reply puts it back for a retry (N-c). */
async function fileWith(store: FilingStore, model: ModelBackend, name: string, cat: Catalogue, item: ClaimedItem): Promise<FiledResult> {
  const as = { item, usage: emptyUsage(), filed: false };
  // No answer yet (a failed call, an unusable reply): written as "unclear",
  // so the writer leaves personal parts out of its pages (F1). A retry that
  // later answers none or mixed can then not carry personal details anywhere.
  const unsure = { ...as, item: { ...item, personal: "unclear" as const } };
  let usage = emptyUsage();
  try {
    const reply = await model.complete(FILING_SYSTEM, buildFilingPrompt(item, cat), ITEM_OUTPUT_TOKENS);
    usage = addUsage(usage, name, reply);
    const filing = reply.finish === "length" ? null : parseFiling(reply.text, new Set(cat.topics.map((t) => t.slug)));
    if (!filing) {
      await later(store, item, "filing reply not usable");
      return { ...unsure, usage };
    }
    // An unclear personal answer (0090): recorded, not filed; the item's
    // pages are then treated as personal, and the writer skips personal parts.
    if (filing.personal === "unclear") {
      await store.fileItem(item.id, [], "unclear", null);
      logger.warn({ item: item.id, model: name }, "curator: unclear personal answer; item recorded unclear, not filed");
      return { ...as, item: { ...item, personal: "unclear" as const }, usage };
    }
    // New topics are never asked for by name (0090): they come from pages that share a theme.
    const r = await store.fileItem(item.id, filing.topics, filing.personal, null);
    if (!r.filed) return { ...as, usage };
    logger.info({ item: item.id, topics: r.topics.length, personal: r.personal }, "curator: item filed");
    return {
      item: { ...item, topics: r.topics, autoFiled: true, ...(r.personal ? { personal: r.personal } : {}) }, usage, filed: true,
      ...(r.keptOffShared ? { keptOffShared: true } : {}),
    };
  } catch (err) {
    await later(store, item, `filing failed (${failed(err)})`);
    return { ...unsure, usage };
  }
}

/** A filer for one run: the catalogue is read once, on the first item that needs it. */
export function makeFiler(store: FilingStore, model: ModelBackend, name: string): Filer {
  // null: a database before 0089 (no catalogue: filing is skipped, as before).
  // An error: a real failure to read it, handled like a failed filing call.
  let catalogue: Promise<Catalogue | null | Error> | undefined;
  const load = () =>
    (catalogue ??= store.topicCatalogue().then((d) => (d === null ? null : readCatalogue(d))).catch((err: unknown) => {
      logger.warn({ error: failed(err) }, "curator: topic catalogue not read; items are tried again later");
      return err instanceof Error ? err : new Error(failed(err));
    }));
  return async (item) => {
    if (item.topics.length > 0) return { item, usage: emptyUsage(), filed: false };
    const cat = await load();
    if (cat instanceof Error) {
      // Like a failed call: not filed, retried later, written as unclear (personal parts left out).
      await later(store, item, `topic catalogue not read (${cat.message})`);
      return { item: { ...item, personal: "unclear" as const }, usage: emptyUsage(), filed: false };
    }
    return cat ? fileWith(store, model, name, cat, item) : { item, usage: emptyUsage(), filed: false };
  };
}

/**
 * Items whose filing failed before and whose retry is due (0090, N-c): filed
 * again; one that fails again waits longer (the database's backoff), so this
 * never calls the model every run for the same item.
 */
export async function fileDueItems(
  store: FilingStore, model: ModelBackend, name: string, over: () => boolean,
): Promise<{ readonly filed: number; readonly retried: number; readonly usage: Usage }> {
  if (typeof store.itemFileDue !== "function") return { filed: 0, retried: 0, usage: emptyUsage() };
  const due = await store.itemFileDue(10);
  if (due.length === 0) return { filed: 0, retried: 0, usage: emptyUsage() };
  const cat = readCatalogue(await store.topicCatalogue());
  let usage = emptyUsage();
  let filed = 0;
  let retried = 0;
  for (const item of due) {
    if (over()) break;
    const r = await fileWith(store, model, name, cat, item);
    usage = mergeUsage(usage, r.usage);
    retried += 1;
    if (r.filed) filed += 1;
  }
  return { filed, retried, usage };
}

export type Estimate = {
  readonly pages: number;
  readonly calls: number;
  readonly inputTokens: number;
  readonly outputTokens: number;
  /** Null for a model with no price. */
  readonly usd: number | null;
};

const EMPTY: Catalogue = { topics: [], corrections: [], curatorMade: 0, cap: 15, minPages: 3 };
/** Characters per page in the taxonomy list (title, drawer and a 160-character summary), and per proposed theme. */
const CORPUS_LINE_CHARS = 260;
const THEME_LINE_CHARS = 120;

/**
 * The cost of a filing request over `pages` pages (0090), before the owner
 * says yes. Four characters to a token.
 *   taxonomy  ceil(corpus / 300) calls (the business pages it reads, at most 1000):
 *             fixed prompt + catalogue + corpus x 260 chars in;
 *             THEME_OUTPUT_TOKENS out each
 *   filing    ceil(pages / 25) calls: fixed prompt + catalogue + up to 12 themes x 120 chars in,
 *             plus pages x (400 + 120) chars; pagesOutputTokens(25) out each (40 a page + 1500)
 *   usd       each call at its own rate (prices.ts, per million), summed
 * An upper bound: most summaries are shorter than 400 characters, and a
 * resumed request reuses its themes.
 */
export function refileEstimate(pages: number, model: string, catalogueChars: number, corpusPages = pages): Estimate {
  const n = Math.max(0, Math.floor(pages));
  // The taxonomy reads the whole corpus (curator_topic_corpus), not only the pages to file.
  const corpus = n === 0 ? 0 : Math.max(n, Math.min(1_000, Math.floor(corpusPages)));
  const taxCalls = corpus === 0 ? 0 : Math.ceil(corpus / TAXONOMY_BATCH);
  const fileCalls = Math.ceil(n / PAGE_BATCH);
  const taxFixed = buildTaxonomyPrompt([], EMPTY, THEMES_MAX, "00000000").length;
  const fileFixed = buildPagesPrompt([], EMPTY, [], "00000000").length;
  const tok = (chars: number) => Math.ceil(chars / 4);
  const taxIn = taxCalls === 0 ? 0 : tok(taxFixed + catalogueChars) + Math.ceil(tok(corpus * CORPUS_LINE_CHARS) / taxCalls);
  const fileIn = fileCalls === 0 ? 0 : tok(fileFixed + catalogueChars + THEMES_MAX * THEME_LINE_CHARS) + Math.ceil(tok(n * (PAGE_TEXT_CHARS + 120)) / fileCalls);
  const fileOut = pagesOutputTokens(Math.min(PAGE_BATCH, n));
  const inputTokens = taxCalls * taxIn + fileCalls * fileIn;
  const outputTokens = taxCalls * THEME_OUTPUT_TOKENS + fileCalls * fileOut;
  // Priced call by call: a model's long-context rate depends on one call's size, not the run's.
  const tax = costOf(model, { input: taxIn, output: THEME_OUTPUT_TOKENS });
  const file = costOf(model, { input: fileIn, output: fileOut });
  const usd = tax === null || file === null ? null : taxCalls * tax + fileCalls * file;
  return { pages: n, calls: taxCalls + fileCalls, inputTokens, outputTokens, usd };
}

import { logger } from "../log/logger.js";
import type { ModelBackend } from "./model.js";
import { costOf } from "./prices.js";
import type { ClaimedItem, Store } from "./store.js";
import {
  FILING_PAGE_CHARS, FILING_SYSTEM, buildFilingPrompt, buildPagesPrompt, parseFiling, parsePagesFiling, readCatalogue,
  type Catalogue,
} from "./topics.js";
import { addUsage, emptyUsage, type Usage } from "./usage.js";

/**
 * Automatic topics in the curator run (0089):
 *
 *   makeFiler     files each new item before it is curated. Only items with
 *                 no rule topics; the database keeps the rest of the rules.
 *                 A failed call or an unreadable reply leaves the item
 *                 unfiled: owner-only, as before.
 *   fileBacklog   the one-time filing of existing pages the owner asked for
 *                 on the Topics screen, in batches of FILING_BATCH.
 *   backfillEstimate  what such a run may cost, shown before the owner says yes.
 */

export const FILING_BATCH = 10;
/** Output tokens the filing model may use for one item, and per page in a batch. */
const ITEM_OUTPUT_TOKENS = 400;
const PAGE_OUTPUT_TOKENS = 60;

export type FiledResult = {
  readonly item: ClaimedItem;
  readonly usage: Usage;
  readonly filed: boolean;
  /** A private item filed under a shared topic: kept off its shared pages (0089). */
  readonly keptOffShared?: boolean;
};
export type Filer = (item: ClaimedItem) => Promise<FiledResult>;

type FilingStore = Pick<Store, "topicCatalogue" | "fileItem">;

const failed = (err: unknown) => (err instanceof Error ? err.message : "error");

/** A filer for one run: the catalogue is read once, on the first item that needs it. */
export function makeFiler(store: FilingStore, model: ModelBackend, name: string): Filer {
  let catalogue: Promise<Catalogue | null> | undefined;
  const load = () =>
    (catalogue ??= store.topicCatalogue().then((d) => (d === null ? null : readCatalogue(d))).catch((err: unknown) => {
      logger.warn({ error: failed(err) }, "curator: topic catalogue not read; items stay unfiled");
      return null;
    }));
  return async (item) => {
    const as = { item, usage: emptyUsage(), filed: false };
    if (item.topics.length > 0) return as;
    const cat = await load();
    if (!cat) return as;
    let usage = emptyUsage();
    try {
      const reply = await model.complete(FILING_SYSTEM, buildFilingPrompt(item, cat), ITEM_OUTPUT_TOKENS);
      usage = addUsage(usage, name, reply);
      const filing = reply.finish === "length" ? null : parseFiling(reply.text, new Set(cat.topics.map((t) => t.slug)));
      if (!filing) {
        logger.warn({ item: item.id, model: name }, "curator: filing reply not usable; item stays unfiled");
        return { ...as, usage };
      }
      const r = await store.fileItem(item.id, filing.topics, filing.personal, filing.newTopic);
      if (!r.filed) return { ...as, usage };
      logger.info({ item: item.id, topics: r.topics.length, personal: r.personal }, "curator: item filed");
      return {
        item: { ...item, topics: r.topics, ...(r.personal ? { personal: r.personal } : {}) }, usage, filed: true,
        ...(r.keptOffShared ? { keptOffShared: true } : {}),
      };
    } catch (err) {
      logger.warn({ item: item.id, error: failed(err) }, "curator: filing failed; item stays unfiled");
      return { ...as, usage };
    }
  };
}

type BacklogStore = Pick<Store, "topicCatalogue" | "backfillNext" | "backfillPages" | "pageFile" | "backfillFinish">;

/** One run of the one-time filing, when the owner asked for one. Null when nothing was asked. */
export async function fileBacklog(
  store: BacklogStore, model: ModelBackend, name: string, over: () => boolean,
): Promise<{ readonly filed: number; readonly usage: Usage } | null> {
  const req = await store.backfillNext();
  if (!req) return null;
  let usage = emptyUsage();
  let filed = 0;
  let read = 0;
  let left = req.limit;
  try {
    const cat = readCatalogue(await store.topicCatalogue());
    const slugs = new Set(cat.topics.map((t) => t.slug));
    while (left > 0 && !over()) {
      const pages = await store.backfillPages(Math.min(FILING_BATCH, left));
      if (pages.length === 0) {
        left = 0;
        break;
      }
      const reply = await model.complete(FILING_SYSTEM, buildPagesPrompt(pages, cat), PAGE_OUTPUT_TOKENS * pages.length + 200);
      usage = addUsage(usage, name, reply);
      const got = reply.finish === "length" ? new Map() : parsePagesFiling(reply.text, pages.length, slugs);
      for (const [i, page] of pages.entries()) {
        // A page the model left out stays owner-only (no topic) and is not offered again.
        const f = got.get(i + 1) ?? { topics: [], personal: "none" as const, newTopic: null };
        if (await store.pageFile(page.id, f.topics, f.personal, f.newTopic)) filed += 1;
      }
      left -= pages.length;
      read += pages.length;
    }
    await store.backfillFinish(req.id, filed, read, left <= 0);
    logger.info({ filed, done: left <= 0 }, "curator: existing pages filed");
  } catch (err) {
    logger.warn({ error: failed(err) }, "curator: filing existing pages stopped");
    await store.backfillFinish(req.id, filed, read, true, "filing stopped; ask again to go on").catch(() => undefined);
  }
  return { filed, usage };
}

export type Estimate = {
  readonly pages: number;
  readonly calls: number;
  readonly inputTokens: number;
  readonly outputTokens: number;
  /** Null for a model with no price. */
  readonly usd: number | null;
};

const EMPTY: Catalogue = { topics: [], corrections: [], curatorMade: 0, cap: 15 };

/**
 * The cost of filing `pages` existing pages, before the owner says yes:
 *   calls  = ceil(pages / 10)
 *   input  = calls x (fixed prompt + catalogue) / 4  +  pages x (1500 + 200) / 4   tokens
 *   output = pages x 60 tokens
 *   usd    = input x input price + output x output price (prices.ts, per million)
 * An upper bound: short pages read less than 1500 characters.
 */
export function backfillEstimate(pages: number, model: string, catalogueChars: number): Estimate {
  const n = Math.max(0, Math.floor(pages));
  const calls = Math.ceil(n / FILING_BATCH);
  const fixed = buildPagesPrompt([], EMPTY, "00000000").length;
  const inputTokens = calls * Math.ceil((fixed + catalogueChars) / 4) + n * Math.ceil((FILING_PAGE_CHARS + 200) / 4);
  const outputTokens = n * PAGE_OUTPUT_TOKENS;
  return { pages: n, calls, inputTokens, outputTokens, usd: costOf(model, { input: inputTokens, output: outputTokens }) };
}

import { db } from "../db.js";
import { DEFAULT_TUNING, parseTuning, type Tuning } from "./tuning.js";
import { logger } from "../log/logger.js";
import type { Candidate } from "./output.js";
import type { IndexRow } from "./page-index.js";
import { parseRules, type OwnerRule } from "./owner-rules.js";
import type { DrivePage } from "./drive-match.js";
import type { Overlay } from "../entities/layout-schema.js";
import { parseLayoutRow } from "../entities/layout-store.js";

/**
 * The curator's only way into the database: the 0053 functions, granted to
 * the service role alone. No function takes an owner argument; the owner is
 * always the owner of the item named.
 *
 * Log lines carry the function name and error code only, never arguments
 * (they hold page and mail text).
 */

export class StoreError extends Error {
  constructor(
    readonly fn: string,
    readonly code: string | undefined,
    message: string,
    /** The database's HINT, kept only for the 0092 twin codes (a page id). */
    readonly hint?: string,
  ) {
    super(message);
  }
}

/** 0092: a new page's key is on an owner-only page in another topic (HINT: its id); update that page. */
export const TWIN_MERGE_CODE = "KBT01";
/** 0092: a new page's key is in another topic and merging could widen who reads it: the owner decides. */
export const TWIN_REVIEW_CODE = "KBT02";
const TWIN_CODES: readonly string[] = [TWIN_MERGE_CODE, TWIN_REVIEW_CODE];

async function call(fn: string, args: Readonly<Record<string, unknown>> = {}): Promise<unknown> {
  const { data, error } = await db().rpc(fn, args);
  if (error) {
    // 22023 carries one of the database's own fixed RAISE texts (no
    // arguments, no page or mail content): log it so the failure is clear.
    // The 0092 twin codes carry fixed texts too, and a page id as HINT.
    const fixed = error.code === "22023" || TWIN_CODES.includes(error.code);
    logger.warn({ fn, code: error.code, ...(fixed ? { error: error.message.slice(0, 300) } : {}) }, "curator RPC failed");
    const hint = TWIN_CODES.includes(error.code) && typeof error.hint === "string" ? error.hint : undefined;
    throw new StoreError(fn, error.code, fixed ? error.message : `${fn} failed`, hint);
  }
  return data;
}

/** PostgREST: no function with these arguments (a migration not applied yet). */
const MISSING_FUNCTION = "PGRST202";

const rows = (data: unknown): Array<Record<string, unknown>> =>
  Array.isArray(data) ? (data as Array<Record<string, unknown>>) : [];

const str = (v: unknown): string => (typeof v === "string" ? v : "");
const strOrNull = (v: unknown): string | null => (typeof v === "string" ? v : null);

/** {model: tokens} from the settings; anything that is not a positive whole number is ignored. */
export function tokenLimits(v: unknown): Record<string, number> {
  if (!v || typeof v !== "object" || Array.isArray(v)) return {};
  return Object.fromEntries(
    Object.entries(v as Record<string, unknown>).filter(([, n]) => typeof n === "number" && Number.isInteger(n) && n > 0),
  ) as Record<string, number>;
}
const list = (v: unknown): string[] => (Array.isArray(v) ? v.map(String) : []);
const obj = (v: unknown): Record<string, unknown> =>
  v && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : {};

export type CuratorSettings = {
  readonly enabled: boolean;
  readonly model: string;
  readonly templates: readonly string[];
  readonly batchSize: number;
  readonly hasModelKey: boolean;
};

export type ClaimedItem = {
  readonly id: string;
  readonly owner_email: string | null;
  readonly source: string;
  readonly source_id: string;
  readonly version: number;
  readonly title: string | null;
  readonly body: string;
  readonly topics: readonly string[];
  readonly metadata: Record<string, unknown>;
  readonly source_created_at: string | null;
  readonly received_at: string;
  readonly released: boolean;
  /** Set by automatic topics (0089): "mixed" makes the writer leave the personal parts out. */
  readonly personal?: "none" | "whole" | "mixed" | "unclear";
  /**
   * Filed automatically this run (no rule topics; 0090). A business item's
   * new pages are then saved untopiced and filed on their own, by their own
   * subject, never by the item's.
   */
  readonly autoFiled?: boolean;
};

/** A full page row from curator_candidates: what a save needs to rebuild it. */
export type PageRow = Candidate & {
  readonly template: string | null;
  readonly aliases: readonly string[];
  readonly topics: readonly string[];
  readonly status: string;
  readonly tags: readonly string[];
  readonly related: readonly string[];
  readonly sources: readonly unknown[];
  readonly generated: Record<string, unknown> | null;
  readonly verified: readonly unknown[];
  readonly matched_on: string;
};

/** A page that answers to a proposed new page's name (curator_name_match, 0067). */
export type NameMatch = { readonly id: string; readonly key: string; readonly title: string; readonly score: number; readonly how: string };

export type SaveRow = { readonly id: string; readonly changed: boolean; readonly created: boolean };

export type ApprovedReview = {
  readonly id: string;
  readonly item_id: string;
  readonly page_id: string | null;
  readonly page_key: string;
  readonly kind: "update" | "new_page";
  readonly proposal: Record<string, unknown>;
  readonly base_hash: string | null;
};

export type QueuedSummary = {
  readonly id: string;
  readonly drawer: string;
  readonly title: string;
  readonly description: string | null;
  readonly body: string;
  readonly summary_queued_at: string;
};

function toClaimed(r: Record<string, unknown>): ClaimedItem {
  return {
    id: str(r["id"]),
    owner_email: strOrNull(r["owner_email"]),
    source: str(r["source"]),
    source_id: str(r["source_id"]),
    version: typeof r["version"] === "number" ? r["version"] : 1,
    title: strOrNull(r["title"]),
    body: str(r["body"]),
    topics: list(r["topics"]),
    metadata: obj(r["metadata"]),
    source_created_at: strOrNull(r["source_created_at"]),
    received_at: str(r["received_at"]),
    released: r["released"] === true,
  };
}

/** The 0090 probe, once per process (pendingPagesSupported). */
let probe: Promise<boolean> | undefined;

function toPageRow(r: Record<string, unknown>): PageRow {
  return {
    id: str(r["id"]),
    drawer: str(r["drawer"]),
    key: str(r["key"]),
    template: strOrNull(r["template"]),
    title: str(r["title"]),
    aliases: list(r["aliases"]),
    description: strOrNull(r["description"]),
    fields: obj(r["fields"]),
    topics: list(r["topics"]),
    status: str(r["status"]) || "unreviewed",
    tags: list(r["tags"]),
    related: list(r["related"]),
    sources: Array.isArray(r["sources"]) ? (r["sources"] as unknown[]) : [],
    generated: r["generated"] ? obj(r["generated"]) : null,
    verified: Array.isArray(r["verified"]) ? (r["verified"] as unknown[]) : [],
    body: str(r["body"]),
    content_hash: str(r["content_hash"]),
    matched_on: str(r["matched_on"]),
  };
}

export const store = {
  async settings(): Promise<CuratorSettings> {
    const r = rows(await call("curator_settings_get"))[0] ?? {};
    return {
      enabled: r["enabled"] === true,
      model: str(r["model"]) || "openai-gpt-oss-120b",
      templates: list(r["templates"]),
      batchSize: typeof r["batch_size"] === "number" ? r["batch_size"] : 10,
      hasModelKey: r["has_model_key"] === true,
    };
  },

  async tickSecretOk(secret: string): Promise<boolean> {
    return (await call("curator_tick_secret_ok", { p_secret: secret })) === true;
  },

  async modelKey(): Promise<string | null> {
    const key = await call("curator_model_key");
    return typeof key === "string" && key !== "" ? key : null;
  },

  /**
   * Start a run with a lease (0064). Before 0064 is applied the old
   * one-argument start is used, so an update never stops the curator.
   */
  async runStart(mode: "tick" | "batch", holder?: string, leaseSeconds = 180): Promise<string | null> {
    if (holder) {
      try {
        return strOrNull(await call("curator_run_start", { p_mode: mode, p_holder: holder, p_lease_seconds: leaseSeconds }));
      } catch (err) {
        if (!(err instanceof StoreError && err.code === MISSING_FUNCTION)) throw err;
      }
    }
    return strOrNull(await call("curator_run_start", { p_mode: mode }));
  },

  /** Renew a run's lease. False once the run was reclaimed as stale. */
  async heartbeat(run: string, leaseSeconds = 180): Promise<boolean> {
    try {
      return (await call("curator_run_heartbeat", { p_run: run, p_lease_seconds: leaseSeconds })) === true;
    } catch (err) {
      if (err instanceof StoreError && err.code === MISSING_FUNCTION) return true;
      throw err;
    }
  },

  /** On boot: close runs an earlier process left running. */
  async runReclaim(holder: string): Promise<number> {
    const n = await call("curator_run_reclaim", { p_holder: holder });
    return typeof n === "number" ? n : 0;
  },

  /** Note a poke that carried the right secret, and what was done with it. */
  async tickSeen(outcome: "started" | "busy" | "skipped" | "failed"): Promise<void> {
    await call("curator_tick_seen", { p_outcome: outcome });
  },

  async runFinish(run: string, ok: boolean, stats: Record<string, unknown>): Promise<void> {
    await call("curator_run_finish", { p_run: run, p_ok: ok, p_stats: stats });
  },

  /** Run the Pipeline ticket checks (0072); the service calls it at the end of each run. */
  async ticketsSync(): Promise<void> {
    await call("curator_tickets_sync", {});
  },

  async lastRunAt(): Promise<string | null> {
    return strOrNull(await call("curator_last_run_at"));
  },

  async pokeFailures(since: string): Promise<{ failed: number; lastError: string | null }> {
    const r = rows(await call("curator_poke_failures", { p_since: since }))[0] ?? {};
    return { failed: typeof r["failed"] === "number" ? r["failed"] : 0, lastError: strOrNull(r["last_error"]) };
  },

  async pruneHistory(): Promise<number> {
    const n = await call("page_history_prune", {});
    return typeof n === "number" ? n : 0;
  },

  async claim(limit: number): Promise<readonly ClaimedItem[]> {
    return rows(await call("curator_claim", { p_limit: limit, p_lease_seconds: 600 })).map(toClaimed);
  },

  /** Items whose filing failed and whose retry is due (0090): only what the filing prompt reads. */
  async itemFileDue(limit: number): Promise<readonly ClaimedItem[]> {
    return rows(await call("curator_item_file_due", { p_limit: limit })).map(toClaimed);
  },

  /** The filing call failed or was unusable: the item waits for a retry (backoff), its pages with it. */
  async itemFileLater(itemId: string): Promise<boolean> {
    return (await call("curator_item_file_later", { p_item_id: itemId })) === true;
  },

  /** Does the database have 0090 (untopiced new pages)? Asked once per process. */
  pendingPagesSupported(): Promise<boolean> {
    probe ??= call("curator_topic_pages", { p_limit: 1, p_mode: "due", p_after: null }).then(
      () => true,
      (err: unknown) => {
        probe = undefined;
        if (err instanceof StoreError && err.code === MISSING_FUNCTION) {
          probe = Promise.resolve(false);
          return false;
        }
        return true;
      },
    );
    return probe;
  },


  /** The item owner's page rules (0100). */
  async pageRules(itemId: string): Promise<readonly OwnerRule[]> {
    return parseRules(await call("curator_page_rules", { p_item_id: itemId }));
  },

  /** True the first time only: the first change under a new rule waits for the owner (0100). */
  async holdRuleOnce(itemId: string, ruleId: string): Promise<boolean> {
    return (await call("curator_rule_hold_once", { p_item_id: itemId, p_rule_id: ruleId })) === true;
  },

  async flag(itemId: string, reason: string): Promise<void> {
    await call("curator_flag", { p_item_id: itemId, p_reason: reason });
  },

  async done(itemId: string, outcome: string, pages: readonly string[], error?: string): Promise<void> {
    await call("curator_item_done", { p_item_id: itemId, p_outcome: outcome, p_pages: pages, p_error: error ?? null });
  },

  /**
   * Move last_contact forward on the people and organisation pages the item's
   * addresses name (0086): no model, no body change, no history row. The
   * number of pages changed; 0 before 0086 is applied.
   */
  async contactTouch(itemId: string, drawers: readonly string[]): Promise<number> {
    try {
      const n = await call("curator_contact_touch", { p_item_id: itemId, p_drawers: drawers });
      return typeof n === "number" ? n : 0;
    } catch (err) {
      if (err instanceof StoreError && err.code === MISSING_FUNCTION) return 0;
      throw err;
    }
  },

  /**
   * What the curator left out of, or repaired in, this item's reply (0096):
   * replaces the item's earlier lines, so only the latest run's show. Read
   * by the owner through admin_item_left_out. No-op before 0096 is applied.
   */
  async leftOut(itemId: string, leftOut: readonly string[], repaired: readonly string[]): Promise<void> {
    try {
      await call("curator_left_out_record", { p_item_id: itemId, p_left_out: leftOut, p_repaired: repaired });
    } catch (err) {
      if (err instanceof StoreError && err.code === MISSING_FUNCTION) return;
      throw err;
    }
  },

  /** A decision the consensus runs could not settle (0062): shown on Indexing. */
  async uncertain(itemId: string, decision: string, proposals: readonly string[]): Promise<void> {
    await call("curator_uncertain_record", { p_item_id: itemId, p_decision: decision, p_proposals: proposals });
  },

  /** Consensus settings (0062): on/off, the tiebreak model, and the strong model (0067). */
  async consensus(): Promise<{
    readonly enabled: boolean; readonly tiebreakModel: string; readonly strongModel?: string;
    /** Output tokens per model name (0068); a model not named keeps its default (model.ts). */
    readonly maxOutputTokens?: Readonly<Record<string, number>>;
    /** The single writer (0069); absent before 0069 is applied. */
    readonly writerModel?: string;
    readonly triage?: boolean;
    readonly triageModel?: string;
  }> {
    const r = (await call("curator_consensus_get")) as Record<string, unknown> | null;
    return {
      ...(typeof r?.["writer_model"] === "string" ? { writerModel: r["writer_model"] } : {}),
      ...(typeof r?.["triage"] === "boolean" ? { triage: r["triage"] } : {}),
      ...(typeof r?.["triage_model"] === "string" ? { triageModel: r["triage_model"] } : {}),
      enabled: r?.["enabled"] !== false,
      tiebreakModel: typeof r?.["tiebreak_model"] === "string" ? r["tiebreak_model"] : "deepseek-v4.1-flash",
      ...(typeof r?.["strong_model"] === "string" ? { strongModel: r["strong_model"] } : {}),
      maxOutputTokens: tokenLimits(r?.["max_output_tokens"]),
    };
  },

  /**
   * The Pipeline screen's choices and the budget rule (0071): the database may
   * switch the writer to the budget model here. Defaults before 0071 is applied.
   */
  async pipeline(): Promise<Tuning> {
    try {
      const r = await call("curator_pipeline_get");
      return parseTuning(r && typeof r === "object" && !Array.isArray(r) ? (r as Record<string, unknown>) : null);
    } catch (err) {
      if (err instanceof StoreError && err.code === MISSING_FUNCTION) return DEFAULT_TUNING;
      throw err;
    }
  },

  /**
   * The owner and account users (0070): never given a person page. With 0077,
   * the name pages use for each. Empty before 0070 is applied.
   */
  async accountPeople(): Promise<readonly { readonly email: string | null; readonly name: string | null; readonly pageName: string | null }[]> {
    try {
      return rows(await call("curator_account_people")).map((r) => ({
        email: strOrNull(r["email"]), name: strOrNull(r["display_name"]), pageName: strOrNull(r["page_name"]),
      }));
    } catch (err) {
      if (err instanceof StoreError && err.code === MISSING_FUNCTION) return [];
      throw err;
    }
  },

  /**
   * The owner's layout overlay and house style note (0106), read once per
   * run. Null before 0106 is applied: the shipped templates alone.
   */
  async layout(): Promise<{ readonly overlay: Overlay; readonly houseStyle: string } | null> {
    try {
      const row = parseLayoutRow(await call("engine_layout_get"));
      return { overlay: row.overlay, houseStyle: row.houseStyle };
    } catch (err) {
      if (err instanceof StoreError && err.code === MISSING_FUNCTION) return null;
      throw err;
    }
  },

  /**
   * The owner's pages a Drive file card may belong to (0105): what matching
   * needs, no page text. Null before 0105 is applied.
   */
  async drivePages(itemId: string, emails: readonly string[], day: string | null): Promise<readonly DrivePage[] | null> {
    try {
      return rows(await call("curator_drive_pages", { p_item_id: itemId, p_emails: emails, p_day: day })).map((r) => ({
        id: str(r["id"]), key: str(r["key"]), drawer: str(r["drawer"]), title: str(r["title"]), aliases: list(r["aliases"]),
        organisation: strOrNull(r["organisation"]), topics: list(r["topics"]), day: strOrNull(r["day"]), reachable: r["reachable"] === true,
      }));
    } catch (err) {
      if (err instanceof StoreError && err.code === MISSING_FUNCTION) return null;
      throw err;
    }
  },

  /** The owner's page index for an item (0067); empty before 0067 is applied. */
  async pageIndex(itemId: string, keys: readonly string[], query: string, embedding: readonly number[] | null, limit: number): Promise<readonly IndexRow[]> {
    try {
      return rows(await call("curator_page_index", {
        p_item_id: itemId, p_keys: keys, p_query: query, p_embedding: embedding, p_limit: limit,
      })).map((r) => ({
        key: str(r["key"]), drawer: str(r["drawer"]), title: str(r["title"]), aliases: list(r["aliases"]),
        description: strOrNull(r["description"]), identities: list(r["identities"]),
        score: typeof r["score"] === "number" ? r["score"] : 0, matched_on: str(r["matched_on"]),
      }));
    } catch (err) {
      if (err instanceof StoreError && err.code === MISSING_FUNCTION) return [];
      throw err;
    }
  },

  /** Pages in one drawer that answer to these names, best first (0067); empty before 0067. */
  async nameMatch(itemId: string, drawer: string, names: readonly string[], embedding: readonly number[] | null): Promise<readonly NameMatch[]> {
    try {
      return rows(await call("curator_name_match", {
        p_item_id: itemId, p_drawer: drawer, p_names: names, p_embedding: embedding, p_limit: 3,
      })).map((r) => ({
        id: str(r["id"]), key: str(r["key"]), title: str(r["title"]),
        score: typeof r["score"] === "number" ? r["score"] : 0, how: str(r["how"]),
      }));
    } catch (err) {
      if (err instanceof StoreError && err.code === MISSING_FUNCTION) return [];
      throw err;
    }
  },

  /**
   * A private item's new page against the pages others can read (0091):
   * "key" (same key or known address), "name" (title or alias only) or
   * null. `strong`: an email or domain drawer with a real key (key only).
   * Null before 0091 is applied (the rc.12 behaviour).
   */
  async sharedTwin(itemId: string, drawer: string, key: string, title: string, strong: boolean): Promise<"key" | "name" | null> {
    try {
      const r = await call("curator_shared_twin", { p_item_id: itemId, p_drawer: drawer, p_key: key, p_title: title, p_strong: strong });
      return r === "key" || r === "name" ? r : null;
    } catch (err) {
      if (err instanceof StoreError && err.code === MISSING_FUNCTION) return null;
      throw err;
    }
  },

  /** The nightly look-alike scan (0067): new pairs, -1 when not due. */
  async duplicatesScan(fallback: number, byDrawer: Record<string, number>, force = false): Promise<number> {
    const n = await call("curator_duplicates_scan", { p_default: fallback, p_thresholds: byDrawer, p_force: force });
    return typeof n === "number" ? n : 0;
  },

  async candidates(itemId: string, keys: readonly string[], query: string, limit = 8): Promise<readonly PageRow[]> {
    return rows(
      await call("curator_candidates", { p_item_id: itemId, p_keys: keys, p_query: query, p_limit: limit }),
    ).map(toPageRow);
  },

  /** The owner-only page a KBT01 named (0092), for the curator to update; null when it is not one. */
  async twinPage(itemId: string, pageId: string): Promise<PageRow | null> {
    const r = rows(await call("curator_topic_twin_page", { p_item_id: itemId, p_page_id: pageId }))[0];
    return r ? toPageRow(r) : null;
  },

  /** An approval from before 0092 that now needs the owner: back to pending with the twin code (0092). */
  async retwinReview(id: string, reason: string): Promise<boolean> {
    return (await call("curator_review_retwin", { p_id: id, p_reason: reason })) === true;
  },

  /** Save the update of that page and move it to the item's topics (0092). */
  async mergeTwin(itemId: string, pageId: string, page: Record<string, unknown>, expectedHash: string): Promise<SaveRow> {
    const r = rows(await call("curator_topic_twin_merge", {
      p_item_id: itemId, p_page_id: pageId, p_page: page, p_expected_hash: expectedHash,
    }))[0];
    if (!r) throw new StoreError("curator_topic_twin_merge", undefined, "the page could not be saved");
    return { id: str(r["id"]), changed: r["changed"] === true, created: r["created"] === true };
  },

  async savePage(itemId: string, page: Record<string, unknown>, expectedHash: string | null): Promise<SaveRow> {
    const r = rows(await call("curator_page_save", { p_item_id: itemId, p_page: page, p_expected_hash: expectedHash }))[0];
    if (!r) throw new StoreError("curator_page_save", undefined, "the page could not be saved");
    return { id: str(r["id"]), changed: r["changed"] === true, created: r["created"] === true };
  },

  async queueReview(args: {
    itemId: string;
    pageId: string | null;
    pageKey: string;
    kind: "update" | "new_page";
    reasons: readonly string[];
    proposal: Record<string, unknown>;
    baseHash: string | null;
  }): Promise<string | null> {
    return strOrNull(
      await call("curator_review_add", {
        p_item_id: args.itemId,
        p_page_id: args.pageId,
        p_page_key: args.pageKey,
        p_kind: args.kind,
        p_reasons: args.reasons,
        p_proposal: args.proposal,
        p_base_hash: args.baseHash,
      }),
    );
  },

  async approvedReviews(limit = 20): Promise<readonly ApprovedReview[]> {
    return rows(await call("curator_reviews_approved", { p_limit: limit })).map((r) => ({
      id: str(r["id"]),
      item_id: str(r["item_id"]),
      page_id: strOrNull(r["page_id"]),
      page_key: str(r["page_key"]),
      kind: r["kind"] === "new_page" ? "new_page" : "update",
      proposal: obj(r["proposal"]),
      base_hash: strOrNull(r["base_hash"]),
    }));
  },

  async markReview(id: string, status: "applied" | "stale", error?: string): Promise<void> {
    await call("curator_review_mark", { p_id: id, p_status: status, p_error: error ?? null });
  },

  async summaryQueue(limit = 20): Promise<readonly QueuedSummary[]> {
    return rows(await call("curator_summary_queue", { p_limit: limit })).map((r) => ({
      id: str(r["id"]),
      drawer: str(r["drawer"]),
      title: str(r["title"]),
      description: strOrNull(r["description"]),
      body: str(r["body"]),
      summary_queued_at: str(r["summary_queued_at"]),
    }));
  },

  // ── automatic topics (0089) ──────────────────────────────────────────────

  /** The topic catalogue for filing; null before 0089 is applied (filing is then skipped). */
  async topicCatalogue(): Promise<unknown> {
    try {
      return await call("curator_topic_catalogue");
    } catch (err) {
      if (err instanceof StoreError && err.code === MISSING_FUNCTION) return null;
      throw err;
    }
  },

  /** File one item (once); the database applies every safety rule. */
  async fileItem(itemId: string, topics: readonly string[], personal: string, newTopic: { name: string; description: string } | null): Promise<FiledItem> {
    const r = obj(await call("curator_item_file", { p_item_id: itemId, p_topics: topics, p_personal: personal, p_new: newTopic }));
    const p = r["personal"];
    return {
      filed: r["filed"] === true, topics: list(r["topics"]), personal: p === "none" || p === "whole" || p === "mixed" ? p : null,
      keptOffShared: r["kept_off_shared"] === true, unclear: r["unclear"] === true,
    };
  },

  /** The oldest open request to file existing pages (marked started), or null. A dry run writes nothing (0090). */
  async backfillNext(): Promise<BackfillRequest | null> {
    try {
      const r = obj(await call("curator_backfill_next"));
      if (!str(r["id"])) return null;
      const plan = r["plan"] && typeof r["plan"] === "object" && !Array.isArray(r["plan"]) ? obj(r["plan"]) : null;
      return { id: str(r["id"]), limit: Math.max(0, Number(r["limit"] ?? 0) || 0), dryRun: r["dry_run"] === true, plan };
    } catch (err) {
      if (err instanceof StoreError && err.code === MISSING_FUNCTION) return null;
      throw err;
    }
  },

  /**
   * The owner's untopiced pages not filed, after `after` (a cursor, by id):
   * "all" for a filing request, "due" for the automatic pass (0090).
   */
  async topicPages(limit: number, mode: "all" | "due", after: string | null): Promise<readonly TopicPage[]> {
    return rows(await call("curator_topic_pages", { p_limit: limit, p_mode: mode, p_after: after })).map((r) => ({
      id: str(r["id"]), drawer: str(r["drawer"]), title: str(r["title"]), description: str(r["description"]),
      text: str(r["text"]), private: r["private"] === true, hash: str(r["hash"]),
    }));
  },

  /** The owner's business pages (title, drawer, short summary) the taxonomy pass reads; never private or personal ones. */
  async topicCorpus(limit: number): Promise<readonly CorpusPage[]> {
    return rows(await call("curator_topic_corpus", { p_limit: limit })).map((r) => ({
      title: str(r["title"]), drawer: str(r["drawer"]), text: str(r["text"]),
    }));
  },

  /** Make (or find) a business topic and file these pages under it; the database checks every page and the min. */
  async topicCreate(name: string, description: string, pageIds: readonly string[]): Promise<TopicMade> {
    const r = obj(await call("curator_topic_create", { p_name: name, p_description: description, p_page_ids: pageIds }));
    return { status: str(r["status"]) || "refused", slug: str(r["slug"]) || null, filed: Number(r["filed"] ?? 0) || 0 };
  },

  /** The unfit pages for the gap pass, when one is due (at most once every 20 hours); null otherwise. */
  async topicGapClaim(limit: number): Promise<{ readonly min: number; readonly pages: readonly GapPage[] } | null> {
    const r = await call("curator_topic_gap_claim", { p_limit: limit });
    if (!r || typeof r !== "object") return null;
    const o = obj(r);
    return {
      min: Number(o["min"] ?? 3) || 3,
      pages: rows(o["pages"]).map((p) => ({ id: str(p["id"]), title: str(p["title"]), drawer: str(p["drawer"]), text: str(p["text"]) })),
    };
  },

  async backfillPages(limit: number): Promise<readonly { id: string; drawer: string; title: string; description: string; text: string }[]> {
    return rows(await call("curator_backfill_pages", { p_limit: limit })).map((r) => ({
      id: str(r["id"]), drawer: str(r["drawer"]), title: str(r["title"]), description: str(r["description"]), text: str(r["text"]),
    }));
  },

  /**
   * File one unfiled page: only its topics change. False when it was left as
   * it was; with no topic decided it is tried again later (0090).
   */
  async pageFile(pageId: string, topics: readonly string[], personal: string, newTopic: { name: string; description: string } | null = null): Promise<boolean> {
    return (await call("curator_page_file", { p_page_id: pageId, p_topics: topics, p_personal: personal, p_new: newTopic })) === true;
  },

  /** Pages a failed model call read: one try each, retried later (0090), so one bad batch never blocks the rest. */
  async pageRetryLater(pageIds: readonly string[]): Promise<number> {
    return Number(await call("curator_page_retry_later", { p_page_ids: pageIds })) || 0;
  },

  // ── members' own topics (0116) ───────────────────────────────────────────

  /**
   * One person's waiting new pages and that person's own topics (0116), or null: nothing waits, or the
   * database has no member filing yet (before 0116 the step is simply skipped).
   */
  async memberNext(limit: number): Promise<MemberBundle | null> {
    try {
      const r = await call("curator_member_next", { p_limit: limit });
      if (!r || typeof r !== "object" || Array.isArray(r)) return null;
      const o = obj(r);
      if (!str(o["person"])) return null;
      return {
        person: str(o["person"]),
        topics: rows(o["topics"]).filter((t) => str(t["slug"]) !== "").map((t) => ({
          slug: str(t["slug"]), name: str(t["name"]) || str(t["slug"]), description: str(t["description"]), pages: Number(t["pages"] ?? 0) || 0,
        })),
        pages: rows(o["pages"]).map((p) => ({
          id: str(p["id"]), drawer: str(p["drawer"]), title: str(p["title"]), description: str(p["description"]), text: str(p["text"]),
        })),
      };
    } catch (err) {
      if (err instanceof StoreError && err.code === MISSING_FUNCTION) return null;
      throw err;
    }
  },

  /** The next "find pages for my topic" request (0117): one person, one own topic. Null when none waits or the database has no 0117. */
  async memberFindNext(): Promise<MemberFind | null> {
    try {
      const r = await call("curator_member_find_next", {});
      if (!r || typeof r !== "object" || Array.isArray(r)) return null;
      const o = obj(r);
      if (!str(o["id"])) return null;
      return { id: str(o["id"]), topic: str(o["topic"]), name: str(o["name"]) || str(o["topic"]), description: str(o["description"]), limit: Number(o["limit"] ?? 0) || 0 };
    } catch (err) {
      if (err instanceof StoreError && err.code === MISSING_FUNCTION) return null;
      throw err;
    }
  },

  /** The owner's next live pages for this find, after the last one read (the database returns only their own, never private). */
  async memberFindPages(find: string, after: string | null, limit: number): Promise<MemberFindPage[]> {
    return rows(await call("curator_member_find_pages", { p_find: find, p_after: after, p_limit: limit })).map((p) => ({
      id: str(p["id"]), drawer: str(p["drawer"]), title: str(p["title"]), description: str(p["description"]), text: str(p["text"]),
    }));
  },

  /** The ids that fit, how many pages were read, and whether the find is over (or failed with `error`). */
  async memberFindFinish(find: string, ids: readonly string[], read: number, done: boolean, error?: string): Promise<void> {
    await call("curator_member_find_finish", { p_find: find, p_ids: ids, p_read: read, p_done: done, p_error: error ?? null });
  },

  /** A member's page answered: the database keeps only that page owner's own topics (at most two). */
  async memberFilePage(pageId: string, topics: readonly string[]): Promise<number> {
    const r = obj(await call("curator_member_file_page", { p_page_id: pageId, p_topics: topics }));
    return Number(r["filed"] ?? 0) || 0;
  },

  /** Member pages the model gave no usable answer for: tried again later; the third time they are done. */
  async memberRetryLater(pageIds: readonly string[]): Promise<number> {
    return Number(await call("curator_member_retry_later", { p_page_ids: pageIds })) || 0;
  },

  /** `read`: pages the run looked at (the owner's limit counts these). `plan`: a dry run's report, or the themes a resumed run reuses. */
  async backfillFinish(id: string, filed: number, read: number, done: boolean, error?: string, plan?: Record<string, unknown>): Promise<void> {
    await call("curator_backfill_finish", {
      p_id: id, p_filed: filed, p_read: read, p_done: done, p_error: error ?? null, p_plan: plan ?? null,
    });
  },

  async writeSummary(pageId: string, queuedAt: string, summary: string, embedding: readonly number[]): Promise<boolean> {
    return (
      (await call("curator_summary_write", {
        p_page_id: pageId,
        p_queued_at: queuedAt,
        p_distillation: summary,
        p_embedding: embedding,
      })) === true
    );
  },
};

export type Store = typeof store;

export type BackfillRequest = {
  readonly id: string;
  readonly limit: number;
  readonly dryRun: boolean;
  readonly plan: Record<string, unknown> | null;
};

/** An untopiced page a filing pass reads (curator_topic_pages, 0090). */
export type TopicPage = {
  readonly id: string;
  readonly drawer: string;
  readonly title: string;
  readonly description: string;
  /** Its summary, else its description, else the start of its body. */
  readonly text: string;
  readonly private: boolean;
  /** Its content hash: a dry run's decision is followed only while it is unchanged (R3). */
  readonly hash: string;
};

/** One person's bundle for the member filer (curator_member_next, 0116): their own topics and their new pages. */
export type MemberBundle = {
  readonly person: string;
  readonly topics: readonly { readonly slug: string; readonly name: string; readonly description: string; readonly pages: number }[];
  readonly pages: readonly { readonly id: string; readonly drawer: string; readonly title: string; readonly description: string; readonly text: string }[];
};

/** One "find pages for my topic" request (curator_member_find_next, 0117). */
export type MemberFind = { readonly id: string; readonly topic: string; readonly name: string; readonly description: string; readonly limit: number };
export type MemberFindPage = { readonly id: string; readonly drawer: string; readonly title: string; readonly description: string; readonly text: string };

export type CorpusPage = { readonly title: string; readonly drawer: string; readonly text: string };
export type GapPage = { readonly id: string; readonly title: string; readonly drawer: string; readonly text: string };
export type TopicMade = { readonly status: string; readonly slug: string | null; readonly filed: number };

export type FiledItem = {
  readonly filed: boolean;
  readonly topics: readonly string[];
  readonly personal: "none" | "whole" | "mixed" | null;
  /** A private item filed under a topic others read: it never updates those shared pages. */
  readonly keptOffShared?: boolean;
  /** Recorded "unclear" (0090): not filed; its pages are treated as personal. */
  readonly unclear?: boolean;
};

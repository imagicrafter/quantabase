import { db } from "../db.js";
import { logger } from "../log/logger.js";
import { dropLayoutCache, getLayout, type Layout } from "../entities/layout-store.js";
import { runTwoStep, type TwoStepResult, type TwoStepSpec } from "../tools/admin/rpc.js";
import { VIEWER_REFUSAL } from "./viewer-gate.js";

/**
 * The app screens' calls into the database (migration 0054, plus the admin
 * functions of 0033). Each takes the signed-in email first; the database
 * resolves it to an active person and applies the rules. Log lines carry the
 * function and SQLSTATE only, never arguments (they hold page text and keys).
 */

/** The database refused on purpose (22023): the message is for the person. */
export class AppInputError extends Error {}
/** Not allowed (42501). */
export class AppDeniedError extends Error {}
/** Anything else. The page says "try again" without detail. */
export class AppStoreError extends Error {}
/**
 * The database has no such function (PostgREST PGRST202): the app was
 * updated and its new migrations were never applied. The page says
 * "Database update needed" and links to /setup/database.
 */
export class AppMissingFunctionError extends AppStoreError {}

/** PostgREST's "function not found in the schema cache". */
export const MISSING_FUNCTION = "PGRST202";

export type Row = Record<string, unknown>;

export type SaveResult = { readonly id: string; readonly content_hash: string; readonly changed: boolean };

export type DrawerQuery = {
  readonly drawer: string;
  readonly query: string | null;
  readonly topic: string | null;
  readonly sort: "title" | "key" | "updated";
  readonly desc: boolean;
  readonly offset: number;
  readonly limit: number;
  /** Only pages nobody has checked yet (0102). */
  readonly unchecked: boolean;
};

export type SharedQuery = {
  readonly owner: string | null;
  readonly topic: string | null;
  readonly query: string | null;
  readonly sort: "updated" | "title" | "owner";
  readonly offset: number;
  readonly limit: number;
};

export type EntityRowsOptions = { readonly hasField?: string };
export type EntityRows = { readonly rows: Row[]; readonly truncated: boolean };
/** The most rows app_entity_rows is asked for. */
export const ENTITY_ROWS_CAP = 2000;

export type AppStore = {
  readonly whoami: (email: string) => Promise<Row | null>;
  readonly reviews: (email: string, status: string | null) => Promise<Row[]>;
  readonly review: (email: string, id: string) => Promise<Row | null>;
  readonly decide: (email: string, id: string, approve: boolean) => Promise<boolean>;
  readonly flagged: (email: string) => Promise<Row[]>;
  readonly release: (email: string, id: string) => Promise<boolean>;
  readonly discard: (email: string, id: string) => Promise<boolean>;
  readonly pages: (email: string, query: string | null) => Promise<Row[]>;
  readonly page: (email: string, id: string) => Promise<Row | null>;
  readonly savePage: (email: string, page: Row, expectedHash: string | null) => Promise<SaveResult>;
  readonly history: (email: string, pageId: string) => Promise<Row[]>;
  readonly version: (email: string, historyId: string) => Promise<Row | null>;
  readonly restore: (email: string, historyId: string, expectedHash: string) => Promise<SaveResult>;
  // the Knowledge screens (0058)
  readonly knowledgeTree: (email: string) => Promise<Row>;
  readonly drawerPages: (email: string, q: DrawerQuery) => Promise<Row>;
  /**
   * The person's own page headers in these drawers, for list views (0087); at
   * most 2000. hasField: only pages holding that field, oldest value first.
   * truncated: more pages matched than were returned.
   */
  readonly entityRows: (email: string, drawers: readonly string[], opts?: EntityRowsOptions) => Promise<EntityRows>;
  // "Shared with me" (0111): other people's pages this person may read, by the one read rule.
  // Optional: a database without 0111 has none of them (AppMissingFunctionError).
  /** Who shares with this person: {people: [{handle, name, pages, newest, topics: [{topic, name, pages}]}]}. */
  readonly sharedTree?: (email: string) => Promise<Row>;
  /** The shared list: {total, rows}. */
  readonly sharedPages?: (email: string, q: SharedQuery) => Promise<Row>;
  /** One shared page for reading; null when missing or not readable (the same answer). */
  readonly sharedPage?: (email: string, id: string) => Promise<Row | null>;
  /** Of these page keys, the ones this person can read: [{key, id, title, drawer, own}]. */
  readonly sharedLinks?: (email: string, keys: readonly string[]) => Promise<Row[]>;
  // "Sharing" (0113): a member's own topics. Optional: a database without 0113 has none of them.
  /** Names for the topic slugs the person owns or holds (and only those): { slug: name }. */
  readonly topicNames?: (email: string) => Promise<Record<string, string>>;
  /** { can_manage, topics: [{ topic, name, description, pages, not_shared, shared_with }] }. */
  readonly myTopics?: (email: string) => Promise<Row>;
  /** Own topics other people shared with the person: [{ topic, name, owner_name, owner_handle, pages }]. */
  readonly sharedTopics?: (email: string) => Promise<Row[]>;
  /** The active people and agents for the picker: [{ id, name, email, kind }]. */
  readonly sharingPeople?: (email: string) => Promise<Row[]>;
  readonly addMyTopic?: (email: string, name: string, description: string) => Promise<Row>;
  readonly renameMyTopic?: (email: string, topic: string, name: string, description: string | null) => Promise<Row>;
  readonly removeMyTopicPreview?: (email: string, topic: string) => Promise<Row>;
  readonly removeMyTopic?: (email: string, topic: string) => Promise<Row>;
  readonly notSharedPages?: (email: string, topic: string, limit: number, offset: number) => Promise<Row>;
  /** { person, already, readable_total, blocked_total, rows } for one list ("readable" or "blocked"), paged. */
  readonly shareTopicPreview?: (email: string, topic: string, person: string, list: string, limit: number, offset: number) => Promise<Row>;
  /** Share it; the count is what the owner saw. { shared } or { changed, readable_total }. */
  readonly shareTopic?: (email: string, topic: string, person: string, confirm: number) => Promise<Row>;
  readonly shareTopicSearch?: (email: string, topic: string, person: string, query: string) => Promise<Row>;
  readonly stopTopicShare?: (email: string, topic: string, person: string) => Promise<Row>;
  // Find pages and the bulk put-in-topic step (0117). Optional: a database without 0117 has none of them.
  /** { find, pages_to_read }. */
  readonly findTopicPages?: (email: string, topic: string) => Promise<Row>;
  /** { status: none|waiting|running|done|error, rows: [{ id, title, drawer, updated_at }], pages_read, pages_to_read, find }. */
  readonly findTopicState?: (email: string, topic: string) => Promise<Row>;
  readonly findTopicCancel?: (email: string, topic: string) => Promise<boolean>;
  /** { who: [name], ok: [row], blocked: [row + reason], already, others: [row] } for the ticked pages. `others` share a source with a ticked page: they wait for their own yes. */
  readonly topicPagesPreview?: (email: string, topic: string, pageIds: readonly string[]) => Promise<Row>;
  /** { shared, already, failed: [{ id, title, reason }] }. */
  readonly topicPagesApply?: (email: string, topic: string, pageIds: readonly string[], find: string | null) => Promise<Row>;
  readonly leaveSharedTopic?: (email: string, topic: string) => Promise<Row>;
  // "Who sees what" (0114), administrators only. Optional: a database without 0114 has none of them.
  /** Topics down, who reads each (kind "team" or "person"); one topic with its holders paged when a topic is given. */
  /** 0115: true when administrators read by grant. Absent or refused on an older database. */
  readonly adminReadsByGrant?: () => Promise<boolean>;
  readonly sharingMatrix?: (email: string, kind: "team" | "person", topic: string | null, limit: number, offset: number, q?: string) => Promise<Row>;
  /** Everything one person can read, and how. */
  readonly sharingPerson?: (email: string, person: string) => Promise<Row>;
  /** What that person's search finds through team topics, limited to pages the administrator can also read. */
  readonly sharingSeeAs?: (email: string, person: string, query: string) => Promise<Row>;
  /** The share log in display form. */
  readonly sharingChanges?: (email: string, limit: number, offset: number) => Promise<Row>;
  /** People only (not agents): kind, state, connected, how many topics each reads. */
  readonly peopleOverview?: (email: string, limit: number, offset: number) => Promise<Row>;
  readonly pageView: (email: string, id: string) => Promise<Row | null>;
  readonly pageLinks: (email: string, id: string) => Promise<Row | null>;
  readonly pin: (email: string, id: string, pin: boolean) => Promise<boolean>;
  readonly markReviewed: (email: string, id: string) => Promise<boolean>;
  // who reads a page (0093): its share list, and Share via tag
  readonly shareState: (email: string, id: string) => Promise<Row | null>;
  readonly sharePreview: (email: string, id: string, topic: string) => Promise<Row | null>;
  /** What removing a source would open: {gains, readers}; null when there is no such page or source. */
  readonly unlinkPreview: (email: string, id: string, item: string) => Promise<Row | null>;
  /** Removes it; {changed: true, gains, readers} and nothing removed when `expected` is not what it opens now. */
  readonly unlinkSource: (email: string, id: string, item: string, expected: readonly string[]) => Promise<Row>;
  /** Tags the page's items; {changed: true, items, pages} and nothing tagged when `expected` is not the current list. */
  readonly shareViaTag: (email: string, id: string, topic: string, expected: readonly string[]) => Promise<Row>;
  /** Take the page out of one of the caller's own topics (0119); absent on an older database. */
  readonly pageTopicOut?: (email: string, id: string, topic: string) => Promise<Row>;
  /** Move a page out of a team topic (the Engine owner only; the database decides). */
  readonly pageTopicLeave?: (email: string, id: string, topic: string) => Promise<boolean>;
  // possible duplicates (0067): the person's own pairs; merge or keep apart
  readonly duplicates: (email: string) => Promise<Row[]>;
  readonly duplicate: (email: string, id: string) => Promise<Row | null>;
  readonly dismissDuplicate: (email: string, id: string) => Promise<boolean>;
  readonly mergePages: (email: string, id: string, keep: string, body: string, keepHash: string, dropHash: string) => Promise<Row>;
  // indexing (administrators, 0058)
  readonly indexing: (email: string) => Promise<Row>;
  /** Model cost this month and per item (0069); fails before 0069 is applied. */
  readonly curatorCost?: (email: string) => Promise<Row>;
  readonly reindexPage: (email: string, id: string) => Promise<boolean>;
  // the Pipeline and Ledger screens (0071): administrators read, the owner changes
  readonly pipeline?: (email: string) => Promise<Row>;
  readonly setPipeline?: (email: string, setting: string, value: string) => Promise<Row>;
  readonly ledger?: (email: string) => Promise<Row>;
  // tickets (0072, administrators): opened by the database, closed by a person
  readonly tickets?: (email: string, status: "open" | "closed" | null) => Promise<Row[]>;
  readonly ticket?: (email: string, ref: string) => Promise<Row | null>;
  readonly ticketNote?: (email: string, ref: string, body: string) => Promise<boolean>;
  readonly closeTicket?: (email: string, ref: string, note: string | null) => Promise<boolean>;
  // the Cataloguer and Index clerk cards (0075)
  /** The pages this administrator may see for a question, as their MCP search ranks them. */
  readonly indexSearch?: (email: string, query: string, embedding: readonly number[], count: number) => Promise<Row[]>;
  /** What a redo would queue: pages, the summary model, the observed cost (administrators). */
  readonly redoPreview?: (email: string) => Promise<Row>;
  /** Re-queue every live page for a new summary and index entry (the Engine owner only). */
  readonly redoSummaries?: (email: string) => Promise<number>;
  readonly rerunSummaries: (email: string) => Promise<number>;
  // settings (administrators)
  readonly templates: () => Promise<string[]>;
  /** The effective layout (chosen templates + the owner's overlay), cached; absent in older fakes. */
  readonly layout?: () => Promise<Layout>;
  readonly setTemplates: (email: string, names: readonly string[]) => Promise<string[]>;
  readonly topics: (email: string) => Promise<Row[]>;
  /** Make a topic (administrators only, checked in the database). True when new. */
  readonly addTopic: (email: string, topic: string, label: string, sensitive: boolean) => Promise<boolean>;
  /** For administrators: how many rules each person has. Never the rules. */
  readonly peopleRuleCounts: (email: string) => Promise<Row[]>;
  readonly people: (email: string) => Promise<Row[]>;
  /** The caller's own display name and name used on pages (administrators, 0077). */
  readonly myNames: (email: string) => Promise<Row>;
  /** Change the caller's OWN names (administrators, 0077). A null page name goes back to the default. */
  readonly setMyNames: (email: string, displayName: string, pageName: string | null) => Promise<Row>;
  // Sources (0063): every person's OWN source accounts and inclusion rules.
  readonly sourceAccounts: (email: string) => Promise<Row[]>;
  /** The caller's own items from one hand-sent source (claude-code): counts and last received. */
  readonly sourceSummary: (email: string, source: string) => Promise<Row>;
  readonly addSourceAccount: (email: string, source: string, account: string) => Promise<Row>;
  readonly sourceRules: (email: string, accountId: string) => Promise<Row>;
  /** Save the whole ordered list; a stale expectedVersion is refused. */
  readonly saveSourceRules: (email: string, accountId: string, rules: readonly unknown[], expectedVersion: number) => Promise<Row>;
  readonly previewSourceRules: (email: string, accountId: string, rules: readonly unknown[]) => Promise<Row>;
  readonly sourceRulesHistory: (email: string, accountId: string) => Promise<Row>;
  readonly recheckSource: (email: string, accountId: string) => Promise<Row>;
  readonly backfillSource: (email: string, accountId: string, since: string) => Promise<Row>;
  readonly requestSample: (email: string, accountId: string) => Promise<boolean>;
  /** Suggested contacts from the caller's own Gmail headers (0080); fails before 0080 is applied. */
  readonly mailContacts?: (email: string, accountId: string) => Promise<Row>;
  readonly recheckPages: (email: string) => Promise<Row[]>;
  readonly pageRecheckDone: (email: string, id: string) => Promise<boolean>;
  /** An admin change in two steps (0033): no code previews, a code applies. */
  readonly twoStep: (email: string, spec: TwoStepSpec) => Promise<TwoStepResult>;
  readonly setModelKey: (email: string, value: string) => Promise<void>;
  readonly timer: (email: string) => Promise<Row>;
  readonly setTimer: (email: string, host: string, enabled: boolean) => Promise<Row>;
  readonly testTimer: (email: string) => Promise<number | null>;
  readonly timerResult: (email: string, id: number) => Promise<Row | null>;
  /** Cron jobs, failed pokes, last tick received, the run holding the lease (0064). */
  readonly curatorHealth: (email: string) => Promise<Row>;
  readonly health: (email: string) => Promise<Row>;
  // backup (the Engine owner only; 0056)
  readonly backup: (email: string) => Promise<Row>;
  readonly setBackup: (email: string, repo: string | null, branch: string, enabled: boolean) => Promise<Row>;
  readonly requestBackup: (email: string) => Promise<Row>;
  readonly setBackupToken: (email: string, value: string) => Promise<void>;
};

async function rpc(fn: string, args: Readonly<Record<string, unknown>>): Promise<unknown> {
  const { data, error } = await db().rpc(fn, args).abortSignal(AbortSignal.timeout(15_000));
  if (error) {
    logger.warn({ fn, code: error.code }, "app RPC failed");
    if (error.code === "22023") throw new AppInputError(error.message.slice(0, 300));
    if (error.code === "42501") throw new AppDeniedError(/viewer can read only/i.test(error.message) ? VIEWER_REFUSAL : "not allowed");
    if (error.code === "40001") throw new AppInputError(error.message.slice(0, 300));
    if (error.code === MISSING_FUNCTION) throw new AppMissingFunctionError(fn);
    throw new AppStoreError("database error");
  }
  return data;
}

const list = (data: unknown): Row[] => (Array.isArray(data) ? (data as Row[]) : []);
const obj = (data: unknown): Row | null =>
  data !== null && typeof data === "object" && !Array.isArray(data) ? (data as Row) : null;

function saved(data: unknown): SaveResult {
  const row = list(data)[0];
  if (!row) throw new AppStoreError("no result");
  return { id: String(row["id"]), content_hash: String(row["content_hash"]), changed: row["changed"] === true };
}

/** The applied migration file names (0059), for the service itself. */
export async function migrationsApplied(): Promise<readonly string[]> {
  const data = await rpc("engine_migrations_applied", {});
  return Array.isArray(data) ? data.map(String) : [];
}

/** The session pooler's host the Database screen kept (0083), or null. */
export async function poolerHost(): Promise<string | null> {
  const data = await rpc("engine_pooler_host", {});
  return typeof data === "string" && data.length > 0 ? data : null;
}

export const liveStore: AppStore = {
  whoami: async (email) => obj(await rpc("app_whoami", { p_email: email })),
  reviews: async (email, status) => list(await rpc("app_review_list", { p_email: email, p_status: status })),
  review: async (email, id) => obj(await rpc("app_review_get", { p_email: email, p_id: id })),
  decide: async (email, id, approve) =>
    (await rpc("app_review_decide", { p_email: email, p_id: id, p_approve: approve })) === true,
  flagged: async (email) => list(await rpc("app_flagged_list", { p_email: email })),
  release: async (email, id) => (await rpc("app_flagged_release", { p_email: email, p_id: id })) === true,
  discard: async (email, id) => (await rpc("app_flagged_discard", { p_email: email, p_id: id })) === true,
  pages: async (email, query) => list(await rpc("app_pages_list", { p_email: email, p_query: query, p_limit: 500 })),
  page: async (email, id) => obj(await rpc("app_page_get", { p_email: email, p_id: id })),
  savePage: async (email, page, expectedHash) =>
    saved(await rpc("app_page_save", { p_email: email, p_page: page, p_expected_hash: expectedHash })),
  history: async (email, pageId) => list(await rpc("app_page_history", { p_email: email, p_page_id: pageId })),
  version: async (email, historyId) => obj(await rpc("app_page_version", { p_email: email, p_history_id: historyId })),
  restore: async (email, historyId, expectedHash) =>
    saved(await rpc("app_page_restore", { p_email: email, p_history_id: historyId, p_expected_hash: expectedHash })),
  knowledgeTree: async (email) => obj(await rpc("app_knowledge_tree", { p_email: email })) ?? {},
  // p_unchecked (0102) is sent only when the filter is on, so a database that has
  // not been updated yet still answers the plain list.
  drawerPages: async (email, q) =>
    obj(
      await rpc("app_drawer_pages", {
        p_email: email, p_drawer: q.drawer, p_query: q.query, p_topic: q.topic,
        p_sort: q.sort, p_desc: q.desc, p_offset: q.offset, p_limit: q.limit,
        ...(q.unchecked ? { p_unchecked: true } : {}),
      }),
    ) ?? {},
  entityRows: async (email, drawers, opts) => {
    const data = obj(await rpc("app_entity_rows", {
      p_email: email, p_drawers: [...drawers], p_has_field: opts?.hasField ?? null, p_limit: ENTITY_ROWS_CAP,
    }));
    return { rows: list(data?.["rows"]), truncated: data?.["truncated"] === true };
  },
  pageView: async (email, id) => obj(await rpc("app_page_view", { p_email: email, p_id: id })),
  sharedTree: async (email) => obj(await rpc("app_shared_tree", { p_email: email })) ?? { people: [] },
  sharedPages: async (email, q) =>
    obj(await rpc("app_shared_pages", {
      p_email: email, p_owner: q.owner, p_topic: q.topic, p_query: q.query, p_sort: q.sort, p_offset: q.offset, p_limit: q.limit,
    })) ?? { total: 0, rows: [] },
  sharedPage: async (email, id) => obj(await rpc("app_shared_page_view", { p_email: email, p_id: id })),
  sharedLinks: async (email, keys) => {
    const data = await rpc("app_shared_link_check", { p_email: email, p_keys: [...keys] });
    return Array.isArray(data) ? (data as Row[]) : [];
  },
  topicNames: async (email) => {
    const data = obj(await rpc("app_topic_names", { p_email: email })) ?? {};
    return Object.fromEntries(Object.entries(data).filter(([, v]) => typeof v === "string")) as Record<string, string>;
  },
  myTopics: async (email) => obj(await rpc("app_my_topics", { p_email: email })) ?? { can_manage: false, topics: [] },
  sharedTopics: async (email) => list(await rpc("app_shared_topics", { p_email: email })),
  sharingPeople: async (email) => list(await rpc("app_people_for_sharing", { p_email: email })),
  addMyTopic: async (email, name, description) =>
    obj(await rpc("app_my_topic_add", { p_email: email, p_name: name, p_description: description })) ?? {},
  renameMyTopic: async (email, topic, name, description) =>
    obj(await rpc("app_my_topic_rename", { p_email: email, p_topic: topic, p_name: name, p_description: description })) ?? {},
  removeMyTopicPreview: async (email, topic) =>
    obj(await rpc("app_my_topic_remove_preview", { p_email: email, p_topic: topic })) ?? {},
  removeMyTopic: async (email, topic) =>
    obj(await rpc("app_my_topic_remove_apply", { p_email: email, p_topic: topic, p_confirm: true })) ?? {},
  notSharedPages: async (email, topic, limit, offset) =>
    obj(await rpc("app_my_topic_not_shared", { p_email: email, p_topic: topic, p_limit: limit, p_offset: offset })) ?? { total: 0, rows: [] },
  shareTopicPreview: async (email, topic, person, listName, limit, offset) =>
    obj(await rpc("app_my_topic_share_preview", {
      p_email: email, p_topic: topic, p_person: person, p_list: listName, p_limit: limit, p_offset: offset,
    })) ?? {},
  shareTopic: async (email, topic, person, confirm) =>
    obj(await rpc("app_my_topic_share_apply", { p_email: email, p_topic: topic, p_person: person, p_confirm: confirm })) ?? {},
  shareTopicSearch: async (email, topic, person, query) =>
    obj(await rpc("app_my_topic_share_search", { p_email: email, p_topic: topic, p_person: person, p_query: query })) ?? { total: 0, rows: [] },
  stopTopicShare: async (email, topic, person) =>
    obj(await rpc("app_my_topic_stop", { p_email: email, p_topic: topic, p_person: person })) ?? {},
  findTopicPages: async (email, topic) => obj(await rpc("app_my_topic_find_request", { p_email: email, p_topic: topic })) ?? {},
  findTopicState: async (email, topic) => obj(await rpc("app_my_topic_find_state", { p_email: email, p_topic: topic })) ?? { status: "none" },
  findTopicCancel: async (email, topic) => (await rpc("app_my_topic_find_cancel", { p_email: email, p_topic: topic })) === true,
  topicPagesPreview: async (email, topic, pageIds) =>
    obj(await rpc("app_my_topic_pages_preview", { p_email: email, p_topic: topic, p_page_ids: pageIds })) ?? {},
  topicPagesApply: async (email, topic, pageIds, find) =>
    obj(await rpc("app_my_topic_pages_apply", { p_email: email, p_topic: topic, p_page_ids: pageIds, p_find: find })) ?? {},
  leaveSharedTopic: async (email, topic) => obj(await rpc("app_shared_leave", { p_email: email, p_topic: topic })) ?? {},
  adminReadsByGrant: async () => (await rpc("engine_admins_read_by_grant", {})) === true,
  sharingMatrix: async (email, kind, topic, limit, offset, q) =>
    obj(await rpc("app_sharing_matrix", { p_email: email, p_kind: kind, p_topic: topic, p_limit: limit, p_offset: offset, ...(q ? { p_q: q } : {}) })) ?? { total: 0, topics: [], people: [] },
  sharingPerson: async (email, person) => obj(await rpc("app_sharing_person", { p_email: email, p_person: person })) ?? {},
  sharingSeeAs: async (email, person, query) =>
    obj(await rpc("app_sharing_see_as", { p_email: email, p_person: person, p_query: query, p_limit: 50 })) ?? { total: 0, rows: [] },
  sharingChanges: async (email, limit, offset) =>
    obj(await rpc("app_sharing_changes", { p_email: email, p_limit: limit, p_offset: offset })) ?? { total: 0, rows: [] },
  peopleOverview: async (email, limit, offset) =>
    obj(await rpc("app_people_overview", { p_email: email, p_limit: limit, p_offset: offset })) ?? { total: 0, agents: 0, rows: [] },
  pageLinks: async (email, id) => obj(await rpc("app_page_links", { p_email: email, p_id: id })),
  pin: async (email, id, pin) => (await rpc("app_page_pin", { p_email: email, p_id: id, p_pin: pin })) === true,
  markReviewed: async (email, id) => (await rpc("app_page_mark_reviewed", { p_email: email, p_id: id })) === true,
  shareState: async (email, id) => obj(await rpc("app_page_share_state", { p_email: email, p_page_id: id })),
  sharePreview: async (email, id, topic) =>
    obj(await rpc("app_page_share_preview", { p_email: email, p_page_id: id, p_topic: topic })),
  unlinkPreview: async (email, id, item) =>
    obj(await rpc("app_page_source_unlink_preview", { p_email: email, p_page_id: id, p_item: item })),
  unlinkSource: async (email, id, item, expected) =>
    obj(await rpc("app_page_source_unlink", { p_email: email, p_page_id: id, p_item: item, p_expected: expected })) ?? {},
  pageTopicOut: async (email, id, topic) => obj(await rpc("app_page_topic_out", { p_email: email, p_page_id: id, p_topic: topic })) ?? {},
  pageTopicLeave: async (email, id, topic) =>
    (await rpc("app_topic_page_move", { p_email: email, p_page_id: id, p_from: topic, p_to: null })) === true,
  shareViaTag: async (email, id, topic, expected) =>
    obj(await rpc("app_page_share_via_tag", { p_email: email, p_page_id: id, p_topic: topic, p_expected: expected })) ?? {},
  duplicates: async (email) => list(await rpc("app_duplicates_list", { p_email: email })),
  duplicate: async (email, id) => obj(await rpc("app_duplicate_get", { p_email: email, p_id: id })),
  dismissDuplicate: async (email, id) => (await rpc("app_duplicate_dismiss", { p_email: email, p_id: id })) === true,
  mergePages: async (email, id, keep, body, keepHash, dropHash) =>
    obj(await rpc("app_page_merge", {
      p_email: email, p_id: id, p_keep: keep, p_body: body, p_keep_hash: keepHash, p_drop_hash: dropHash,
    })) ?? {},
  indexing: async (email) => obj(await rpc("app_indexing", { p_email: email })) ?? {},
  curatorCost: async (email) => obj(await rpc("app_curator_cost", { p_email: email })) ?? {},
  pipeline: async (email) => obj(await rpc("app_pipeline_get", { p_email: email })) ?? {},
  setPipeline: async (email, setting, value) =>
    obj(await rpc("app_pipeline_set", { p_email: email, p_setting: setting, p_value: value })) ?? {},
  ledger: async (email) => obj(await rpc("app_ledger", { p_email: email })) ?? {},
  tickets: async (email, status) => list(await rpc("app_tickets_list", { p_email: email, p_status: status })),
  ticket: async (email, ref) => obj(await rpc("app_ticket_get", { p_email: email, p_ref: ref })),
  ticketNote: async (email, ref, body) => (await rpc("app_ticket_note", { p_email: email, p_ref: ref, p_body: body })) === true,
  closeTicket: async (email, ref, note) =>
    (await rpc("app_ticket_close", { p_email: email, p_ref: ref, p_note: note })) === true,
  indexSearch: async (email, query, embedding, count) =>
    list(await rpc("app_index_search", { p_email: email, query_text: query, query_embedding: embedding, match_count: count })),
  redoPreview: async (email) => obj(await rpc("app_summaries_redo_preview", { p_email: email })) ?? {},
  redoSummaries: async (email) => {
    const data = await rpc("app_summaries_redo", { p_email: email });
    return typeof data === "number" ? data : 0;
  },
  reindexPage: async (email, id) => (await rpc("app_page_reindex", { p_email: email, p_id: id })) === true,
  rerunSummaries: async (email) => {
    const data = await rpc("app_summaries_rerun", { p_email: email });
    return typeof data === "number" ? data : 0;
  },
  templates: async () => {
    const data = await rpc("engine_templates_get", {});
    return Array.isArray(data) ? data.map(String) : [];
  },
  layout: getLayout,
  setTemplates: async (email, names) => {
    const data = await rpc("app_templates_set", { p_email: email, p_names: names });
    dropLayoutCache();
    return Array.isArray(data) ? data.map(String) : [];
  },
  topics: async (email) => list(await rpc("app_topics_list", { p_email: email })),
  addTopic: async (email, topic, label, sensitive) =>
    (await rpc("app_topic_add", { p_email: email, p_topic: topic, p_label: label, p_sensitive: sensitive })) === true,
  peopleRuleCounts: async (email) => list(await rpc("app_people_rule_counts", { p_email: email })),
  sourceAccounts: async (email) => list(await rpc("app_source_accounts_list", { p_email: email })),
  sourceSummary: async (email, source) => obj(await rpc("app_source_summary", { p_email: email, p_source: source })) ?? {},
  addSourceAccount: async (email, source, account) =>
    obj(await rpc("app_source_account_add", { p_email: email, p_source: source, p_account: account })) ?? {},
  sourceRules: async (email, id) => obj(await rpc("app_source_rules_get", { p_email: email, p_account_id: id })) ?? {},
  saveSourceRules: async (email, id, rules, expected) =>
    obj(await rpc("app_source_rules_save", { p_email: email, p_account_id: id, p_rules: rules, p_expected_version: expected })) ?? {},
  previewSourceRules: async (email, id, rules) =>
    obj(await rpc("app_source_rules_preview", { p_email: email, p_account_id: id, p_rules: rules })) ?? {},
  sourceRulesHistory: async (email, id) =>
    obj(await rpc("app_source_rules_history", { p_email: email, p_account_id: id })) ?? {},
  recheckSource: async (email, id) => obj(await rpc("app_source_recheck", { p_email: email, p_account_id: id })) ?? {},
  backfillSource: async (email, id, since) =>
    obj(await rpc("app_source_backfill", { p_email: email, p_account_id: id, p_since: since })) ?? {},
  requestSample: async (email, id) =>
    (await rpc("app_source_sample_request", { p_email: email, p_account_id: id })) === true,
  mailContacts: async (email, id) => obj(await rpc("app_source_contacts_get", { p_email: email, p_account_id: id })) ?? {},
  recheckPages: async (email) => list(await rpc("app_pages_recheck_list", { p_email: email })),
  pageRecheckDone: async (email, id) => (await rpc("app_page_recheck_done", { p_email: email, p_id: id })) === true,
  people: async (email) => list(await rpc("admin_people_list", { p_email: email })),
  myNames: async (email) => obj(await rpc("app_my_names", { p_email: email })) ?? {},
  setMyNames: async (email, displayName, pageName) =>
    obj(await rpc("app_my_names_set", { p_email: email, p_display_name: displayName, p_page_name: pageName ?? "" })) ?? {},
  twoStep: (email, spec) => runTwoStep(spec, email),
  setModelKey: async (email, value) => {
    await rpc("app_secret_set", { p_email: email, p_name: "kbe_model_key", p_value: value });
  },
  timer: async (email) => obj(await rpc("app_timer_get", { p_email: email })) ?? {},
  setTimer: async (email, host, enabled) =>
    obj(await rpc("app_timer_set", { p_email: email, p_host: host, p_enabled: enabled })) ?? {},
  testTimer: async (email) => {
    const data = await rpc("app_timer_test", { p_email: email });
    return typeof data === "number" ? data : null;
  },
  timerResult: async (email, id) => obj(await rpc("app_timer_result", { p_email: email, p_request: id })),
  curatorHealth: async (email) => obj(await rpc("app_curator_health", { p_email: email })) ?? {},
  health: async (email) => obj(await rpc("app_health", { p_email: email })) ?? {},
  backup: async (email) => obj(await rpc("app_backup_get", { p_email: email })) ?? {},
  setBackup: async (email, repo, branch, enabled) =>
    obj(await rpc("app_backup_set", { p_email: email, p_repo: repo, p_branch: branch, p_enabled: enabled })) ?? {},
  requestBackup: async (email) => obj(await rpc("app_backup_request", { p_email: email })) ?? {},
  setBackupToken: async (email, value) => {
    await rpc("app_secret_set", { p_email: email, p_name: "kbe_backup_token", p_value: value });
  },
};

/** The same call, for screens with their own small store (topics-store.ts). */
export { rpc as appRpc };

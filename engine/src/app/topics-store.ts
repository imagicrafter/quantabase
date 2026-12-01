import { runTwoStep, type TwoStepResult } from "../tools/admin/rpc.js";
import { appRpc, type Row } from "./store.js";

/**
 * The Topics screen's calls (migration 0089). Each takes the signed-in email
 * first; the database lets only the Engine owner through (42501 otherwise).
 */
export type TopicsStore = {
  readonly catalogue: (email: string) => Promise<Row>;
  readonly pages: (email: string, topic: string) => Promise<Row[]>;
  readonly move: (email: string, pageId: string, from: string | null, to: string | null) => Promise<boolean>;
  readonly rename: (email: string, topic: string, name: string, description: string) => Promise<void>;
  /** Without a code: the preview (pages, private ones, who sees the target). With it: the merge. */
  readonly merge: (email: string, from: string, into: string, code?: string) => Promise<TwoStepResult>;
  /** Make one private page follow its topics again (logged). */
  readonly clearPrivate: (email: string, pageId: string) => Promise<boolean>;
  readonly remove: (email: string, topic: string) => Promise<number>;
  readonly setPersonal: (email: string, topic: string, personal: boolean) => Promise<void>;
  /** Ask the curator to file existing pages; a dry run only writes a plan (0090). */
  readonly backfill: (email: string, limit: number, dryRun?: boolean) => Promise<string>;
  /** Items whose filing failed 8 times (0090): not filed, their pages owner-only. */
  readonly stuckItems: (email: string) => Promise<Row[]>;
  /** "Try again": one stuck item, or all (null), start over. How many. */
  readonly retryItems: (email: string, itemId: string | null) => Promise<number>;
};

const rows = (data: unknown): Row[] => (Array.isArray(data) ? (data as Row[]) : []);
const obj = (data: unknown): Row => (data && typeof data === "object" && !Array.isArray(data) ? (data as Row) : {});

export const liveTopicsStore: TopicsStore = {
  catalogue: async (email) => obj(await appRpc("app_topic_catalogue", { p_email: email })),
  pages: async (email, topic) => rows(await appRpc("app_topic_pages", { p_email: email, p_topic: topic, p_limit: 500 })),
  move: async (email, pageId, from, to) =>
    (await appRpc("app_topic_page_move", { p_email: email, p_page_id: pageId, p_from: from, p_to: to })) === true,
  rename: async (email, topic, name, description) =>
    void (await appRpc("app_topic_rename", { p_email: email, p_topic: topic, p_name: name, p_description: description })),
  merge: async (email, from, into, code) =>
    runTwoStep({ fn: "app_topic_merge", args: { p_from: from, p_into: into }, ...(code ? { confirmCode: code } : {}) }, email),
  clearPrivate: async (email, pageId) => (await appRpc("app_page_private_clear", { p_email: email, p_page_id: pageId })) === true,
  remove: async (email, topic) => Number(await appRpc("app_topic_delete", { p_email: email, p_topic: topic })) || 0,
  setPersonal: async (email, topic, personal) =>
    void (await appRpc("app_topic_personal_set", { p_email: email, p_topic: topic, p_personal: personal })),
  stuckItems: async (email) => rows(await appRpc("app_topic_items_stuck", { p_email: email })),
  retryItems: async (email, itemId) => Number(await appRpc("app_topic_item_retry", { p_email: email, p_item_id: itemId })) || 0,
  backfill: async (email, limit, dryRun = false) =>
    String(await appRpc("app_topic_backfill_request", { p_email: email, p_limit: limit, p_dry_run: dryRun })),
};

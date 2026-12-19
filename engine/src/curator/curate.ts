import type { EntitySchema } from "../entities/templates.js";
import { applyDriveCard } from "./drive-card.js";
import { driveCardOf } from "./drive-match.js";
import { withMeetingPage } from "./meeting-page.js";
import { alreadyHas, newPage, sourceRef, updatedPage, withUpdateLine, type Generated } from "./apply.js";
import { inline, screen } from "./guard.js";
import { itemKeys, sourceKeyRules } from "./keys.js";
import { MAX_OUTPUT_TOKENS, OUTPUT_TOKENS_CEILING, type ModelBackend } from "./model.js";
import { checkReply, eventsRule, type CheckResult, type Plan, type PlannedNewPage, type PlannedUpdate } from "./output.js";
import { planKeyLinks, planTitleLinks } from "./links.js";
import { judgeNewPage, judgeUpdate, type Verdict } from "./policy.js";
import { fixNote, planChanges, ruleCheck, ruleHolds, rulesBlock, type Broken, type OwnerRule } from "./owner-rules.js";
import { removalShare, type Tuning } from "./tuning.js";
import { dropRepeats } from "./dedupe.js";
import { normKey, resolveCreates } from "./resolve.js";
import { twinUpdate } from "./topic-twin.js";
import { consult, type ConsultLabel } from "./consult.js";
import { preferOpen } from "./consensus.js";
import { logger } from "../log/logger.js";
import { SYSTEM_PROMPT, buildPrompt, houseStyleBlock, itemDate, requiredHint } from "./prompt.js";
import { StoreError, type ClaimedItem, type PageRow, type Store } from "./store.js";
import { INDEX_ROWS, type IndexRow } from "./page-index.js";
import { rulesOf, strongRouting } from "./quality.js";
import { acceptedIdentities } from "./identity.js";
import { fileByName } from "./namematch.js";
import { writeItem, type Written } from "./writer.js";
import { touchContacts, withoutFutureContacts } from "./contacts.js";
import { fieldsOnlyPlan } from "./crm.js";
import { accountPeople, dropAccountPages, ownerPerson, type AccountPerson } from "./accounts.js";
import { factCheck } from "./factcheck.js";
import { factSource } from "./session-note.js";
import { fileOnSameMeeting } from "./meetings.js";
import { seenPages } from "./deals.js";
import { linkNewDeals } from "./deal-links.js";
import { bulkKind, bulkNewPages } from "./bulk.js";
import { withoutBusinessPages } from "./personal.js";
import { TOPIC_TWIN_CODE, TOPIC_TWIN_REVIEW, TWIN_REASON, topicTwinOf, withoutSharedTwins } from "./twins.js";
import { addUsage, emptyUsage, mergeUsage, totalTokens, totalUsd, type Usage } from "./usage.js";

/**
 * One item through the curator: screen, match, ask, check, apply or queue,
 * close. Every write goes through the 0053 functions, which hold the item to
 * its owner's pages and its own topics whatever happens here.
 *
 * Two ways to decide (curator_settings.consensus, 0069 default off):
 *   off  one strong writer, after an optional cheap triage (writer.ts)
 *   on   consensus runs, tiebreak and strong-model routing (consult.ts)
 * A template's required_when pattern is a hint in the prompt, never a failure.
 */

export type CurateDeps = {
  readonly store: Store;
  readonly model: ModelBackend;
  readonly modelName: string;
  readonly schema: EntitySchema;
  readonly now: () => Date;
  /** Consensus curation: present when on (curator_settings.consensus). */
  readonly consensus?: { readonly tiebreak: ModelBackend; readonly tiebreakName: string };
  /** The strong model (curator_settings.strong_model): judgement drawers and uncertain items. */
  readonly strong?: { readonly model: ModelBackend; readonly name: string };
  /** Embeds text for the page index and name matching; keyword-only without it. */
  readonly embed?: (text: string) => Promise<number[]>;
  /**
   * The single-writer curator (consensus off): `model` is the writer, and
   * `triage`, when set, reads every item first (writer.ts).
   */
  readonly writer?: { readonly triage?: { readonly model: ModelBackend; readonly name: string } };
  /**
   * The Engine's owner and account users (curator_account_people, 0070):
   * never given a person page. The item's owner is always added.
   */
  readonly people?: readonly AccountPerson[];
  /** The owner's safe choices from the Pipeline screen (tuning.ts, 0071). Absent: the defaults. */
  readonly tuning?: Tuning;
  /** The owner's house style note (Layouts, 0106): only the page writer's system prompt carries it. Absent or empty: nothing. */
  readonly houseStyle?: string;
};

export type ItemOutcome = "flagged" | "applied" | "queued" | "mixed" | "no_change" | "failed";

export type ItemResult = {
  readonly outcome: ItemOutcome;
  readonly pages: readonly string[];
  readonly queued: number;
  readonly reason?: string;
  /** single (consensus off), agreed, tiebreak or uncertain. */
  readonly consensus?: ConsultLabel;
  /** Model tokens (input + output, cache included) spent on this item. */
  readonly tokens?: number;
  /** The strong model decided this item. */
  readonly escalated?: boolean;
  /** Consensus on: share of decisions the two primary runs agreed on, 0 to 1. */
  readonly agreement?: number;
  /** Why the strong model was, or was not, asked (or how the writer was fed). */
  readonly routing?: string;
  /** Patches, fields, links or pages left out of the reply, one line each with why (output.ts). */
  readonly dropped?: readonly string[];
  /** Patches and keys rewritten to fit (a section the page lacks, a loose key). */
  readonly repaired?: readonly string[];
  /** Tokens and USD per model spent on this item (usage.ts). */
  readonly usage?: Usage;
  /** USD spent on this item, from the price table (prices.ts). */
  readonly usd?: number;
  /** Triage stopped the item: nothing durable. */
  readonly triaged?: boolean;
  /** The narrative check left out everything as content judgements (narrative.ts): no change. */
  readonly narrative?: boolean;
  /** Triage found nothing for the story but a CRM change: the writer set fields only (crm.ts). */
  readonly crmOnly?: boolean;
  /** People and organisation pages whose last_contact this item moved forward (0086). */
  readonly contacts?: number;
};

const SHORTLIST_SIZE = 8;

function outcomeOf(applied: number, queued: number): ItemOutcome {
  if (applied > 0 && queued > 0) return "mixed";
  if (applied > 0) return "applied";
  if (queued > 0) return "queued";
  return "no_change";
}

function searchText(item: ClaimedItem): string {
  return inline(item.title ?? "", 200).replace(/[^\p{L}\p{N}\s.@-]/gu, " ");
}

type Step = { readonly applied: readonly string[]; readonly queued: number };

/**
 * A save the database refused with 22023 (invalid value: a stale hash, a
 * topic or key rule). Logged with the item id and the database's own
 * message (fixed texts, never page keys, page or mail content), so a failure
 * can be diagnosed from the log alone.
 */
function refused(err: unknown, item: ClaimedItem): err is StoreError {
  if (!(err instanceof StoreError) || err.code !== "22023") return false;
  logger.warn({ item: item.id, fn: err.fn, code: err.code, error: err.message }, "curator: save refused");
  return true;
}

/**
 * Queue a change for the owner's yes. Counts as queued only when a review
 * row was made: a repeat of an open review is ignored by the database and
 * the log says so, so the run summary and the log never disagree.
 */
async function toReview(item: ClaimedItem, deps: CurateDeps, args: Parameters<Store["queueReview"]>[0]): Promise<Step> {
  const id = await deps.store.queueReview(args);
  if (id) logger.info({ item: item.id, review: id, kind: args.kind }, "curator: change sent for review");
  else logger.info({ item: item.id, kind: args.kind }, "curator: change already waiting for review");
  return { applied: [], queued: id ? 1 : 0 };
}

type Identity = { readonly field: string; readonly add: readonly string[] };

/** The identities of an update the item clearly ties to the page (identity.ts); refusals are logged. */
function identityFor(item: ClaimedItem, u: PlannedUpdate, page: PageRow, deps: CurateDeps): Identity | undefined {
  if (!u.identities || u.identities.length === 0) return undefined;
  const drawer = deps.schema.drawers.find((d) => d.id === page.drawer);
  const got = acceptedIdentities(u.identities, page, drawer, `${item.title ?? ""}\n${item.body}`);
  if (got.refused.length > 0) logger.info({ item: item.id, refused: got.refused.map((r) => r.why) }, "curator: identities not added");
  const field = drawer?.key_rule.identities;
  return field && got.add.length > 0 ? { field, add: got.add } : undefined;
}

/** The page with its dated updates line (rules.page_shape), when the list is on and the reply gave one. */
function shaped(page: Record<string, unknown>, line: string | undefined, item: ClaimedItem, deps: CurateDeps): Record<string, unknown> {
  const shape = rulesOf(deps.schema).pageShape;
  if (!shape?.updatesHeading || !line || typeof page["body"] !== "string") return page;
  return { ...page, body: withUpdateLine(page["body"], { heading: shape.updatesHeading, max: shape.updatesMax, date: itemDate(item), text: line }) };
}

/** A verdict that also waits for the owner for these reasons (owner page rules). */
function withHeld(verdict: Verdict, held: readonly string[] = []): Verdict {
  if (held.length === 0) return verdict;
  return { apply: false, reasons: [...(verdict.apply ? [] : verdict.reasons), ...held] };
}

/** Why each change waits for the owner under their page rules; the hold-once is used up in the database. */
async function holdsFor(
  item: ClaimedItem, deps: CurateDeps, plan: Plan, d: Decided, drawerOf: (key: string) => string | undefined,
): Promise<ReadonlyMap<string, readonly string[]>> {
  const rules = d.rules ?? [];
  if (rules.length === 0) return new Map();
  const hold = (deps.store as Partial<Store>).holdRuleOnce;
  const once = async (ruleId: string): Promise<boolean> => {
    if (typeof hold !== "function") return false;
    try {
      return await hold.call(deps.store, item.id, ruleId);
    } catch (err) {
      logger.warn({ item: item.id, error: err instanceof Error ? err.message.slice(0, 200) : "error" }, "curator: rule hold not recorded");
      return false;
    }
  };
  return ruleHolds(planChanges(plan, drawerOf), rules, d.broken ?? [], once);
}

async function handleUpdate(
  item: ClaimedItem, u: PlannedUpdate, page: PageRow, deps: CurateDeps, gen: Generated, identity?: Identity, labels: readonly string[] = [],
  held: readonly string[] = [],
): Promise<Step> {
  const ref = sourceRef(item);
  const verdict = withHeld(judgeUpdate(u, page, deps.schema, item.released, removalShare(deps.tuning?.publisherAsk)), held);
  let reasons: readonly string[] = verdict.apply ? [] : verdict.reasons;
  if (verdict.apply) {
    try {
      const next = shaped(updatedPage(page, u, ref, gen, identity, labels), u.update_line, item, deps);
      const saved = await deps.store.savePage(item.id, next, page.content_hash);
      return { applied: [saved.id], queued: 0 };
    } catch (err) {
      // The database refused this change (the page changed since it was
      // read, a rule on the page): a person decides; the item does not fail.
      if (!refused(err, item)) throw err;
      reasons = [`could not apply: ${err.message}`];
    }
  }
  return toReview(item, deps, {
    itemId: item.id,
    pageId: page.id,
    pageKey: page.key,
    kind: "update",
    reasons,
    proposal: { ref, generated: gen, update: { key: u.key, patches: u.patches, fields: u.fields, related: u.related } },
    baseHash: page.content_hash,
  });
}

/**
 * A business item filed automatically (0090): its new page is saved with no
 * topics (owner-only) and filed by its own subject in the same run
 * (topic-refile.ts), so a page about one thing never lands in a topic about
 * another because its item did. Rule topics and personal items keep the
 * item's topics, as before.
 */
export function withPageTopics(page: Record<string, unknown>, item: ClaimedItem): Record<string, unknown> {
  if (!item.autoFiled || item.personal === "whole") return page;
  return { ...page, topics: [], topics_pending: true };
}

/** The 0089 refusal of an untopiced new page: a database before 0090. */
const BEFORE_0090 = /exactly the item'?s topic/;

/**
 * Save a new page. A page waiting untopiced (withPageTopics) that a
 * database before 0090 refuses (an engine deployed before its migration) is
 * saved once more with the item's topics, as 0089 wants. On a database with
 * 0090 (probed once) such a refusal is a real one, with its own reason: it
 * goes to the owner like any other.
 */
async function saveNew(item: ClaimedItem, page: Record<string, unknown>, deps: CurateDeps) {
  try {
    return await deps.store.savePage(item.id, page, null);
  } catch (err) {
    if (page["topics_pending"] !== true || !(err instanceof StoreError) || err.code !== "22023" || !BEFORE_0090.test(err.message)) throw err;
    const has0090 = typeof deps.store.pendingPagesSupported === "function" ? await deps.store.pendingPagesSupported() : false;
    if (has0090) {
      logger.warn({ item: item.id, error: err.message }, "curator: untopiced new page refused");
      throw err;
    }
    logger.warn({ item: item.id }, "curator: the database is before 0090; new page saved in the item's topics");
    const rest = Object.fromEntries(Object.entries(page).filter(([k]) => k !== "topics_pending"));
    return deps.store.savePage(item.id, { ...rest, topics: item.topics }, null);
  }
}

/** A new page whose key is in another topic waits for the owner (0092); the code lets their yes make it. */
function topicTwinReview(
  item: ClaimedItem, n: PlannedNewPage, page: Record<string, unknown>, deps: CurateDeps, more: readonly string[] = [],
): Promise<Step> {
  return toReview(item, deps, {
    itemId: item.id, pageId: null, pageKey: n.key, kind: "new_page", reasons: [TOPIC_TWIN_REVIEW, ...more],
    proposal: { ref: sourceRef(item), page, reason_code: TOPIC_TWIN_CODE }, baseHash: null,
  });
}

/**
 * The owner's only page on this key is in another topic, and only they read
 * it and the new content (0092, KBT01): the new page becomes an update of
 * that page, as a create on a key in the item's own topics does
 * (resolve.ts): its sections are added to the page's body, nothing is
 * replaced. The database then moves the page to the item's topics.
 */
async function handleTopicTwin(
  item: ClaimedItem, n: PlannedNewPage, pageId: string, page: Record<string, unknown>, deps: CurateDeps, gen: Generated,
): Promise<Step> {
  const twin = await deps.store.twinPage(item.id, pageId);
  if (!twin) return topicTwinReview(item, n, page, deps);
  if (alreadyHas(twin, item.id)) return { applied: [twin.id], queued: 0 };
  const u = twinUpdate(twin, n, deps.schema);
  const verdict = judgeUpdate(u, twin, deps.schema, item.released, removalShare(deps.tuning?.publisherAsk));
  if (!verdict.apply) return topicTwinReview(item, n, page, deps, verdict.reasons);
  try {
    const next = shaped(updatedPage(twin, u, sourceRef(item), gen), n.update_line, item, deps);
    const saved = await deps.store.mergeTwin(item.id, twin.id, next, twin.content_hash);
    logger.info({ item: item.id, page: twin.id }, "curator: new page on a key in another topic became an update");
    return { applied: [saved.id], queued: 0 };
  } catch (err) {
    if (!refused(err, item)) throw err;
    return topicTwinReview(item, n, page, deps, [`could not apply: ${err.message}`]);
  }
}

async function handleNewPage(item: ClaimedItem, n: PlannedNewPage, deps: CurateDeps, gen: Generated, held: readonly string[] = []): Promise<Step> {
  const drawer = deps.schema.drawers.find((d) => d.id === n.drawer);
  const page = shaped(withPageTopics(newPage(n, drawer?.sections ?? [], item.topics, sourceRef(item), gen), item), n.update_line, item, deps);
  // A page a fields-only (CRM) item proposes always waits for the owner (crm.ts), as does one under a page rule.
  const verdict = withHeld(judgeNewPage(n, deps.schema, item.released), [...(n.review ?? []), ...held]);
  if (verdict.apply) {
    try {
      const saved = await saveNew(item, page, deps);
      return { applied: [saved.id], queued: 0 };
    } catch (err) {
      // The key is on the owner's page in another topic (0092).
      const twin = topicTwinOf(err);
      if (twin?.kind === "merge") return handleTopicTwin(item, n, twin.pageId, page, deps, gen);
      if (twin?.kind === "review") return topicTwinReview(item, n, page, deps);
      // Creates on a key the owner already has in these topics became
      // patches before saving (resolve.ts); a refusal here is a page made
      // since, or another rule: a person decides.
      if (!refused(err, item)) throw err;
      return toReview(item, deps, {
        itemId: item.id, pageId: null, pageKey: n.key, kind: "new_page",
        reasons: [`could not create: ${err.message}`], proposal: { ref: sourceRef(item), page }, baseHash: null,
      });
    }
  }
  return toReview(item, deps, {
    itemId: item.id, pageId: null, pageKey: n.key, kind: "new_page",
    reasons: verdict.reasons, proposal: { ref: sourceRef(item), page }, baseHash: null,
  });
}

async function ask(item: ClaimedItem, shortlist: readonly PageRow[], index: readonly IndexRow[], deps: CurateDeps, note = "") {
  const prompt = buildPrompt(item, shortlist, deps.schema, undefined, index, accountPeople(deps.people ?? [], item.owner_email));
  const user = note ? `${prompt}\n\n${note}` : prompt;
  // The consensus runs write pages too: they get the owner's house style note the same way (system prompt only).
  const style = houseStyleBlock(deps.houseStyle);
  const system = style ? `${SYSTEM_PROMPT}\n\n${style}` : SYSTEM_PROMPT;
  let reply = await deps.model.complete(system, user);
  let usage = addUsage(emptyUsage(), deps.modelName, reply);
  // A reply cut off at the output limit (finish_reason=length) is never
  // parsed: its JSON is incomplete. Ask once more with twice the room.
  if (reply.finish === "length") {
    const first = deps.model.maxOutputTokens ?? MAX_OUTPUT_TOKENS;
    const more = Math.min(first * 2, OUTPUT_TOKENS_CEILING);
    logger.warn({ item: item.id, model: deps.modelName, max_tokens: first, retry_with: more }, "curator: model reply cut off; asking once more");
    reply = await deps.model.complete(system, user, more);
    usage = addUsage(usage, deps.modelName, reply);
    if (reply.finish === "length") {
      return { ok: false as const, reason: `the model reply was cut off at ${more} output tokens (finish_reason=length)`, tokens: totalTokens(usage), usage };
    }
  }
  const result = checkReply(reply.text, {
    shortlist, schema: deps.schema, sourceText: `${item.title ?? ""}\n${item.body}`, indexKeys: index.map((r) => r.key), index,
  });
  return { ...result, tokens: totalTokens(usage), usage };
}

/** The owner's page index for this item; empty when it cannot be read. */
async function pageIndex(item: ClaimedItem, keys: readonly string[], deps: CurateDeps): Promise<readonly IndexRow[]> {
  const text = `${item.title ?? ""}\n${item.body}`.slice(0, 2000);
  const vector = deps.embed ? await deps.embed(text).catch(() => null) : null;
  return deps.store.pageIndex(item.id, keys, searchText(item), vector, INDEX_ROWS).catch((err: unknown) => {
    logger.warn({ item: item.id, error: err instanceof Error ? err.message : "error" }, "curator: page index not read");
    return [];
  });
}

async function fail(item: ClaimedItem, deps: CurateDeps, reason: string, pages: readonly string[] = [], queued = 0): Promise<ItemResult> {
  await deps.store.done(item.id, "failed", pages, reason);
  return { outcome: "failed", pages, queued, reason };
}

/** The owner's page on exactly this key in the item's topics, if any. */
function lookupFor(item: ClaimedItem, deps: CurateDeps) {
  return async (key: string): Promise<PageRow | null> => {
    const rows = await deps.store.candidates(item.id, [key], "", 1);
    return rows.find((p) => normKey(p.key) === key) ?? null;
  };
}

const spent = (usage: Usage) => ({ usage, tokens: totalTokens(usage), usd: Math.round(totalUsd(usage) * 1e6) / 1e6 });

/** What was decided, and how: the plan and the facts the item result carries. */
type Decided = {
  readonly checked: CheckResult;
  readonly shortlist: readonly PageRow[];
  readonly label: ConsultLabel;
  readonly usage: Usage;
  readonly modelName: string;
  readonly routing: string;
  readonly agreed: { readonly agreement?: number };
  readonly escalated: boolean;
  /** Fields-only mode (crm.ts): triage found only a CRM change. */
  readonly crmOnly?: boolean;
  /** The item owner's page rules (owner-rules.ts). */
  readonly rules?: readonly OwnerRule[];
  /** Rules the Publisher found still broken after the one rewrite. */
  readonly broken?: readonly Broken[];
};

/** The item owner's page rules; none when they cannot be read (a database before 0100). */
async function loadRules(item: ClaimedItem, deps: CurateDeps): Promise<readonly OwnerRule[]> {
  const read = (deps.store as Partial<Store>).pageRules;
  if (typeof read !== "function") return [];
  try {
    return await read.call(deps.store, item.id);
  } catch (err) {
    logger.warn({ item: item.id, error: err instanceof Error ? err.message.slice(0, 200) : "error" }, "curator: page rules not read; going on without them");
    return [];
  }
}

type FactChecked =
  | { readonly stop: true; readonly w: Written & { readonly stop: true } }
  | { readonly stop: false; readonly w: Written & { readonly stop: false }; readonly checked: CheckResult; readonly usage: Usage; readonly routing: string };

/**
 * The writer, then the fact check (the triage model): sentences the source
 * does not support are cut. For a session note the source is its labelled
 * exact quotes.
 */
async function writeFactChecked(
  item: ClaimedItem, shortlist: readonly PageRow[], index: readonly IndexRow[], deps: CurateDeps, extra: string,
): Promise<FactChecked> {
  const w = await writeItem(item, shortlist, index, deps, lookupFor(item, deps), extra);
  if (w.stop) return { stop: true, w };
  const t = deps.writer?.triage;
  const fc = t && w.checked.ok ? await factCheck(w.checked.plan, factSource(item), t, item.id, ownerPerson(deps.people ?? [], item.owner_email)) : null;
  const checked: CheckResult = fc && w.checked.ok ? { ok: true, plan: fc.plan } : w.checked;
  return { stop: false, w, checked, usage: fc ? mergeUsage(w.usage, fc.usage) : w.usage, routing: fc ? `${w.note}; fact checked` : w.note };
}

type Ruled = {
  readonly checked: CheckResult; readonly pages: readonly PageRow[]; readonly usage: Usage; readonly routing: string;
  readonly crmOnly?: boolean; readonly broken: readonly Broken[];
};

const drawerIn = (pages: readonly PageRow[], index: readonly IndexRow[]) => (key: string): string | undefined =>
  [...pages, ...index].find((p) => p.key === key)?.drawer;

/**
 * The Publisher's rule check (the triage model). A broken rule gets one
 * rewrite that names it; what is still broken after it waits for the owner
 * (applyPlan). An unusable rewrite keeps the first plan, its broken rules
 * waiting for the owner.
 */
async function checkRules(
  item: ClaimedItem, first: FactChecked & { readonly stop: false }, rules: readonly OwnerRule[],
  shortlist: readonly PageRow[], index: readonly IndexRow[], deps: CurateDeps,
): Promise<Ruled> {
  const base: Ruled = { checked: first.checked, pages: first.w.pages, usage: first.usage, routing: first.routing, crmOnly: first.w.crmOnly, broken: [] };
  const t = deps.writer?.triage;
  if (!t || !first.checked.ok || rules.length === 0) return base;
  const rc = await ruleCheck(first.checked.plan, rules, drawerIn(first.w.pages, index), t, item.id);
  const usage = mergeUsage(first.usage, rc.usage);
  if (!rc.ran) return { ...base, usage };
  if (rc.broken.length === 0) return { ...base, usage, routing: `${first.routing}; rules checked` };
  const again = await writeFactChecked(item, shortlist, index, deps, `${rulesBlock(rules)}\n\n${fixNote(rc.broken)}`);
  if (again.stop || !again.checked.ok) {
    const spentAgain = again.stop ? again.w.usage : again.usage;
    return { ...base, usage: mergeUsage(usage, spentAgain), routing: `${first.routing}; rules checked; rewrite unusable`, broken: rc.broken };
  }
  const rc2 = await ruleCheck(again.checked.plan, rules, drawerIn(again.w.pages, index), t, item.id);
  return {
    checked: again.checked, pages: again.w.pages, usage: mergeUsage(mergeUsage(usage, again.usage), rc2.usage),
    routing: `${again.routing}; rules checked; rewrote once for ${rc.broken.length} broken`, crmOnly: again.w.crmOnly, broken: rc2.broken,
  };
}

/** Consensus on: two runs, a tiebreak when they disagree, and the strong model where judgement matters. */
async function viaConsensus(item: ClaimedItem, shortlist: readonly PageRow[], index: readonly IndexRow[], deps: CurateDeps): Promise<Decided> {
  const hint = requiredHint(`${item.title ?? ""}\n${item.body}`, deps.schema);
  const safeAsk = (d: CurateDeps, note = hint) =>
    ask(item, shortlist, index, d, note).catch((err: unknown) => ({
      ok: false as const, reason: err instanceof Error ? err.message : "model call failed", tokens: 0, usage: emptyUsage(),
    }));
  const vote = { schema: deps.schema, shortlist };
  const consulted = await consult(deps, safeAsk, vote);
  let usage = consulted.usage;
  let checked: CheckResult = consulted.result;
  const agreed = consulted.agreement !== undefined ? { agreement: consulted.agreement } : {};
  const base = { shortlist, label: consulted.label, agreed, escalated: false, modelName: deps.modelName };
  if (!checked.ok) return { ...base, checked, usage, routing: "" };
  // Where judgement matters, the strong model decides (its plan replaces the
  // primary one; if it fails, the primary plan stands). Why, or why not, is logged.
  const routing = strongRouting(checked.plan, consulted.label, deps.schema, { shortlist, ...agreed }, deps.strong !== undefined);
  logger.info({ item: item.id, escalate: routing.why !== null, note: routing.note }, "curator: strong model routing");
  let escalated = false;
  let modelName = deps.modelName;
  if (routing.why && deps.strong) {
    const strong = await safeAsk({ ...deps, model: deps.strong.model, modelName: deps.strong.name });
    usage = mergeUsage(usage, strong.usage);
    escalated = strong.ok;
    logger.info({ item: item.id, why: routing.why, ok: strong.ok }, "curator: strong model asked");
    if (strong.ok) {
      checked = strong;
      modelName = deps.strong.name;
    }
  }
  if (!escalated) for (const u of consulted.uncertain) await deps.store.uncertain(item.id, u.decision, u.proposals);
  return { ...base, checked, usage, routing: routing.note, escalated, modelName };
}

/**
 * Key-form links in the plan's text named by title (links.ts): titles from
 * the pages shown, the index and the plan's new pages, and one lookup for
 * keys none of those name. A key no page answers to is left as written.
 */
async function linkedByTitle(item: ClaimedItem, deps: CurateDeps, plan: Plan, shown: readonly PageRow[], index: readonly IndexRow[]): Promise<Plan> {
  const wanted = planKeyLinks(plan);
  if (wanted.length === 0) return plan;
  const titles = new Map<string, string>();
  for (const r of index) titles.set(r.key.toLowerCase(), r.title);
  for (const p of shown) titles.set(p.key.toLowerCase(), p.title);
  for (const n of plan.newPages) titles.set(n.key.toLowerCase(), n.title);
  const unknown = wanted.filter((k) => !titles.has(k));
  if (unknown.length > 0) {
    const rows = await deps.store.candidates(item.id, unknown, "", Math.min(unknown.length, 20)).catch(() => []);
    for (const r of rows) if (unknown.includes(r.key.toLowerCase())) titles.set(r.key.toLowerCase(), r.title);
  }
  return planTitleLinks(plan, titles);
}

/** New pages that repeat a meeting the owner has, re-keyed onto that page (a near decision is the writer's call: retry.ts). */
async function refile(plan: Plan, item: ClaimedItem, deps: CurateDeps, shown: readonly PageRow[], index: readonly IndexRow[]): Promise<Plan> {
  if (plan.newPages.length === 0) return plan;
  const rows = [...shown, ...index];
  const lookup = lookupFor(item, deps);
  const read = async (key: string) => shown.find((p) => p.key === key) ?? (await lookup(normKey(key)));
  return fileOnSameMeeting(plan, item, deps.schema, rows, read);
}

/** Bulk mail's new pages left out (a Promotions mail from a known organisation may still open a deal). */
function withoutBulkPages(plan: Plan, item: ClaimedItem, deps: CurateDeps, shown: readonly PageRow[], index: readonly IndexRow[]): Plan {
  const kind = plan.newPages.length > 0 ? bulkKind(item) : null;
  return kind ? bulkNewPages(plan, kind, item, seenPages(shown, index, deps.schema), deps.schema) : plan;
}

/** Apply a checked plan: creates on known keys become updates, names are matched, then each change is saved or queued. */
async function applyPlan(
  item: ClaimedItem, deps: CurateDeps, d: Decided & { readonly checked: { ok: true } & CheckResult }, done: readonly string[], index: readonly IndexRow[] = [],
): Promise<ItemResult> {
  const gen: Generated = { by: "curator", model: d.modelName, at: deps.now().toISOString() };
  const steps: Step[] = [];
  const touched = [...done];
  let twins = 0;
  let twinLines: readonly string[] = [];
  // The owner and account users never get a person page.
  const own = dropAccountPages(d.checked.plan, accountPeople(deps.people ?? [], item.owner_email), deps.schema);
  // A personal item makes and changes no business page (personal.ts).
  const drawerOf = (key: string) => [...d.shortlist, ...index].find((p) => p.key === key)?.drawer;
  const personal = withoutBusinessPages(own.plan, item, deps.schema, drawerOf);
  // A model's last_contact more than a day ahead is left out (contacts.ts).
  const start = withoutFutureContacts(personal, deps.now());
  const droppedAll = [...(start.dropped ?? []), ...own.dropped];
  const how = {
    consensus: d.label, ...spent(d.usage), routing: d.routing, ...d.agreed, ...(d.escalated ? { escalated: true } : {}),
    ...(d.crmOnly ? { crmOnly: true } : {}),
    ...(droppedAll.length > 0 ? { dropped: droppedAll } : {}),
    ...((d.checked.plan.repaired ?? []).length > 0 ? { repaired: d.checked.plan.repaired } : {}),
  };
  try {
    // A second page for one meeting is filed on the first (meetings.ts).
    const refiled = await refile(start, item, deps, d.shortlist, index);
    // A new deal names its organisation (deal-links.ts) BEFORE the open-deal
    // check, so a new deal for an organisation with an open deal updates it.
    const linked = linkNewDeals(refiled, { schema: deps.schema, pages: seenPages(d.shortlist, index, deps.schema), itemKeys: itemKeys(item) });
    // Every create on a key the owner already has here becomes a patch.
    const resolved = await resolveCreates(preferOpen(linked, { schema: deps.schema, shortlist: d.shortlist }), d.shortlist, item.id, lookupFor(item, deps), eventsRule(deps.schema));
    if (resolved.converted.length > 0) {
      logger.info({ item: item.id, converted: resolved.converted.length }, "curator: new pages on existing keys became updates");
    }
    touched.push(...resolved.done.filter((id) => !touched.includes(id)));
    // A page without a strong key is filed on a page with the same name instead.
    // Update first: a page that is an existing page under another name is a patch to it.
    const named = await fileByName(resolved.plan, resolved.shortlist, item, deps, lookupFor(item, deps), index);
    touched.push(...named.done.filter((id) => !touched.includes(id)));
    const pagesShown = named.shortlist;
    // Bulk mail makes no new page (bulk.ts).
    const sorted = withoutBulkPages(named.plan, item, deps, pagesShown, index);
    // Fields-only (CRM): a create that became an update of an existing page is cut to fields again.
    const cut = d.crmOnly ? fieldsOnlyPlan(sorted, deps.schema, (key) => pagesShown.find((p) => p.key === key)?.drawer) : sorted;
    // A Fireflies meeting's page is keyed by its meeting id and, from the webhook, built
    // from the item in a fixed shape (meeting-page.ts); before the title links and the
    // shared-twin check, so both see its final key and title.
    const meetingPlan = await withMeetingPage(dropRepeats(cut, pagesShown), item, deps.schema, lookupFor(item, deps));
    const linkedPlan = await linkedByTitle(item, deps, meetingPlan, pagesShown, index);
    // A private item never makes a private twin of a shared page (twins.ts, 0091).
    const twinned = await withoutSharedTwins(linkedPlan, item, deps.store, deps.schema);
    twins = twinned.twins;
    twinLines = (twinned.plan.dropped ?? []).filter((l) => l.endsWith(TWIN_REASON));
    const plan = twinned.plan;
    // The only labels a new dated list line may carry: exact titles the item knows.
    const labels = [item.title ?? "", ...pagesShown.map((p) => p.title), ...index.map((r) => r.title)].filter((t) => t.trim() !== "");
    // Owner page rules (owner-rules.ts): a rule still broken, or the first change under a new rule, waits for the owner.
    const holds = await holdsFor(item, deps, plan, d, drawerIn(pagesShown, index));
    for (const u of plan.updates) {
      const page = pagesShown.find((p) => p.key === u.key);
      if (!page) continue;
      const identity = identityFor(item, u, page, deps);
      const empty = u.patches.length === 0 && Object.keys(u.fields).length === 0 && u.related.length === 0
        && (u.aliases ?? []).length === 0 && !identity;
      if (!empty) steps.push(await handleUpdate(item, u, page, deps, gen, identity, labels, holds.get(u.key)));
    }
    for (const n of plan.newPages) steps.push(await handleNewPage(item, n, deps, gen, holds.get(n.key)));
  } catch (err) {
    const written = [...touched, ...steps.flatMap((s) => s.applied)];
    const queuedSoFar = steps.reduce((n, s) => n + s.queued, 0);
    return { ...(await fail(item, deps, err instanceof Error ? err.message : "save failed", written, queuedSoFar)), ...how };
  }

  const pages = [...touched, ...steps.flatMap((s) => s.applied)];
  const queued = steps.reduce((n, s) => n + s.queued, 0);
  if (how.dropped || how.repaired) {
    // Counts only: the lines name page keys, which are never logged.
    logger.info({ item: item.id, dropped: how.dropped?.length ?? 0, repaired: how.repaired?.length ?? 0 }, "curator: parts of the reply left out or repaired");
  }
  const outcome = outcomeOf(pages.length, queued);
  // Nothing durable in the item: the model's reason is kept on the result.
  // A no change the narrative check decided also keeps its reason on the
  // item (source_items.curator_error; migration 0085 stores it for
  // no_change; readers that list failures filter on curator_outcome).
  const notes = d.checked.plan.notes;
  const narrative = outcome === "no_change" && d.checked.plan.judged === true;
  // A private item kept off a shared page says so on a "no change" (0085 stores it).
  const twinOnly = outcome === "no_change" && !narrative && twins > 0;
  const kept = narrative ? notes.slice(0, 500) : twinOnly ? TWIN_REASON : undefined;
  await (kept !== undefined ? deps.store.done(item.id, outcome, pages, kept) : deps.store.done(item.id, outcome, pages));
  if (narrative) logger.info({ item: item.id }, "curator: narrative check left nothing to write; no change");
  const said = twinOnly ? TWIN_REASON : notes;
  const reason = outcome === "no_change" && said ? { reason: said.slice(0, 300) } : {};
  const dropped = twinLines.length > 0 ? { dropped: [...(how.dropped ?? []), ...twinLines] } : {};
  return { outcome, pages, queued, ...how, ...dropped, ...reason, ...(narrative ? { narrative: true } : {}) };
}

/**
 * One item, then contact tracking (contacts.ts, 0086): whatever the model
 * wrote, a closed item moves last_contact forward on the people and
 * organisation pages its addresses name. Never for a failed or held item.
 */
export async function curateItem(item: ClaimedItem, deps: CurateDeps): Promise<ItemResult> {
  const result = await decideItem(item, deps);
  const contacts = await touchContacts(item, result.outcome, deps.store, deps.schema);
  return contacts > 0 ? { ...result, contacts } : result;
}

async function decideItem(item: ClaimedItem, deps: CurateDeps): Promise<ItemResult> {
  // A Drive file card is linked by code, before anything reads it: no model, no search on its text (drive-card.ts).
  const card = driveCardOf(item);
  if (card) return applyDriveCard(item, card, deps);
  if (!item.released) {
    const held = screen(item.title, item.body);
    if (held.flagged) {
      await deps.store.flag(item.id, held.reason);
      return { outcome: "flagged", pages: [], queued: 0, reason: held.reason };
    }
  }

  const drawers = new Set(deps.schema.drawers.map((d) => d.id));
  const keys = itemKeys(item, sourceKeyRules(deps.schema.drawers));
  const found = await deps.store.candidates(item.id, keys, searchText(item), SHORTLIST_SIZE);
  const index = await pageIndex(item, keys, deps);
  // A page that already lists this item was written by an earlier, cut-short
  // run: it counts as touched and is not offered again.
  const done = found.filter((p) => alreadyHas(p, item.id)).map((p) => p.id);
  const shortlist = found.filter((p) => !alreadyHas(p, item.id) && drawers.has(p.drawer));

  // The owner's page rules (owner-rules.ts): the writer follows them, the Publisher checks them.
  const rules = await loadRules(item, deps);
  let decided: Decided;
  if (deps.writer && !deps.consensus) {
    const first = await writeFactChecked(item, shortlist, index, deps, rulesBlock(rules));
    if (first.stop) {
      const w = first.w;
      await deps.store.done(item.id, "no_change", done);
      logger.info({ item: item.id, tokens: totalTokens(w.usage), usd: spent(w.usage).usd }, "curator: triage found nothing durable");
      return { outcome: "no_change", pages: done, queued: 0, reason: w.reason, consensus: "single", triaged: true, routing: "triage: no change", ...spent(w.usage) };
    }
    const ruled = await checkRules(item, first, rules, shortlist, index, deps);
    decided = {
      checked: ruled.checked, shortlist: ruled.pages, label: "single", usage: ruled.usage, modelName: deps.modelName, routing: ruled.routing,
      agreed: {}, escalated: false, ...(ruled.crmOnly ? { crmOnly: true } : {}), rules, broken: ruled.broken,
    };
  } else {
    decided = { ...(await viaConsensus(item, shortlist, index, deps)), rules };
  }
  logger.info({ item: item.id, consensus: decided.label, tokens: totalTokens(decided.usage), usd: spent(decided.usage).usd }, "curator: item decided");
  const checked = decided.checked;
  if (!checked.ok) {
    return { ...(await fail(item, deps, checked.reason, done)), consensus: decided.label, ...spent(decided.usage), ...decided.agreed };
  }
  return applyPlan(item, deps, { ...decided, checked }, done, index);
}

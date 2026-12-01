import { logger } from "../log/logger.js";
import type { ModelBackend } from "./model.js";
import type { Store, TopicPage } from "./store.js";
import { PAGE_BATCH, buildPagesPrompt, pagesOutputTokens, parsePagesReply, type PageDecision, type Theme } from "./topic-pages.js";
import {
  TAXONOMY_BATCH, TAXONOMY_SYSTEM, THEME_OUTPUT_TOKENS, buildGapPrompt, buildTaxonomyPrompt, parseGroups, parseThemes, themeRoom,
  topicNorm, topicSame, type ThemeProposal,
} from "./topic-taxonomy.js";
import { FILING_SYSTEM, personalOf, readCatalogue, type Catalogue } from "./topics.js";
import { addUsage, emptyUsage, mergeUsage, totalUsd, type Usage } from "./usage.js";

/**
 * Filing pages under topics in a curator run (0090). Every page is filed by
 * its own title and short summary (topic-pages.ts); the database applies
 * every safety rule (curator_page_file, curator_topic_create).
 *
 *   fileRequest   the owner's filing request from the Topics screen: the
 *                 taxonomy pass proposes themes, then every unfiled page is
 *                 filed under a topic or a theme; a theme becomes a topic
 *                 only when at least the owner's min pages chose it. A dry
 *                 run does the same reading and writes only a plan.
 *   fileDuePages  every run: new pages from auto-filed items and unfit
 *                 pages whose retry time has come, against the topics there.
 *   gapPass       at most once a day: unfit pages that share a theme no
 *                 topic covers become a new topic.
 * A page that fits nothing is not marked filed; the database retries it
 * later with a backoff, so it does not cost a call every hour.
 */

export type TopicStore = Pick<
  Store, "topicCatalogue" | "backfillNext" | "backfillFinish" | "topicPages" | "topicCorpus" | "topicCreate" | "topicGapClaim" | "pageFile"
  | "pageRetryLater"
>;
export type Ask = { readonly model: ModelBackend; readonly name: string };

/** Pages the automatic pass files in one run, at most. */
export const DUE_PER_RUN = 50;
/** Unfit pages the gap pass reads, and new topics it may make, at most. */
const GAP_PAGES = 150;
const GAP_TOPICS = 5;
/** Planned assignments a dry run lists (the counts cover every page). */
const PLAN_ROWS = 300;

const num = (v: unknown): number => Number(v ?? 0) || 0;

const NONE: PageDecision = { personal: "none", topics: [], themes: [] };

/** What one filing pass did, or would do (a dry run). */
type Tally = {
  read: number;
  filed: number;
  unfit: number;
  personal: number;
  readonly toTopic: Map<string, number>;
  readonly byTheme: Map<string, string[]>;
  readonly rows: { title: string; topics: string[] }[];
  /** Every page's decision, by page id: a dry run keeps them so the live run follows the same plan. */
  readonly decided: Record<string, PageDecision & { readonly hash: string }>;
};

const tally = (): Tally => ({ read: 0, filed: 0, unfit: 0, personal: 0, toTopic: new Map(), byTheme: new Map(), rows: [], decided: {} });

/** One call: a decision for each page (none for a page left out or an unreadable reply). */
async function decide(pages: readonly TopicPage[], cat: Catalogue, themes: readonly Theme[], ask: Ask) {
  const slugs = new Set(cat.topics.map((t) => t.slug));
  const reply = await ask.model.complete(FILING_SYSTEM, buildPagesPrompt(pages, cat, themes), pagesOutputTokens(pages.length));
  const usage = addUsage(emptyUsage(), ask.name, reply);
  const got = reply.finish === "length" ? new Map<number, PageDecision>() : parsePagesReply(reply.text, pages.length, slugs, new Set(themes.map((t) => t.id)));
  if (got.size === 0) logger.warn({ model: ask.name, pages: pages.length }, "curator: page filing reply not usable; pages tried again later");
  return { decisions: pages.map((_, i) => got.get(i + 1) ?? NONE), usage };
}

/** Apply (or, in a dry run, only count) one page's decision. A theme only collects the page; see settleThemes. */
async function apply(store: TopicStore, page: TopicPage, d: PageDecision, t: Tally, dry: boolean, names: ReadonlyMap<string, string>) {
  t.read += 1;
  t.decided[page.id] = { ...d, hash: page.hash };
  const theme = !page.private && d.topics.length === 0 && d.personal !== "whole" ? d.themes[0] : undefined;
  if (t.rows.length < PLAN_ROWS) {
    const shown = d.personal === "whole" ? ["(personal)"] : theme ? [names.get(theme) ?? theme] : d.topics.map((s) => names.get(s) ?? s);
    t.rows.push({ title: page.title, topics: shown });
  }
  if (theme) {
    t.byTheme.set(theme, [...(t.byTheme.get(theme) ?? []), page.id]);
    return;
  }
  const topics = d.personal === "whole" ? [] : d.topics;
  if (d.personal === "whole") t.personal += 1;
  else if (topics.length === 0) t.unfit += 1;
  else for (const s of topics) t.toTopic.set(s, (t.toTopic.get(s) ?? 0) + 1);
  if (dry) return;
  if (await store.pageFile(page.id, topics, d.personal)) t.filed += 1;
}

/** Themes chosen by enough pages become topics (the database checks again); the other pages are unfit for now. */
async function settleThemes(store: TopicStore, themes: readonly Theme[], t: Tally, min: number, dry: boolean): Promise<number> {
  let made = 0;
  for (const theme of themes) {
    const ids = t.byTheme.get(theme.id) ?? [];
    if (ids.length === 0) continue;
    if (dry) {
      if (ids.length < min) t.unfit += ids.length;
      continue;
    }
    const r = ids.length >= min ? await store.topicCreate(theme.name, theme.description, ids) : null;
    if (r?.status === "created") made += 1;
    t.filed += r?.filed ?? 0;
    const left = ids.length - (r?.filed ?? 0);
    t.unfit += left;
    // Pages the new topic did not take: tried again later (a filed page is left as it is).
    if (left > 0) for (const id of ids) await store.pageFile(id, [], "none");
  }
  return made;
}

/** The taxonomy pass: new themes over every business page, in batches, within the room left. */
async function taxonomy(store: TopicStore, cat: Catalogue, ask: Ask): Promise<{ themes: Theme[]; usage: Usage }> {
  const room = themeRoom(cat);
  let usage = emptyUsage();
  if (room === 0) return { themes: [], usage };
  const corpus = await store.topicCorpus(1_000);
  if (corpus.length < cat.minPages) return { themes: [], usage };
  let found: ThemeProposal[] = [];
  for (let i = 0; i < corpus.length && found.length < room; i += TAXONOMY_BATCH) {
    const reply = await ask.model.complete(TAXONOMY_SYSTEM, buildTaxonomyPrompt(corpus.slice(i, i + TAXONOMY_BATCH), cat, room - found.length), THEME_OUTPUT_TOKENS);
    usage = addUsage(usage, ask.name, reply);
    if (reply.finish !== "length") found = parseThemes(reply.text, room, cat, found);
  }
  return { themes: found.map((t, i) => ({ id: `t${i + 1}`, ...t })), usage };
}

function themesFromPlan(plan: Record<string, unknown> | null): Theme[] | null {
  const raw = plan?.["themes"];
  if (!Array.isArray(raw)) return null;
  return raw.flatMap((t: unknown, i) => {
    const o = t && typeof t === "object" ? (t as Record<string, unknown>) : {};
    return typeof o["name"] === "string" && o["name"] ? [{ id: `t${i + 1}`, name: o["name"], description: typeof o["description"] === "string" ? o["description"] : "" }] : [];
  });
}

/**
 * The decisions a dry run kept (S1), still valid for this run: an explicit
 * personal answer, topics still in the catalogue and themes still proposed.
 */
type Planned = PageDecision & { readonly hash: string };

function plannedDecisions(plan: Record<string, unknown> | null, cat: Catalogue, themes: readonly Theme[]): Map<string, Planned> {
  const raw = plan?.["decisions"];
  const out = new Map<string, Planned>();
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return out;
  const slugs = new Set(cat.topics.map((c) => c.slug));
  const ids = new Set(themes.map((th) => th.id));
  for (const [id, v] of Object.entries(raw as Record<string, unknown>)) {
    const o = v && typeof v === "object" ? (v as Record<string, unknown>) : {};
    const personal = personalOf(o["personal"]);
    const topics = Array.isArray(o["topics"]) ? o["topics"].map(String) : null;
    const th = Array.isArray(o["themes"]) ? o["themes"].map(String) : null;
    if (!personal || !topics || !th || !topics.every((x) => slugs.has(x)) || !th.every((x) => ids.has(x))) continue;
    out.set(id, { personal, topics, themes: th, hash: typeof o["hash"] === "string" ? o["hash"] : "" });
  }
  return out;
}

/**
 * Decisions for one batch: the planned ones where valid and the page is
 * unchanged since (same content hash, R3), the model's for the rest (one
 * call, only when needed).
 */
async function decideBatch(pages: readonly TopicPage[], cat: Catalogue, themes: readonly Theme[], ask: Ask, planned: ReadonlyMap<string, Planned>) {
  const follow = (p: TopicPage): PageDecision | undefined => {
    const d = planned.get(p.id);
    return d && d.hash !== "" && d.hash === p.hash ? { personal: d.personal, topics: d.topics, themes: d.themes } : undefined;
  };
  const fresh = pages.filter((p) => !follow(p));
  const got = fresh.length > 0 ? await decide(fresh, cat, themes, ask) : { decisions: [], usage: emptyUsage() };
  const byId = new Map(fresh.map((p, i) => [p.id, got.decisions[i] ?? NONE]));
  return { decisions: pages.map((p) => follow(p) ?? byId.get(p.id) ?? NONE), usage: got.usage, reused: pages.length - fresh.length };
}

function report(t: Tally, themes: readonly Theme[], cat: Catalogue, usage: Usage, partial: boolean): Record<string, unknown> {
  const names = new Map(cat.topics.map((c) => [c.slug, c.name]));
  return {
    dry_run: true, partial, pages_read: t.read, personal: t.personal, unfit: t.unfit, min_pages: cat.minPages,
    to_topics: [...t.toTopic].map(([slug, pages]) => ({ slug, name: names.get(slug) ?? slug, pages })),
    themes: themes.map((th) => {
      const pages = t.byTheme.get(th.id)?.length ?? 0;
      return { name: th.name, description: th.description, pages, would_create: pages >= cat.minPages };
    }),
    assignments: t.rows,
    decisions: t.decided,
    usd: Math.round(totalUsd(usage) * 1e6) / 1e6,
  };
}

/** One run of the owner's filing request, live or dry. Null when nothing was asked. */
export async function fileRequest(
  store: TopicStore, ask: Ask, over: () => boolean,
): Promise<{ readonly filed: number; readonly made: number; readonly dryRun: boolean; readonly usage: Usage } | null> {
  const req = await store.backfillNext();
  if (!req) return null;
  let usage = emptyUsage();
  const t = tally();
  let themes: Theme[] = [];
  let made = 0;
  let followed = 0;
  let redecided = 0;
  let left = req.limit;
  try {
    const cat = readCatalogue(await store.topicCatalogue());
    const reused = req.dryRun ? null : themesFromPlan(req.plan);
    if (reused) themes = reused;
    else {
      const tx = await taxonomy(store, cat, ask);
      themes = tx.themes;
      usage = mergeUsage(usage, tx.usage);
    }
    const names = new Map<string, string>([...cat.topics.map((c) => [c.slug, c.name] as const), ...themes.map((th) => [th.id, `${th.name} (new)`] as const)]);
    const planned = req.dryRun ? new Map<string, Planned>() : plannedDecisions(req.plan, cat, themes);
    let after: string | null = null;
    while (left > 0 && !over()) {
      const pages = await store.topicPages(Math.min(PAGE_BATCH, left), "all", after);
      if (pages.length === 0) {
        left = 0;
        break;
      }
      const got = await decideBatch(pages, cat, themes, ask, planned);
      followed += got.reused;
      redecided += pages.length - got.reused;
      usage = mergeUsage(usage, got.usage);
      for (const [i, page] of pages.entries()) await apply(store, page, got.decisions[i] ?? NONE, t, req.dryRun, names);
      after = pages[pages.length - 1]!.id;
      left -= pages.length;
    }
    made = await settleThemes(store, themes, t, cat.minPages, req.dryRun);
    const done = req.dryRun || left <= 0;
    const fromDry = req.plan?.["from_dry_run"];
    const plan = req.dryRun ? report(t, themes, cat, usage, left > 0) : {
      themes: themes.map(({ name, description }) => ({ name, description })),
      // After a dry run: how many pages followed its plan, and how many were decided again (new or changed since).
      ...(typeof fromDry === "string" ? {
        from_dry_run: fromDry, decisions: req.plan?.["decisions"] ?? {},
        reused: followed + num(req.plan?.["reused"]), redecided: redecided + num(req.plan?.["redecided"]),
      } : {}),
    };
    await store.backfillFinish(req.id, t.filed, t.read, done, undefined, plan);
    logger.info({ filed: t.filed, read: t.read, made, dry_run: req.dryRun, done }, "curator: filing request run");
  } catch (err) {
    logger.warn({ error: err instanceof Error ? err.message : "error" }, "curator: filing request stopped");
    await store.backfillFinish(req.id, t.filed, t.read, true, "filing stopped; ask again to go on").catch(() => undefined);
  }
  return { filed: t.filed, made, dryRun: req.dryRun, usage };
}

/** The automatic pass: pages whose retry time has come, against the topics there. No call when none is due. */
export async function fileDuePages(
  store: TopicStore, ask: Ask, over: () => boolean, max = DUE_PER_RUN,
): Promise<{ readonly filed: number; readonly unfit: number; readonly usage: Usage }> {
  let usage = emptyUsage();
  const t = tally();
  let cat: Catalogue | null = null;
  let after: string | null = null;
  while (t.read < max && !over()) {
    const pages = await store.topicPages(Math.min(PAGE_BATCH, max - t.read), "due", after);
    if (pages.length === 0) break;
    cat ??= readCatalogue(await store.topicCatalogue());
    let got: Awaited<ReturnType<typeof decide>>;
    try {
      got = await decide(pages, cat, [], ask);
    } catch (err) {
      // A failed call (an error, a refusal, a timeout): these pages wait for
      // their retry, so the same batch is not read again every run (S2).
      await store.pageRetryLater(pages.map((p) => p.id));
      throw err;
    }
    usage = mergeUsage(usage, got.usage);
    for (const [i, page] of pages.entries()) await apply(store, page, got.decisions[i] ?? NONE, t, false, new Map());
    after = pages[pages.length - 1]!.id;
  }
  return { filed: t.filed, unfit: t.unfit, usage };
}

/** The gap pass, when one is due: groups of unfit pages that share a theme become topics. */
export async function gapPass(store: TopicStore, ask: Ask): Promise<{ readonly made: number; readonly filed: number; readonly usage: Usage } | null> {
  const claim = await store.topicGapClaim(GAP_PAGES);
  if (!claim) return null;
  const cat = readCatalogue(await store.topicCatalogue());
  const room = Math.min(GAP_TOPICS, Math.max(0, cat.cap - cat.curatorMade));
  if (room === 0) return { made: 0, filed: 0, usage: emptyUsage() };
  const reply = await ask.model.complete(TAXONOMY_SYSTEM, buildGapPrompt(claim.pages, cat, claim.min, room), THEME_OUTPUT_TOKENS);
  const usage = addUsage(emptyUsage(), ask.name, reply);
  // Only the same name files under an existing topic; a group merely LIKE
  // one (it may be shared) is never sent (R1; the database refuses it too).
  const like = (name: string) => cat.topics.some((t) => !t.personal && topicNorm(t.name) !== topicNorm(name) && topicSame(t.name, name));
  const groups = (reply.finish === "length" ? [] : parseGroups(reply.text, claim.pages.length, claim.min, room)).filter((g) => !like(g.name));
  let made = 0;
  let filed = 0;
  for (const g of groups) {
    const r = await store.topicCreate(g.name, g.description, g.pages.map((n) => claim.pages[n - 1]!.id));
    if (r.status === "created") made += 1;
    filed += r.filed;
  }
  logger.info({ groups: groups.length, made, filed }, "curator: gap pass");
  return { made, filed, usage };
}

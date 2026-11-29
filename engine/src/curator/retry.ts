import { logger } from "../log/logger.js";
import { accountPeople } from "./accounts.js";
import { sendersOf } from "./bulk.js";
import type { CurateDeps } from "./curate.js";
import { dealNote, keepsContent, missingDeal, seenPages, type DealContext } from "./deals.js";
import { nearDecisions, nearNote, type NearDecision } from "./decisions.js";
import { itemKeys } from "./keys.js";
import type { ModelReply } from "./model.js";
import { checkReply, type CheckResult } from "./output.js";
import type { IndexRow } from "./page-index.js";
import type { ClaimedItem, PageRow } from "./store.js";
import type { Usage } from "./usage.js";

/**
 * The writer's one retry (writer.ts), for two judgements code does not make:
 *   deal      the reply records new paid work for an organisation with a
 *             page and makes or updates no deal (deals.ts missingDeal)
 *   decision  a new decision is near an existing one (same subject words,
 *             same project or organisation, within the drawer's window:
 *             decisions.ts nearDecisions); that page is added to the
 *             shortlist and the writer decides whether it is the same
 * Both notes go in one retry. The second reply stands only when it passes
 * the check, makes the deal that was missing (if one was), and keeps every
 * page the first reply touched (a new decision filed on the near page it
 * was shown counts as kept). Otherwise the first reply stands.
 */

export type RetryInput = {
  readonly checked: CheckResult;
  readonly shown: readonly PageRow[];
  readonly rows: readonly IndexRow[];
  readonly lookup: (key: string) => Promise<PageRow | null>;
  /** The writer's user message for these pages. */
  readonly promptFor: (pages: readonly PageRow[]) => string;
  readonly ctx: (shown: readonly PageRow[]) => Parameters<typeof checkReply>[1];
  readonly complete: (user: string) => Promise<{ readonly reply: ModelReply; readonly usage: Usage }>;
  /** Pages a reply updates that it saw only in the index, read by key. */
  readonly readNamed: (text: string, shown: readonly PageRow[]) => Promise<PageRow[]>;
};

export type Retried = { readonly checked: CheckResult; readonly shown: readonly PageRow[]; readonly usage: Usage; readonly why: string };

const RESEND = "Send the whole reply again: keep every change you made, and change only what the CHECK lines below ask.";

function dealContext(item: ClaimedItem, deps: CurateDeps, shown: readonly PageRow[], rows: readonly IndexRow[]): DealContext {
  const people = accountPeople(deps.people ?? [], item.owner_email);
  const ownerNames = people.flatMap((p) => [p.name ?? "", p.pageName ?? ""]).filter((n) => n.trim() !== "");
  const mine = new Set(people.map((p) => (p.email ?? "").toLowerCase()).filter((e) => e !== ""));
  const fromOwner = sendersOf(item).some((e) => mine.has(e));
  return { schema: deps.schema, pages: seenPages(shown, rows, deps.schema), itemKeys: itemKeys(item), ownerNames, fromOwner };
}

/** The retry's result, or null when the first reply needed none. */
export async function askOnceMore(item: ClaimedItem, deps: CurateDeps, r: RetryInput): Promise<Retried | null> {
  if (!r.checked.ok) return null;
  const first = r.checked.plan;
  const missing = missingDeal(first, dealContext(item, deps, r.shown, r.rows));
  const read = async (key: string) => r.shown.find((p) => p.key === key) ?? (await r.lookup(key));
  const near: NearDecision[] = (await nearDecisions(first, item, deps.schema, [...r.shown, ...r.rows], read))
    .filter((d) => !first.updates.some((u) => u.key === d.page.key));
  if (!missing && near.length === 0) return null;
  const why = [missing ? "a deal" : "", near.length > 0 ? "a similar decision" : ""].filter((w) => w !== "").join(" and ");
  logger.info({ item: item.id, deal: missing !== null, near: near.length }, "curator: asking the writer once more");
  const pages = [...r.shown, ...near.map((d) => d.page).filter((p, i, all) => !r.shown.some((s) => s.key === p.key) && all.findIndex((x) => x.key === p.key) === i)];
  const notes = [RESEND, ...(missing ? [dealNote(missing)] : []), ...(near.length > 0 ? [nearNote(near)] : [])].join("\n");
  const done = await r.complete(`${r.promptFor(pages)}\n\n${notes}`);
  const keep = { checked: r.checked, shown: r.shown, usage: done.usage, why };
  if (done.reply.finish === "length") return keep;
  const extra = await r.readNamed(done.reply.text, pages);
  const shown = extra.length > 0 ? [...pages, ...extra] : pages;
  const second = checkReply(done.reply.text, r.ctx(shown));
  if (!second.ok) return keep;
  const accepted = new Map(near.map((d) => [d.newKey, d.page.key]));
  const dealOk = !missing || missingDeal(second.plan, dealContext(item, deps, shown, r.rows)) === null;
  return dealOk && keepsContent(first, second.plan, accepted) ? { checked: second, shown, usage: done.usage, why } : keep;
}

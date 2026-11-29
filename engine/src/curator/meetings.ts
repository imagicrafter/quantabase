import type { EntitySchema } from "../entities/templates.js";
import { itemKeys, sourceKeys, sourceKeyRules } from "./keys.js";
import type { Plan } from "./output.js";
import { itemDate } from "./prompt.js";
import type { ClaimedItem, PageRow } from "./store.js";

/**
 * One meeting, one page. A recap email from a meeting tool ("Your meeting
 * recap - Weekly sync", from Fireflies, Zoom, Teams, Google Meet or Otter)
 * is about a meeting that usually has a page already, keyed by the tool's
 * meeting id (meeting:<id>). The model cannot know that id from the mail, so
 * it makes a page keyed by a title slug: a second page for the same meeting.
 *
 * Only for recaps from a known tool's sender (isMeetingRecap): a new page in
 * a meeting drawer (key kind source_id) whose key is not the item's own
 * meeting key is filed on an existing page of that drawer with the same
 * title, a date within one day (the exact date first, then the closest) and
 * an organisation, project or attendee in common. A tie, or no overlap, is
 * no merge: when unsure the page is made as it would be. resolve.ts then
 * turns a merge into an update of that page (or nothing, when it adds nothing).
 */

/**
 * Domains of meeting tools: their mail is a recap only with a recap subject
 * (their newsletters are not). Google and Microsoft are not listed: they send
 * far more than recaps, so only their recap-only addresses count.
 */
const TOOL_DOMAINS = /@(?:[a-z0-9-]+\.)*(?:fireflies\.ai|zoom\.us|zoom\.com|otter\.ai|fathom\.video|read\.ai|tldv\.io|granola\.so|granola\.ai|grain\.com|avoma\.com|fellow\.app|fellow\.co|supernormal\.com|webex\.com|teams\.microsoft\.com)$/i;
/** Addresses that send only meeting recaps and notes: a recap whatever the subject. */
const RECAP_ADDRESSES = new Set([
  "fred@fireflies.ai", "no-reply@zoom.us", "noreply@zoom.us", "no-reply@otter.ai", "noreply@otter.ai", "no-reply@fathom.video",
  "notetaker@read.ai", "notetaker@e.read.ai", "notes@granola.so", "notes@granola.ai", "no-reply@grain.com", "noreply@avoma.com",
  "no-reply@fellow.app", "notifications@supernormal.com", "messenger@webex.com", "gemini-notes@google.com",
  "meetings-noreply@google.com", "meet-recordings-noreply@google.com", "no-reply@teams.mail.microsoft", "noreply@email.teams.microsoft.com",
]);

/** Subjects of meeting recaps; group 1 is the meeting title. */
const RECAP_SUBJECTS: readonly RegExp[] = [
  /^(?:your\s+)?meeting\s+(?:recap|summary|notes)\s*(?:for|of|from)?\s*[-:–—|]\s*(.+)$/i,
  /^(?:your\s+)?meeting\s+(?:recap|summary|notes)\s+(?:for|of|from)\s+(.+)$/i,
  /^recap(?:\s+of)?\s*[-:–—]?\s+(.+)$/i,
  /^notes\s*:\s*(.+)$/i,
  /^meeting\s+assets\s+for\s+(.+?)\s+are\s+ready!?$/i,
];

const MONTH_DATE = /\s+(?:on\s+)?(?:jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?\s+\d{1,2}(?:,?\s+\d{4})?\s*$/i;
const ISO_DATE = /\s+(?:on\s+)?\d{4}-\d{2}-\d{2}\s*$/;

const stripPrefixes = (s: string): string => s.replace(/^\s*(?:(?:re|fwd?|aw|wg)\s*:\s*)+/i, "").trim();

function senders(item: Pick<ClaimedItem, "metadata" | "body">): string[] {
  const provider = item.metadata["provider"];
  const from = provider && typeof provider === "object" ? (provider as Record<string, unknown>)["from"] : undefined;
  const listed = Array.isArray(from) ? from.map(String) : typeof from === "string" ? [from] : [];
  const header = /^from\s*:.*?([a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,})/im.exec(item.body.slice(0, 2000))?.[1];
  return [...listed, ...(header ? [header] : [])].map((e) => e.trim().toLowerCase());
}

/** The meeting title a recap subject names, or null when the subject is not a recap. */
export function recapTitle(subject: string | null): string | null {
  const s = stripPrefixes(subject ?? "");
  for (const re of RECAP_SUBJECTS) {
    const m = re.exec(s);
    const title = (m?.[1] ?? "").replace(/^["'“‘]+|["'”’]+$/g, "").trim();
    if (title) return title.replace(MONTH_DATE, "").replace(ISO_DATE, "").replace(/^["'“‘]+|["'”’]+$/g, "").trim() || null;
  }
  return null;
}

/**
 * A meeting tool's recap: mail from an address that sends only recaps
 * (fred@fireflies.ai, gemini-notes@google.com ...), or mail from a meeting
 * tool's domain with a recap subject ("Your meeting recap - <title>"). A
 * "Recap:" subject from anyone else, or a tool's own newsletter
 * (news@fireflies.ai), is not one: it goes through the bulk check.
 */
export function isMeetingRecap(item: Pick<ClaimedItem, "title" | "metadata" | "body">): boolean {
  const from = senders(item);
  if (from.some((e) => RECAP_ADDRESSES.has(e))) return true;
  return recapTitle(item.title) !== null && from.some((e) => TOOL_DOMAINS.test(e));
}

const normTitle = (s: string): string =>
  s.toLowerCase().replace(/\(part \d+ of \d+\)/g, " ").replace(/[^\p{L}\p{N}]+/gu, " ").trim();

const DAY_MS = 86_400_000;

function daysApart(a: string, b: string): number {
  const x = Date.parse(`${a.slice(0, 10)}T00:00:00Z`);
  const y = Date.parse(`${b.slice(0, 10)}T00:00:00Z`);
  return Number.isNaN(x) || Number.isNaN(y) ? Number.POSITIVE_INFINITY : Math.abs(x - y) / DAY_MS;
}

export type TitledRow = { readonly key: string; readonly drawer: string; readonly title: string };

/** The dates a meeting page is for: its date field, else the ISO dates its text names. */
function pageDates(p: PageRow): string[] {
  if (typeof p.fields["date"] === "string" && p.fields["date"] !== "") return [p.fields["date"]];
  return p.body.match(/\b\d{4}-\d{2}-\d{2}\b/g) ?? [];
}

const EMAIL_OR_DOMAIN = /[a-z0-9._%+-]+@([a-z0-9.-]+\.[a-z]{2,})/gi;

/** The organisations, projects and attendees a meeting page names: links, key fields and addresses in its text. */
function pageAnchors(p: PageRow): Set<string> {
  const fromFields = Object.values(p.fields).filter((v): v is string => typeof v === "string" && /^[^\s]+$/.test(v) && /[.:@]/.test(v));
  const addresses = [...p.body.matchAll(EMAIL_OR_DOMAIN)].flatMap((m) => [m[0].toLowerCase(), (m[1] ?? "").toLowerCase()]);
  return new Set([...p.related, ...fromFields, ...addresses].map((k) => k.trim().toLowerCase()).filter((k) => k !== ""));
}

/** What the new page and the item name: its links and key fields, and the item's addresses (the tool's own left out). */
function newAnchors(n: Plan["newPages"][number], item: ClaimedItem): Set<string> {
  const tool = (k: string) => TOOL_DOMAINS.test(k.includes("@") ? k : `x@${k}`) || RECAP_ADDRESSES.has(k);
  const fromFields = Object.values(n.fields).filter((v): v is string => typeof v === "string" && /[.:@]/.test(v));
  return new Set([...n.related, ...fromFields, ...itemKeys(item)].map((k) => k.trim().toLowerCase()).filter((k) => k !== "" && !tool(k)));
}

const validDay = (v: unknown): v is string => typeof v === "string" && /^\d{4}-\d{2}-\d{2}$/.test(v);

type Candidate = { readonly key: string; readonly days: number };

/**
 * The one page this recap is about, or null (a tie, or doubt). Same title
 * and a date within a day; then
 *   anchored  pages that share an organisation, project or attendee with
 *             the item: the closest date wins, a tie is no merge
 *   exact     else, when exactly one same-title page is on the exact date and
 *             it names no organisation the item contradicts (both sides
 *             name some, none shared), that page
 */
async function sameMeeting(
  n: Plan["newPages"][number], item: ClaimedItem, rows: readonly TitledRow[], read: (key: string) => Promise<PageRow | null>,
): Promise<string | null> {
  const wanted = new Set([recapTitle(item.title) ?? "", n.title].map(normTitle).filter((t) => t !== ""));
  const date = validDay(n.fields["date"]) ? n.fields["date"] : itemDate(item);
  const mine = newAnchors(n, item);
  const anchored: Candidate[] = [];
  const exact: Candidate[] = [];
  const keys = [...new Set(rows.filter((x) => x.drawer === n.drawer && x.key !== n.key && wanted.has(normTitle(x.title))).map((x) => x.key))];
  for (const key of keys) {
    const page = await read(key).catch(() => null);
    if (!page || anchored.some((c) => c.key === page.key) || exact.some((c) => c.key === page.key)) continue;
    const days = Math.min(...pageDates(page).map((d) => daysApart(d, date)));
    if (days > 1) continue;
    const theirs = pageAnchors(page);
    const overlap = [...mine].some((k) => theirs.has(k));
    if (overlap) anchored.push({ key: page.key, days });
    else if (days === 0 && (mine.size === 0 || theirs.size === 0)) exact.push({ key: page.key, days });
  }
  if (anchored.length > 0) {
    const best = Math.min(...anchored.map((c) => c.days));
    const top = anchored.filter((c) => c.days === best);
    return top.length === 1 ? top[0]!.key : null;
  }
  return exact.length === 1 ? exact[0]!.key : null;
}

/**
 * The plan with each new meeting page of a meeting tool's recap mail
 * re-keyed onto the existing page of that meeting, one repaired line each.
 * Only for recaps (isMeetingRecap); the page must have the same title, a
 * date within a day (the exact date wins, then the closest) and share an
 * organisation, project or attendee with the item. A tie or no overlap is
 * no merge: the page is made as it would be. `rows` are the pages the item
 * can see (shown and index); `read` reads one page by key.
 */
export async function fileOnSameMeeting(
  plan: Plan,
  item: ClaimedItem,
  schema: EntitySchema,
  rows: readonly TitledRow[],
  read: (key: string) => Promise<PageRow | null>,
): Promise<Plan> {
  if (!isMeetingRecap(item)) return plan;
  const drawers = new Set(schema.drawers.filter((d) => d.key_rule.kind === "source_id").map((d) => d.id));
  const own = new Set(sourceKeys(item, sourceKeyRules(schema.drawers)));
  const repaired: string[] = [];
  const newPages = [];
  for (const n of plan.newPages) {
    const hit = drawers.has(n.drawer) && !own.has(n.key) ? await sameMeeting(n, item, rows, read) : null;
    if (hit) repaired.push(`new page "${n.key}": the same meeting as "${hit}", filed there`);
    newPages.push(hit ? { ...n, key: hit } : n);
  }
  return repaired.length === 0 ? plan : { ...plan, newPages, repaired: [...(plan.repaired ?? []), ...repaired] };
}

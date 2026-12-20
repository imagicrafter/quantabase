import { keyPrefix, type EntitySchema } from "../entities/templates.js";
import { neutralise } from "./guard.js";
import { sourceKeyRules, sourceKeys } from "./keys.js";
import type { Plan, PlannedNewPage } from "./output.js";
import { isWholePersonal } from "./personal.js";
import type { ClaimedItem, PageRow } from "./store.js";

/**
 * A Fireflies meeting gets one page in a fixed shape, built from the item
 * itself, not written by the model: Summary, Overview, Notes, Topics, Action
 * Items, Keywords, Attendees, Transcript, Source. The model's reply still
 * gives the page its description, fields (organisation, project) and links.
 * The page is keyed by the Fireflies meeting id (meeting:<id>), whatever key
 * the model chose, so a recap mail and a later delivery find it again.
 *
 * The item body is the one fireflies/body.ts builds: a Participants line, an
 * optional Duration line, labelled summary blocks ("Summary:", "Overview:",
 * "Meeting notes:", "Notes:", "Action items:", "Keywords:") and "Transcript:"
 * with one "Speaker [mm:ss]: text" line each. Items stored before the
 * timestamps and detailed notes were kept read the same way, without them.
 */

/** Page bodies are refused over 200,000 characters (migration 0051): the transcript gives way first. */
export const PAGE_BUDGET = 190_000;
const VIEW_URL = "https://app.fireflies.ai/view/";
const LABELS: Readonly<Record<string, keyof Blocks>> = {
  "summary": "summary", "overview": "overview", "meeting notes": "meetingNotes",
  "notes": "topics", "action items": "actions", "keywords": "keywords",
};
const LABEL_LINE = /^(Summary|Overview|Meeting notes|Notes|Action items|Keywords):\s*$/i;
const PART_HEADER = /^\(Part \d+ of \d+ of this meeting; Fireflies meeting [^)]*\.\)\n/;
const PART_TITLE = /\s*\(part \d+ of \d+\)\s*$/i;
/** A Google Meet code ("abc-defg-hij"): what Fireflies names a meeting with no calendar title. */
const MEET_CODE = /^[a-z]{3}-[a-z]{4}-[a-z]{3}$/i;
const SPEAKER_LINE = /^([^[\]:]{1,120}?)( \[\d{1,2}:\d{2}(?::\d{2})?\])?: (.*)$/;

type Blocks = {
  readonly summary: string; readonly overview: string; readonly meetingNotes: string;
  readonly topics: string; readonly actions: string; readonly keywords: string;
};
export type ParsedMeeting = Blocks & {
  readonly participants: readonly string[];
  readonly minutes: number | null;
  readonly transcript: readonly string[];
  /** A "Transcript:" label was found: the body is in the webhook's shape. */
  readonly hasTranscript: boolean;
};

/** The item body read back into its parts. */
export function parseMeetingBody(raw: string): ParsedMeeting {
  const body = raw.replace(PART_HEADER, "");
  const lines = body.split("\n");
  const blocks: Record<keyof Blocks, string[]> = { summary: [], overview: [], meetingNotes: [], topics: [], actions: [], keywords: [] };
  let participants: string[] = [];
  let minutes: number | null = null;
  let current: keyof Blocks | null = null;
  let transcript: string[] | null = null;
  // A label counts only at the start of a block (after a blank line, or the
  // header lines), so a line inside the summary that reads "Notes:" or
  // "Transcript: send it to Pat" stays text.
  let atBlockStart = true;
  for (const line of lines) {
    if (transcript) { transcript.push(line); continue; }
    const blank = line.trim() === "";
    if (atBlockStart && current === null) {
      const p = /^Participants:\s*(.*)$/.exec(line);
      if (p) {
        participants = (p[1] ?? "").split(",").map((x) => x.trim()).filter((x) => x !== "" && x !== "(none listed)");
        continue;
      }
      const d = /^Duration:\s*(\d+(?:\.\d+)?)\s*min\s*$/.exec(line);
      if (d) { minutes = Math.round(Number(d[1])); continue; }
    }
    if (atBlockStart && !blank) {
      // "Transcript: none yet (...)" opens an empty transcript.
      if (/^Transcript:/.test(line)) { transcript = []; current = null; continue; }
      const label = LABEL_LINE.exec(line);
      if (label) { current = LABELS[(label[1] ?? "").toLowerCase()] ?? null; atBlockStart = false; continue; }
    }
    atBlockStart = blank;
    if (current) blocks[current].push(line);
  }
  const text = (k: keyof Blocks) => blocks[k].join("\n").trim();
  return {
    summary: text("summary"), overview: text("overview"), meetingNotes: text("meetingNotes"),
    topics: text("topics"), actions: text("actions"), keywords: text("keywords"),
    participants, minutes,
    transcript: (transcript ?? []).filter((l) => l.trim() !== ""),
    hasTranscript: transcript !== null,
  };
}

/** Headings in Fireflies' notes ("## **Budget**") pushed under the page's own "## Notes". */
export function demoteHeadings(text: string, levels = 2): string {
  return text.replace(/^(#{1,4}) /gm, (_m, hashes: string) => `${"#".repeat(Math.min(6, hashes.length + levels))} `);
}

/**
 * Text from the meeting as page text: hidden characters, role tags and
 * delimiter look-alikes defanged (the page is shown to later prompts as page
 * text, not as quoted source), and any heading pushed below the page's own.
 * The raw words stay on the source item.
 */
export function pageText(text: string, levels = 2): string {
  return demoteHeadings(neutralise(text), levels);
}

/** "Pat [01:02]: Hello." as "**Pat** [01:02]: Hello."; any other line as it is. */
export function transcriptLine(line: string): string {
  const clean = pageText(line);
  const m = SPEAKER_LINE.exec(clean);
  return m ? `**${(m[1] ?? "").trim()}**${m[2] ?? ""}: ${m[3] ?? ""}` : clean;
}

/** A summary section longer than this is cut: only the transcript is ever long. */
const SECTION_MAX = 20_000;
const capped = (text: string) => (text.length <= SECTION_MAX ? text : `${text.slice(0, SECTION_MAX)}\n\n(Cut here; the rest is on Fireflies.)`);

/** The transcript lines that fit in `budget` characters, and whether any were left out. */
function fitTranscript(lines: readonly string[], budget: number): { readonly text: string; readonly cut: boolean } {
  const kept: string[] = [];
  let used = 0;
  for (const line of lines) {
    const shown = transcriptLine(line);
    if (used + shown.length + 1 > budget) return { text: kept.join("\n"), cut: true };
    kept.push(shown);
    used += shown.length + 1;
  }
  return { text: kept.join("\n"), cut: false };
}

export type Section = { readonly heading: string; readonly text: string };

/** The page's sections, in order, empty ones left out. */
export function meetingSections(m: ParsedMeeting, meetingId: string, part?: { readonly k: number; readonly n: number }): readonly Section[] {
  const link = `Fireflies: ${VIEW_URL}${meetingId}`;
  const head: Section[] = [
    { heading: "Summary", text: m.summary },
    { heading: "Overview", text: m.overview },
    { heading: "Notes", text: m.meetingNotes },
    { heading: "Topics", text: m.topics },
    { heading: "Action Items", text: m.actions },
    { heading: "Keywords", text: m.keywords },
    { heading: "Attendees", text: m.participants.map((p) => `- ${p}`).join("\n") },
  ].map((s) => ({ heading: s.heading, text: capped(pageText(s.text)) })).filter((s) => s.text.trim() !== "");
  const source: Section = {
    heading: "Source",
    text: [link, ...(m.minutes ? [`Duration: ${m.minutes} min`] : [])].join("\n"),
  };
  const used = [...head, source].reduce((n, s) => n + s.heading.length + s.text.length + 8, 0);
  const fit = fitTranscript(m.transcript, Math.max(0, PAGE_BUDGET - used));
  const notes = [
    ...(part && part.n > 1 ? [`(This is part ${part.k} of ${part.n} of the transcript; the rest is on Fireflies.)`] : []),
    ...(fit.cut ? ["(The transcript is cut here to fit the page; the full transcript is on Fireflies.)"] : []),
  ];
  const transcript = m.transcript.length === 0
    ? "(No transcript from Fireflies yet.)"
    : [fit.text, ...notes].filter((t) => t !== "").join("\n\n");
  return [...head, { heading: "Transcript", text: transcript }, source];
}

/** The meetings drawer a Fireflies item keys into, and the item's key there; null for any other item. */
export function firefliesMeeting(item: Pick<ClaimedItem, "source" | "source_id" | "metadata">, schema: EntitySchema): { readonly drawer: string; readonly key: string; readonly id: string } | null {
  if (item.source !== "fireflies") return null;
  const drawer = schema.drawers.find((d) => d.key_rule.kind === "source_id" && (d.key_rule.sources ?? []).includes("fireflies"));
  const prefix = drawer ? keyPrefix(drawer) : null;
  if (!drawer || !prefix) return null;
  const key = sourceKeys(item, sourceKeyRules([drawer]))[0];
  const metaId = item.metadata["meeting_id"];
  const id = typeof metaId === "string" && metaId.trim() !== "" ? metaId.trim() : item.source_id.replace(/#part\d+$/, "");
  return key ? { drawer: drawer.id, key, id } : null;
}

/** No real name: a Meet code, or the stand-in fireflies/body.ts uses for a meeting with no title. */
const unnamed = (title: string) => title === "" || MEET_CODE.test(title) || title.toLowerCase() === "fireflies meeting";

/** The page title: Fireflies' title, unless it is only a Meet code or the stand-in. */
export function meetingTitle(item: Pick<ClaimedItem, "title" | "source_created_at">, modelTitle: string | undefined): string {
  const own = (item.title ?? "").replace(PART_TITLE, "").trim();
  if (!unnamed(own)) return own;
  const theirs = (modelTitle ?? "").trim();
  if (!unnamed(theirs)) return theirs;
  const day = (item.source_created_at ?? "").slice(0, 10);
  return day ? `Meeting on ${day}` : "Meeting";
}

const partOf = (item: Pick<ClaimedItem, "metadata">) => {
  const k = Number(item.metadata["part"]);
  const n = Number(item.metadata["parts"]);
  return Number.isInteger(k) && Number.isInteger(n) && n > 1 ? { k, n } : undefined;
};

/** Links to `from` in the plan's pages point at `to` instead. */
function relinked(plan: Plan, from: readonly string[], to: string): Plan {
  const gone = new Set(from.map((k) => k.toLowerCase()).filter((k) => k !== to));
  if (gone.size === 0) return plan;
  const fix = (related: readonly string[]) => [...new Set(related.map((k) => (gone.has(k.toLowerCase()) ? to : k)))];
  return {
    ...plan,
    updates: plan.updates.map((u) => ({ ...u, related: fix(u.related) })),
    newPages: plan.newPages.map((n) => ({ ...n, related: fix(n.related) })),
  };
}

/** The first sentence of the summary, short enough for a description. */
export function meetingDescription(m: ParsedMeeting): string | undefined {
  const text = (m.summary || m.overview).replace(/\s+/g, " ").trim();
  if (text === "") return undefined;
  const first = /^(.+?[.!?])(\s|$)/.exec(text)?.[1] ?? text;
  return first.length <= 140 ? first : `${first.slice(0, 139).trimEnd()}…`;
}

/** The keys in the plan of pages a meeting links to (its drawer's links_to: organisations, projects), by drawer. */
function linkedKeys(plan: Plan, schema: EntitySchema, drawerId: string): ReadonlyMap<string, readonly string[]> {
  const targets = schema.drawers.filter((d) => (schema.drawers.find((m) => m.id === drawerId)?.curator?.links_to ?? []).includes(d.id));
  const keys = [...plan.updates.map((u) => u.key), ...plan.newPages.map((n) => n.key)].map((k) => k.toLowerCase());
  const byDrawer = new Map<string, readonly string[]>();
  for (const d of targets) {
    const prefix = keyPrefix(d);
    const mine = keys.filter((k) => (d.key_rule.kind === "domain" ? /^[a-z0-9.-]+\.[a-z]{2,}$/.test(k) : prefix !== null && k.startsWith(`${prefix}:`)));
    if (mine.length > 0) byDrawer.set(d.id, [...new Set(mine)]);
  }
  return byDrawer;
}

/** A meeting page for a webhook meeting the model made no page for: fields and links from the rest of its plan. */
function ownMeetingPage(plan: Plan, item: ClaimedItem, schema: EntitySchema, drawer: string): PlannedNewPage {
  const links = linkedKeys(plan, schema, drawer);
  const one = (id: string) => (links.get(id)?.length === 1 ? links.get(id)?.[0] : undefined);
  const org = one("organisations");
  const project = one("projects");
  const description = meetingDescription(parseMeetingBody(item.body));
  return {
    drawer, key: "", title: "", fields: { ...(org ? { organisation: org } : {}), ...(project ? { project } : {}) },
    related: [...links.values()].flat().slice(0, 8), sections: [],
    ...(description ? { description } : {}),
  };
}

/**
 * The plan with the Fireflies meeting page keyed by the meeting id and, for a
 * webhook item, built in the fixed shape. Every webhook meeting with a
 * transcript gets its page, as the old kb-engine did, even when the model only
 * changed other pages; its fields and links then come from those pages. Any
 * other meeting pages the model proposed for this item are left out (a second
 * page for one meeting), and links to them point at the meeting key. The
 * model's review reasons are kept. A wholly personal item makes no page; a
 * partly personal item, or a body not in the webhook's shape, gets a page only
 * when the model proposed one, and keeps the model's sections (the writer left
 * the personal parts out of those). Runs before the shared-twin check, so that
 * check sees the final key and title.
 */
export async function withMeetingPage(
  plan: Plan, item: ClaimedItem, schema: EntitySchema, lookup: (key: string) => Promise<PageRow | null>,
): Promise<Plan> {
  const meeting = firefliesMeeting(item, schema);
  if (!meeting || isWholePersonal(item)) return plan;
  const parsed = parseMeetingBody(item.body);
  const whole = item.metadata["via"] === "webhook" && parsed.hasTranscript && (item.personal ?? "none") === "none";
  const proposed = plan.newPages.find((n) => n.drawer === meeting.drawer);
  if (!proposed && !whole) return plan;
  const mine = plan.newPages.filter((n) => n.drawer === meeting.drawer).map((n) => n.key);
  const others = plan.newPages.filter((n) => n.drawer !== meeting.drawer);
  const part = partOf(item);
  const later = part !== undefined && part.k > 1;
  if (later || plan.updates.some((u) => u.key.toLowerCase() === meeting.key) || (await lookup(meeting.key))) {
    return relinked({ ...plan, newPages: others }, mine, meeting.key);
  }
  const theirs = proposed ?? ownMeetingPage(plan, item, schema, meeting.drawer);
  const day = (item.source_created_at ?? "").slice(0, 10);
  const page: PlannedNewPage = {
    ...theirs,
    key: meeting.key,
    title: meetingTitle(item, proposed?.title),
    fields: { ...(/^\d{4}-\d{2}-\d{2}$/.test(day) ? { date: day } : {}), ...theirs.fields },
    ...(whole ? { sections: [...meetingSections(parsed, meeting.id, part)], fixed: true } : {}),
  };
  return relinked({ ...plan, newPages: [page, ...others] }, mine, meeting.key);
}

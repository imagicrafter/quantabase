import { cardOf, modifiedDay, type DriveCard } from "../sources/drive-card.js";

/**
 * Which pages a Drive file card belongs to. Pure functions, no model, no
 * database. A match must be unambiguous: on each shelf the strongest level
 * that matched must name exactly ONE page (a tie is "left out").
 *
 *   a  a folder above the file is named like the page (title or other name)
 *   b  the page's title or other name is in the file's name, as whole words
 *   c  an editor or the owner holds a person page whose `organisation`
 *      points at an organisation page: that organisation
 *
 * Meeting recap rule: a file whose name has a meeting page's title as whole
 * words, modified on that meeting's day or the day after, belongs to it.
 */

/** The shelves a file is linked on, in the order they are tried. */
export const FILE_SHELVES = ["organisations", "projects", "deals"] as const;
export const MEETINGS = "meetings";

/** What curator_drive_pages (0105) says about a page: enough to match, never its text. */
export type DrivePage = {
  readonly id: string;
  readonly key: string;
  readonly drawer: string;
  readonly title: string;
  readonly aliases: readonly string[];
  readonly organisation: string | null;
  readonly topics: readonly string[];
  readonly day: string | null;
  /** The item may write to the page (it is not shared more widely than the file). */
  readonly reachable: boolean;
};

export type Level = "folder" | "name" | "person";
export type Match = { readonly shelf: string; readonly level: Level; readonly page: DrivePage };
export type Matched = {
  readonly matches: readonly Match[];
  /** One plain line per shelf that tied or could not be written to; never an address. */
  readonly reasons: readonly string[];
};

export const SHARED_WIDER = "page is shared more widely than the file";
export const NO_PAGE = "no page matched this file";
const MIN_NAME = 3;

/** Lower case, letters and digits only, single spaces: "Northwind — Q3 plan.docx" -> "northwind q3 plan docx". */
export const norm = (s: string): string =>
  s.normalize("NFKD").replace(/[\u0300-\u036f]/g, "").toLowerCase().replace(/[^a-z0-9]+/g, " ").trim();

const namesOf = (p: DrivePage): string[] => [...new Set([p.title, ...p.aliases].map(norm).filter((n) => n.length >= MIN_NAME))];

const wholeWords = (haystack: string, needle: string): boolean => ` ${haystack} `.includes(` ${needle} `);

const byFolder = (card: DriveCard, p: DrivePage): boolean => {
  const folders = card.folders.map(norm);
  return namesOf(p).some((n) => folders.includes(n));
};
const byName = (card: DriveCard, p: DrivePage): boolean => {
  const file = norm(card.name);
  return namesOf(p).some((n) => wholeWords(file, n));
};

/** Organisation keys (lower case) of the people the card's owner and editors are (the database sent only those). */
const personOrganisations = (pages: readonly DrivePage[]): Set<string> =>
  new Set(pages.filter((p) => p.drawer === "people" && p.organisation).map((p) => p.organisation as string));

/** One shelf: the strongest level with any hit decides; exactly one page = a match. */
function onShelf(shelf: string, card: DriveCard, pages: readonly DrivePage[]): { match?: Match; tie?: true } {
  const here = pages.filter((p) => p.drawer === shelf);
  const levels: Array<[Level, DrivePage[]]> = [
    ["folder", here.filter((p) => byFolder(card, p))],
    ["name", here.filter((p) => byName(card, p))],
    ...(shelf === "organisations" ? ([["person", here.filter((p) => personOrganisations(pages).has(p.key.toLowerCase()))]] as Array<[Level, DrivePage[]]>) : []),
  ];
  const hit = levels.find(([, found]) => found.length > 0);
  if (!hit) return {};
  const [level, found] = hit;
  return found.length === 1 && found[0] ? { match: { shelf, level, page: found[0] } } : { tie: true };
}

/** The meeting a recap document belongs to: its title is in the file name and the day fits. */
function recapMeeting(card: DriveCard, pages: readonly DrivePage[]): { match?: Match; tie?: true } {
  const modified = modifiedDay(card.modified);
  if (!modified) return {};
  const before = new Date(`${modified}T00:00:00Z`);
  before.setUTCDate(before.getUTCDate() - 1);
  const days = new Set([modified, before.toISOString().slice(0, 10)]);
  const found = pages.filter((p) => p.drawer === MEETINGS && p.day !== null && days.has(p.day) && byName(card, p));
  return found.length === 1 && found[0] ? { match: { shelf: MEETINGS, level: "name", page: found[0] } } : found.length > 1 ? { tie: true } : {};
}

export function matchCard(card: DriveCard, pages: readonly DrivePage[]): Matched {
  const matches: Match[] = [];
  const reasons: string[] = [];
  for (const shelf of [...FILE_SHELVES, MEETINGS]) {
    const r = shelf === MEETINGS ? recapMeeting(card, pages) : onShelf(shelf, card, pages);
    if (r.tie) reasons.push(`more than one page matched: ${shelf}`);
    else if (r.match) matches.push(r.match);
  }
  const writable = matches.filter((m) => m.page.reachable);
  const blocked = matches.length > writable.length;
  if (blocked) reasons.push(SHARED_WIDER);
  if (matches.length === 0 && reasons.length === 0) reasons.push(NO_PAGE);
  return { matches: writable, reasons };
}

/** The card an item carries (source drive, metadata.card), or null. */
export const driveCardOf = (item: { readonly source: string; readonly metadata: Record<string, unknown> }): DriveCard | null =>
  item.source === "drive" ? cardOf(item.metadata) : null;

/** The addresses a card names, lower case, for the database to find person pages. Used for matching only. */
export const cardEmails = (card: DriveCard): string[] =>
  [...new Set([card.owner ?? "", ...card.editors].map((e) => e.trim().toLowerCase()).filter((e) => e.includes("@")))];

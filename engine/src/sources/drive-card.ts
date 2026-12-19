import { z } from "zod";

/**
 * A Drive FILE CARD: what a file is called, where it sits, when it changed
 * and where to open it. Never its text. record_source_item takes the card as
 * `card` and renders the item's body from it, so a rename, a move or a new
 * date changes the body (the Engine de-duplicates on the body's hash) and a
 * re-sent card arrives as a new version instead of being skipped. The owner
 * and editor addresses are kept in metadata.card for matching only: the
 * rendered body never carries them.
 */

export const CARD_KIND = "drive-file";

/** A Drive file id: letters, digits, "_" and "-". */
export const FILE_ID = /^[A-Za-z0-9_-]{10,200}$/;

const Line = (n: number) => z.string().trim().max(n);

export const driveCardSchema = z
  .object({
    kind: z.literal(CARD_KIND),
    file_id: z.string().trim().regex(FILE_ID, "file_id is the Drive file id (letters, digits, _ and -)"),
    name: Line(300).min(1),
    /** The folders above the file, outermost first. */
    folders: z.array(Line(200).min(1)).max(20).default([]),
    description: Line(500).optional(),
    owner: Line(254).optional(),
    editors: z.array(Line(254)).max(50).default([]),
    modified: z.string().trim().min(1).max(64),
    url: Line(2000).optional(),
  })
  .strict();

export type DriveCard = z.infer<typeof driveCardSchema>;

/** Does `text` hold the file id as a WHOLE id (never as the start, end or middle of a longer one)? */
export function holdsId(text: string, fileId: string): boolean {
  const re = new RegExp(`(?<![A-Za-z0-9_-])${fileId.replace(/[-_]/g, (c) => `\\${c}`)}(?![A-Za-z0-9_-])`);
  return re.test(text);
}

const HOSTS = new Set(["drive.google.com", "docs.google.com"]);

/** The address that opens a file given only its id. */
export const canonicalUrl = (fileId: string): string => `https://drive.google.com/open?id=${fileId}`;

/**
 * The link a page gets: the card's own address when it is plain https on
 * drive.google.com or docs.google.com, else the canonical one built from the
 * id. The id also has to be in the address, so the line can be found again.
 */
export function safeUrl(raw: string | undefined, fileId: string): string {
  try {
    const u = new URL(raw ?? "");
    const clean = u.protocol === "https:" && HOSTS.has(u.hostname) && u.username === "" && u.password === "" && u.port === "";
    if (clean && holdsId(u.href, fileId)) return u.href.replace(/\(/g, "%28").replace(/\)/g, "%29");
  } catch {
    // not an address
  }
  return canonicalUrl(fileId);
}

/** YYYY-MM-DD of the card's modified time, or "" when it is not a date. */
export function modifiedDay(modified: string): string {
  const m = /^(\d{4}-\d{2}-\d{2})(?:$|[T ])/.exec(modified);
  if (!m?.[1]) return "";
  const d = new Date(`${m[1]}T00:00:00Z`);
  return Number.isNaN(d.getTime()) || d.toISOString().slice(0, 10) !== m[1] ? "" : m[1];
}

/** The item's title: the file's name. */
export const cardTitle = (c: DriveCard): string => c.name;

/** The one-line body: what changes when the file is renamed, moved or edited. No addresses of people. */
export function renderCard(c: DriveCard): string {
  const folder = c.folders.length > 0 ? c.folders.join(" / ") : "no folder";
  return `Drive file: ${c.name} | ${folder} | modified ${modifiedDay(c.modified) || c.modified} | ${safeUrl(c.url, c.file_id)}`;
}

/** The card an item carries in metadata.card, or null (not a card, or malformed). */
export function cardOf(metadata: Record<string, unknown> | undefined): DriveCard | null {
  const raw = metadata?.["card"];
  if (!raw || typeof raw !== "object") return null;
  const parsed = driveCardSchema.safeParse(raw);
  return parsed.success ? parsed.data : null;
}

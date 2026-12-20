import { z } from "zod";

/**
 * The owner's layout overlay (migration 0106): what the Engine owner changed
 * on top of the shipped templates, and nothing else. The database holds this
 * document as JSON; layout.ts merges it with the shipped templates.
 *
 * Everything an owner types that can reach the writer prompt (names, values,
 * labels, the "when to make a page" sentence) is plain text with a short
 * length and no markup: the shapes below are the first guard rail, the
 * checks in layout-check.ts are the rest.
 */

/** Plain words only: no control characters, no markup, no braces, no backslash. */
const MARKUP = /[<>`{}\\]/;
export const isPlain = (s: string): boolean => !MARKUP.test(s) && ![...s].some((c) => c.charCodeAt(0) < 32 || c.charCodeAt(0) === 127);
const PLAIN_MESSAGE = "use plain words (no markup or special characters)";
const plain = (max: number) => z.string().trim().min(1).max(max).refine(isPlain, PLAIN_MESSAGE);

/** A shelf id doubles as its key prefix ("risk:<name>"), and that prefix has letters and hyphens only. */
export const SHELF_ID = /^[a-z][a-z-]{0,38}[a-z]$/;

const Slug = z.string().regex(/^[a-z][a-z0-9_-]*$/).max(40);
/** A section name: letters, numbers, spaces and a few marks. */
export const NAME_PATTERN = /^[A-Za-z0-9][A-Za-z0-9 ,'&/()-]*$/;
const Name = z.string().trim().min(1).max(60).regex(NAME_PATTERN, "a name is plain words, letters and numbers");

/** A field an owner adds: the kinds the schema already has; no free `text` (it would reach the prompt). */
export const overlayFieldSchema = z
  .object({
    name: Slug,
    kind: z.enum(["text", "date", "number", "enum", "key", "email", "url"]),
    values: z.array(z.string().trim().min(1).max(40).regex(/^[A-Za-z0-9][A-Za-z0-9 _/-]*$/)).min(1).max(20).optional(),
    label: plain(40).optional(),
  })
  .strict()
  .refine((f) => (f.kind === "enum") === (f.values !== undefined), { message: "an enum field needs values, and only an enum field has them" });

export const overlayViewSchema = z
  .object({ name: Slug, filter: Slug.optional(), sort: Slug.optional(), desc: z.boolean().optional(), label: plain(40).optional() })
  .strict();

const when = z.string().trim().max(200).refine(isPlain, PLAIN_MESSAGE);

export const overlayShelfSchema = z
  .object({
    id: z.string().regex(SHELF_ID, "a shelf id is lower-case letters and hyphens, 2 to 40 characters"),
    label: plain(40),
    icon: Slug.optional(),
    /** One plain sentence: when the writer should make a page on this shelf (200 characters). */
    when: when.optional(),
    fields: z.array(overlayFieldSchema).max(30),
    sections: z.array(Name).min(1).max(30),
    list_views: z.array(overlayViewSchema).max(10),
    /** Fields the writer may fill without a person's yes; the rest wait for a yes. */
    curator_auto: z.array(Slug).max(30).optional(),
  })
  .strict();

/** What an owner may do to a shelf that already exists (shipped or their own). */
export const overlayEditSchema = z
  .object({
    label: plain(40).optional(),
    when: when.optional(),
    field_labels: z.record(Slug, plain(40)).optional(),
    view_labels: z.record(Slug, plain(40)).optional(),
    add_fields: z.array(overlayFieldSchema).max(30).optional(),
    add_sections: z.array(z.object({ name: Name, after: Name.optional() }).strict()).max(30).optional(),
    section_order: z.array(Name).max(60).optional(),
    add_views: z.array(overlayViewSchema).max(10).optional(),
    hide_fields: z.array(Slug).max(30).optional(),
    hide_sections: z.array(Name).max(30).optional(),
    curator_auto: z.array(Slug).max(30).optional(),
  })
  .strict();

export const overlaySchema = z
  .object({
    shelves: z.array(overlayShelfSchema).max(20).optional(),
    edits: z.record(z.string().regex(/^[a-z][a-z0-9-]*$/), overlayEditSchema).optional(),
  })
  .strict();

export type Overlay = z.infer<typeof overlaySchema>;
export type OverlayShelf = z.infer<typeof overlayShelfSchema>;
export type OverlayEdit = z.infer<typeof overlayEditSchema>;
export type OverlayField = z.infer<typeof overlayFieldSchema>;

export const EMPTY_OVERLAY: Overlay = {};

/** The most the database stores for one layout (characters of JSON). */
export const MAX_LAYOUT_CHARS = 65_536;
export const MAX_HOUSE_STYLE = 600;

/**
 * Ids no shelf may take: words the app uses in addresses (/app/knowledge/<id>
 * and the screens beside it), and a few the brief names. Shipped drawer ids
 * and key prefixes are refused separately, from the templates themselves.
 */
export const RESERVED_IDS: ReadonlySet<string> = new Set([
  "pages", "new", "search", "topics", "settings", "admin", "api", "files",
  "app", "setup", "home", "knowledge", "open", "reviews", "flagged", "history", "todo", "sources", "edit", "share",
  "pin", "reviewed", "unlink", "decide", "release", "discard", "restore", "tickets", "health", "repair", "backup",
  "backups", "database", "updates", "timer", "template", "layouts", "layout", "agents", "model", "ledger", "pipeline", "indexing",
  "fireflies", "duplicates", "shared", "sharing", "auto-update", "mcp", "oauth", "static", "assets", "login", "logout", "public",
]);

/**
 * Field names the Engine's own code reads on a shipped shelf (follow-ups,
 * contact tracking, deals, matching, meeting dates). They may be relabelled
 * but never hidden.
 */
export const PROTECTED_FIELDS: ReadonlySet<string> = new Set([
  "last_contact", "next_date", "next_step", "stage", "value", "status", "date", "organisation", "emails", "domains", "role",
]);

/** Section names the page shape reads (dated lists): never hidden. */
export const PROTECTED_SECTIONS: ReadonlySet<string> = new Set(["timeline", "key interactions"]);

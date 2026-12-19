import { db } from "../db.js";
import { McpAppError } from "../mcp/errors.js";
import { logger } from "../log/logger.js";
import { effectiveLayout } from "./layout.js";
import { EMPTY_OVERLAY, overlaySchema, type Overlay } from "./layout-schema.js";
import { entitySchema, type EntitySchema } from "./templates.js";

/**
 * The effective layout, cached. ONE database call (engine_layout_get, 0106)
 * gives the chosen templates, the overlay, its version and the house style
 * note; it replaces the separate template reads. Per process, for 30 seconds,
 * and dropped at once when this process saves a layout or changes the
 * templates, so a second running instance catches up within the time limit.
 * A database that cannot answer is an error, never "no layout". A database
 * without 0106 runs the shipped templates exactly as before.
 */

export const LAYOUT_TTL_MS = 30_000;

export type LayoutRow = {
  /** The business templates chosen on the Template screen (base is always on). */
  readonly templates: readonly string[];
  readonly version: number;
  readonly overlay: Overlay;
  readonly houseStyle: string;
  /** false: the database has no layout tables yet (0106 not applied). */
  readonly supported: boolean;
};

export type Layout = LayoutRow & {
  /** The shipped schema for the chosen templates, before the overlay. */
  readonly shipped: EntitySchema;
  /** The schema every reader uses: shipped + overlay. */
  readonly schema: EntitySchema;
  /** Drawer id to its icon name, for the shelves the owner made. */
  readonly icons: ReadonlyMap<string, string>;
};

const MISSING_FUNCTION = "PGRST202";

/** The overlay as stored; one that no longer fits the schema is ignored (and said so), never trusted. */
export function parseOverlay(raw: unknown): Overlay {
  if (raw === null || raw === undefined) return EMPTY_OVERLAY;
  const parsed = overlaySchema.safeParse(raw);
  if (parsed.success) return parsed.data;
  logger.warn({ issues: parsed.error.issues.length }, "layout: the stored overlay does not fit and is ignored");
  return EMPTY_OVERLAY;
}

/** The row engine_layout_get returns, as a LayoutRow. */
export function parseLayoutRow(data: unknown): LayoutRow {
  const o = data && typeof data === "object" ? (data as Record<string, unknown>) : {};
  return {
    templates: Array.isArray(o["templates"]) ? o["templates"].map(String) : [],
    version: typeof o["version"] === "number" ? o["version"] : 0,
    overlay: parseOverlay(o["overlay"]),
    houseStyle: typeof o["house_style"] === "string" ? o["house_style"] : "",
    supported: true,
  };
}

async function readLayout(): Promise<LayoutRow> {
  const { data, error } = await db().rpc("engine_layout_get");
  if (!error) return parseLayoutRow(data);
  if (error.code !== MISSING_FUNCTION) throw new McpAppError("internal_error", "The Engine's layout could not be read");
  const old = await db().rpc("engine_templates_get");
  if (old.error) throw new McpAppError("internal_error", "The Engine's templates could not be read");
  return { templates: Array.isArray(old.data) ? old.data.map(String) : [], version: 0, overlay: EMPTY_OVERLAY, houseStyle: "", supported: false };
}

/** Base plus the chosen templates. Unknown names (a template file removed) are skipped. */
function shippedFor(names: readonly string[]): EntitySchema {
  const known = names.filter((n) => {
    try {
      entitySchema([n]);
      return true;
    } catch {
      return false;
    }
  });
  return entitySchema(known);
}

/** Build the layout from a row. Pure. */
export function layoutFrom(row: LayoutRow): Layout {
  const shipped = shippedFor(row.templates);
  const schema = effectiveLayout(shipped, row.overlay);
  const icons = new Map((row.overlay.shelves ?? []).flatMap((s) => (s.icon ? [[s.id, s.icon] as const] : [])));
  return { ...row, shipped, schema, icons };
}

let reader: () => Promise<LayoutRow> = readLayout;
let clock: () => number = Date.now;
let cached: { readonly at: number; readonly layout: Layout } | null = null;
let inflight: Promise<Layout> | null = null;
/** The last layout this process read: for the code that draws an icon and cannot wait (app/icons.ts). */
let snapshot: Layout | null = null;

export async function getLayout(): Promise<Layout> {
  if (cached && clock() - cached.at < LAYOUT_TTL_MS) return cached.layout;
  // Callers that miss together share one read.
  inflight ??= reader()
    .then((row) => {
      const layout = layoutFrom(row);
      cached = { at: clock(), layout };
      snapshot = layout;
      return layout;
    })
    .finally(() => {
      inflight = null;
    });
  return inflight;
}

/** The layout as it was last read (null before the first read). Never reads the database. */
export const lastLayout = (): Layout | null => snapshot;

/** Drop the cache: this process saved a layout or changed the templates. */
export function dropLayoutCache(): void {
  cached = null;
}

/** Tests only: replace the reader and the clock (and drop everything); pass nothing to restore them. */
export function _setLayoutForTests(opts?: { reader?: () => Promise<LayoutRow>; now?: () => number }): void {
  reader = opts?.reader ?? readLayout;
  clock = opts?.now ?? Date.now;
  cached = null;
  inflight = null;
  snapshot = null;
}

import { ICON_NAMES } from "../app/icons.js";
import { describeChanges } from "./layout-diff.js";
import { layoutProblems, NO_USAGE, type Usage } from "./layout-check.js";
import { dropLayoutCache, getLayout, parseOverlay } from "./layout-store.js";
import { overlaySchema, type Overlay } from "./layout-schema.js";

/**
 * The owner's layout, read and changed through the database functions of
 * migration 0106. The Layouts screen and the owner's tools both use this one
 * service, so they check, preview and apply exactly the same way. The database
 * decides who may change anything (the Engine owner only); this code adds the
 * checks only the Engine can run (layout-check.ts) and the plain-words preview.
 *
 * `rpc` is how a caller reaches the database as ONE signed-in person: the
 * screen's calls carry their email, the tools' calls their sign-in subject.
 * It also turns the database's refusals into the caller's own kind (a page for
 * the screen, a tool error for the tools). This module never names a database
 * function or an identity.
 */

export type LayoutCall = "get" | "usage" | "version" | "apply" | "restore";
export type LayoutRpc = (call: LayoutCall, args: Readonly<Record<string, unknown>>) => Promise<unknown>;

export type HistoryRow = { readonly version: number; readonly at: string; readonly by: string; readonly note: string };

export type Current = {
  readonly version: number;
  readonly overlay: Overlay;
  readonly houseStyle: string;
  readonly isOwner: boolean;
  readonly history: readonly HistoryRow[];
};

export type Preview = {
  /** The version this preview was made against; apply must send it back. */
  readonly version: number;
  readonly isOwner: boolean;
  readonly next: Overlay;
  /** Why the layout cannot be saved, one per line; empty when it can. */
  readonly problems: readonly string[];
  /** What changes, in people's words; empty when nothing does. */
  readonly changes: readonly string[];
};

export type Applied = { readonly ok: true; readonly version: number; readonly changed: boolean } | { readonly ok: false; readonly problems: readonly string[] };

const obj = (v: unknown): Record<string, unknown> => (v !== null && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : {});
const str = (v: unknown): string => (typeof v === "string" ? v : "");

function historyOf(v: unknown): HistoryRow[] {
  return (Array.isArray(v) ? v : []).map((r) => {
    const row = obj(r);
    return { version: Number(row["version"]) || 0, at: str(row["at"]), by: str(row["by"]), note: str(row["note"]) };
  });
}

export function parseCurrent(data: unknown): Current {
  const row = obj(data);
  return {
    version: Number(row["version"]) || 0,
    overlay: parseOverlay(row["overlay"]),
    houseStyle: str(row["house_style"]),
    isOwner: row["is_owner"] === true,
    history: historyOf(row["history"]),
  };
}

function parseUsage(data: unknown): Usage {
  const row = obj(data);
  const fields = Object.fromEntries(Object.entries(obj(row["fields"])).map(([k, v]) => [k, Array.isArray(v) ? v.map(String) : []]));
  const drawers = Object.fromEntries(Object.entries(obj(row["drawers"])).map(([k, v]) => [k, Number(v) || 0]));
  return { drawers, fields };
}

export type LayoutService = {
  readonly current: () => Promise<Current>;
  readonly preview: (next: unknown, houseStyle?: string) => Promise<Preview>;
  readonly apply: (next: unknown, expected: number, note?: string, houseStyle?: string) => Promise<Applied>;
  readonly previewVersion: (version: number) => Promise<Preview & { readonly styleChanges: boolean }>;
  readonly restore: (version: number, expected: number) => Promise<Applied>;
};

/** A service for one signed-in person (the screen: by email; a tool: by sign-in subject). */
export type LayoutFactory = (email: string) => LayoutService;

export function layoutService(rpc: LayoutRpc): LayoutService {
  const current = async (): Promise<Current> => parseCurrent(await rpc("get", {}));

  async function check(cur: Current, next: unknown, houseStyle?: string): Promise<Preview> {
    const parsed = overlaySchema.safeParse(next);
    const shipped = (await getLayout()).shipped;
    const usage = parseUsage(await rpc("usage", {}));
    const problems = layoutProblems({
      shipped, previous: cur.overlay, next: parsed.success ? parsed.data : (next as Overlay), usage: parsed.success ? usage : NO_USAGE,
      icons: ICON_NAMES, houseStyle: houseStyle ?? cur.houseStyle,
    });
    const overlay = parsed.success ? parsed.data : cur.overlay;
    const changes = problems.length === 0 ? describeChanges(shipped, cur.overlay, overlay) : [];
    return { version: cur.version, isOwner: cur.isOwner, next: overlay, problems, changes };
  }

  /** The house style line of a preview, in people's words; none when the note is the same. */
  const styleLine = (before: string, after: string | undefined): string[] =>
    after === undefined || after === before ? [] : [after === "" ? "House style note removed" : before === "" ? "New house style note" : "House style note changed"];

  const preview: LayoutService["preview"] = async (next, houseStyle) => {
    const cur = await current();
    const seen = await check(cur, next, houseStyle);
    return seen.problems.length > 0 ? seen : { ...seen, changes: [...seen.changes, ...styleLine(cur.houseStyle, houseStyle)] };
  };

  const apply: LayoutService["apply"] = async (next, expected, note, houseStyle) => {
    const cur = await current();
    const seen = await check(cur, next, houseStyle);
    if (seen.problems.length > 0) return { ok: false, problems: seen.problems };
    // Only the note changed and no words were given: say so in the history.
    const why = note || (houseStyle !== undefined && houseStyle !== cur.houseStyle && seen.changes.length === 0 ? "house style note" : null);
    const row = obj(await rpc("apply", { layout: seen.next, house_style: houseStyle ?? null, expected_version: expected, note: why }));
    dropLayoutCache();
    return { ok: true, version: Number(row["version"]) || 0, changed: row["changed"] === true };
  };

  const previewVersion: LayoutService["previewVersion"] = async (version) => {
    const cur = await current();
    const old = obj(await rpc("version", { version }));
    const seen = await check(cur, old["overlay"] ?? {}, str(old["house_style"]));
    return { ...seen, styleChanges: str(old["house_style"]) !== cur.houseStyle };
  };

  const restore: LayoutService["restore"] = async (version, expected) => {
    const seen = await previewVersion(version);
    if (seen.problems.length > 0) return { ok: false, problems: seen.problems };
    const row = obj(await rpc("restore", { version, expected_version: expected }));
    dropLayoutCache();
    return { ok: true, version: Number(row["version"]) || 0, changed: row["changed"] === true };
  };

  return { current, preview, apply, previewVersion, restore };
}

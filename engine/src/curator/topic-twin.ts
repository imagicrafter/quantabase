import type { EntitySchema } from "../entities/templates.js";
import { alreadyHas, updatedPage, type Generated, type SourceRef } from "./apply.js";
import { eventsRule, type PlannedNewPage, type PlannedUpdate } from "./output.js";
import { asUpdate } from "./resolve.js";
import type { PageRow, SaveRow, Store } from "./store.js";

/**
 * A new page whose key the owner already holds, owner-only, in another
 * topic becomes an update of that page (0092, KBT01): each proposed section
 * is added to the page's body as a create on a key in the item's own topics
 * is (resolve.ts asUpdate), so nothing old is lost. The database checks
 * again and moves the page to the item's topics (curator_topic_twin_merge).
 */

type NewContent = Pick<PlannedNewPage, "sections" | "fields" | "related">;

/** The update a new page's content makes on the page in the other topic. */
export function twinUpdate(twin: PageRow, content: NewContent, schema: EntitySchema): PlannedUpdate {
  return asUpdate(content as PlannedNewPage, twin, eventsRule(schema));
}

const H1 = /^#\s+/;
const H2 = /^##\s+(.+?)\s*#*\s*$/;

/** A saved new page's body back as sections: each "## " heading and its text; the "# " title is left out. */
export function sectionsOf(body: string): PlannedNewPage["sections"] {
  const lines = body.split("\n").filter((l) => !H1.test(l) || H2.test(l));
  const starts = lines.flatMap((l, i) => (H2.test(l) ? [i] : []));
  const intro = lines.slice(0, starts[0] ?? lines.length).join("\n").trim();
  const parts = starts.map((s, k) => ({
    heading: (H2.exec(lines[s]!) ?? [])[1] ?? "",
    text: lines.slice(s + 1, starts[k + 1] ?? lines.length).join("\n").trim(),
  }));
  return [...(intro ? [{ heading: "Summary", text: intro }] : []), ...parts].filter((p) => p.heading !== "" && p.text !== "");
}

/** A proposed page (a review's JSON) as the content a twin update needs. */
export function contentOf(page: Record<string, unknown>): NewContent {
  const fields = page["fields"];
  const related = page["related"];
  return {
    sections: sectionsOf(typeof page["body"] === "string" ? page["body"] : ""),
    fields: fields && typeof fields === "object" && !Array.isArray(fields) ? (fields as PlannedNewPage["fields"]) : {},
    related: Array.isArray(related) ? related.map(String) : [],
  };
}

export type TwinSave = { readonly saved: SaveRow | null; readonly twin: PageRow | null };

/**
 * Read the page a KBT01 named and save the update. `saved` is null when the
 * page is gone or no longer owner-only (`twin` null), or already lists the
 * item (nothing to write).
 */
export async function mergeIntoTwin(
  store: Pick<Store, "twinPage" | "mergeTwin">, itemId: string, pageId: string,
  update: (twin: PageRow) => Record<string, unknown> | null,
): Promise<TwinSave> {
  const twin = await store.twinPage(itemId, pageId);
  if (!twin) return { saved: null, twin: null };
  if (alreadyHas(twin, itemId)) return { saved: { id: twin.id, changed: false, created: false }, twin };
  const next = update(twin);
  if (!next) return { saved: null, twin };
  return { saved: await store.mergeTwin(itemId, twin.id, next, twin.content_hash), twin };
}

/** The page an approved review's content makes of the twin. */
export function approvedTwinPage(
  twin: PageRow, page: Record<string, unknown>, ref: SourceRef, gen: Generated, schema: EntitySchema,
): Record<string, unknown> {
  return updatedPage(twin, twinUpdate(twin, contentOf(page), schema), ref, gen);
}

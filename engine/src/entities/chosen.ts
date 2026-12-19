import type { EntitySchema } from "./templates.js";
import { EMPTY_OVERLAY } from "./layout-schema.js";
import { _setLayoutForTests, getLayout } from "./layout-store.js";

/**
 * The templates this Engine uses, chosen on the Template setup screen and
 * stored in the database (engine_templates, migration 0054), and the schema
 * they make once the owner's layout is added (layout-store.ts: one cached
 * read, migration 0106). Base is always on and never listed. A database that
 * cannot answer is an error, never "no templates".
 */

export async function chosenTemplates(): Promise<readonly string[]> {
  return (await getLayout()).templates;
}

/** Base plus the chosen templates, plus the owner's layout. */
export async function chosenSchema(): Promise<EntitySchema> {
  return (await getLayout()).schema;
}

/** Tests only: replace the reader (and drop the cache); pass nothing to restore it. */
export function _setChosenTemplatesForTests(fn?: () => Promise<readonly string[]>): void {
  _setLayoutForTests(
    fn
      ? { reader: async () => ({ templates: await fn(), version: 0, overlay: EMPTY_OVERLAY, houseStyle: "", supported: true }) }
      : undefined,
  );
}

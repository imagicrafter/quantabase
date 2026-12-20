import { logger } from "../log/logger.js";
import { modifiedDay, type DriveCard } from "../sources/drive-card.js";
import { alreadyHas, sourceRef, updatedPage, type Generated } from "./apply.js";
import type { CurateDeps, ItemResult } from "./curate.js";
import { cardEmails, matchCard, type Match } from "./drive-match.js";
import { withFileLine } from "./drive-line.js";
import { normKey } from "./resolve.js";
import type { ClaimedItem } from "./store.js";

/**
 * A Drive file card never reaches a model and never makes a page. The
 * curator matches it to the owner's existing pages by name (drive-match.ts)
 * and writes ONE line on each page it belongs to (drive-line.ts), in code, in
 * a fixed shape, the way a webhook meeting's page is built. No match: nothing
 * is written and the reasons are kept for the owner (the left-out path).
 *
 * Before migration 0105 (curator_drive_pages) the card is closed as "no
 * change" with a reason that 0105 itself looks for: applying the update puts
 * the card back in the queue. Nothing else waits, no retry is burned and no
 * ticket is raised.
 */

export const NEEDS_UPDATE = "needs database update 0105";

const GENERATED = (now: Date): Generated => ({ by: "curator", model: "drive file card (no model)", at: now.toISOString() });

async function writeLine(item: ClaimedItem, card: DriveCard, m: Match, deps: CurateDeps): Promise<{ id: string; saved: boolean } | string> {
  const rows = await deps.store.candidates(item.id, [m.page.key], "", 1);
  const row = rows.find((p) => normKey(p.key) === normKey(m.page.key));
  if (!row) return `${m.shelf}: the page could not be read`;
  const body = withFileLine(row.body, card);
  if (body === row.body) return { id: row.id, saved: false };
  const next = updatedPage(row, { patches: [], fields: {} }, sourceRef(item), GENERATED(deps.now()));
  const page = { ...next, body, sources: alreadyHas(row, item.id) ? row.sources : next["sources"] };
  const saved = await deps.store.savePage(item.id, page, row.content_hash);
  return { id: saved.id, saved: true };
}

export async function applyDriveCard(item: ClaimedItem, card: DriveCard, deps: CurateDeps): Promise<ItemResult> {
  const found = await deps.store.drivePages(item.id, cardEmails(card), modifiedDay(card.modified) || null);
  if (found === null) {
    await deps.store.done(item.id, "no_change", [], NEEDS_UPDATE);
    logger.warn({ item: item.id }, "curator: a Drive card waits for database update 0105");
    return { outcome: "no_change", pages: [], queued: 0, reason: NEEDS_UPDATE };
  }
  const { matches, reasons: left } = matchCard(card, found);
  const reasons = [...left];
  const pages: string[] = [];
  let written = 0;
  for (const m of matches) {
    const r = await writeLine(item, card, m, deps);
    if (typeof r === "string") reasons.push(r);
    else {
      pages.push(r.id);
      if (r.saved) written += 1;
    }
  }
  const outcome = written > 0 ? "applied" : "no_change";
  await deps.store.done(item.id, outcome, pages);
  logger.info({ item: item.id, matched: matches.length, written, left: reasons.length }, "curator: Drive file card linked");
  return { outcome, pages, queued: 0, ...(reasons.length > 0 ? { dropped: reasons } : {}) };
}

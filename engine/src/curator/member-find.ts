import { z } from "zod";
import { logger } from "../log/logger.js";
import { DATA_NOTICE, inline, newBlockId, wrap } from "./guard.js";
import { MEMBERS_SUFFIX } from "./member-filer.js";
import type { ModelBackend } from "./model.js";
import type { MemberFind, MemberFindPage, Store } from "./store.js";
import { FILING_SYSTEM, decode } from "./topics.js";
import { addUsage, emptyUsage, type Usage } from "./usage.js";

/**
 * "Find pages for this topic" (0117, S7 part B). A member asked, on the Sharing screen, for
 * pages of theirs that belong in one of their OWN topics. The cheap model reads a few at a
 * time and says which fit. It files nothing and shares nothing: the answer is a list the owner
 * sees, unticks from, and confirms.
 *
 * The database decides everything that matters. curator_member_find_next hands out ONE
 * request (one person, one topic); curator_member_find_pages returns only that person's own
 * live pages (never a private one, never another person's); curator_member_find_finish keeps
 * only ids that are still such pages, whatever the model said. A pause (0104) means no find.
 */

/** Pages per model call (the database caps it at 25 too). */
export const FIND_BATCH = 25;
/** Calls in one run: a find of 300 pages is 12 calls. */
export const FIND_CALLS_PER_RUN = 14;
const PAGE_TEXT_CHARS = 400;

const OUTPUT = `OUTPUT (one JSON object, nothing else)
{"fits": [<page number>, ...]}
List only the numbers of pages that clearly belong in the topic. [] when none do.`;

export function buildFindPrompt(find: MemberFind, pages: readonly MemberFindPage[], blockId: string = newBlockId()): string {
  const body = pages.map((p, i) =>
    `PAGE ${i + 1}\nTitle: ${inline(p.title, 200)}\nDrawer: ${inline(p.drawer, 40)}\nAbout: ${inline(p.text || p.description || "(nothing)", PAGE_TEXT_CHARS)}`,
  ).join("\n\n");
  return [
    "TASK",
    "A person keeps a topic of their own. Say which of THEIR pages below belong in it. This only suggests: they see the list and decide.",
    "",
    `THE TOPIC\nName: ${inline(find.name, 60)}\nWhat it is for: ${inline(find.description || "(no description)", 200)}`,
    "",
    "RULES\nPick a page only when what it is about clearly fits the topic. When unsure, leave it out: a short list is a good answer.",
    "",
    OUTPUT, "",
    DATA_NOTICE,
    wrap(body, blockId),
  ].join("\n");
}

/** The page numbers the reply named, inside 1..count, each once. A reply that cannot be read names none. */
export function parseFindReply(text: string, count: number): readonly number[] {
  const r = z.object({ fits: z.array(z.number().int()).max(200) }).passthrough().safeParse(decode(text));
  if (!r.success) return [];
  return [...new Set(r.data.fits.filter((n) => n >= 1 && n <= count))];
}

type FindStore = Pick<Store, "memberFindNext" | "memberFindPages" | "memberFindFinish">;
export type FindDone = { readonly finds: number; readonly pages: number; readonly usage: Usage };

const asMembers = (u: Usage, name: string): Usage => (u[name] ? { [name + MEMBERS_SUFFIX]: u[name] } : emptyUsage());

/**
 * The find step of a run: take one waiting request and read its pages in batches until it is done, the run
 * is over, or the per-run cap. A failed call ends that find with the error (the person sees it and can ask
 * again); it never stops the run.
 */
export async function runFinds(
  store: FindStore, model: ModelBackend, name: string, over: () => boolean, maxCalls = FIND_CALLS_PER_RUN,
): Promise<FindDone> {
  let usage = emptyUsage();
  let finds = 0;
  let pagesRead = 0;
  let calls = 0;
  while (calls < maxCalls && !over()) {
    const find = await store.memberFindNext();
    if (!find) break;
    finds += 1;
    let after: string | null = null;
    let left = find.limit;
    try {
      while (calls < maxCalls && !over() && left > 0) {
        const pages = await store.memberFindPages(find.id, after, Math.min(FIND_BATCH, left));
        if (pages.length === 0) {
          await store.memberFindFinish(find.id, [], 0, true);
          break;
        }
        calls += 1;
        const reply = await model.complete(FILING_SYSTEM, buildFindPrompt(find, pages), 400);
        usage = addUsage(usage, name, reply);
        if (reply.finish === "length") throw new Error("The model's answer was cut short.");
        const fits = parseFindReply(reply.text, pages.length).map((n) => pages[n - 1]!.id);
        after = pages[pages.length - 1]!.id;
        left -= pages.length;
        pagesRead += pages.length;
        await store.memberFindFinish(find.id, fits, pages.length, pages.length < FIND_BATCH);
      }
      // Out of calls or time with pages left: the request stays leased and is picked up again.
    } catch (err) {
      const message = err instanceof Error ? err.message : "error";
      logger.warn({ error: message }, "curator: member find failed");
      await store.memberFindFinish(find.id, [], 0, true, "The search did not finish. Try again.").catch(() => undefined);
    }
  }
  return { finds, pages: pagesRead, usage: asMembers(usage, name) };
}

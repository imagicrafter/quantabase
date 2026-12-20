import { z } from "zod";
import { logger } from "../log/logger.js";
import { DATA_NOTICE, inline, newBlockId, wrap } from "./guard.js";
import type { ModelBackend } from "./model.js";
import type { MemberBundle, Store } from "./store.js";
import { FILING_SYSTEM, MAX_TOPICS, decode } from "./topics.js";
import { addUsage, emptyUsage, type Usage } from "./usage.js";

/**
 * Members' own topics (0116, S7): the cheap model files a member's NEW pages into
 * the member's OWN topics. It only organises; it never shares.
 *
 * The database decides who is asked about: curator_member_next hands out ONE person's
 * bundle (their own topics, their new pages), and curator_member_file_page keeps only
 * slugs that are in the page owner's own topics, whatever the model says. This module
 * never chooses a person or builds a topic list of its own: it reads the bundle, asks one
 * question, and passes the answer back. A reply that names another person's topic, a
 * team topic or a made-up one is dropped by the database.
 */

/** Pages in one call. */
export const MEMBER_BATCH = 25;
/** Bundles (people) looked at in one run. */
export const MEMBER_BUNDLES_PER_RUN = 4;
/** The Costs line this step's usage is kept under. */
export const MEMBERS_SUFFIX = " (members)";
const PAGE_TEXT_CHARS = 400;

const OUTPUT = `OUTPUT (one JSON object, nothing else)
{"pages": [{"n": <page number>, "topics": ["<slug>"]}]}
One entry for every page, by its number. "topics": [] when nothing clearly fits.`;

export function buildMemberPrompt(bundle: MemberBundle, blockId: string = newBlockId()): string {
  const topics = bundle.topics.map(
    (t) => `- ${t.slug} | ${inline(t.name, 60)} | ${inline(t.description || "(no description)", 200)} | ${t.pages} pages`,
  ).join("\n");
  const body = bundle.pages.map((p, i) =>
    `PAGE ${i + 1}\nTitle: ${inline(p.title, 200)}\nDrawer: ${inline(p.drawer, 40)}\nAbout: ${inline(p.text || p.description || "(nothing)", PAGE_TEXT_CHARS)}`,
  ).join("\n\n");
  return [
    "TASK",
    "This person keeps their own topics. For each new page, say which of THEIR topics it belongs in. This only organises their pages: it shares nothing.",
    "",
    "THEIR TOPICS (slug | name | description | pages)",
    topics || "(none)",
    "",
    `RULES\nPick 0, 1 or ${MAX_TOPICS} slugs from THEIR TOPICS per page, by what the page itself is about. Use only the slugs listed. When nothing clearly fits, pick none: that is a good answer.`,
    "",
    OUTPUT, "",
    DATA_NOTICE,
    wrap(body, blockId),
  ].join("\n");
}

const Entry = z.object({ n: z.number().int(), topics: z.array(z.string().max(80)).max(20).optional() }).passthrough();

/** Page number -> slugs (known ones only, lower case, at most two). Pages the reply leaves out have no entry. */
export function parseMemberReply(text: string, count: number, slugs: ReadonlySet<string>): ReadonlyMap<number, readonly string[]> {
  const r = z.object({ pages: z.array(Entry).max(200) }).passthrough().safeParse(decode(text));
  const out = new Map<number, readonly string[]>();
  if (!r.success) return out;
  for (const p of r.data.pages) {
    if (p.n < 1 || p.n > count || out.has(p.n)) continue;
    const known = [...new Set((p.topics ?? []).map((t) => t.trim().toLowerCase()).filter((t) => slugs.has(t)))].slice(0, MAX_TOPICS);
    out.set(p.n, known);
  }
  return out;
}

type MemberStore = Pick<Store, "memberNext" | "memberFilePage" | "memberRetryLater">;
export type MemberFiled = { readonly people: number; readonly filed: number; readonly looked: number; readonly usage: Usage };

/** The usage kept under its own Costs line, priced at the real model's rate. */
function asMembers(u: Usage, name: string): Usage {
  const one = u[name];
  return one ? { [name + MEMBERS_SUFFIX]: one } : emptyUsage();
}

/**
 * The member step of a run: one bundle (one person) per model call, until nothing waits, the run is
 * over, or the per-run cap. No topics, no call. A failed or unusable call puts the pages back for a
 * retry (the database counts the tries); one person's failure never stops the others.
 */
export async function fileMembers(
  store: MemberStore, model: ModelBackend, name: string, over: () => boolean, maxBundles = MEMBER_BUNDLES_PER_RUN,
): Promise<MemberFiled> {
  let usage = emptyUsage();
  let people = 0;
  let filed = 0;
  let looked = 0;
  while (people < maxBundles && !over()) {
    const bundle = await store.memberNext(MEMBER_BATCH);
    if (!bundle || bundle.pages.length === 0 || bundle.topics.length === 0) break;
    people += 1;
    const ids = bundle.pages.map((p) => p.id);
    try {
      const reply = await model.complete(FILING_SYSTEM, buildMemberPrompt(bundle), 40 * bundle.pages.length + 1_500);
      usage = addUsage(usage, name, reply);
      const answers = reply.finish === "length" ? new Map<number, readonly string[]>() : parseMemberReply(reply.text, bundle.pages.length, new Set(bundle.topics.map((t) => t.slug)));
      const later: string[] = [];
      for (const [i, page] of bundle.pages.entries()) {
        const slugs = answers.get(i + 1);
        if (!slugs) {
          later.push(page.id);
          continue;
        }
        filed += await store.memberFilePage(page.id, slugs);
        looked += 1;
      }
      if (later.length > 0) await store.memberRetryLater(later);
    } catch (err) {
      logger.warn({ error: err instanceof Error ? err.message : "error" }, "curator: member filing failed; pages tried again later");
      await store.memberRetryLater(ids).catch(() => 0);
    }
  }
  return { people, filed, looked, usage: asMembers(usage, name) };
}

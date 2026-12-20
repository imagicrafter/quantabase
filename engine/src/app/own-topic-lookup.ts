import type { Row, AppStore } from "./store.js";

/**
 * Is this topic a member's own topic (0113)? An administrator may Stop a share
 * of one but is never shown its slug in a sentence: the screens say "a topic of
 * <owner>". Returns the owner's name and a way to name a holder, or null for a
 * team topic, a made-up slug, or a database without 0114.
 */

export type OwnTopicView = {
  readonly owner: string;
  readonly holderName: (email: string) => string;
};

const TOPIC = /^[a-z][a-z0-9-]{0,39}$/;

export async function ownTopicView(store: Pick<AppStore, "sharingMatrix">, adminEmail: string, slug: string): Promise<OwnTopicView | null> {
  if (!store.sharingMatrix || !TOPIC.test(slug)) return null;
  try {
    const result = await store.sharingMatrix(adminEmail, "person", slug, 100, 0);
    const topic = (Array.isArray(result["topics"]) ? (result["topics"] as Row[]) : [])[0];
    if (!topic) return null;
    const holders = Array.isArray(topic["holders"]) ? (topic["holders"] as Row[]) : [];
    return {
      owner: String(topic["owner_name"] ?? "a member"),
      holderName: (email) => String(holders.find((h) => String(h["email"] ?? "").toLowerCase() === email.toLowerCase())?.["name"] ?? email),
    };
  } catch {
    return null;
  }
}

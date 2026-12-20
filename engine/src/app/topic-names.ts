import type { AppStore } from "./store.js";

/**
 * Names for topic slugs (0113). A member's own topic has a random slug that
 * tells nothing, so every screen that would show a slug shows the name
 * instead: "Clients" for the person's own topic, "Clients (Ona Owner)" for a
 * topic someone shared with them. The database returns a name only for a topic
 * the person owns or holds; any other slug is simply absent and shows as it is.
 * An old database (no 0113) has none: every slug shows as it always did.
 */

export type TopicNames = Readonly<Record<string, string>>;

export const NO_NAMES: TopicNames = {};

/** The name for a slug, or the slug itself. */
export function topicName(names: TopicNames | undefined, slug: string): string {
  return names?.[slug] ?? slug;
}

/** Names for this person's own and held topics; empty when the database has none or does not answer. */
export async function loadTopicNames(store: Pick<AppStore, "topicNames">, email: string): Promise<TopicNames> {
  if (!store.topicNames) return NO_NAMES;
  try {
    return await store.topicNames(email);
  } catch {
    return NO_NAMES;
  }
}

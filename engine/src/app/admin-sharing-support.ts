import { AppMissingFunctionError, type AppStore } from "./store.js";

/**
 * Does this database have the administrators' "Who sees what" screens (0114)?
 * Asked once per store and remembered: a database only ever gains functions, so
 * a yes lasts. A no is asked again after a minute (the owner may apply the
 * update meanwhile); any other failure counts as a no for ten seconds. Never
 * throws, never fails a page. An old database keeps its old People screen and
 * shows no menu item.
 */

const answers = new WeakMap<object, { readonly ok: boolean; readonly until: number }>();

export async function adminSharingAvailable(store: Pick<AppStore, "peopleOverview">, email: string, now: number = Date.now()): Promise<boolean> {
  const known = answers.get(store);
  if (known && (known.ok || now < known.until)) return known.ok;
  if (!store.peopleOverview) return false;
  try {
    await store.peopleOverview(email, 1, 0);
    answers.set(store, { ok: true, until: Infinity });
    return true;
  } catch (err) {
    answers.set(store, { ok: false, until: now + (err instanceof AppMissingFunctionError ? 60_000 : 10_000) });
    return false;
  }
}

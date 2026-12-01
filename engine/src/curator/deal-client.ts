import type { PlannedNewPage } from "./output.js";
import { itemOrganisations, lower, orgPages, type DealContext, type SeenPage } from "./deals.js";

/**
 * A deal's organisation is the client who pays (rc.13), never the partner
 * who introduced the client or delivers the work with the owner. The
 * partner may stay in the deal's text and in "related". When unsure, the
 * deal stays where the reply put it or waits for the owner's yes: a deal
 * the partner itself pays for (it resells the owner's work) is common.
 *
 * Only a known client counts: an organisation page with role "client" or
 * "prospect". A vendor, a partner or a page with no role is never a client.
 *
 *   role   the chosen organisation is a partner or vendor and a known
 *          client is in the deal's related list or the item's own
 *          addresses: the deal waits for the owner's yes, never moves on
 *          its own (a partner may pay for the work itself, e.g. a mail
 *          from the partner with the client cc'd). A client only named in
 *          the deal's text never counts ("Bright pays us for the Engine
 *          they resell to Acme").
 *   title  the chosen organisation has no role, and the deal's title names
 *          exactly one known client and not the chosen one: the deal
 *          moves to it.
 * On the title path, a reply that set the organisation itself gets a
 * review instead of a move. Two or more possible clients: a review. None:
 * the organisation stays.
 * Pure functions.
 */

export const PARTNER_DEAL_REVIEW = "a new deal whose paying client is unclear (set on a partner, or another client in its title): it needs your yes";

const CLIENT = new Set(["client", "prospect"]);
const NOT_CLIENT = new Set(["partner", "vendor"]);
/** A one-word name shorter than this is too easy to find by chance ("Blue", fine; "ABC", not). */
const MIN_ONE_WORD = 4;

const escape = (s: string): string => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
const roleOf = (p: SeenPage): string => (typeof p.fields?.["role"] === "string" ? lower(String(p.fields["role"])) : "");
const isClient = (p: SeenPage): boolean => CLIENT.has(roleOf(p));

/**
 * The text names the organisation: its exact title (case and all), as whole
 * words not joined to a letter, a digit or a hyphen ("Blue" is not in
 * "blue-sky" or "Blue-Sky"). A one-word title needs at least MIN_ONE_WORD letters.
 */
export function namesOrg(text: string, title: string): boolean {
  const t = title.trim();
  if (!/\s/.test(t) && t.length < MIN_ONE_WORD) return false;
  return new RegExp(`(?<![\\p{L}\\p{N}-])${escape(t)}(?![\\p{L}\\p{N}-])`, "u").test(text);
}

export type ClientPick =
  | { readonly kind: "keep" }
  | { readonly kind: "move"; readonly client: SeenPage }
  | { readonly kind: "review" };

const decide = (clients: readonly SeenPage[], explicit: boolean): ClientPick => {
  if (clients.length === 0) return { kind: "keep" };
  if (explicit || clients.length > 1) return { kind: "review" };
  return { kind: "move", client: clients[0]! };
};

/**
 * Who pays for this new deal: keep the chosen organisation, move to the
 * client, or ask. `explicit`: the reply set the organisation itself.
 */
export function payingClient(n: PlannedNewPage, chosen: SeenPage, ctx: DealContext, explicit: boolean): ClientPick {
  const others = orgPages(ctx).filter((o) => lower(o.key) !== lower(chosen.key) && isClient(o));
  if (NOT_CLIENT.has(roleOf(chosen))) {
    const related = new Set(n.related.map(lower));
    const addressed = new Set(itemOrganisations(ctx).map((o) => lower(o.key)));
    // A partner may pay for the work itself (it resells it): never a move without the owner's yes.
    return decide(others.filter((o) => related.has(lower(o.key)) || addressed.has(lower(o.key))), true);
  }
  if (roleOf(chosen) !== "") return { kind: "keep" };
  if (namesOrg(n.title, chosen.title)) return { kind: "keep" };
  const inTitle = others.filter((o) => namesOrg(n.title, o.title));
  return inTitle.length === 1 ? decide(inTitle, explicit) : { kind: "keep" };
}

/** The deal's title with a leading "<Partner>:" taken off, ready for "<Client>: <what>". */
export function withoutPartnerPrefix(title: string, partner: SeenPage): string {
  const t = title.trim();
  const re = new RegExp(`^${escape(partner.title.trim())}\\s*[:\\-\\u2013\\u2014]\\s*`, "iu");
  return re.test(t) ? t.replace(re, "") : t;
}

/** The deal's key on the client's domain when it was on the partner's ("deal:partner.example-x"). */
export function rekeyed(key: string, prefix: string | null, from: string, to: string): string {
  if (!prefix) return key;
  const head = `${prefix}:${lower(from)}`;
  return lower(key).startsWith(head) ? `${prefix}:${lower(to)}${key.slice(head.length)}` : key;
}

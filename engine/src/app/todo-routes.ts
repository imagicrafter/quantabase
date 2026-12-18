import type { Context, Hono } from "hono";
import type { Allowed, ScreenDeps } from "./guard.js";
import { appLayout, card, esc, sendPage, when } from "./html.js";
import { icon } from "./icons.js";
import { chosenDrawers } from "./knowledge.js";
import { FOLLOW_UP_ROWS, followUpCardHtml, followUpDrawers, followUps } from "./list-views.js";
import type { Row } from "./store.js";
import { ticketLine } from "./tickets-routes.js";

/**
 * /app/todo: one list of everything waiting for the signed-in person, from
 * the places that keep their own screens (and addresses):
 *
 * In this order:
 *   follow up            pages whose next_date is within 7 days or passed
 *                        (app_entity_rows, 0087; list-views.ts)
 *   changes to approve   /app/reviews     (curator_reviews, pending)
 *   held mail            /app/flagged     (looked like it gave orders)
 *   tickets              /app/tickets/:ref (administrators; 0072)
 *   look-alike pages     /app/duplicates  (the Librarian's nightly check),
 *                        each pair once, named apart in the headline
 *
 * Read only: each row links to the screen where it is decided. A list that
 * cannot be read is shown as such; it never fails the page.
 */

type Handler = (c: Context, me: Allowed, deps: ScreenDeps) => Promise<Response>;

const object = (v: unknown): Row => (v && typeof v === "object" && !Array.isArray(v) ? (v as Row) : {});
/** Rows shown per kind; the full list is one click away. */
export const TODO_LIMIT = 20;

type Kind = {
  readonly title: string;
  readonly what: string;
  readonly href: string;
  readonly rows: Row[] | null;
  readonly line: (r: Row) => string;
};

function section(k: Kind): string {
  if (k.rows === null) return card(`<h2>${esc(k.title)}</h2><p class="hint">This list could not be read just now. <a href="${esc(k.href)}">Open it</a>.</p>`);
  const items = k.rows.slice(0, TODO_LIMIT).map((r) => `<li>${k.line(r)}</li>`).join("");
  const more = k.rows.length > TODO_LIMIT ? `<p><a href="${esc(k.href)}">See all ${esc(k.rows.length)}</a></p>` : "";
  return card(`<h2>${esc(k.title)} <span class="count">${esc(k.rows.length)}</span></h2><p class="hint">${esc(k.what)}</p>${
    k.rows.length ? `<ul class="todo">${items}</ul>${more}` : "<p>Nothing here.</p>"}`);
}

const safe = <T,>(p: Promise<T>): Promise<T | null> => p.catch(() => null);

/** Each pair once: two rows naming the same two page ids, in either order, are one pair. */
export function uniquePairs(rows: readonly Row[]): Row[] {
  const seen = new Set<string>();
  return rows.filter((r) => {
    const a = String(object(r["a"])["id"] ?? "");
    const b = String(object(r["b"])["id"] ?? "");
    const key = a && b ? [a, b].sort().join("|") : `row:${String(r["id"] ?? "")}`;
    if (seen.has(key)) return false;
    seen.add(key);
    return true;
  });
}

const things = (n: number): string => `${n} ${n === 1 ? "thing needs" : "things need"} you.`;
const pairs = (n: number): string => `${n} ${n === 1 ? "pair of pages may be" : "pairs of pages may be"} the same.`;

/** The headline: what a person must act on, then the look-alikes named apart. */
export function headlineHtml(needs: number, lookAlikes: number): string {
  if (needs === 0 && lookAlikes === 0) return "Nothing is waiting for you.";
  const first = needs > 0 ? things(needs) : "Nothing needs you.";
  return lookAlikes > 0 ? `${first} ${pairs(lookAlikes)}` : first;
}

const todo: Handler = async (c, me, deps) => {
  const admin = me.who?.["role"] === "administrator" && deps.store.tickets !== undefined;
  const drawers = followUpDrawers(chosenDrawers(await deps.store.templates().catch(() => [])));
  const [tickets, reviews, flagged, dupRows, follow] = await Promise.all([
    admin && deps.store.tickets ? safe(deps.store.tickets(me.email, "open")) : Promise.resolve(null),
    safe(deps.store.reviews(me.email, "pending")),
    safe(deps.store.flagged(me.email)),
    safe(deps.store.duplicates(me.email)),
    drawers.length ? safe(deps.store.entityRows(me.email, drawers.map((d) => d.id), FOLLOW_UP_ROWS)) : Promise.resolve(null),
  ]);
  const due = follow ? followUps(follow.rows, drawers, deps.now(), deps.timeZone).length : 0;
  const dups = dupRows ? uniquePairs(dupRows) : null;
  const needs = [tickets, reviews, flagged].reduce((n, l) => n + (l?.length ?? 0), due);
  const ticketKind: Kind[] = admin
    ? [{
        title: "Tickets", what: "Problems on the Pipeline, and steps that need a person. Each stays open until someone closes it.",
        href: "/setup/pipeline", rows: tickets, line: ticketLine,
      }]
    : [];
  const kinds: Kind[] = [
    {
      title: "Changes to approve", what: "The curator will not make these without your yes.", href: "/app/reviews", rows: reviews,
      line: (r) => `${icon("check", 16)} <a href="/app/reviews/${esc(r["id"])}">${esc(r["kind"] === "new_page" ? "New page" : "Change to")} ${esc(r["page_key"])}</a> <span class="hint">${esc(when(r["created_at"]))}</span>`,
    },
    {
      title: "Held mail", what: "These looked like they were giving orders, so nothing in them was acted on.", href: "/app/flagged", rows: flagged,
      line: (r) => `${icon("flag", 16)} <a href="/app/flagged">${esc(r["title"] ?? "(no title)")}</a> <span class="hint">${esc(r["source"])} · ${esc(when(r["received_at"]))}</span>`,
    },
    ...ticketKind,
    {
      title: "Look-alike pages", what: "Two pages that may be the same thing. Merge them or keep them apart.", href: "/app/duplicates", rows: dups,
      line: (r) => `${icon("collection", 16)} <a href="/app/duplicates">${esc(object(r["a"])["title"])} and ${esc(object(r["b"])["title"])}</a> <span class="hint">${esc(r["reason"])}</span>`,
    },
  ];
  const head = card(`<p><strong>${esc(headlineHtml(needs, dups?.length ?? 0))}</strong></p>`);
  const followCard = drawers.length ? followUpCardHtml(follow, drawers, deps.now(), deps.timeZone) : "";
  return sendPage(c, 200, appLayout("app", "/app/todo", "To do", head + followCard + kinds.map(section).join("")));
};

export function addTodoRoutes(app: Hono, h: (handler: Handler) => (c: Context) => Promise<Response>): void {
  app.get("/todo", h(todo));
}

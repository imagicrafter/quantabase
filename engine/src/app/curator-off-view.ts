import { card, esc, hidden } from "./html.js";
import type { Row } from "./store.js";

/**
 * What the Pipeline screen says when the curator is off, or on but has never
 * run while work waits: a red banner at the top, and the Curator box on the
 * New mail alert card. The owner gets a "Turn the curator on" button (POST
 * /setup/pipeline/curator-on, the same store call as the Timer screen's Save).
 */

export const TURN_ON_ACTION = "/setup/pipeline/curator-on";
export const OFF_SENTENCE = "The curator is off, so nothing new is read, written or summarised.";
const ASK_OWNER = "Ask the Engine owner to turn it on.";

const object = (v: unknown): Row => (v && typeof v === "object" && !Array.isArray(v) ? (v as Row) : {});
const count = (v: unknown): number => (Number.isFinite(Number(v)) ? Number(v) : 0);
const plural = (n: number, one: string): string => `${n.toLocaleString("en-US")} ${n === 1 ? one : `${one}s`}`;

export const curatorIsOff = (p: Row): boolean => p["curator_on"] !== true;

/** On, but no run has ever started, while items or summaries wait. */
export function curatorNeverRan(p: Row): boolean {
  if (curatorIsOff(p) || object(p["last_run"])["started_at"]) return false;
  return count(p["items_waiting"]) > 0 || count(p["summaries_pending"]) > 0;
}

/** The owner's turn-on button (no script: a plain POST form with its token). */
export const turnOnForm = (csrf: string): string =>
  `<form method="post" action="${TURN_ON_ACTION}">${hidden("csrf", csrf)}<button type="submit">Turn the curator on</button></form>`;

const turnOnOrAsk = (csrf: string | null): string => (csrf === null ? `<p>${esc(ASK_OWNER)}</p>` : turnOnForm(csrf));

/** The Curator box on the New mail alert card while the curator is off. */
export function curatorOffBox(csrf: string | null): string {
  return `<div class="tune"><span class="tune-label">Curator</span><p class="tune-value"><strong>Curator: Off</strong> <span class="needs-you">Needs you</span></p>` +
    `<p class="effect">${esc(OFF_SENTENCE)}</p>${turnOnOrAsk(csrf)}</div>`;
}

function waitingText(p: Row): string {
  return `${plural(count(p["items_waiting"]), "item")} waiting; ${plural(count(p["summaries_pending"]), "page")} waiting for a summary.`;
}

/** The red banner at the top of the Pipeline screen, or "" when all is well. */
export function curatorBanner(p: Row, csrf: string | null): string {
  if (curatorIsOff(p)) {
    return `<div class="card errors curator-off" role="alert"><p><strong>${esc(OFF_SENTENCE)}</strong> ${esc(waitingText(p))}</p>${turnOnOrAsk(csrf)}</div>`;
  }
  if (curatorNeverRan(p)) {
    return `<div class="card errors curator-off" role="alert"><p><strong>The curator is on but has not run yet.</strong> ${esc(waitingText(p))} ` +
      `Open <a href="/setup/timer">Timer</a> and press “Test the timer now”.</p></div>`;
  }
  return "";
}

/** The notice after the turn-on button worked. */
export const turnedOnNotice = (): string =>
  card(`<p><strong>The curator is on.</strong> It runs when new items arrive and every hour. To check it wakes, open <a href="/setup/timer">Timer</a> and press “Test the timer now”.</p>`);

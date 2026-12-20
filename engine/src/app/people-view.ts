import { card, esc, hidden, postForm } from "./html.js";
import type { Row } from "./store.js";

/**
 * Settings > People (0114): only people. Name, email, kind, state, whether they
 * have connected Claude, how many topics they read (linking to Who sees what)
 * and how many source rules they wrote. The topic forms are on Who sees what.
 * Pure HTML builders; every value goes through esc(); there is no script.
 */

export const PEOPLE_PAGE = 50;

const ROLE_NAMES: Readonly<Record<string, string>> = { reader: "Member", viewer: "Viewer", administrator: "Administrator", reviewer: "Member" };
const roleName = (role: unknown): string => ROLE_NAMES[String(role)] ?? String(role);
const rowsOf = (v: unknown): Row[] => (Array.isArray(v) ? (v as Row[]).filter((r) => r && typeof r === "object") : []);
const num = (v: unknown): number => (Number.isFinite(Number(v)) ? Number(v) : 0);

/**
 * The one line under a person who has not connected Claude yet, by the sign-in
 * level chosen at setup (the Sign-in screen reads the same value). No line when
 * the level was not recorded: nothing is guessed.
 */
export function signInLine(level: string | undefined, email: string): string {
  if (level === "people") {
    return `Add ${esc(email)} to the Cloudflare rule so they can sign in. <a href="/setup">Sign-in settings</a>`;
  }
  if (level === "domain") return "Can sign in now.";
  if (level === "owner") return 'Sign-in is limited to the owner. <a href="/setup">Change the level on Sign-in</a> so they can sign in.';
  return "";
}

function stateCell(p: Row, level: string | undefined): string {
  if (p["active"] !== true) return "Switched off";
  if (p["connected"] === true) return "Connected to Claude";
  const line = signInLine(level, String(p["email"] ?? ""));
  return `Has not connected Claude yet${line ? `<br><span class="hint">${line}</span>` : ""}`;
}

function switchForm(p: Row, csrf: string, self: boolean): string {
  if (self) return "";
  const off = p["active"] === true;
  return postForm("/setup/people/change", csrf, `${hidden("action", off ? "deactivate" : "reactivate")}${hidden("email", String(p["email"] ?? ""))}`, off ? "Switch off" : "Switch on");
}

export type PeopleScreen = {
  readonly overview: Row;
  readonly rulesOf: ReadonlyMap<string, number>;
  readonly csrf: string;
  readonly level: string | undefined;
  readonly selfEmail: string;
  readonly pageNo: number;
};

function pager(total: number, pageNo: number): string {
  const last = Math.max(1, Math.ceil(total / PEOPLE_PAGE));
  if (last === 1) return "";
  const prev = pageNo > 1 ? `<a href="/setup/people?p=${pageNo - 1}">Previous</a>` : "";
  const next = pageNo < last ? `<a href="/setup/people?p=${pageNo + 1}">Next</a>` : "";
  return `<p class="hint">Page ${pageNo} of ${last} ${prev} ${next}</p>`;
}

export function peopleHtml(s: PeopleScreen): string {
  const rows = rowsOf(s.overview["rows"])
    .map((p) => {
      const email = String(p["email"] ?? "");
      return `<tr><td>${esc(p["name"])}</td><td>${esc(email)}</td><td>${esc(roleName(p["role"]))}</td><td>${stateCell(p, s.level)}</td>` +
        `<td><a href="/setup/sharing?person=${encodeURIComponent(String(p["id"]))}">reads ${num(p["topics_read"])} ${num(p["topics_read"]) === 1 ? "topic" : "topics"}</a></td>` +
        `<td>${esc(s.rulesOf.get(email.toLowerCase()) ?? 0)}</td><td>${switchForm(p, s.csrf, email.toLowerCase() === s.selfEmail.toLowerCase())}</td></tr>`;
    })
    .join("");
  const agents = num(s.overview["agents"]);
  return card(`<h2>People</h2><table><thead><tr><th>Name</th><th>Email</th><th>Kind</th><th>State</th><th>Topics</th><th>Source rules</th><th></th></tr></thead><tbody>${rows}</tbody></table>${pager(num(s.overview["total"]), s.pageNo)}
<p class="hint">Topics: how many topics the person reads. Open it to see which, and to Stop or Share. Source rules: how many rules each person wrote for their own sources; their contents are theirs alone.</p>
<p class="hint">${agents} ${agents === 1 ? "agent has" : "agents have"} their own screen: <a href="/setup/agents">Agents</a>. Who reads which topic, and every share: <a href="/setup/sharing">Who sees what</a>.</p>`);
}

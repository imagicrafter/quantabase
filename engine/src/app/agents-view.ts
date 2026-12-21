import type { AgentRow } from "./agents-store.js";
import { card, esc, hidden, notice, postForm, previewBlock } from "./html.js";
import { stopForm } from "./who-sees-view.js";
import { day } from "./html.js";

/**
 * Settings > Agents, in plain words. An agent is software (not a person) that
 * reaches the Engine through Claude's tools with its own Cloudflare service
 * token. Only the last 6 characters of its client id are ever shown.
 */

export const SCOPE = "agents";
const NOT_USED_DAYS = 90;
const DAY_MS = 86_400_000;

const stale = (a: AgentRow, nowMs: number): boolean => {
  const since = Date.parse(a.lastUsedAt ?? a.addedAt ?? "");
  return Number.isFinite(since) && nowMs - since > NOT_USED_DAYS * DAY_MS;
};

/** What the agent reads, one light line each: the topic and a small Stop; then one small Share for a topic it does not read yet. */
export type AgentSharing = { readonly peopleCsrf: string; readonly topics: readonly { readonly slug: string; readonly label: string }[] };

function readsCell(a: AgentRow, sharing: AgentSharing | undefined): string {
  if (!sharing || !a.email || !a.teamTopics) {
    return a.topics.length === 0 ? '<span class="hint">nothing yet</span>' : esc(a.topics.join(", "));
  }
  const held = new Set(a.teamTopics.map((t) => t.slug));
  const lines = a.teamTopics.map((t) => `<li>${esc(t.label)} ${stopForm(sharing.peopleCsrf, a.email!, t.slug, "Stop", "agents")}</li>`).join("");
  const member = (a.memberTopics ?? 0) > 0 ? `<li class="hint">${a.memberTopics} topic${a.memberTopics === 1 ? "" : "s"} of members</li>` : "";
  const rest = sharing.topics.filter((t) => !held.has(t.slug));
  const give = rest.length === 0
    ? ""
    : `<form method="post" action="/setup/people/change" class="inline">${hidden("csrf", sharing.peopleCsrf)}${hidden("action", "grant")}${hidden("email", a.email)}${hidden("from", "agents")}${hidden("person_name", a.name)}<label class="hint" for="give_${esc(a.handle)}">Share a topic</label> <select id="give_${esc(a.handle)}" name="topic">${rest.map((t) => `<option value="${esc(t.slug)}">${esc(t.label)}</option>`).join("")}</select> <button type="submit" class="quiet">Share</button></form>`;
  const none = lines === "" && member === "" ? '<span class="hint">nothing yet</span>' : `<ul class="link-list">${lines}${member}</ul>`;
  return `${none}${give}`;
}

function row(a: AgentRow, csrf: string, nowMs: number, tz: string, sharing?: AgentSharing): string {
  const topics = readsCell(a, sharing);
  const used = a.lastUsedAt ? esc(day(a.lastUsedAt, tz)) : "never";
  const old = a.active && stale(a, nowMs) ? ` <span class="hint">not used for ${NOT_USED_DAYS} days</span>` : "";
  const button = postForm("/setup/agents/switch", csrf, `${hidden("handle", a.handle)}${hidden("to", a.active ? "off" : "on")}`, a.active ? "Switch off" : "Switch on")
    .replace('<form method="post"', '<form class="inline" method="post"')
    .replace("<p><button", "<button").replace("</button></p>", "</button>")
    .replace('<button type="submit">', `<button type="submit" class="quiet${a.active ? " warn" : ""}">`);
  return `<tr><td>${esc(a.name)}<br><span class="hint">${esc(a.handle)} &middot; token ends ${esc(a.clientTail)}</span></td>`
    + `<td>${topics}</td><td>${used}${old}</td><td>${esc(a.addedBy ?? "unknown")}</td>`
    + `<td>${a.active ? "On" : "Off"}</td><td class="row-actions">${button}</td></tr>`;
}

const STEPS = `<ol>
<li>In Cloudflare, open <strong>Zero Trust</strong>, then <strong>Access</strong>, then <strong>Service credentials</strong>, and make a <strong>service token</strong>. Keep its secret for the agent only.</li>
<li>Fill in the form here with a name, a short handle and the token's <strong>client id</strong> (it ends in <code>.access</code>). Never paste the secret.</li>
<li>Give it topics on <a href="/setup/sharing">Who sees what</a>, using the address <code>handle@agent.invalid</code>. It starts with none.</li>
<li>The agent calls your Engine's <code>/mcp</code> address with its client id and secret.</li></ol>`;

function addCard(csrf: string, typed: Readonly<Record<string, string>> = {}): string {
  const v = (k: string) => esc(typed[k] ?? "");
  const inner = `<label for="agent_name">Name</label><input type="text" id="agent_name" name="name" value="${v("name")}" required maxlength="120" autocomplete="off">
<label for="agent_handle">Handle</label><input type="text" id="agent_handle" name="handle" value="${v("handle")}" required maxlength="40" pattern="[a-z][a-z0-9-]{1,39}" autocomplete="off">
<p class="hint">2 to 40 lower-case letters, digits or dashes.</p>
<label for="agent_client">Client id</label><input type="text" id="agent_client" name="client_id" value="${v("client_id")}" required maxlength="80" autocomplete="off">`;
  return card(`<h2>Add an agent</h2>${STEPS}${postForm("/setup/agents/add", csrf, inner, "Check this agent")}`);
}

export function listBody(rows: readonly AgentRow[], csrf: string, nowMs: number, tz: string, flash = "", errors: readonly string[] = [], typed?: Readonly<Record<string, string>>, sharing?: AgentSharing): string {
  const lead = `<p>An agent is a piece of software, not a person, that reads your library through Claude's tools with its own login. Each one has its own name, a person answers for it, and you can switch it off at once.</p>`;
  const flashHtml = flash ? notice("ok", flash) : "";
  const errorHtml = errors.map((e) => notice("error", e)).join("");
  const table = rows.length === 0
    ? card(`${lead}<p>No agents yet. Add one below.</p>`)
    : card(`${lead}<table><thead><tr><th>Agent</th><th>Can read</th><th>Last used</th><th>Answers for it</th><th>State</th><th></th></tr></thead><tbody>${rows.map((a) => row(a, csrf, nowMs, tz, sharing)).join("")}</tbody></table>
<p class="hint">Switching off stops it at once and keeps its topics; switching on gives back exactly those. An agent is never deleted, so its history stays readable.</p>`);
  return `${flashHtml}${errorHtml}${table}${addCard(csrf, typed)}`;
}

/** What adding would do, and the one button that adds exactly that. */
export function addPreviewBody(csrf: string, form: Readonly<Record<string, string>>, preview: string, code: string): string {
  const fields = ["name", "handle", "client_id"].map((k) => hidden(k, form[k] ?? "")).join("");
  return card(`<h2>Check this agent</h2>${previewBlock(preview)}`)
    + card(postForm("/setup/agents/add", csrf, `${fields}${hidden("confirm_code", code)}`, "Yes, add this agent") + '<p><a href="/setup/agents">No, go back</a></p><p class="hint">The confirmation works once, for this exact agent, for 10 minutes.</p>');
}

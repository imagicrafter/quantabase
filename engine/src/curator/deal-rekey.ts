import type { Patch } from "../entities/sections.js";
import type { Plan, PlannedNewPage, PlannedUpdate } from "./output.js";

/**
 * A page key renamed inside one plan (rc.13: a deal moved from a partner to
 * its paying client gets the client's key). Every reference the plan makes
 * to the old key follows: "related" lists, key fields and [[old key]] links
 * in new text. A replace-line's "old" is the page's existing text and is
 * never changed. Keys compare without case. Pure.
 */

const same = (a: string, b: string): boolean => a.trim().toLowerCase() === b.trim().toLowerCase();
const escape = (s: string): string => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

function relinked(text: string, from: string, to: string): string {
  return text.replace(new RegExp(`\\[\\[\\s*${escape(from)}\\s*((?:\\|[^\\]]*)?)\\]\\]`, "gi"), (_m, label: string) => `[[${to}${label}]]`);
}

const keys = (list: readonly string[], from: string, to: string): string[] => list.map((k) => (same(k, from) ? to : k));

function fields<V>(f: Readonly<Record<string, V>>, from: string, to: string): Record<string, V | string> {
  return Object.fromEntries(Object.entries(f).map(([k, v]) => [k, typeof v === "string" && same(v, from) ? to : v]));
}

function patch(p: Patch, from: string, to: string): Patch {
  switch (p.op) {
    case "append-bullet":
    case "append-paragraph":
      return { ...p, text: relinked(p.text, from, to) };
    case "replace-line":
      return { ...p, new: relinked(p.new, from, to) };
    case "new-section-after":
      return p.text === undefined ? p : { ...p, text: relinked(p.text, from, to) };
  }
}

function newPage(n: PlannedNewPage, from: string, to: string): PlannedNewPage {
  return {
    ...n,
    key: same(n.key, from) ? to : n.key,
    related: keys(n.related, from, to),
    fields: fields(n.fields, from, to),
    sections: n.sections.map((s) => ({ ...s, text: relinked(s.text, from, to) })),
  };
}

function update(u: PlannedUpdate, from: string, to: string): PlannedUpdate {
  return { ...u, related: keys(u.related, from, to), fields: fields(u.fields, from, to), patches: u.patches.map((p) => patch(p, from, to)) };
}

export function renameKey(plan: Plan, from: string, to: string): Plan {
  if (same(from, to)) return plan;
  return { ...plan, newPages: plan.newPages.map((n) => newPage(n, from, to)), updates: plan.updates.map((u) => update(u, from, to)) };
}

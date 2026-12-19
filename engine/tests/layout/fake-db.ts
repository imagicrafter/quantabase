import { AppDeniedError, AppInputError } from "../../src/app/store.js";
import type { LayoutRpc } from "../../src/entities/layout-service.js";

/** An in-memory stand-in for migrations 0106/0107: versions, owner only, stale refusal. Fiction only. */

export type FakeVersion = { version: number; layout: unknown; house_style: string; note: string; by: string; at: string };

export function fakeLayoutDb(opts: { owner?: boolean; usage?: { drawers?: Record<string, number>; fields?: Record<string, string[]> } } = {}) {
  const versions: FakeVersion[] = [];
  const calls: { call: string; args: Record<string, unknown> }[] = [];
  const state = { owner: opts.owner ?? true };
  const latest = () => versions[versions.length - 1];
  const store = (layout: unknown, style: string | null, expected: unknown, note: string): { version: number; changed: boolean } => {
    if ((latest()?.version ?? 0) !== expected) throw new AppInputError("The layout changed since you opened it. Reload and try again.");
    const same = latest() && JSON.stringify(latest()?.layout) === JSON.stringify(layout) && latest()?.house_style === (style ?? latest()?.house_style ?? "");
    if (same) return { version: latest()?.version ?? 0, changed: false };
    const version = (latest()?.version ?? 0) + 1;
    versions.push({ version, layout, house_style: style ?? latest()?.house_style ?? "", note, by: "ona@quillhaven.example", at: `2026-12-18T10:0${version}:00Z` });
    return { version, changed: true };
  };
  const rpc: LayoutRpc = async (call, a) => {
    calls.push({ call, args: a });
    switch (call) {
      case "get":
        return {
          version: latest()?.version ?? 0, overlay: latest()?.layout ?? {}, house_style: latest()?.house_style ?? "", is_owner: state.owner,
          history: [...versions].reverse().map((v) => ({ version: v.version, at: v.at, by: v.by, note: v.note })),
        };
      case "usage": return { drawers: opts.usage?.drawers ?? {}, fields: opts.usage?.fields ?? {} };
      case "version": {
        const v = versions.find((x) => x.version === a["version"]);
        if (!v) throw new AppInputError("no such layout version");
        return { version: v.version, overlay: v.layout, house_style: v.house_style };
      }
      case "apply":
        if (!state.owner) throw new AppDeniedError("not allowed");
        return store(a["layout"], (a["house_style"] as string | null) ?? null, a["expected_version"], String(a["note"] ?? ""));
      case "restore": {
        if (!state.owner) throw new AppDeniedError("not allowed");
        const v = versions.find((x) => x.version === a["version"]);
        if (!v) throw new AppInputError("no such layout version");
        return store(v.layout, v.house_style, a["expected_version"], `restored from version ${v.version}`);
      }
    }
  };
  return { rpc, versions, calls, state, latest };
}

import { describe, expect, it, vi } from "vitest";
import { MEMBERS_SUFFIX } from "../../src/curator/member-filer.js";
import { buildFindPrompt, parseFindReply, runFinds } from "../../src/curator/member-find.js";
import type { MemberFind, MemberFindPage } from "../../src/curator/store.js";

// Fiction only.
const FIND: MemberFind = { id: "f1", topic: "t-ona-clients", name: "Clients", description: "Ona's client work", limit: 60 };
const pages = (n: number, from = 0): MemberFindPage[] =>
  Array.from({ length: n }, (_, i) => ({ id: `p${from + i + 1}`, drawer: "notes", title: `Page ${from + i + 1}`, description: "", text: "About Acme." }));
const answer = (fits: number[]) => ({ complete: vi.fn().mockResolvedValue({ text: JSON.stringify({ fits }), finish: "stop", inputTokens: 1000, outputTokens: 20 }) });

function store(find: MemberFind | null, batches: MemberFindPage[][]) {
  const queue = [...batches];
  let given = false;
  return {
    memberFindNext: vi.fn(async () => (given ? null : ((given = true), find))),
    memberFindPages: vi.fn(async () => queue.shift() ?? []),
    memberFindFinish: vi.fn(async () => undefined),
  };
}

describe("the find prompt and reply", () => {
  it("shows the topic and only the pages handed over; quotes page text as data", () => {
    const p = buildFindPrompt(FIND, pages(2), "0123abcd");
    expect(p).toContain("Clients");
    expect(p).toContain("PAGE 2");
    expect(p).toContain("they see the list and decide");
  });

  it("keeps numbers inside the batch, each once; unreadable answers name nothing", () => {
    expect(parseFindReply(JSON.stringify({ fits: [1, 3, 3, 9, 0, -1] }), 3)).toEqual([1, 3]);
    expect(parseFindReply("not json", 3)).toEqual([]);
    expect(parseFindReply(JSON.stringify({ fits: "all" }), 3)).toEqual([]);
  });
});

describe("runFinds", () => {
  it("reads a find in batches and hands back the page ids that fit, nothing else", async () => {
    const s = store(FIND, [pages(25), pages(10, 25)]);
    const m = answer([1, 2]);
    const r = await runFinds(s, m, "cheap", () => false);
    expect(r.finds).toBe(1);
    expect(r.pages).toBe(35);
    expect(s.memberFindFinish).toHaveBeenNthCalledWith(1, "f1", ["p1", "p2"], 25, false);
    expect(s.memberFindFinish).toHaveBeenNthCalledWith(2, "f1", ["p26", "p27"], 10, true);
    expect(Object.keys(r.usage)).toEqual(["cheap" + MEMBERS_SUFFIX]);
  });

  it("an empty list finishes the find at once with no model call", async () => {
    const s = store(FIND, []);
    const m = answer([]);
    await runFinds(s, m, "cheap", () => false);
    expect(m.complete).not.toHaveBeenCalled();
    expect(s.memberFindFinish).toHaveBeenCalledWith("f1", [], 0, true);
  });

  it("no waiting find means no model call; a run that is over asks for nothing", async () => {
    const none = store(null, []);
    expect((await runFinds(none, answer([]), "cheap", () => false)).finds).toBe(0);
    const over = store(FIND, [pages(3)]);
    expect((await runFinds(over, answer([]), "cheap", () => true)).finds).toBe(0);
    expect(over.memberFindNext).not.toHaveBeenCalled();
  });

  it("a failed call ends that find with a plain error the person can see", async () => {
    const s = store(FIND, [pages(3)]);
    const m = { complete: vi.fn().mockRejectedValue(new Error("boom with detail")) };
    await runFinds(s, m, "cheap", () => false);
    expect(s.memberFindFinish).toHaveBeenCalledWith("f1", [], 0, true, "The search did not finish. Try again.");
  });

  it("a cut-off answer is an error, not a list", async () => {
    const s = store(FIND, [pages(3)]);
    const m = { complete: vi.fn().mockResolvedValue({ text: "{", finish: "length", inputTokens: 1, outputTokens: 1 }) };
    await runFinds(s, m, "cheap", () => false);
    expect(s.memberFindFinish).toHaveBeenCalledWith("f1", [], 0, true, "The search did not finish. Try again.");
  });

  it("stops at the per-run call cap and leaves the find leased for the next run", async () => {
    const s = store(FIND, [pages(25), pages(25, 25), pages(10, 50)]);
    const r = await runFinds(s, answer([]), "cheap", () => false, 1);
    expect(r.pages).toBe(25);
    expect(s.memberFindFinish).toHaveBeenCalledTimes(1);
  });
});

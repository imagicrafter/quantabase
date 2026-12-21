import { expectNoRetiredWords } from "./words.js";
import { describe, expect, it } from "vitest";
import { Hono } from "hono";
import { shown } from "../shown.js";
import { makeOwnerRoutes } from "../../src/app/owner-routes.js";
import { whoReads } from "../../src/app/sharing-find-view.js";
import { stoppedLine } from "../../src/app/sharing-find-view.js";
import { viewerMayOpen } from "../../src/app/viewer-gate.js";
import type { Row } from "../../src/app/store.js";
import { ASSERT, client, createScreens, csrfIn } from "./fakes.js";

// Fiction only.
const SLUG = "t-0123456789ab";
const P1 = "11111111-1111-4111-8111-111111111111";
const P2 = "22222222-2222-4222-8222-222222222222";
const P3 = "33333333-3333-4333-8333-333333333333";
const FIND = "99999999-9999-4999-8999-999999999999";
const row = (id: string, title: string): Row => ({ id, title, drawer: "notes", updated_at: "2026-12-01T00:00:00Z" });

type State = { status: string; rows?: Row[]; error?: string };

function world(state: State, over: { shared?: string[] } = {}) {
  const base = createScreens();
  const calls: { fn: string; args: unknown[] }[] = [];
  const rec = (fn: string, ...a: unknown[]) => { calls.push({ fn, args: a }); };
  const store = {
    ...base.fake.store,
    topicNames: async () => ({ [SLUG]: "Clients <b>" }),
    myTopics: async () => ({
      can_manage: true,
      topics: [{ topic: SLUG, name: "Clients <b>", description: "", pages: 3, shared: 1, waiting: 2, not_shared: 0, stopped: 2, shared_with: over.shared ?? [] }],
    }),
    sharedTopics: async () => [],
    findTopicPages: async (...a: unknown[]) => { rec("find", ...a); return { find: FIND, pages_to_read: 40 }; },
    findTopicState: async () => ({ pages_read: 10, pages_to_read: 40, find: FIND, ...state }),
    findTopicCancel: async (...a: unknown[]) => { rec("cancel", ...a); return true; },
    topicPagesPreview: async (...a: unknown[]) => {
      rec("preview", ...a);
      return {
        who: ["Bea", "Dan"], ok: [row(P1, "Plan <i>"), row(P2, "Notes")], already: 1,
        blocked: [{ ...row(P3, "Private memo"), reason: "It is a private page." }], others: [row("44444444-4444-4444-8444-444444444444", "Side page")],
      };
    },
    topicPagesApply: async (...a: unknown[]) => {
      rec("apply", ...a);
      return { shared: 2, failed: [{ id: P3, title: "Private memo", reason: "It is a private page." }] };
    },
  } as unknown as typeof base.deps.store;
  const deps = { ...base.deps, store } as typeof base.deps;
  const app = new Hono();
  app.route("/app", makeOwnerRoutes(() => deps));
  return { calls, http: client(app) };
}

const text = (r: Response) => r.text();
const csrf = async (w: ReturnType<typeof world>) => csrfIn(await text(await w.http.get("/app/sharing", ASSERT.reader)));

describe("Find pages for this topic", () => {
  it("offers the button and the 'stopped' line on a topic card, with the rule hint", async () => {
    const html = shown(await text(await world({ status: "none" }).http.get("/app/sharing", ASSERT.reader)));
    expect(html).toContain("Find pages for this topic");
    expect(html).toContain("3 pages, 1 shared, 2 waiting for your yes");
    expect(html).toContain("2 pages stopped being shared since new sources arrived.");
    expect(html).toContain("To keep a shared page shared when new mail arrives, <a href=\"/app/sources\">add a source rule</a> that puts that mail in this topic. New pages always wait for your yes.");
    expect(stoppedLine(SLUG, 0)).toBe("");
  });

  it("says what it will do before anything runs, then asks only on a post", async () => {
    const w = world({ status: "none" });
    const page = shown(await text(await w.http.get(`/app/sharing/${SLUG}/find`, ASSERT.reader)));
    expect(page).toContain("Nothing is filed until you say yes.");
    expect(w.calls).toEqual([]);
    const res = await w.http.post(`/app/sharing/${SLUG}/find`, { csrf: await csrf(w) }, ASSERT.reader);
    expect(res.status).toBe(303);
    expect(w.calls.map((c) => c.fn)).toEqual(["find"]);
    expect((await w.http.post(`/app/sharing/${SLUG}/find`, { csrf: "bad" }, ASSERT.reader)).status).toBe(403);
  });

  it("shows waiting, error and done states", async () => {
    expect(shown(await text(await world({ status: "running" }).http.get(`/app/sharing/${SLUG}/find`, ASSERT.reader)))).toContain("10 of 40 pages read so far.");
    expect(shown(await text(await world({ status: "error", error: "It broke" }).http.get(`/app/sharing/${SLUG}/find`, ASSERT.reader)))).toContain("The search did not finish: It broke.");
    const done = await text(await world({ status: "done", rows: [row(P1, "Plan <i>"), row(P2, "Notes")] }).http.get(`/app/sharing/${SLUG}/find`, ASSERT.reader));
    expect(shown(done)).toContain("2 pages may belong in");
    expect(done).toContain(`name="p_${P1}" value="1" checked`);
    expect(done).toContain(`name="p_${P2}" value="1" checked`);
    expect(done).not.toContain("Plan <i>");
    expect(done).toContain("Plan &lt;i&gt;");
  });

  it("the confirm step names who reads them, lists blocked pages with the reason, and the side-effect pages", async () => {
    const w = world({ status: "none" }, { shared: ["x"] });
    const res = await w.http.post(`/app/sharing/${SLUG}/review`, { csrf: await csrf(w), find: FIND, [`p_${P1}`]: "1", [`p_${P2}`]: "1", p_nope: "1" }, ASSERT.reader);
    const page = await text(res);
    const words = shown(page);
    expect(words).toContain("Bea and Dan, who this topic is shared with, will be able to read 2 pages right away.");
    expect(words).toContain("1 page is already shared.");
    expect(words).toContain("Also waiting for your yes");
    expect(words).toContain("Side page");
    expect(words).toContain("Private memo</a> <span class=\"hint\">notes · It is a private page.</span>");
    expect(words).toContain("Yes, put 2 pages in the topic");
    expect(w.calls.find((c) => c.fn === "preview")?.args.slice(1, 3)).toEqual([SLUG, [P1, P2]]);
    expect(page).not.toContain('name="x_');
    expect(words).toContain("will not be shared");
    expect(w.calls.some((c) => c.fn === "apply")).toBe(false);
  });

  it("says 'Only you for now' when nobody holds the topic", () => {
    expect(whoReads([])).toBe("Only you for now");
    expect(whoReads(["Bea"])).toBe("Bea, who this topic is shared with");
  });

  it("the yes sends the ticked pages and the find, nothing else", async () => {
    const w = world({ status: "none" });
    const done = await w.http.post(`/app/sharing/${SLUG}/put`, { csrf: await csrf(w), find: FIND, [`p_${P1}`]: "1", [`x_${P2}`]: "1" }, ASSERT.reader);
    expect(shown(await text(done))).toContain("2 pages put in");
    expect(w.calls.find((c) => c.fn === "apply")?.args.slice(1)).toEqual([SLUG, [P1], FIND]);
    expect((await w.http.post(`/app/sharing/${SLUG}/put`, { csrf: await csrf(w) }, ASSERT.reader)).status).toBe(400);
  });

  it("refuses a Viewer and a topic that is not yours", async () => {
    for (const tail of ["find", "find/cancel", "review", "put"]) expect(viewerMayOpen("POST", `/app/sharing/${SLUG}/${tail}`)).toBe(false);
    expect(viewerMayOpen("GET", `/app/sharing/${SLUG}/find`)).toBe(false);
    const w = world({ status: "none" });
    expect((await w.http.get("/app/sharing/t-ffffffffffff/find", ASSERT.reader)).status).toBe(404);
  });
});

describe("no retired words or slugs on Find", () => {
  it("none, running, done and error", async () => {
    for (const status of ["none", "running", "done", "error"]) {
      const res = await world({ status, rows: [row(P1, "Plan"), row(P2, "Notes")], error: "It broke" }).http.get(`/app/sharing/${SLUG}/find`, ASSERT.reader);
      expect(res.status).toBe(200);
      expectNoRetiredWords(await res.text(), `find ${status}`);
    }
    const w = world({ status: "done", rows: [row(P1, "Plan")] });
    const csrf = csrfIn(await (await w.http.get("/app/sharing", ASSERT.reader)).text());
    const review = await w.http.post(`/app/sharing/${SLUG}/review`, { csrf, [`p_${P1}`]: "1" }, ASSERT.reader);
    expectNoRetiredWords(await review.text(), "find review");
    const put = await w.http.post(`/app/sharing/${SLUG}/put`, { csrf, [`p_${P1}`]: "1" }, ASSERT.reader);
    expectNoRetiredWords(await put.text(), "find done");
  });
});

import { beforeEach, describe, expect, it, vi } from "vitest";

const rpcMock = vi.fn();

vi.mock("../../src/db.js", () => ({
  db: () => ({ rpc: (fn: string, args: unknown) => ({ abortSignal: () => rpcMock(fn, args) }) }),
}));

const { liveStore, AppDeniedError } = await import("../../src/app/store.js");

const VIC = "vic@example.com";
const ID = "11111111-1111-4111-8111-111111111111";
const REFUSED = { data: null, error: { code: "42501", message: "A viewer can read only." } };

beforeEach(() => {
  rpcMock.mockReset();
  rpcMock.mockResolvedValue(REFUSED);
});

// The database refuses a viewer by itself (supabase/tests/viewer_role_test.sql
// calls every write function as a viewer). These calls go straight to the
// store, NOT through the /app gate: the refusal still comes, and the person
// sees the plain sentence.
describe("a viewer's write, straight to the store, is refused by the database", () => {
  const families: readonly [string, string, () => Promise<unknown>][] = [
    ["page: save", "app_page_save", () => liveStore.savePage(VIC, { id: ID, title: "x" }, null)],
    ["page: pin", "app_page_pin", () => liveStore.pin(VIC, ID, true)],
    ["page: mark as checked", "app_page_mark_reviewed", () => liveStore.markReviewed(VIC, ID)],
    ["share: share via tag", "app_page_share_via_tag", () => liveStore.shareViaTag(VIC, ID, "team", [])],
    ["review: decide", "app_review_decide", () => liveStore.decide(VIC, ID, true)],
    ["source: add an account", "app_source_account_add", () => liveStore.addSourceAccount(VIC, "gmail", "vic@example.com")],
  ];

  for (const [label, fn, call] of families) {
    it(`${label} (${fn})`, async () => {
      await expect(call()).rejects.toMatchObject({ name: expect.any(String), message: "A viewer can read only." });
      await expect(call()).rejects.toBeInstanceOf(AppDeniedError);
      expect(rpcMock.mock.calls[0]?.[0]).toBe(fn);
      expect(rpcMock.mock.calls[0]?.[1]).toMatchObject({ p_email: VIC });
    });
  }
});

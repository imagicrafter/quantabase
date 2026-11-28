import { describe, it, expect } from "vitest";
import { createDoApi, DoApiError } from "../../src/app/do-api.js";

// Synthetic values only, built from pieces so secret scanners do not flag them.
const FAKE_TOKEN = ["dop", "v1", "f".repeat(64)].join("_");
const APP_ID = "0f1e2d3c-4b5a-4968-8776-655443322110";
const FAKE_PW = ["fake", "pw", "123"].join("-");
const FAKE_URI = `postgresql://postgres.abcdefghij0123456789:${FAKE_PW}@aws-0-us-east-1.pooler.supabase.com:5432/postgres`;

type Call = { method: string; url: string; auth: string | null; body: string };

function fakeDo(answer: (call: Call) => Response) {
  const calls: Call[] = [];
  const fetch = async (url: string, init: RequestInit) => {
    const headers = new Headers(init.headers as HeadersInit);
    const call = { method: init.method ?? "GET", url, auth: headers.get("authorization"), body: typeof init.body === "string" ? init.body : "" };
    calls.push(call);
    return answer(call);
  };
  return { fetch, calls };
}

const json = (data: unknown, status = 200) => new Response(JSON.stringify(data), { status, headers: { "content-type": "application/json" } });

describe("createDoApi", () => {
  it("reads one app's spec and writes it back, to this app only, with the token as a bearer", async () => {
    const spec = { name: "qb", services: [{ name: "web" }] };
    const f = fakeDo((c) => (c.method === "GET" ? json({ app: { id: APP_ID, spec } }) : json({ app: { id: APP_ID, pending_deployment: { id: "dep-1" } } })));
    const api = createDoApi(FAKE_TOKEN, APP_ID, f.fetch);
    expect(await api.getSpec()).toEqual(spec);
    const out = await api.putSpec({ ...spec, jobs: [] });
    expect(out.deploymentId).toBe("dep-1");
    expect(f.calls.map((c) => [c.method, c.url])).toEqual([
      ["GET", `https://api.digitalocean.com/v2/apps/${APP_ID}`],
      ["PUT", `https://api.digitalocean.com/v2/apps/${APP_ID}`],
    ]);
    expect(f.calls.every((c) => c.auth === `Bearer ${FAKE_TOKEN}`)).toBe(true);
    expect(JSON.parse(f.calls[1]?.body ?? "{}")).toEqual({ spec: { ...spec, jobs: [] } });
  });

  it("refuses a malformed token or app id before calling anyone", () => {
    expect(() => createDoApi("short", APP_ID, fakeDo(() => json({})).fetch)).toThrow(DoApiError);
    expect(() => createDoApi(FAKE_TOKEN, "not-a-uuid", fakeDo(() => json({})).fetch)).toThrow(DoApiError);
  });

  it.each([
    [401, /refused the token/],
    [403, /app:read and app:update/],
    [404, /no app with this id/i],
    [429, /too many requests/i],
    [500, /HTTP 500/],
  ])("explains HTTP %i plainly, without the token", async (status, text) => {
    const f = fakeDo(() => json({ id: "x", message: `bad thing ${FAKE_TOKEN}` }, status));
    const err = await createDoApi(FAKE_TOKEN, APP_ID, f.fetch).getSpec().catch((e: unknown) => e);
    expect(err).toBeInstanceOf(DoApiError);
    expect((err as Error).message).toMatch(text);
    expect((err as Error).message).not.toContain(FAKE_TOKEN);
  });

  it("a refused spec says why, without echoing the token, the connection string or the password", async () => {
    const f = fakeDo(() => json({ id: "unprocessable_entity", message: `invalid spec: ${FAKE_URI} ${FAKE_TOKEN}` }, 422));
    const err = (await createDoApi(FAKE_TOKEN, APP_ID, f.fetch).putSpec({}, [FAKE_URI, FAKE_PW]).catch((e: unknown) => e)) as Error;
    expect(err.message).toMatch(/did not accept/);
    expect(err.message).not.toContain(FAKE_TOKEN);
    expect(err.message).not.toContain(FAKE_PW);
  });

  it("a network failure is plain too", async () => {
    const api = createDoApi(FAKE_TOKEN, APP_ID, async () => {
      throw new Error(`ECONNRESET ${FAKE_TOKEN}`);
    });
    const err = (await api.getSpec().catch((e: unknown) => e)) as Error;
    expect(err.message).toMatch(/did not answer/);
    expect(err.message).not.toContain(FAKE_TOKEN);
  });

  it("an answer without a spec is an error, not an empty spec", async () => {
    const api = createDoApi(FAKE_TOKEN, APP_ID, fakeDo(() => json({ app: { id: APP_ID } })).fetch);
    await expect(api.getSpec()).rejects.toThrow(/no app spec/i);
  });
});

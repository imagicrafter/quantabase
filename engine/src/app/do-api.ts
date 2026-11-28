/**
 * A small client for DigitalOcean's App Platform API, for one thing only:
 * reading this app's spec and writing it back (auto-update-routes.ts).
 *
 * THE TOKEN is typed into the Database screen, used for this one request and
 * goes nowhere else: not into a log line, a page or the database. Error text
 * that comes back is cut short, with the token and any other secret the
 * caller names removed, before it is shown.
 *
 * ONE APP: the client is pinned to this app's id (APP_ID); nothing else can
 * be reached through it.
 */

export const DO_API = "https://api.digitalocean.com";
export const DO_API_HOST = "api.digitalocean.com";
const TIMEOUT_MS = 60_000;
const APP_ID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const TOKEN_PATTERN = /^[A-Za-z0-9_-]{20,200}$/;

export type FetchLike = (url: string, init: RequestInit) => Promise<Response>;

export class DoApiError extends Error {
  constructor(
    readonly status: number,
    message: string,
  ) {
    super(message);
    this.name = "DoApiError";
  }
}

export type DoApi = {
  readonly getSpec: () => Promise<Record<string, unknown>>;
  /** `hide`: more secrets to cut out of an error (the connection string, the password). */
  readonly putSpec: (spec: Record<string, unknown>, hide?: readonly string[]) => Promise<{ readonly deploymentId: string | null }>;
};

function scrub(text: string, secrets: readonly string[]): string {
  return secrets
    .filter((s) => s.length >= 6)
    .reduce((t, s) => t.split(s).join("[redacted]").split(encodeURIComponent(s)).join("[redacted]"), text.slice(0, 600))
    .slice(0, 300);
}

function explain(status: number, said: string): DoApiError {
  if (status === 401) return new DoApiError(401, "DigitalOcean refused the token. Check you copied all of it and that it has not expired or been deleted.");
  if (status === 403) return new DoApiError(403, "DigitalOcean says this token may not do that. It needs the app:read and app:update scopes (or full access).");
  if (status === 404) return new DoApiError(404, "DigitalOcean has no app with this id for this token's team. Was the token made in the team that owns this app?");
  if (status === 429) return new DoApiError(429, "DigitalOcean says too many requests. Wait a minute, then try again.");
  if (status === 400 || status === 422) {
    return new DoApiError(status, `DigitalOcean did not accept the change${said ? `: ${said}` : "."} Nothing was changed.`);
  }
  return new DoApiError(status, `DigitalOcean answered HTTP ${status}${said ? `: ${said}` : ""}. Try again later.`);
}

const asObject = (v: unknown): Record<string, unknown> | null =>
  v !== null && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : null;

export function createDoApi(token: string, appId: string, fetchFn: FetchLike): DoApi {
  if (!TOKEN_PATTERN.test(token)) {
    throw new DoApiError(400, "That does not look like a DigitalOcean API token. Paste the whole token and nothing else.");
  }
  if (!APP_ID_PATTERN.test(appId)) throw new DoApiError(400, "This app's DigitalOcean id is not known.");
  const url = `${DO_API}/v2/apps/${appId}`;

  const call = async (method: "GET" | "PUT", body: string | undefined, hide: readonly string[]): Promise<Record<string, unknown>> => {
    const headers: Record<string, string> = { Authorization: `Bearer ${token}` };
    if (body !== undefined) headers["Content-Type"] = "application/json";
    let res: Response;
    try {
      res = await fetchFn(url, { method, headers, body, signal: AbortSignal.timeout(TIMEOUT_MS) });
    } catch {
      throw new DoApiError(502, "DigitalOcean did not answer. Try again in a minute.");
    }
    const text = await res.text();
    let data: Record<string, unknown> = {};
    try {
      data = asObject(text ? JSON.parse(text) : {}) ?? {};
    } catch {
      data = {};
    }
    if (res.ok) return data;
    throw explain(res.status, scrub(String(data["message"] ?? ""), [token, ...hide]));
  };

  return {
    getSpec: async () => {
      const spec = asObject(asObject((await call("GET", undefined, []))["app"])?.["spec"]);
      if (!spec) throw new DoApiError(502, "DigitalOcean answered with no app spec.");
      return spec;
    },
    putSpec: async (spec, hide = []) => {
      const app = asObject((await call("PUT", JSON.stringify({ spec }), hide))["app"]);
      const dep = asObject(app?.["pending_deployment"]) ?? asObject(app?.["in_progress_deployment"]);
      const id = dep?.["id"];
      return { deploymentId: typeof id === "string" ? id : null };
    },
  };
}

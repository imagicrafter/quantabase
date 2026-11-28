/**
 * The three Supabase values the Engine cannot start without, checked BEFORE
 * env.ts is loaded (env.ts throws on a bad value, and a crash at boot makes
 * DigitalOcean restart the app in a loop with nothing on screen).
 *
 * The "Deploy to DigitalOcean" form shows an input box only for a variable
 * that has a value in .do/deploy.template.yaml, so the template ships the
 * placeholders below. An app whose values are missing, still a placeholder
 * or plainly wrong starts anyway and serves one "Almost there" page that
 * says which values to add and where to find them. /health answers 200 so
 * the platform keeps the app up while the owner fixes it.
 *
 * The page never shows a value, only the variable names.
 */

export const REQUIRED_KEYS = ["SUPABASE_URL", "SUPABASE_ANON_KEY", "SUPABASE_JWT_SECRET"] as const;
export type RequiredKey = (typeof REQUIRED_KEYS)[number];

/** What .do/deploy.template.yaml ships in each box. Kept in step by scripts/kbe/tests/test_deploy_button.py. */
export const PLACEHOLDERS: Readonly<Record<RequiredKey, string>> = {
  SUPABASE_URL: "PASTE_SUPABASE_PROJECT_URL_HERE",
  SUPABASE_ANON_KEY: "PASTE_SUPABASE_ANON_KEY_HERE",
  SUPABASE_JWT_SECRET: "PASTE_SUPABASE_JWT_SECRET_HERE",
};

const WHERE: Readonly<Record<RequiredKey, string>> = {
  SUPABASE_URL: "Supabase dashboard → Project Settings → Data API → Project URL (https://….supabase.co)",
  SUPABASE_ANON_KEY: "Supabase dashboard → Project Settings → API Keys → anon public key",
  SUPABASE_JWT_SECRET: "Supabase dashboard → Project Settings → JWT Keys → Legacy JWT secret",
};

export type EnvGap = {
  readonly key: RequiredKey;
  readonly problem: "missing" | "placeholder" | "invalid";
  readonly where: string;
};

function isUrl(v: string): boolean {
  try {
    const u = new URL(v);
    return u.protocol === "https:" || u.protocol === "http:";
  } catch {
    return false;
  }
}

/** The same lower bounds env.ts enforces. */
const VALID: Readonly<Record<RequiredKey, (v: string) => boolean>> = {
  SUPABASE_URL: isUrl,
  SUPABASE_ANON_KEY: (v) => v.length >= 20,
  SUPABASE_JWT_SECRET: (v) => v.length >= 32,
};

const looksLikePlaceholder = (key: RequiredKey, v: string): boolean =>
  v === PLACEHOLDERS[key] || /^PASTE_[A-Z_]*_HERE$/.test(v) || /^<[^>]*>$/.test(v);

/** The required values that are missing, placeholders or plainly wrong, in a fixed order. */
export function envGaps(values: Readonly<Record<string, string | undefined>>): readonly EnvGap[] {
  return REQUIRED_KEYS.flatMap((key): EnvGap[] => {
    const v = (values[key] ?? "").trim();
    const where = WHERE[key];
    if (!v) return [{ key, problem: "missing", where }];
    if (looksLikePlaceholder(key, v)) return [{ key, problem: "placeholder", where }];
    if (!VALID[key](v)) return [{ key, problem: "invalid", where }];
    return [];
  });
}

const PROBLEM: Readonly<Record<EnvGap["problem"], string>> = {
  missing: "not set",
  placeholder: "still the placeholder",
  invalid: "does not look right",
};

const esc = (s: string): string =>
  s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");

export function almostTherePage(gaps: readonly EnvGap[]): string {
  const one = gaps.length === 1;
  const items = gaps
    .map((g) => `<li><code>${esc(g.key)}</code> (${PROBLEM[g.problem]})<br><small>${esc(g.where)}</small></li>`)
    .join("\n");
  return `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Almost there</title>
<style>body{font-family:system-ui,sans-serif;max-width:40rem;margin:3rem auto;padding:0 1rem;line-height:1.5}code{font-weight:600}li{margin:.75rem 0}small{color:#555}</style>
</head><body>
<h1>Almost there</h1>
<p>Your Engine is running, but it needs ${one ? "this value" : `these ${gaps.length} values`} from Supabase before it can start:</p>
<ol>
${items}
</ol>
<p>Add ${one ? "it" : "them"} in DigitalOcean: open this app, then <strong>Settings → Environment Variables</strong>, put each value in place of the placeholder, save, and let the app redeploy (or choose <strong>Actions → Force Rebuild and Deploy</strong>).</p>
<p>Then open this address again. The next step shows a one-time code in the app's Runtime Logs.</p>
</body></html>`;
}

export type BootReply = { readonly status: number; readonly type: string; readonly body: string };

/** One answer per request while the values are missing: /health passes, everything else gets the page. */
export function makeAlmostThereHandler(gaps: readonly EnvGap[]): (method: string, path: string) => BootReply {
  const page = almostTherePage(gaps);
  const health = JSON.stringify({ ok: true, setup: "env_missing", missing: gaps.map((g) => g.key) });
  return (_method, path) =>
    path === "/health"
      ? { status: 200, type: "application/json", body: health }
      : { status: 503, type: "text/html; charset=utf-8", body: page };
}

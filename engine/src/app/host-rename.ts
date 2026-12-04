import { esc } from "../status/page.js";
import { isHostname } from "../setup/inputs.js";

/**
 * Renaming the Engine's hostname after sign-in is set up breaks sign-in
 * without a word: the Cloudflare applications, the stored host and the Host
 * check all still name the old address. This module notices a different
 * hostname and says how to move sign-in to it.
 *
 * Three signals, any one is enough:
 *   - a request arrived on a hostname that is not the stored one and not the
 *     platform's own (*.ondigitalocean.app); DigitalOcean's edge routes only
 *     hostnames listed on the app, so such a request means the app has it;
 *   - the config names a connector address on another hostname;
 *   - the stored connector address (resource URL) is on another hostname.
 *
 * The request log lives in this process only (a few hostnames, a day).
 */

const KEEP = 5;
const WINDOW_MS = 24 * 3600_000;

export function isPlatformHost(host: string): boolean {
  const h = host.toLowerCase();
  return h === "localhost" || h.startsWith("127.") || h.endsWith(".ondigitalocean.app");
}

export type HostLog = {
  readonly note: (host: string) => void;
  /** Foreign hostnames seen in the last day, newest first. */
  readonly recent: () => readonly string[];
};

export function createHostLog(now: () => number = Date.now): HostLog {
  let entries: ReadonlyArray<{ readonly host: string; readonly at: number }> = [];
  return {
    note: (raw) => {
      const host = raw.trim().toLowerCase();
      if (!host || isPlatformHost(host) || !isHostname(host)) return;
      entries = [{ host, at: now() }, ...entries.filter((e) => e.host !== host)].slice(0, KEEP);
    },
    recent: () => entries.filter((e) => now() - e.at < WINDOW_MS).map((e) => e.host),
  };
}

/** The process-wide log the Host check writes to (not-found.ts wrongHost). */
export const hostLog = createHostLog();

export type HostSignals = {
  readonly configured?: string | null | undefined;
  readonly resourceUrl?: string | undefined;
  readonly seen: readonly string[];
};

function hostOf(url: string | undefined): string | null {
  if (!url) return null;
  try {
    return new URL(url).hostname.toLowerCase();
  } catch {
    return null;
  }
}

/** The other hostname the Engine seems to have moved to, or null. */
export function hostMismatch(stored: string, signals: HostSignals): string | null {
  const mine = stored.trim().toLowerCase();
  const candidates = [
    (signals.configured ?? "").trim().toLowerCase() || null,
    hostOf(signals.resourceUrl),
    ...signals.seen.map((h) => h.toLowerCase()),
  ];
  return candidates.find((h): h is string => !!h && h !== mine && !isPlatformHost(h)) ?? null;
}

/** A warning card with the exact steps to move sign-in to the new hostname. */
export function renameWarning(stored: string, other: string): string {
  const s = esc(stored);
  const o = esc(other);
  return `<div class="card errors" role="alert">
<h2>Sign-in is set up for a different address</h2>
<p>Sign-in (Cloudflare Access) is set up for <span class="mono">${s}</span>, but this Engine is also being reached as <span class="mono">${o}</span>. Sign-in does not follow a rename: on <span class="mono">${o}</span> nobody can sign in until it is moved.</p>
<p>If you renamed the Engine, move sign-in to the new address:</p>
<ol>
<li>On the machine that holds the Engine's tooling, run <code>python -m qbe access reopen --clipboard</code>. It reopens setup and copies a new one-time code.</li>
<li>DigitalOcean: your app, <strong>Settings → Environment Variables</strong>: set <code>SETUP_CODE</code> to that code and save (the app redeploys).</li>
<li>Make a fresh Cloudflare API token, open <span class="mono">https://${s}/setup</span> (sign-in stays on the old address until the new setup finishes), and run setup with the hostname <span class="mono">${o}</span>. Or do it in one command: <code>python -m qbe access setup --host ${o}</code>.</li>
<li>DigitalOcean: <strong>Settings → Domains</strong>: make sure <span class="mono">${o}</span> is listed, then check Health ("Hostname reaches the app").</li>
<li>In Claude, change the connector address to <span class="mono">https://${o}/mcp</span>.</li>
</ol>
<p class="hint">Did not rename it? Then something else points <span class="mono">${o}</span> at this app: remove it under Settings → Domains.</p>
</div>`;
}

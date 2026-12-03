import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import type { Context } from "hono";

/**
 * GET /setup/assets/:file and /app/assets/:file. Serves the setup page's
 * stylesheet and copy-button script from engine/public/setup/, and the
 * Quantabase logos and tab icons from engine/public/brand/. The name is
 * looked up in an allowlist and never joined into a path, so there is nothing
 * for a hostile request to traverse. Nothing here is private: it is served in
 * setup mode with no sign-in.
 */

const SETUP_DIR = fileURLToPath(new URL("../../public/setup/", import.meta.url));
const BRAND_DIR = fileURLToPath(new URL("../../public/brand/", import.meta.url));
const PNG = "image/png";

const FILES = {
  "setup.css": { type: "text/css; charset=utf-8", dir: SETUP_DIR },
  // The copy buttons on the rule screen (no data, no inline script).
  "copy.js": { type: "text/javascript; charset=utf-8", dir: SETUP_DIR },
  "quantabase-logo-dark.png": { type: PNG, dir: BRAND_DIR },
  "quantabase-logo-light.png": { type: PNG, dir: BRAND_DIR },
  "quantabase-icon-dark.png": { type: PNG, dir: BRAND_DIR },
  "quantabase-icon-light.png": { type: PNG, dir: BRAND_DIR },
  "favicon.ico": { type: "image/x-icon", dir: BRAND_DIR },
  "favicon-32.png": { type: PNG, dir: BRAND_DIR },
  "apple-touch-icon.png": { type: PNG, dir: BRAND_DIR },
} as const;
type AssetName = keyof typeof FILES;

const isAsset = (name: string): name is AssetName =>
  Object.prototype.hasOwnProperty.call(FILES, name);

const cache = new Map<AssetName, Buffer>();

function read(name: AssetName): Buffer {
  const hit = cache.get(name);
  if (hit) return hit;
  const body = readFileSync(`${FILES[name].dir}${name}`);
  cache.set(name, body);
  return body;
}

let version: string | undefined;

/** Changes exactly when one of the served files changes (they are cached for a year). */
export function setupAssetVersion(): string {
  if (version) return version;
  const hash = createHash("sha256");
  for (const name of Object.keys(FILES) as AssetName[]) hash.update(name).update(read(name));
  version = hash.digest("hex").slice(0, 12);
  return version;
}

export function setupAssets(c: Context) {
  const name = c.req.param("file") ?? "";
  if (!isAsset(name)) return c.text("Not found", 404);
  c.header("Content-Type", FILES[name].type);
  c.header("X-Content-Type-Options", "nosniff");
  c.header(
    "Cache-Control",
    c.req.query("v") ? "public, max-age=31536000, immutable" : "no-cache",
  );
  return c.body(new Uint8Array(read(name)));
}

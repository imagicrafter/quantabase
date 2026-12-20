import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import type { Context, Hono } from "hono";
import { logger } from "../log/logger.js";
import type { Allowed, ScreenDeps } from "./guard.js";
import { appLayout, card, sendPage } from "./html.js";
import { renderMarkdown } from "./markdown.js";

/**
 * /app/guide: the user guide, docs/guide.md, rendered with the same safe
 * Markdown renderer as page text. The path is fixed here (never built from a
 * request) and the file is read as text, so nothing from the address reaches
 * the disk and no raw HTML from the file reaches the page. The Dockerfile
 * copies this one file into the image; when it is missing (an older image) the
 * screen says so and the rest of the app is unaffected.
 *
 * Links to other docs (manual.md and the like) are not served by the Engine:
 * they show as their words, with the file name in plain text.
 */

type Handler = (c: Context, me: Allowed, deps: ScreenDeps) => Promise<Response>;

export const NO_GUIDE = "This version of the app does not carry the guide. It is in the docs folder of the project, as guide.md.";

/** Three folders above engine/dist/app (or engine/src/app): the project root, /app in the image. */
export function guideFile(start: URL = new URL("../../../docs/guide.md", import.meta.url)): string {
  return fileURLToPath(start);
}

/** The guide as text, or null when the file is not there or cannot be read. */
export function readGuide(path: string = guideFile()): string | null {
  try {
    return existsSync(path) ? readFileSync(path, "utf8") : null;
  } catch (err) {
    logger.warn({ err }, "app: the guide could not be read");
    return null;
  }
}

/** Markdown links to files other than http(s) become their words: the Engine does not serve them. */
export function plainOtherLinks(md: string): string {
  return md.replace(/\[([^\]\n]+)\]\((?!https?:\/\/|mailto:)[^)\s]*\)/g, "$1");
}

export function guideBody(md: string | null): string {
  return md === null
    ? card(`<p>${NO_GUIDE}</p>`)
    : `<div class="card guide">${renderMarkdown(plainOtherLinks(md))}</div>`;
}

const guide: Handler = async (c, _me, _deps) => sendPage(c, 200, appLayout("app", "/app/guide", "Guide", guideBody(readGuide())));

export function addGuideRoutes(app: Hono, h: (handler: Handler) => (c: Context) => Promise<Response>): void {
  app.get("/guide", h(guide));
}

/**
 * The /app screens a Viewer may open: Home, the Reading room, one page, the
 * Guide. Everything else (Sources, To do, edit, history, every form post)
 * gets the standard refusal. This is a convenience for the person: the
 * database refuses every write a Viewer attempts whatever reaches it.
 */

export const VIEWER_REFUSAL = "A viewer can read only.";

const READ_ONLY_SCREENS: readonly RegExp[] = [
  /^\/app$/,
  /^\/app\/guide$/,
  /^\/app\/knowledge$/,
  /^\/app\/knowledge\/[a-z0-9_-]{1,63}$/,
  /^\/app\/open$/,
  /^\/app\/shared$/,
  /^\/app\/shared\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/,
  /^\/app\/sharing$/,
  /^\/app\/sharing\/leave$/,
  /^\/app\/pages$/,
  /^\/app\/pages\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/,
];

const LEAVE_POST = /^\/app\/sharing\/leave$/;

/** True when a Viewer may open this address with this method. */
export function viewerMayOpen(method: string, path: string): boolean {
  const clean = path.length > 1 ? path.replace(/\/+$/, "") : path;
  // The one write a Viewer may do: leave a topic someone shared with them (it only narrows their own reading).
  if (method === "POST") return LEAVE_POST.test(clean);
  if (method !== "GET" && method !== "HEAD") return false;
  return READ_ONLY_SCREENS.some((screen) => screen.test(clean));
}

/** True when the signed-in person (app_whoami's row) is a Viewer. */
export function isViewer(who: Readonly<Record<string, unknown>> | null | undefined): boolean {
  return who?.["role"] === "viewer";
}

/**
 * The next step on a "No access" page. The usual cause is a Cloudflare Access
 * session for another email, or an old one, that the browser keeps sending:
 * the person is signed in, just not as the account the Engine knows. The
 * text names the email Cloudflare vouched for and how to drop that session.
 * Plain text: every page that shows it escapes it.
 */

/** <team domain>/cdn-cgi/access/logout, or null when the team domain is not a URL. */
export function accessLogoutUrl(teamDomain: string | undefined): string | null {
  if (!teamDomain) return null;
  try {
    const u = new URL(teamDomain);
    return `${u.origin}/cdn-cgi/access/logout`;
  } catch {
    return null;
  }
}

export function noAccessText(reason: string, teamDomain: string | undefined, email: string | undefined): string {
  const logout = accessLogoutUrl(teamDomain) ?? "https://<team>.cloudflareaccess.com/cdn-cgi/access/logout";
  const who = email ? ` You are signed in as ${email}.` : "";
  return (
    `${reason}${who} Signed in as someone else, or an old session? ` +
    `Try a private window, or sign out at ${logout} and sign in again.`
  );
}

"""`kbe access add-bypass` -- add the two bypass applications to an Engine whose
sign-in is already set up, without running the whole setup again.

    kbe access add-bypass [--token-file PATH] [--legacy-format]
                          [--replace] [--dry-run] [--yes] [--via auto|api|db]

Two paths must skip Cloudflare sign-in, because what calls them cannot sign in:

- `/internal/curator/tick` (Supabase cron pokes the curator; guarded by the
  timer secret);
- `/hooks/fireflies` (Fireflies posts finished meetings, migration 0081;
  guarded by each account's signing secret).

An Engine whose sign-in was set up before these were added to the setup plan
is missing one or both. This command adds exactly what the setup plan
(`engine/src/setup/plan.ts`, tickPolicy/tickApp and hooksPolicy/hooksApp) and
its apply step (`steps-access.ts`) make, and nothing else:

- a reusable rule `KB Engine timer bypass: <host>` /
  `KB Engine Fireflies webhook bypass: <host>`: decision bypass, include
  everyone, session 24h;
- an application `KB Engine timer: <host>` / `KB Engine Fireflies webhook:
  <host>` for `<host><path>`: self_hosted, session 24h, not in the app
  launcher, the account's one-time PIN login, that one rule attached.

It is idempotent: what is already there and right is left alone; a rule of
that name that differs is rewritten; an application for that path that this
setup did not make is only taken over with --replace. --dry-run reads
Cloudflare and says what it would do, and changes nothing.

THE TOKEN. As for `kbe access setup`: it is read from the clipboard or
--token-file, never shown, never stored, and only sent to api.cloudflare.com
(cloudflare_api.py). The stored sign-in settings are read and never changed.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
from typing import Callable, Mapping, Sequence

from . import access, cloudflare_api, cloudflare_token_link, config_store, secrets, token_input
from .context import Context
from .errors import KbeError, UsageError

TICK_PATH = "/internal/curator/tick"
HOOKS_PATH = "/hooks/fireflies"
BYPASS_SESSION = "24h"

# Rule fields that change what a rule demands (steps-access.ts POLICY_EXTRAS).
_POLICY_EXTRAS = ("mfa_config", "approval_required", "approval_groups", "isolation_required",
                  "purpose_justification_required", "connection_rules")
# Application fields that loosen sign-in when switched on (APP_EXTRAS).
_APP_EXTRAS = ("cors_headers", "options_preflight_bypass", "allow_authenticate_via_warp",
               "allow_iframe", "read_service_tokens_from_header", "service_auth_401_redirect",
               "skip_interstitial")
# The only fields of an existing application an update keeps (COSMETIC).
_COSMETIC = ("logo_url", "custom_deny_message", "custom_deny_url",
             "custom_non_identity_deny_url", "custom_pages", "tags")
_WORDS = {"create": "Create", "update": "Rewrite", "keep": "Already in place"}


@dataclass(frozen=True)
class Bypass:
    """One path that skips sign-in: its rule and its application (plan.ts)."""

    title: str
    path: str
    policy_name: str
    app_name: str

    def domain(self, host: str) -> str:
        return f"{host}{self.path}"


def bypasses(host: str) -> tuple[Bypass, ...]:
    return (
        Bypass("the curator timer", TICK_PATH,
               f"KB Engine timer bypass: {host}", f"KB Engine timer: {host}"),
        Bypass("the Fireflies webhook", HOOKS_PATH,
               f"KB Engine Fireflies webhook bypass: {host}", f"KB Engine Fireflies webhook: {host}"),
    )


def policy_body(bypass: Bypass) -> dict:
    return {
        "name": bypass.policy_name,
        "decision": "bypass",
        "include": [{"everyone": {}}],
        "exclude": [],
        "require": [],
        "session_duration": BYPASS_SESSION,
    }


def app_fields(bypass: Bypass, host: str, login_method_id: str) -> dict:
    domain = bypass.domain(host)
    return {
        "name": bypass.app_name,
        "type": "self_hosted",
        "domain": domain,
        "destinations": [{"type": "public", "uri": domain}],
        "session_duration": BYPASS_SESSION,
        "app_launcher_visible": False,
        "allowed_idps": [login_method_id],
    }


# ── the same checks as steps-access.ts and merge.ts ──────────────────────────


def _is_set(value) -> bool:
    if value is None or value is False:
        return False
    if isinstance(value, str):
        return value != ""
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return value != 0
    if isinstance(value, list):
        return any(_is_set(v) for v in value)
    if isinstance(value, Mapping):
        return any(_is_set(v) for v in value.values())
    return True


def _contains(actual, wanted) -> bool:
    if isinstance(wanted, list):
        return (isinstance(actual, list) and len(actual) == len(wanted)
                and all(_contains(a, w) for a, w in zip(actual, wanted)))
    if isinstance(wanted, Mapping):
        return isinstance(actual, Mapping) and all(_contains(actual.get(k), v) for k, v in wanted.items())
    return actual == wanted


def _empty(value) -> bool:
    return value is None or (isinstance(value, list) and not value)


def _same_items(a, b: list) -> bool:
    import json

    if not isinstance(a, list) or len(a) != len(b):
        return False
    return sorted(json.dumps(x, sort_keys=True) for x in a) == sorted(json.dumps(x, sort_keys=True) for x in b)


def policy_matches(current: Mapping, wanted: Mapping) -> bool:
    return (current.get("decision") == wanted["decision"]
            and _same_items(current.get("include"), wanted["include"])
            and _empty(current.get("exclude")) and _empty(current.get("require"))
            and current.get("session_duration") == wanted["session_duration"]
            and not any(_is_set(current.get(k)) for k in _POLICY_EXTRAS))


def _attached(app: Mapping) -> list[str]:
    policies = app.get("policies")
    if not isinstance(policies, list):
        return []
    return [p if isinstance(p, str) else str((p or {}).get("id", "")) for p in policies]


def app_matches(current: Mapping, fields: Mapping, policy_id: str) -> bool:
    return (_contains(current, fields) and _attached(current) == [policy_id]
            and not any(_is_set(current.get(k)) for k in _APP_EXTRAS))


# ── reading Cloudflare ───────────────────────────────────────────────────────


def zone_candidates(host: str) -> list[str]:
    """engine.sub.example.com -> itself, sub.example.com, example.com (discover.ts)."""
    labels = host.split(".")
    return [".".join(labels[i:]) for i in range(max(len(labels) - 1, 1))]


def account_for(client: cloudflare_api.Client, host: str) -> str:
    for name in zone_candidates(host):
        zones = client.get(["zones"], {"name": name})
        for zone in zones if isinstance(zones, list) else []:
            account = (zone or {}).get("account") if isinstance(zone, Mapping) else None
            if isinstance(account, Mapping) and isinstance(account.get("id"), str):
                return account["id"]
    raise KbeError(f"This token cannot see a Cloudflare zone for {host}. Make the token for "
                   "the zone that holds the hostname, then run this again.")


def login_method_for(client: cloudflare_api.Client, account_id: str) -> str:
    found = client.list(["accounts", account_id, "access", "identity_providers"])
    for item in found:
        if isinstance(item, Mapping) and item.get("type") == "onetimepin" and isinstance(item.get("id"), str):
            return item["id"]
    raise KbeError("This Cloudflare account has no one-time PIN login, so sign-in was not set "
                   "up here. Run `python -m kbe access reopen` and the setup page instead.")


@dataclass(frozen=True)
class Step:
    """What to do for one rule or one application: create, update or keep."""

    kind: str  # "policy" or "app"
    bypass: Bypass
    action: str
    current: Mapping | None


def _find_policy(policies: Sequence, name: str) -> Mapping | None:
    return next((p for p in policies if isinstance(p, Mapping) and p.get("name") == name
                 and isinstance(p.get("id"), str)), None)


def _find_app(apps: Sequence, domain: str) -> Mapping | None:
    return next((a for a in apps if isinstance(a, Mapping) and a.get("type") == "self_hosted"
                 and a.get("domain") == domain and isinstance(a.get("id"), str)), None)


def plan(client: cloudflare_api.Client, account_id: str, host: str, login_id: str,
         replace: bool) -> list[Step]:
    """Read-only: what each rule and application needs."""
    base = ["accounts", account_id, "access"]
    policies = client.list([*base, "policies"])
    apps = client.list([*base, "apps"])
    steps: list[Step] = []
    for bypass in bypasses(host):
        policy = _find_policy(policies, bypass.policy_name)
        if policy is None:
            steps.append(Step("policy", bypass, "create", None))
        else:
            ok = policy_matches(policy, policy_body(bypass))
            steps.append(Step("policy", bypass, "keep" if ok else "update", policy))
        app = _find_app(apps, bypass.domain(host))
        if app is None:
            steps.append(Step("app", bypass, "create", None))
            continue
        if app.get("name") != bypass.app_name and not replace:
            raise KbeError(
                f"Cloudflare already has an application for {bypass.domain(host)} that setup "
                "did not make. Nothing was changed. To take it over, run this again with "
                "--replace.")
        fields = app_fields(bypass, host, login_id)
        same = policy is not None and app_matches(app, fields, policy["id"])
        steps.append(Step("app", bypass, "keep" if same else "update", app))
    return steps


def describe(step: Step, host: str) -> str:
    if step.kind == "policy":
        return f"{_WORDS[step.action]}: rule \"{step.bypass.policy_name}\" (bypass, everyone, 24h)"
    return (f"{_WORDS[step.action]}: application \"{step.bypass.app_name}\" for "
            f"{step.bypass.domain(host)}")


def carry_out(client: cloudflare_api.Client, account_id: str, host: str, login_id: str,
              steps: Sequence[Step]) -> list[str]:
    """Make the changes, rules first. Returns one line per step done."""
    base = ["accounts", account_id, "access"]
    ids: dict[str, str] = {}
    done: list[str] = []
    for step in steps:
        if step.kind == "policy":
            body = policy_body(step.bypass)
            if step.action == "create":
                made = client.send("POST", [*base, "policies"], body)
                ids[step.bypass.path] = str((made or {}).get("id", ""))
            else:
                ids[step.bypass.path] = str(step.current["id"])
                if step.action == "update":
                    client.send("PUT", [*base, "policies", ids[step.bypass.path]], body)
        else:
            policy_id = ids.get(step.bypass.path, "")
            if not policy_id:
                raise KbeError("Cloudflare did not return the new rule's id. Run this again.")
            fields = {**app_fields(step.bypass, host, login_id),
                      "policies": [{"id": policy_id, "precedence": 1}]}
            if step.action == "create":
                client.send("POST", [*base, "apps"], fields)
            elif step.action == "update":
                kept = {k: v for k, v in step.current.items() if k in _COSMETIC}
                client.send("PUT", [*base, "apps", str(step.current["id"])], {**kept, **fields})
        done.append(describe(step, host).replace("Create:", "Created:").replace("Rewrite:", "Rewritten:"))
    return done


# ── the command ──────────────────────────────────────────────────────────────


def _say_token(ctx: Context, host: str, src: token_input.Source) -> None:
    ctx.out("This needs a one-time Cloudflare API token, the same kind `kbe access setup` uses:")
    ctx.out(f"  {cloudflare_token_link.link()}")
    for line in cloudflare_token_link.BY_HAND:
        ctx.out(f"  - {line.format(host=host)}")
    where = "copy it" if src.is_clipboard else f"save it in {src.name}"
    ctx.out(f"Make it, then {where}. It is never shown or stored.")


def _client(token: str) -> cloudflare_api.Client:
    """A function so a test can stand in for the network."""
    return cloudflare_api.Client(token)


def _read_token(src: token_input.Source, values: Mapping[str, str]) -> str:
    text = src.read()
    why = token_input.problem(text, values, "", src.legacy)
    if why is not None:
        raise UsageError(f"Nothing was changed: {src.name} {why}. Copy the token from "
                         "Cloudflare and run this again.")
    return text


def run(args: argparse.Namespace, ctx: Context) -> int:
    values = secrets.load(ctx.env_file)
    store = config_store.choose(values, args.via, ctx.runner)
    status = access.read_status(store)
    if not access.has_sign_in(status):
        raise KbeError("This Engine has no sign-in yet. `python -m kbe access setup` makes "
                       "the bypass applications with everything else.")
    host = str(status["access"]["host"])
    src = token_input.source(ctx, args.token_file, args.legacy_format)
    _say_token(ctx, host, src)
    token = _read_token(src, values)
    try:
        client = _client(token)
        account_id = account_for(client, host)
        login_id = login_method_for(client, account_id)
        steps = plan(client, account_id, host, login_id, bool(args.replace))
        for step in steps:
            ctx.out(f"  {describe(step, host)}")
        if all(step.action == "keep" for step in steps):
            ctx.out("Nothing to do: both bypass applications are in place.")
            return 0
        if args.dry_run:
            ctx.out("Dry run: nothing was changed in Cloudflare.")
            return 0
        if not args.yes and not ctx.confirm("Make these changes in Cloudflare?"):
            raise KbeError("Not changed. Re-run with --yes to go ahead without being asked.")
        for line in carry_out(client, account_id, host, login_id, steps):
            ctx.out(f"  {line}")
    finally:
        _forget(ctx, src)
    ctx.out("Done. The sign-in settings stored in the Engine were not changed. Delete the "
            "token in Cloudflare (My Profile, API Tokens).")
    return 0


def _forget(ctx: Context, src: token_input.Source) -> None:
    if src.is_clipboard:
        ctx.out("The clipboard was cleared." if token_input.clear_clipboard(ctx)
                else "The clipboard could not be cleared. Copy something else now.")
    else:
        ctx.out(f"Delete {src.name} now: it still holds the token.")


def add_parser(commands: argparse._SubParsersAction, common: Callable[..., None]) -> None:
    parser = commands.add_parser(
        "add-bypass",
        help="add the curator timer and Fireflies webhook bypasses to a set-up Engine",
        description="For an Engine whose sign-in is already set up: adds the two "
        "applications that let the curator timer (/internal/curator/tick) and Fireflies "
        "(/hooks/fireflies) through without sign-in, exactly as the setup plan makes them, "
        "with a one-time Cloudflare token from the clipboard or --token-file. Changes "
        "nothing else and never the stored sign-in settings. Safe to run again. "
        "--dry-run reads Cloudflare and changes nothing.",
    )
    parser.add_argument("--token-file", metavar="PATH",
                        help="read the Cloudflare token from this file instead of the clipboard")
    parser.add_argument("--legacy-format", action="store_true",
                        help="also accept a Cloudflare token in the old 40-character form")
    parser.add_argument("--replace", action="store_true",
                        help="take over an application for one of the two paths that setup "
                        "did not make")
    common(parser, changes=True)
    parser.set_defaults(func=run)

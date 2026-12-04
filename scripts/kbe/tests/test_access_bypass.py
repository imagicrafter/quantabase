"""`qbe access add-bypass`: the two bypass applications, exactly as the setup plan makes them."""

from __future__ import annotations

import json
import re
from pathlib import Path

import pytest

from kbe import access_bypass, cli, cloudflare_api, config_store
from kbe.tests.helpers import FakeRunner, make_context

ROOT = Path(__file__).resolve().parents[3]
HOST = "engine.example.com"
TEAM = "https://example-team.cloudflareaccess.com"
TOKEN = "cfut_" + "A" * 40
ACCOUNT = "acct0000000000000000000000000001"
OTP = "otp-login-method-id"
DB_LINE = "KBE_DATABASE_URL=postgresql://postgres:fake-local-pw@localhost/db\n"
SIGNED_IN = {"setup_state": "complete", "setup_code_set": False,
             "access": {"team_domain": TEAM, "aud": "aud-of-the-mcp-app", "host": HOST,
                        "resource_url": f"https://{HOST}/mcp", "level": "owner",
                        "session": "8760h"}}


class Store:
    def __init__(self, status):
        self.status, self.calls = dict(status), []

    def describe(self):
        return "a fake database"

    def call(self, function, args=None):
        self.calls.append(function)
        return self.status


class Response:
    def __init__(self, status, body):
        self.status_code, self.text = status, json.dumps(body)


class FakeCloudflare:
    """Stands in for api.cloudflare.com: zones, the login method, rules and applications."""

    def __init__(self, policies=(), apps=(), fail=None):
        self.policies = [dict(p) for p in policies]
        self.apps = [dict(a) for a in apps]
        self.writes, self.headers, self.fail = [], [], fail
        self.n = 0

    def _ok(self, result):
        return Response(200, {"success": True, "result": result,
                              "result_info": {"total_pages": 1}})

    def __call__(self, method, url, headers, body, timeout):
        self.headers.append(dict(headers))
        path = url.split("/client/v4/", 1)[1].split("?", 1)[0]
        if self.fail and self.fail in path:
            return Response(403, {"success": False, "errors": [
                {"code": 10000, "message": f"Authentication error for {TOKEN}"}]})
        if method == "GET" and path == "zones":
            name = url.split("name=", 1)[1].split("&", 1)[0]
            return self._ok([{"id": "zone1", "account": {"id": ACCOUNT}}] if name == "example.com" else [])
        if method == "GET" and path.endswith("identity_providers"):
            return self._ok([{"id": "gh", "type": "github"}, {"id": OTP, "type": "onetimepin"}])
        kind = "policies" if "/policies" in path else "apps"
        table = self.policies if kind == "policies" else self.apps
        if method == "GET":
            return self._ok(table)
        self.writes.append((method, path, body))
        self.n += 1
        if method == "POST":
            made = {**body, "id": f"{kind}-{self.n}", "aud": f"aud{self.n:020d}"}
            table.append(made)
            return self._ok(made)
        target = path.rsplit("/", 1)[1]
        for i, item in enumerate(table):
            if item["id"] == target:
                table[i] = {**body, "id": target, "aud": item.get("aud", "x" * 20)}
                return self._ok(table[i])
        return Response(404, {"success": False, "errors": [{"code": 7003, "message": "not found"}]})


@pytest.fixture
def env(tmp_path, monkeypatch):
    def build(cloudflare, status=SIGNED_IN, confirm=None, clipboard=TOKEN):
        runner = FakeRunner({"pbpaste": lambda _a, _s: _proc(clipboard)})
        ctx, seen = make_context(tmp_path, runner, confirm)
        ctx.env_file.write_text(DB_LINE)
        store = Store(status)
        monkeypatch.setattr(config_store, "choose", lambda *_a, **_k: store)
        monkeypatch.setattr(access_bypass, "_client",
                            lambda token: cloudflare_api.Client(token, cloudflare))
        return ctx, seen, runner, store
    return build


def _proc(text):
    from kbe import proc

    return proc.ProcResult(0, text, "")


def _policy(name, **over):
    return {"id": "pol-" + name.split(":")[0].replace(" ", "-"), "name": name, "decision": "bypass", "include": [{"everyone": {}}],
            "exclude": [], "require": [], "session_duration": "24h", **over}


def _app(name, path, policy_id, **over):
    domain = f"{HOST}{path}"
    return {"id": "app-" + path.strip("/").replace("/", "-"), "aud": "a" * 20, "name": name, "type": "self_hosted",
            "domain": domain, "destinations": [{"type": "public", "uri": domain}],
            "session_duration": "24h", "app_launcher_visible": False, "allowed_idps": [OTP],
            "policies": [{"id": policy_id, "precedence": 1}], **over}


def _all_in_place():
    tick, hooks = (f"KB Engine timer bypass: {HOST}", f"KB Engine Fireflies webhook bypass: {HOST}")
    return (
        [_policy(tick), _policy(hooks)],
        [_app(f"KB Engine timer: {HOST}", "/internal/curator/tick", _policy(tick)["id"]),
         _app(f"KB Engine Fireflies webhook: {HOST}", "/hooks/fireflies", _policy(hooks)["id"])],
    )


# --- the plan matches engine/src/setup/plan.ts ---------------------------------


def test_the_names_paths_and_session_are_the_setup_plans():
    plan_ts = (ROOT / "engine" / "src" / "setup" / "plan.ts").read_text(encoding="utf-8")
    assert f'export const TICK_PATH = "{access_bypass.TICK_PATH}"' in plan_ts
    assert f'export const HOOKS_PATH = "{access_bypass.HOOKS_PATH}"' in plan_ts
    assert f'const ENGINE_SESSION = "{access_bypass.BYPASS_SESSION}"' in plan_ts
    for text in ("KB Engine timer bypass: ${inputs.host}", "KB Engine timer: ${inputs.host}",
                 "KB Engine Fireflies webhook bypass: ${inputs.host}",
                 "KB Engine Fireflies webhook: ${inputs.host}", 'decision: "bypass"',
                 "include: [{ everyone: {} }]", 'type: "self_hosted"', "app_launcher_visible: false"):
        assert text in plan_ts
    tick, hooks = access_bypass.bypasses(HOST)
    assert (tick.policy_name, tick.app_name) == (f"KB Engine timer bypass: {HOST}", f"KB Engine timer: {HOST}")
    assert hooks.domain(HOST) == f"{HOST}/hooks/fireflies"
    assert access_bypass.policy_body(hooks) == {
        "name": f"KB Engine Fireflies webhook bypass: {HOST}", "decision": "bypass",
        "include": [{"everyone": {}}], "exclude": [], "require": [], "session_duration": "24h"}
    assert access_bypass.app_fields(hooks, HOST, OTP) == {
        "name": f"KB Engine Fireflies webhook: {HOST}", "type": "self_hosted",
        "domain": f"{HOST}/hooks/fireflies",
        "destinations": [{"type": "public", "uri": f"{HOST}/hooks/fireflies"}],
        "session_duration": "24h", "app_launcher_visible": False, "allowed_idps": [OTP]}


# --- the command ---------------------------------------------------------------


def test_creates_both_rules_then_both_apps_and_keeps_the_sign_in_settings(env):
    cf = FakeCloudflare()
    ctx, seen, runner, store = env(cf, confirm=lambda _q: True)
    assert cli.main(["access", "add-bypass"], ctx) == 0
    posts = [(m, p.rsplit("/", 1)[1], b["name"]) for m, p, b in cf.writes]
    assert posts == [
        ("POST", "policies", f"KB Engine timer bypass: {HOST}"),
        ("POST", "apps", f"KB Engine timer: {HOST}"),
        ("POST", "policies", f"KB Engine Fireflies webhook bypass: {HOST}"),
        ("POST", "apps", f"KB Engine Fireflies webhook: {HOST}"),
    ]
    hooks_app = cf.writes[3][2]
    assert hooks_app["policies"] == [{"id": "policies-3", "precedence": 1}]
    assert hooks_app["allowed_idps"] == [OTP] and hooks_app["app_launcher_visible"] is False
    assert all(path.startswith(f"accounts/{ACCOUNT}/access/") for _m, path, _b in cf.writes)
    # The stored sign-in settings are only read.
    assert store.calls == ["engine_access_status"]
    assert "pbcopy" in runner.lines()
    text = "\n".join(seen)
    assert TOKEN not in text and "Done." in text


def test_the_token_is_only_in_the_authorization_header(env):
    cf = FakeCloudflare()
    ctx, seen, _runner, _store = env(cf, confirm=lambda _q: True)
    assert cli.main(["access", "add-bypass"], ctx) == 0
    assert all(h["Authorization"] == f"Bearer {TOKEN}" for h in cf.headers)
    assert all(TOKEN not in json.dumps(body) for _m, _p, body in cf.writes)


def test_is_idempotent_nothing_written_when_all_is_in_place(env):
    policies, apps = _all_in_place()
    cf = FakeCloudflare(policies, apps)
    ctx, seen, _runner, _store = env(cf, confirm=lambda _q: pytest.fail("must not ask"))
    assert cli.main(["access", "add-bypass"], ctx) == 0
    assert cf.writes == []
    assert any("Nothing to do" in line for line in seen)


def test_adds_only_the_missing_fireflies_bypass(env):
    policies, apps = _all_in_place()
    cf = FakeCloudflare(policies[:1], apps[:1])
    ctx, _seen, _runner, _store = env(cf, confirm=lambda _q: True)
    assert cli.main(["access", "add-bypass"], ctx) == 0
    assert [(m, b["name"]) for m, _p, b in cf.writes] == [
        ("POST", f"KB Engine Fireflies webhook bypass: {HOST}"),
        ("POST", f"KB Engine Fireflies webhook: {HOST}"),
    ]


def test_a_weakened_rule_and_a_loosened_app_are_rewritten_keeping_cosmetics(env):
    policies, apps = _all_in_place()
    policies[1] = {**policies[1], "session_duration": "720h"}
    apps[1] = {**apps[1], "allow_iframe": True, "logo_url": "https://example.com/logo.png"}
    cf = FakeCloudflare(policies, apps)
    ctx, _seen, _runner, _store = env(cf, confirm=lambda _q: True)
    assert cli.main(["access", "add-bypass", "--yes"], ctx) == 0
    assert [(m, p.rsplit("/", 2)[1]) for m, p, _b in cf.writes] == [("PUT", "policies"), ("PUT", "apps")]
    rule, app = cf.writes[0][2], cf.writes[1][2]
    assert rule["session_duration"] == "24h"
    assert "allow_iframe" not in app and app["logo_url"] == "https://example.com/logo.png"


def test_dry_run_reads_and_changes_nothing(env):
    cf = FakeCloudflare()
    ctx, seen, _runner, _store = env(cf)
    assert cli.main(["access", "add-bypass", "--dry-run"], ctx) == 0
    assert cf.writes == []
    assert any("Dry run" in line for line in seen)
    assert sum("Create:" in line for line in seen) == 4


def test_without_a_yes_nothing_is_written(env, capsys):
    cf = FakeCloudflare()
    ctx, _seen, _runner, _store = env(cf, confirm=lambda _q: False)
    assert cli.main(["access", "add-bypass"], ctx) == 1
    assert cf.writes == [] and "Not changed" in capsys.readouterr().err


def test_an_app_setup_did_not_make_is_taken_over_only_with_replace(env, capsys):
    policies, apps = _all_in_place()
    apps[1] = {**apps[1], "name": "Someone else's app"}
    cf = FakeCloudflare(policies, apps)
    ctx, _seen, _runner, _store = env(cf, confirm=lambda _q: True)
    assert cli.main(["access", "add-bypass"], ctx) == 1
    assert "--replace" in capsys.readouterr().err and cf.writes == []
    assert cli.main(["access", "add-bypass", "--replace"], ctx) == 0
    assert [m for m, _p, _b in cf.writes] == ["PUT"]


def test_refuses_an_engine_without_sign_in(env, capsys):
    cf = FakeCloudflare()
    ctx, _seen, _runner, _store = env(cf, status={"setup_state": "open", "access": None})
    assert cli.main(["access", "add-bypass"], ctx) == 1
    assert "qbe access setup" in capsys.readouterr().err and cf.headers == []


def test_refuses_what_is_not_a_token_by_name_only(env, capsys):
    cf = FakeCloudflare()
    ctx, _seen, _runner, _store = env(cf, clipboard="not a token at all")
    assert cli.main(["access", "add-bypass"], ctx) == 2
    err = capsys.readouterr().err
    assert "does not hold a Cloudflare API token" in err and "not a token at all" not in err
    assert cf.headers == []


def test_a_cloudflare_refusal_never_repeats_the_token(env, capsys):
    cf = FakeCloudflare(fail="policies")
    ctx, seen, _runner, _store = env(cf)
    assert cli.main(["access", "add-bypass"], ctx) == 1
    err = capsys.readouterr().err
    assert "403" in err and TOKEN not in err and TOKEN not in "\n".join(seen)


def test_reads_the_token_from_a_file(env, tmp_path):
    cf = FakeCloudflare()
    token_file = tmp_path / "cf-token"
    token_file.write_text(TOKEN)
    ctx, seen, runner, _store = env(cf, confirm=lambda _q: True, clipboard="")
    assert cli.main(["access", "add-bypass", "--token-file", str(token_file)], ctx) == 0
    assert "pbpaste" not in runner.lines()
    assert any("Delete the file" in line for line in seen)


def test_the_client_refuses_a_path_that_leaves_the_api():
    with pytest.raises(cloudflare_api.CloudflareError):
        cloudflare_api.build_url(["accounts", "../../evil"])
    assert re.fullmatch(r"https://api\.cloudflare\.com/client/v4/zones\?name=example\.com",
                        cloudflare_api.build_url(["zones"], {"name": "example.com"}))


def test_zone_candidates_walk_up_the_hostname():
    assert access_bypass.zone_candidates("kb.sub.example.com") == [
        "kb.sub.example.com", "sub.example.com", "example.com"]

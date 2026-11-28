"""The "Deploy to DigitalOcean" button: .do/deploy.template.yaml, the Dockerfile and the README.

`doctl apps spec validate` needs the DigitalOcean API, so these checks hold the
template to the parts of the app spec schema it uses, offline.
"""

from __future__ import annotations

import re
import shutil
import subprocess
from pathlib import Path

import pytest
import yaml

from kbe import deploy_render as dr

ROOT = Path(__file__).resolve().parents[3]
TEMPLATE = ROOT / ".do" / "deploy.template.yaml"
DOCKERFILE = ROOT / "Dockerfile"
DOCKERIGNORE = ROOT / ".dockerignore"

# The app spec keys this template may use (DigitalOcean App Platform spec).
SPEC_KEYS = {"name", "region", "alerts", "services"}
SERVICE_KEYS = {
    "name", "git", "github", "dockerfile_path", "source_dir", "http_port", "instance_count",
    "instance_size_slug", "health_check", "envs", "run_command", "build_command",
}
ENV_KEYS = {"key", "value", "scope", "type"}
REGIONS = {"nyc", "ams", "sfo", "sgp", "lon", "fra", "tor", "blr", "syd"}


def _spec() -> dict:
    loaded = yaml.safe_load(TEMPLATE.read_text(encoding="utf-8"))
    assert set(loaded) == {"spec"}, "the button reads a template wrapped in `spec:`"
    return loaded["spec"]


def _envs(service: dict) -> dict:
    return {e["key"]: e for e in service["envs"]}


def test_one_service_and_nothing_else():
    spec = _spec()
    assert set(spec) <= SPEC_KEYS
    assert spec["region"] in REGIONS
    assert re.fullmatch(r"[a-z][a-z0-9-]{0,30}[a-z0-9]", spec["name"])
    assert len(spec["services"]) == 1
    for kind in ("jobs", "workers", "static_sites", "functions", "databases"):
        assert kind not in spec, f"the button deploys one service only, not {kind}"


def test_the_service_builds_the_root_dockerfile_from_the_public_repo():
    service = _spec()["services"][0]
    assert set(service) <= SERVICE_KEYS
    assert service["git"] == {"repo_clone_url": dr.ENGINE_CLONE_URL, "branch": dr.STABLE_BRANCH}
    assert service["dockerfile_path"] == "Dockerfile" and DOCKERFILE.is_file()
    assert service["source_dir"] == "/"
    assert service["http_port"] == 8080 and service["instance_count"] == 1
    assert service["health_check"]["http_path"] == "/health"


def test_asks_only_for_what_boot_needs_and_holds_no_secret_value():
    envs = _envs(_spec()["services"][0])
    for env in envs.values():
        assert set(env) <= ENV_KEYS and env["scope"] == "RUN_TIME"
    for key in ("SUPABASE_ANON_KEY", "SUPABASE_JWT_SECRET"):
        assert envs[key]["type"] == "SECRET"
    # The app makes its own one-time code; the embed token lives in Vault.
    for key in ("SETUP_CODE", "EMBED_TOKEN", "KB_SCHEMA", "DO_INFERENCE_KEY", "GITHUB_TOKEN"):
        assert key not in envs
    asked = {k for k, e in envs.items() if str(e.get("value", "")).startswith("PASTE_")}
    assert asked == {"SUPABASE_URL", "SUPABASE_ANON_KEY", "SUPABASE_JWT_SECRET"}
    assert envs["PORT"]["value"] == "8080"


def test_the_three_asked_values_carry_the_placeholders_the_engine_knows():
    # DigitalOcean's Deploy form shows no input box for a variable without a
    # value, so each carries an obvious placeholder; the Engine recognises it
    # and serves the "Almost there" page instead of crashing (boot/env-gaps.ts).
    envs = _envs(_spec()["services"][0])
    gaps_ts = (ROOT / "engine" / "src" / "boot" / "env-gaps.ts").read_text(encoding="utf-8")
    for key in ("SUPABASE_URL", "SUPABASE_ANON_KEY", "SUPABASE_JWT_SECRET"):
        value = envs[key]["value"]
        assert re.fullmatch(r"PASTE_[A-Z_]+_HERE", value), key
        assert f'{key}: "{value}"' in gaps_ts, key


def test_every_variable_the_service_requires_is_there():
    env_ts = (ROOT / "engine" / "src" / "env.ts").read_text(encoding="utf-8")
    required = {"SUPABASE_URL", "SUPABASE_JWT_SECRET", "SUPABASE_ANON_KEY"}
    for key in required:
        assert re.search(rf"^\s*{key}: z\.string\(\)", env_ts, re.M), key
    assert required <= set(_envs(_spec()["services"][0]))


def test_the_image_carries_what_the_database_screen_needs():
    text = DOCKERFILE.read_text(encoding="utf-8")
    for path in ("supabase/migrations", "supabase/functions/embed", "engine/templates",
                 "engine/public", "engine/package.json"):
        assert re.search(rf"^COPY .*\b{re.escape(path)} ", text, re.M), path
    assert re.search(r"^WORKDIR /app$", text, re.M)
    assert 'CMD ["node", "engine/dist/boot.js"]' in text
    assert re.search(r"^USER node$", text, re.M)
    # db-setup.ts findRepoDir looks three folders above engine/dist/app/.
    db_setup = (ROOT / "engine" / "src" / "app" / "db-setup.ts").read_text(encoding="utf-8")
    assert 'new URL("../../../", import.meta.url)' in db_setup


def test_secrets_and_local_state_stay_out_of_the_build():
    ignored = DOCKERIGNORE.read_text(encoding="utf-8").split()
    for entry in (".env", ".env.*", ".git", ".venv", ".kb-engine-local"):
        assert entry in ignored


def test_readme_has_the_button_and_says_updates_need_a_redeploy():
    readme = (ROOT / "README.md").read_text(encoding="utf-8")
    url = f"https://cloud.digitalocean.com/apps/new?repo=https://github.com/imagicrafter/quantabase/tree/{dr.STABLE_BRANCH}"
    assert url in readme
    assert "deploytodo.com/do-btn-blue.svg" in readme
    ops = (ROOT / "docs" / "operations.md").read_text(encoding="utf-8")
    assert "Force Rebuild and Deploy" in ops


# ── automatic database updates: the PRE_DEPLOY job an owner adds ────────────

MIGRATE_JOB = ROOT / ".do" / "migrate-job.yaml"
JOB_KEYS = {
    "name", "kind", "git", "github", "dockerfile_path", "source_dir", "run_command",
    "instance_size_slug", "instance_count", "envs",
}


PLACEHOLDER = "PASTE_YOUR_SESSION_POOLER_URI_HERE"


def _snippet() -> dict:
    loaded = yaml.safe_load(MIGRATE_JOB.read_text(encoding="utf-8"))
    assert set(loaded) == {"envs", "jobs"}, "one paste at the end of the App Spec: envs: and jobs:"
    return loaded


def _migrate_job() -> dict:
    jobs = _snippet()["jobs"]
    assert len(jobs) == 1
    return jobs[0]


def test_the_snippet_is_one_paste_at_the_top_level_of_the_spec():
    text = MIGRATE_JOB.read_text(encoding="utf-8")
    body = [line for line in text.splitlines() if line.strip() and not line.lstrip().startswith("#")]
    tops = [line for line in body if not line.startswith(" ")]
    assert tops == ["envs:", "jobs:"], "only two top-level keys, so it pastes at the end as is"
    # The button template has no app-level envs or jobs of its own to clash with.
    assert "envs" not in _spec() and "jobs" not in _spec()
    # App-level: the screens' on/off flag only, plain, never a secret.
    assert _snippet()["envs"] == [{"key": "DB_AUTO_UPDATE", "scope": "RUN_TIME", "value": "on"}]


def test_the_migrate_job_snippet_is_a_pre_deploy_job_from_the_same_image():
    job = _migrate_job()
    service = _spec()["services"][0]
    assert set(job) <= JOB_KEYS
    assert job["name"] == "migrate-db"
    assert job["kind"] == "PRE_DEPLOY"
    assert job["git"] == service["git"]
    assert job["dockerfile_path"] == service["dockerfile_path"] == "Dockerfile"
    assert job["source_dir"] == "/"
    assert job["instance_count"] == 1
    assert job["run_command"] == "node engine/dist/app/migrate-job.js"
    assert (ROOT / "engine" / "src" / "app" / "migrate-job.ts").is_file()
    # The Dockerfile builds engine/src into engine/dist under /app.
    assert re.search(r"^WORKDIR /app$", DOCKERFILE.read_text(encoding="utf-8"), re.M)


def test_the_migrate_job_asks_for_one_optional_secret_scoped_to_itself():
    envs = _envs(_migrate_job())
    assert set(envs) == {"SUPABASE_DB_URL"}
    entry = envs["SUPABASE_DB_URL"]
    # The owner replaces the placeholder in place; DigitalOcean encrypts a
    # SECRET value when the spec is saved.
    assert entry == {"key": "SUPABASE_DB_URL", "scope": "RUN_TIME", "type": "SECRET",
                     "value": PLACEHOLDER}
    # Never given to the web service, never app-level, never asked for by the button.
    assert "SUPABASE_DB_URL" not in _envs(_spec()["services"][0])
    assert all(e["key"] != "SUPABASE_DB_URL" for e in _snippet()["envs"])
    # Optional in the job: unset or the placeholder means "off", exit 0 (db-auto-update.ts).
    code = (ROOT / "engine" / "src" / "app" / "db-auto-update.ts").read_text(encoding="utf-8")
    assert "auto-update off: SUPABASE_DB_URL not set; apply updates on the Database screen" in code
    assert f'"{PLACEHOLDER}"' in code


def test_the_button_template_still_deploys_one_service_and_asks_nothing_new():
    spec = _spec()
    assert "jobs" not in spec
    asked = {k for k, e in _envs(spec["services"][0]).items() if str(e.get("value", "")).startswith("PASTE_")}
    assert asked == {"SUPABASE_URL", "SUPABASE_ANON_KEY", "SUPABASE_JWT_SECRET"}


def test_doctl_accepts_the_button_spec_with_the_migrate_job(tmp_path):
    """Schema check only: `--schema-only` makes no API call."""
    doctl = shutil.which("doctl")
    if not doctl:
        pytest.skip("doctl is not installed")
    spec = {**_spec(), **_snippet()}
    path = tmp_path / "spec.yaml"
    path.write_text(yaml.safe_dump(spec), encoding="utf-8")
    done = subprocess.run(
        [doctl, "apps", "spec", "validate", "--schema-only", str(path)],
        capture_output=True, text=True, timeout=60, check=False,
    )
    if done.returncode != 0 and "unknown flag" in done.stderr:
        pytest.skip("this doctl has no offline schema check")
    assert done.returncode == 0, done.stderr


def test_operations_doc_says_how_to_turn_automatic_updates_on_and_off():
    ops = (ROOT / "docs" / "operations.md").read_text(encoding="utf-8")
    for text in (".do/migrate-job.yaml", "SUPABASE_DB_URL", "Session pooler", "5432",
                 "PRE_DEPLOY", "DB_AUTO_UPDATE", "migrate-db", PLACEHOLDER,
                 "database update: up to date", "Automatic database updates"):
        assert text in ops, text
    security = (ROOT / "docs" / "security.md").read_text(encoding="utf-8")
    assert "SUPABASE_DB_URL" in security

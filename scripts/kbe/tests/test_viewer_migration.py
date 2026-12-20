"""Migration 0110 (the viewer role) redefines about thirty functions by copying
their last earlier definition. This test proves the copy is exact: for every
function it redefines, the body must equal the last definition before 0110
with ONLY the named caller-lookup swap (or, for the few listed changes, the
named lines). Anything else fails.

Method: read the migration files in order, find every `create or replace
function workspace.NAME(`, keep the last one before 0110, apply the swap, and
compare text. A create-or-replace keeps a function's grants and comments, and
its header (language, volatility, security definer, search_path) is part of
the compared text, so those are identical too; tests/viewer_role_test.sql
asserts the grants from the catalogue.
"""

from __future__ import annotations

import re
from pathlib import Path

MIGRATIONS = Path(__file__).resolve().parents[3] / "supabase" / "migrations"
THIS = "0110_viewer_role.sql"

# Functions whose ONLY change is the caller lookup.
APP_WRITERS = """app_duplicate_dismiss app_fireflies_connect app_fireflies_disconnect app_flagged_discard
app_flagged_release app_page_mark_reviewed app_page_merge app_page_pin app_page_recheck_done
app_page_restore app_page_save app_page_share_via_tag app_page_source_unlink app_review_decide
app_source_account_add app_source_backfill app_source_recheck app_source_rules_save
app_source_sample_request""".split()
SUBJECT_WRITERS = "page_save source_item_record source_candidates_report source_contacts_report source_ingest_plan".split()

# Functions changed on purpose, with the exact replacements.
CHANGED = {
    "curator_claim": [
        (
            "join workspace.principals o on o.id = s.owner_principal_id and o.active is true",
            "join workspace.principals o on o.id = s.owner_principal_id and o.active is true\n"
            "                                       and o.role is distinct from 'viewer'",
        )
    ],
    "fireflies_hook_record": [
        (
            "begin\n    select a.* into v_acct",
            "begin\n    -- A viewer's delivery is recorded and waits (see the item guard, 0110).\n"
            "    perform set_config('kbe.viewer_item_wait', 'on', true);\n    select a.* into v_acct",
        )
    ],
    "_admin_do_person_add": [
        ("v_role not in ('reader', 'reviewer', 'administrator')", "v_role not in ('reader', 'viewer', 'administrator')"),
        ("'role must be reader, reviewer or administrator'", "'role must be reader, viewer or administrator'"),
        (
            "format('Add %s (%s) as %s. ', v_name, v_email, v_role)",
            "format('Add %s (%s) as %s. ', v_name, v_email,\n"
            "                   case v_role when 'administrator' then 'an Administrator' when 'viewer' then 'a Viewer (read only)' else 'a Member' end)",
        ),
        (
            "else 'They start with no topics; grant topics separately. ' end",
            "when v_role = 'viewer'\n"
            "                    then 'They can only read what is shared with them, and start with no topics; grant topics separately. '\n"
            "                    else 'They start with no topics; grant topics separately. ' end",
        ),
    ],
    "_admin_run": [
        (
            "when 'agent_add'         then return workspace._admin_do_agent_add(p_who, p_args, p_apply);",
            "when 'agent_add'         then return workspace._admin_do_agent_add(p_who, p_args, p_apply);\n"
            "        when 'role_change'       then return workspace._admin_do_role_change(p_who, p_args, p_apply);",
        )
    ],
}

# Functions that are new in 0110.
NEW = {
    "_writer_id",
    "_writer_id_for_oauth_subject",
    "_app_writer",
    "_refuse_readonly_owner",
    "_admin_do_role_change",
    "admin_role_change_preview",
    "admin_role_change_apply",
    "engine_caller_role",
}

APP_SWAP = ("workspace._app_person(", "workspace._app_writer(")
SUBJECT_SWAP = (
    "workspace._principal_id_for_oauth_subject(p_oauth_subject)",
    "workspace._writer_id_for_oauth_subject(p_oauth_subject)",
)


def _definitions(text: str) -> list[tuple[str, str]]:
    """Every (name, full statement) of `create or replace function workspace.NAME(`."""
    found = []
    for m in re.finditer(r"create or replace function workspace\.([a-z_0-9]+)\(", text):
        start = m.start()
        body = re.compile(r"\bas\s+(\$[a-z_]*\$)").search(text, m.end())
        assert body is not None, m.group(1)
        tag = body.group(1)
        end = text.index(tag, body.end()) + len(tag)
        semi = text.index(";", end)
        found.append((m.group(1), text[start : semi + 1]))
    return found


def _earlier_last() -> dict[str, str]:
    last: dict[str, str] = {}
    for path in sorted(MIGRATIONS.glob("0*.sql")):
        if path.name >= THIS:
            break
        for name, statement in _definitions(path.read_text()):
            last[name] = statement
    return last


def _now() -> dict[str, str]:
    return dict(_definitions((MIGRATIONS / THIS).read_text()))


def test_every_redefined_function_is_known() -> None:
    expected = set(APP_WRITERS) | set(SUBJECT_WRITERS) | set(CHANGED) | NEW
    assert set(_now()) == expected, "0110 redefines a function this test does not list (or lacks one it does)"


def test_each_write_function_differs_only_in_the_caller_lookup() -> None:
    before, now = _earlier_last(), _now()
    for names, (old, new) in ((APP_WRITERS, APP_SWAP), (SUBJECT_WRITERS, SUBJECT_SWAP)):
        for name in names:
            assert name in before, f"{name} has no earlier definition"
            assert old in before[name], f"{name} does not use {old}"
            assert now[name] == before[name].replace(old, new), f"{name} differs beyond the caller lookup"


def test_the_listed_changes_are_exactly_those_lines() -> None:
    before, now = _earlier_last(), _now()
    for name, pairs in CHANGED.items():
        expected = before[name]
        for old, new in pairs:
            assert expected.count(old) == 1, f"{name}: {old!r} is not in the earlier definition exactly once"
            expected = expected.replace(old, new)
        assert now[name] == expected, f"{name} differs beyond the listed lines"


def test_reviewers_become_readers_and_the_value_stays_allowed() -> None:
    sql = (MIGRATIONS / THIS).read_text()
    assert "update workspace.principals set role = 'reader' where role = 'reviewer';" in sql
    assert "check (role in ('reader', 'reviewer', 'viewer', 'administrator'))" in sql

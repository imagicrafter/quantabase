"""Migration 0112 (topic owners and the share log) changes no behaviour. It
redefines a few functions only to write one log row before the change they
already made. This test proves each redefined function equals its last earlier
definition plus exactly the listed lines, and that the functions every access
rule rests on are NOT redefined (so they stay byte for byte as they were).

Method: read the migration files in order, keep the last definition of each
function before 0112, apply the listed replacements, and compare text.
"""

from __future__ import annotations

import re
from pathlib import Path

MIGRATIONS = Path(__file__).resolve().parents[3] / "supabase" / "migrations"
THIS = "0112_topic_owners_share_log.sql"

LOG = "perform workspace._share_log_write"

# Functions changed on purpose: the exact replacements (each old text occurs once).
CHANGED: dict[str, list[tuple[str, str]]] = {
    "_admin_do_grant": [
        (
            "    if p_apply then\n        insert into workspace.access_grants (principal_id, domain, granted_by)\n        values (v_person.id, v_topic, p_who.handle);",
            "    if p_apply then\n        " + LOG + "('share', v_topic, v_person.id, null, p_who.id, null);\n"
            "        insert into workspace.access_grants (principal_id, domain, granted_by)\n        values (v_person.id, v_topic, p_who.handle);",
        )
    ],
    "_admin_do_revoke": [
        (
            "    if p_apply then\n        delete from workspace.access_grants g\n        where g.principal_id = v_person.id and g.domain = v_topic;",
            "    if p_apply then\n        " + LOG + "('stop', v_topic, v_person.id, null, p_who.id, null);\n"
            "        delete from workspace.access_grants g\n        where g.principal_id = v_person.id and g.domain = v_topic;",
        )
    ],
    "_topic_remove": [
        (
            "        delete from workspace.access_grants g where g.domain = p_topic;",
            "        " + LOG + "('stop', p_topic, g.principal_id, null, p_who, null)\n"
            "        from workspace.access_grants g where g.domain = p_topic;\n"
            "        delete from workspace.access_grants g where g.domain = p_topic;",
        )
    ],
    "domains_apply": [
        (
            "    delete from workspace.access_grants g\n    where g.domain = 'unclassified'",
            "    " + LOG + "('stop', 'unclassified', g.principal_id, null, null, 'config')\n"
            "    from workspace.access_grants g\n"
            "    where g.domain = 'unclassified' and g.principal_id is distinct from v_owner_id;\n"
            "    delete from workspace.access_grants g\n    where g.domain = 'unclassified'",
        ),
        (
            "    if v_owner_id is not null then\n        insert into workspace.access_grants",
            "    if v_owner_id is not null then\n"
            "        if not exists (select 1 from workspace.access_grants g\n"
            "                       where g.principal_id = v_owner_id and g.domain = 'unclassified') then\n"
            "            " + LOG + "('share', 'unclassified', v_owner_id, null, null, 'config');\n"
            "        end if;\n        insert into workspace.access_grants",
        ),
    ],
    "app_page_share_via_tag": [
        (
            "values (v_item.id, v_item.source, v_item.source_id, v_page.id, v_topic, v_who.id, 'share_via_tag', v_item.topics, v_after);\n",
            "values (v_item.id, v_item.source, v_item.source_id, v_page.id, v_topic, v_who.id, 'share_via_tag', v_item.topics, v_after);\n"
            "        " + LOG + "('page_in', v_topic, null, v_page.id, v_who.id, null);\n",
        )
    ],
    "app_page_source_unlink": [
        (
            "            array(select jsonb_array_elements_text(v_gains->'share_before')), v_page.share_topics);\n",
            "            array(select jsonb_array_elements_text(v_gains->'share_before')), v_page.share_topics);\n"
            "    " + LOG + "('page_out', t, null, v_page.id, v_who.id, null)\n"
            "    from jsonb_array_elements_text(v_gains->'share_before') t\n"
            "    where not (v_page.share_topics @> array[t]);\n",
        )
    ],
}

# Functions that are new in 0112.
NEW = {
    "_topic_owner_of",
    "_topic_owners_backfill",
    "_share_log_backfill",
    "_domains_owner_check",
    "_share_log_write",
    "_share_log_gap",
    "_access_grants_log",
    "_share_log_append_only",
    "app_share_log",
}

# The functions every access rule rests on: 0112 must not redefine any of them.
UNTOUCHED = (
    "_topic_owner _topic_implicit _topic_private _page_visible _page_readable "
    "_resolve_domains_for_principal resolve_domains_for_oauth_subject _document_visible"
).split()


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
    assert set(_now()) == set(CHANGED) | NEW, "0112 redefines a function this test does not list (or lacks one it does)"


def test_the_listed_changes_are_exactly_those_lines() -> None:
    before, now = _earlier_last(), _now()
    for name, pairs in CHANGED.items():
        expected = before[name]
        for old, new in pairs:
            assert expected.count(old) == 1, f"{name}: {old!r} is not in the earlier definition exactly once"
            expected = expected.replace(old, new)
        assert now[name] == expected, f"{name} differs beyond the listed lines"


def test_the_access_rules_are_not_redefined() -> None:
    redefined = set(_now())
    for name in UNTOUCHED:
        assert name not in redefined, f"0112 must not redefine {name}"

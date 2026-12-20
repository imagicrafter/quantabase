"""Migration 0113 (a member's own topics) widens access on purpose, and only
through a grant row. It must not touch the functions every access rule rests on.
It redefines four existing functions by a few exact lines. This test proves each
equals its last earlier definition plus exactly the listed lines, and that the
access rules are NOT redefined (they stay byte for byte as they were).
"""

from __future__ import annotations

import re
from pathlib import Path

MIGRATIONS = Path(__file__).resolve().parents[3] / "supabase" / "migrations"
THIS = "0113_own_topics.sql"

CHANGED: dict[str, list[tuple[str, str]]] = {
    # An administrator tool never grants a member's own topic (the same answer as a made-up one).
    "_admin_do_grant": [
        (
            "    select * into v_domain from workspace.domains d where d.domain = v_topic;\n    if not found then",
            "    select * into v_domain from workspace.domains d where d.domain = v_topic;\n"
            "    -- 0113: a member's own topic is never granted by an administrator tool (the answer of a made-up one).\n"
            "    if not found or exists (select 1 from workspace.own_topics o where o.slug = v_topic) then",
        )
    ],
    # A config apply never adopts, changes or deletes an own topic.
    "domains_apply": [
        (
            "        if v_id = any (v_ids) then",
            "        if exists (select 1 from workspace.own_topics o where o.slug = v_id) then\n"
            "            raise exception 'topic id % is not valid', v_id\n"
            "                using errcode = '22023';\n"
            "        end if;\n"
            "        if v_id = any (v_ids) then",
        ),
        (
            "        where d.domain <> 'unclassified' and d.domain <> all (v_ids)\n",
            "        where d.domain <> 'unclassified' and d.domain <> all (v_ids)\n"
            "          and not exists (select 1 from workspace.own_topics o where o.slug = d.domain)\n",
        ),
    ],
    # S3 follow-up: the log's net matches the transaction by time as well as txid.
    "_share_log_gap": [
        (
            "where l.txid = txid_current() and l.kind in",
            "where l.txid = txid_current() and l.at = transaction_timestamp() and l.kind in",
        )
    ],
    # Shared with me shows a member topic by its name and its owner.
    "app_shared_tree": [
        (
            "'name', coalesce(c.name, d.label, pt.topic),",
            "'name', coalesce(own.name || ' (' || oo.display_name || ')', c.name, d.label, pt.topic),",
        ),
        (
            "left join workspace.domains d on d.domain = pt.topic",
            "left join workspace.domains d on d.domain = pt.topic\n"
            "                              left join workspace.own_topics own on own.slug = pt.topic\n"
            "                              left join workspace.principals oo on oo.id = own.owner_principal_id",
        ),
    ],
    # An own topic carries ONLY ITS OWNER'S pages: a slug owned by someone else never enters share_topics.
    "_page_share_topics_if": [
        (
            "                 where not exists (select 1 from workspace.topic_catalogue c where c.slug = t and c.personal)\n",
            "                 where not exists (select 1 from workspace.topic_catalogue c where c.slug = t and c.personal)\n"
            "                   and not exists (select 1 from workspace.own_topics o where o.slug = t and o.owner_principal_id <> p_owner)\n",
        )
    ],
    # What a person may file under or offer in a source rule: an own topic only to its owner.
    "_src_held": [
        (
            "                 where t <> 'unclassified' order by 1)",
            "                 where t <> 'unclassified'\n"
            "                   and not exists (select 1 from workspace.own_topics o where o.slug = t and o.owner_principal_id <> p_owner)\n"
            "                 order by 1)",
        )
    ],
    "app_page_save": [
        (
            "coalesce(workspace._resolve_domains_for_principal(v_who), array[]::text[]),",
            "workspace._fileable_topics(v_who),",
        )
    ],
    "page_save": [
        (
            "        coalesce(workspace.resolve_domains_for_oauth_subject(p_oauth_subject), array[]::text[]),",
            "        workspace._fileable_topics((select p from workspace.principals p\n"
            "                                    where p.id = workspace._writer_id_for_oauth_subject(p_oauth_subject))),",
        )
    ],
    "app_page_restore": [
        (
            "coalesce(workspace._resolve_domains_for_principal(v_who), array[]::text[]),",
            "workspace._fileable_topics(v_who),",
        )
    ],
    "app_page_share_via_tag": [
        (
            "if not (v_topic = any (workspace._resolve_domains_for_principal(v_who))) then",
            "if not (v_topic = any (workspace._fileable_topics(v_who))) then",
        )
    ],
}

NEW = {
    "_fileable_topics",
    "_own_topic_grants_guard",
    "_own_person",
    "_own_topic_of",
    "_own_topic_name",
    "_own_topic_pages",
    "_own_topic_target",
    "app_my_topic_add",
    "app_my_topic_rename",
    "app_my_topic_remove_preview",
    "app_my_topic_remove_apply",
    "app_my_topic_share_preview",
    "app_my_topic_share_apply",
    "app_my_topic_share_search",
    "app_my_topic_stop",
    "app_my_topic_not_shared",
    "app_shared_leave",
    "app_people_for_sharing",
    "app_my_topics",
    "app_shared_topics",
    "app_topic_names",
}

# The functions every access rule rests on: 0113 must not redefine any of them.
UNTOUCHED = (
    "_topic_owner _topic_implicit _topic_private _page_visible _page_readable "
    "_resolve_domains_for_principal resolve_domains_for_oauth_subject _document_visible "
    "_topic_owner_of _shared_pages _admin_do_revoke _topic_remove"
).split()


def _definitions(text: str) -> list[tuple[str, str]]:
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
    assert set(_now()) == set(CHANGED) | NEW, "0113 redefines a function this test does not list (or lacks one it does)"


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
        assert name not in redefined, f"0113 must not redefine {name}"

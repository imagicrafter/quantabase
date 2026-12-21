"""Migration 0116 (member filing): the writer's own-topic filing is NEW functions beside the owner's, and the three S4
screens that count a topic's pages differ from their 0113 text only where they ask "is the page in this topic". Every
owner-path and access function is NOT redefined (its last text stays the live one).
"""

from __future__ import annotations

import re
from pathlib import Path

MIGRATIONS = Path(__file__).resolve().parents[3] / "supabase" / "migrations"
THIS = "0116_member_filing.sql"

CHANGED: dict[str, list[tuple[str, str]]] = {
    "_own_topic_pages": [
        (
            "and (p_slug = any (p.topics) or p_slug = any (p.share_topics))",
            "and (workspace._in_own_topic(p.topics, p.id, p_slug) or p_slug = any (p.share_topics))",
        )
    ],
    "app_my_topic_remove_preview": [
        (
            "where p.deleted_at is null and p.owner_principal_id = v_who.id and v_t.slug = any (p.topics)",
            "where p.deleted_at is null and p.owner_principal_id = v_who.id and workspace._in_own_topic(p.topics, p.id, v_t.slug)",
        )
    ],
    "app_my_topics": [
        (
            "where p.owner_principal_id = v_who.id and p.deleted_at is null and o.slug = any (p.topics)),",
            "where p.owner_principal_id = v_who.id and p.deleted_at is null and workspace._in_own_topic(p.topics, p.id, o.slug)),",
        ),
        (
            "and o.slug = any (p.topics) and (p.private or not (o.slug = any (p.share_topics)))),",
            "and workspace._in_own_topic(p.topics, p.id, o.slug) and (p.private or not (o.slug = any (p.share_topics)))),",
        ),
    ],
}
NEW = {
    "_in_own_topic",
    "_member_can_file",
    "curator_member_next",
    "curator_member_file_page",
    "curator_member_retry_later",
}
# The owner's filing and every access function: 0116 must leave each exactly as it is.
UNTOUCHED = [
    "curator_item_file", "curator_item_file_due", "curator_item_file_later", "curator_page_file",
    "curator_topic_catalogue", "curator_topic_corpus", "curator_topic_pages", "curator_backfill_pages",
    "curator_backfill_next", "curator_backfill_finish", "curator_page_retry_later", "curator_topic_create",
    "curator_page_save", "curator_claim", "curator_candidates", "curator_page_index", "curator_name_match",
    "_topic_decide", "_topic_catalogue_retry", "_topic_gap_page", "_item_rule_topics_end_wait", "_topic_implicit",
    "_topic_private", "_topic_page_set", "topic_refile_preview", "app_topic_backfill_request", "app_topic_pages",
    "app_topic_page_move", "_curator_item_scope", "_curator_reach", "_curator_item_auto",
    "_resolve_domains_for_principal", "_page_visible", "_page_readable", "_page_share_topics_if", "_topic_owner",
    "app_page_share_via_tag", "_fileable_topics",
]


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


def test_every_function_in_0116_is_known() -> None:
    assert set(_now()) == set(CHANGED) | NEW, "0116 defines a function this test does not list (or lacks one it does)"


def test_the_listed_changes_are_exactly_those_lines() -> None:
    before, now = _earlier_last(), _now()
    for name, pairs in CHANGED.items():
        expected = before[name]
        for old, new in pairs:
            assert expected.count(old) == 1, f"{name}: {old!r} is not in the earlier definition exactly once"
            expected = expected.replace(old, new)
        assert now[name] == expected, f"{name} differs beyond the listed lines"


def test_the_owner_path_and_access_functions_are_not_redefined() -> None:
    redefined = set(_now())
    for name in UNTOUCHED:
        assert name not in redefined, f"0116 must not redefine {name}"


def test_own_topic_membership_feeds_no_access_function() -> None:
    """own_topic_pages is read only by the member functions, the screens that count a topic's pages and, since
    0117, _own_topic_yes (the invariant: an own slug stays shared only with a hand topic or a 'yes' row). A read
    rule (who may read a page) never asks it: the fence only REMOVES a slug from share_topics."""
    allowed = NEW | set(CHANGED) | {
        "_pages_own_topic_fence", "_pages_own_topic_after", "_own_pages_check", "_own_pages_others",
        "app_my_topic_pages_apply", "app_my_topic_find_state", "_find_pages", "_own_topic_pages", "app_my_topics", "_own_topic_yes", "_own_page_yes", "app_page_share_via_tag", "app_page_share_state", "app_page_topic_out",
    }
    for path in sorted(MIGRATIONS.glob("0*.sql")):
        if path.name < THIS:
            continue
        for name, statement in _definitions(path.read_text()):
            if name in allowed:
                continue
            assert not re.search(r"workspace\.own_topic_pages\b", statement), f"{path.name}: {name} reads own_topic_pages"

"""Migration 0117 (own topics are labels, not scope for the writer): every redefined function equals its last earlier
text plus exactly the listed lines; the rest of the read rule and the writer's save path are NOT redefined.
"""

from __future__ import annotations

import re
from pathlib import Path

MIGRATIONS = Path(__file__).resolve().parents[3] / "supabase" / "migrations"
THIS = "0117_member_find.sql"

CHANGED: dict[str, list[tuple[str, str]]] = {
    "_curator_item_scope": [
        (
            "        array(select t from unnest(case when cardinality(v_item.topics) > 0 then v_item.topics\n"
            "                                        else v_item.auto_topics end) t",
            "        array(select t from unnest(case when cardinality(workspace._without_own_topics(v_item.topics)) > 0\n"
            "                                        then v_item.topics\n"
            "                                        else v_item.auto_topics || v_item.topics end) t",
        )
    ],
    "_curator_item_auto": [
        (
            "select coalesce((select cardinality(s.topics) = 0 and s.auto_filed_at is not null",
            "select coalesce((select cardinality(workspace._without_own_topics(s.topics)) = 0 and s.auto_filed_at is not null",
        )
    ],
    "_curator_reach": [
        (
            "    select p_page_topics = p_allowed\n"
            "        or (p_auto and p_page_topics <@ p_allowed\n"
            "            and (cardinality(p_page_topics) > 0",
            "    select workspace._without_own_topics(p_page_topics) = workspace._without_own_topics(p_allowed)\n"
            "        or (p_auto and workspace._without_own_topics(p_page_topics) <@ workspace._without_own_topics(p_allowed)\n"
            "            and (cardinality(workspace._without_own_topics(p_page_topics)) > 0",
        )
    ],
    "curator_page_save": [
        (
            "select * into v_saved from workspace._page_save_as(v_owner, v_allowed, p_page, p_expected_hash, true);",
            "select * into v_saved from workspace._page_save_as(v_owner, v_allowed || workspace._own_topics_in(v_topics, v_owner), p_page, p_expected_hash, true);",
        )
    ],
    "app_page_share_via_tag": [
        (
            "    if not (v_topic = any (v_page.topics)) then",
            "    if not workspace._in_own_topic(v_page.topics, v_page.id, v_topic) then",
        )
    ],
    "_own_topic_pages": [
        (
            "                when p.private then 'It is a private page.'\n",
            "                when p.private then 'It is a private page.'\n"
            "                when exists (select 1 from workspace.own_topic_pages w where w.page_id = p.id and w.topic = p_slug and w.how = 'waiting')\n"
            "                    then 'A source in this topic was added to this page. It is waiting for your yes.'\n"
            "                when exists (select 1 from workspace.share_log l where l.kind = 'page_in' and l.topic = p_slug and l.page_id = p.id)\n"
            "                    then 'It was shared before. A new source arrived, so it is waiting for your yes again.'\n",
        )
    ],
    "app_my_topics": [
        (
            "                       'shared_with', coalesce((",
            "                       'stopped', (select count(*) from workspace.pages p\n"
            "                                   where p.owner_principal_id = v_who.id and p.deleted_at is null and not p.private\n"
            "                                     and workspace._in_own_topic(p.topics, p.id, o.slug) and not (o.slug = any (p.share_topics))\n"
            "                                     and exists (select 1 from workspace.share_log l\n"
            "                                                 where l.kind = 'page_in' and l.topic = o.slug and l.page_id = p.id)),\n"
            "                       'shared_with', coalesce((",
        )
    ],
    "app_ledger": [
        (
            "                                                              'other_usd', round(greatest(d.total - greatest(d.author, 0) - d.cataloguer, 0), 4))",
            "                                                              'members_usd', round(d.members, 4),\n"
            "                                                              'other_usd', round(greatest(d.total - greatest(d.author, 0) - d.cataloguer - d.members, 0), 4))",
        ),
        (
            "                              sum((case when jsonb_typeof(r.stats->('usd:' || coalesce(r.stats->>'writer_model', ''))) = 'number'",
            "                              sum(case when jsonb_typeof(r.stats->'usd_members') = 'number'\n"
            "                                       then (r.stats->>'usd_members')::numeric else 0 end) as members,\n"
            "                              sum((case when jsonb_typeof(r.stats->('usd:' || coalesce(r.stats->>'writer_model', ''))) = 'number'",
        ),
    ],
}
NEW = {
    "_without_own_topics", "_own_topics_in", "_pages_own_topic_fence", "_pages_own_topic_after", "_find_cap", "_find_pages",
    "_own_pages_check", "_own_pages_others", "app_my_topic_pages_preview", "app_my_topic_pages_apply",
    "app_my_topic_find_request", "app_my_topic_find_state", "app_my_topic_find_cancel",
    "curator_member_find_next", "curator_member_find_pages", "curator_member_find_finish",
}
# The rest of the read rule, the writer's retrieval and filing, and the page-save internals: 0117 must leave each as it is.
UNTOUCHED = [
    "_resolve_domains_for_principal", "_page_visible", "_page_readable", "_page_share_topics_if", "_page_share_topics",
    "_pages_share_topics_set", "_source_items_share_topics", "_topic_owner", "curator_candidates", "curator_page_index",
    "curator_name_match", "curator_item_file", "curator_page_file", "curator_claim", "_page_save_as", "_topic_page_set",
    "_curator_topic_twin_check", "_in_own_topic", "_page_share_items", "_page_share_others",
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


def test_every_function_in_0117_is_known() -> None:
    assert set(_now()) == set(CHANGED) | NEW, "0117 defines a function this test does not list (or lacks one it does)"


def test_the_listed_changes_are_exactly_those_lines() -> None:
    before, now = _earlier_last(), _now()
    for name, pairs in CHANGED.items():
        expected = before[name]
        for old, new in pairs:
            assert expected.count(old) == 1, f"{name}: {old!r} is not in the earlier definition exactly once"
            expected = expected.replace(old, new)
        assert now[name] == expected, f"{name} differs beyond the listed lines"


def test_the_rest_of_the_read_rule_and_the_writer_are_not_redefined() -> None:
    redefined = set(_now())
    for name in UNTOUCHED:
        assert name not in redefined, f"0117 must not redefine {name}"

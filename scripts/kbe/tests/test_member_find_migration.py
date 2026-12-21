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
            "        array(select t from unnest(workspace._without_own_topics(\n"
            "                                  case when cardinality(workspace._without_own_topics(v_item.topics)) > 0\n"
            "                                       then v_item.topics\n"
            "                                       else v_item.auto_topics || v_item.topics end)) t",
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
            "            and (cardinality(p_page_topics) > 0\n"
            "                 or not exists (select 1 from workspace.topic_catalogue c\n"
            "                                where c.personal and c.slug = any (p_allowed))));",
            "    select case when p_page_topics is null or p_allowed is null\n"
            "                then p_page_topics = p_allowed\n"
            "                     or (p_auto and p_page_topics <@ p_allowed\n"
            "                         and (cardinality(p_page_topics) > 0\n"
            "                              or not exists (select 1 from workspace.topic_catalogue c\n"
            "                                             where c.personal and c.slug = any (p_allowed))))\n"
            "                else workspace._without_own_topics(p_page_topics) = workspace._without_own_topics(p_allowed)\n"
            "                     or (p_auto and workspace._without_own_topics(p_page_topics) <@ workspace._without_own_topics(p_allowed)\n"
            "                         and (cardinality(workspace._without_own_topics(p_page_topics)) > 0\n"
            "                              or not exists (select 1 from workspace.topic_catalogue c\n"
            "                                             where c.personal and c.slug = any (p_allowed))))\n"
            "           end;",
        )
    ],
    "curator_page_save": [
        ("    v_pending boolean;\nbegin", "    v_pending boolean;\n    v_raw     text[];\n    v_keep    text[];\nbegin"),
        (
            "                      order by 1);\n    v_pending :=",
            "                      order by 1);\n"
            "    -- 0117: an own topic is a label. The page is written without own slugs; an item that carries only\n"
            "    -- own tags and was filed automatically writes its automatic topics.\n"
            "    v_raw := v_topics;\n"
            "    v_topics := workspace._without_own_topics(v_topics);\n"
            "    if cardinality(v_topics) = 0 and cardinality(v_raw) > 0 and v_auto then\n"
            "        v_topics := v_allowed;\n"
            "    end if;\n"
            "    if v_topics is distinct from v_raw then\n"
            "        p_page := jsonb_set(p_page, '{topics}', to_jsonb(v_topics), true);\n"
            "    end if;\n"
            "    v_pending :=",
        ),
        (
            "    select * into v_saved from workspace._page_save_as(v_owner, v_allowed, p_page, p_expected_hash, true);",
            "    -- 0117: a page the writer updates keeps the own slugs it already carries (a hand filing, an old write).\n"
            "    if p_expected_hash is not null then\n"
            "        select array(select t from unnest(p.topics) t where not (t = any (workspace._without_own_topics(p.topics))) order by t)\n"
            "          into v_keep\n"
            "        from workspace.pages p\n"
            "        where p.owner_principal_id = v_owner and p.deleted_at is null\n"
            "          and p.key = lower(btrim(coalesce(p_page->>'key', ''))) and workspace._without_own_topics(p.topics) = v_topics\n"
            "        order by (p.content_hash = p_expected_hash) desc nulls last, p.updated_at desc\n"
            "        limit 1;\n"
            "        if cardinality(coalesce(v_keep, array[]::text[])) > 0 then\n"
            "            v_topics := array(select distinct t from unnest(v_topics || v_keep) t order by 1);\n"
            "            v_allowed := array(select distinct t from unnest(v_allowed || v_keep) t order by 1);\n"
            "            p_page := jsonb_set(p_page, '{topics}', to_jsonb(v_topics), true);\n"
            "        end if;\n"
            "    end if;\n"
            "    select * into v_saved from workspace._page_save_as(v_owner, v_allowed, p_page, p_expected_hash, true);",
        ),
        (
            "and p.key = lower(btrim(coalesce(p_page->>'key', ''))) and p.topics = v_topics",
            "and p.key = lower(btrim(coalesce(p_page->>'key', ''))) and workspace._without_own_topics(p.topics) = v_topics",
        ),
    ],
    "app_page_share_via_tag": [
        (
            "    for v_item in\n"
            "        select i.id, i.topics, i.source, i.source_id from workspace.source_items i\n"
            "        where i.id = any (v_items)",
            "    -- 0117: this button is the owner's yes for this page and topic.\n"
            "    insert into workspace.own_topic_pages (topic, page_id, how)\n"
            "    select v_topic, v_page.id, 'yes' where exists (select 1 from workspace.own_topics o where o.slug = v_topic)\n"
            "    on conflict (topic, page_id) do update set how = 'yes';\n"
            "    for v_item in\n"
            "        select i.id, i.topics, i.source, i.source_id from workspace.source_items i\n"
            "        where i.id = any (v_items)",
        ),
        (
            "        perform workspace._share_log_write('page_in', v_topic, null, v_page.id, v_who.id, null);\n"
            "        v_n := v_n + 1;\n"
            "    end loop;",
            "        v_n := v_n + 1;\n"
            "    end loop;\n"
            "    perform workspace._share_log_write('page_in', v_topic, null, v_page.id, v_who.id, null);",
        ),
        (
            "    return jsonb_build_object('tagged', v_n,",
            "    update workspace.pages p set share_topics = p.share_topics where p.id = v_page.id;\n"
            "    return jsonb_build_object('tagged', v_n,",
        ),
    ],
    "_own_topic_pages": [
        (
            "                when p.private then 'It is a private page.'\n",
            "                when p.private then 'It is a private page.'\n"
            "                when workspace._topics_personal(p.topics) then 'It is in a Personal topic.'\n"
            "                when exists (select 1 from workspace.own_topic_pages w where w.page_id = p.id and w.topic = p_slug and w.how = 'waiting')\n"
            "                    then 'A source in this topic was added to this page. It is waiting for your yes.'\n"
            "                when exists (select 1 from workspace.share_log l where l.kind = 'page_in' and l.topic = p_slug and l.page_id = p.id)\n"
            "                    then 'It was shared before. A new source arrived that is not in this topic yet. Say yes to put it in, or add a source rule.'\n",
        )
    ],
    "app_my_topics": [
        (
            "                       'shared_with', coalesce((",
            "                       'shared', (select count(*) from workspace.pages p\n"
            "                                  where p.owner_principal_id = v_who.id and p.deleted_at is null and not p.private\n"
            "                                    and workspace._in_own_topic(p.topics, p.id, o.slug) and o.slug = any (p.share_topics)),\n"
            "                       'waiting', (select count(*) from workspace.pages p\n"
            "                                   where p.owner_principal_id = v_who.id and p.deleted_at is null and not p.private\n"
            "                                     and workspace._in_own_topic(p.topics, p.id, o.slug) and not (o.slug = any (p.share_topics))\n"
            "                                     and (exists (select 1 from workspace.own_topic_pages w where w.page_id = p.id and w.topic = o.slug and w.how = 'waiting')\n"
            "                                          or exists (select 1 from workspace.share_log l where l.kind = 'page_in' and l.topic = o.slug and l.page_id = p.id))),\n"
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
    "_without_own_topics", "_own_topic_yes", "_own_page_yes", "_pages_own_topic_fence", "_pages_own_topic_after", "_find_cap", "_find_pages",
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

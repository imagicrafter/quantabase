"""Migration 0115 (administrators read only what is shared with them) changes the one function every read rule rests on,
and only narrows it. This test proves each redefined function equals its last earlier definition plus exactly the listed
lines; that the functions the rule calls (the Engine owner's clauses, the page and document checks) are NOT redefined; and
that app_source_tag_set (switched off for every app role) is untouched.
"""

from __future__ import annotations

import re
from pathlib import Path

MIGRATIONS = Path(__file__).resolve().parents[3] / "supabase" / "migrations"
THIS = "0115_admins_read_by_grant.sql"

CHANGED: dict[str, list[tuple[str, str]]] = {'app_topic_add': [('declare\n'
                    "    v_topic text := lower(btrim(coalesce(p_topic, '')));\n"
                    "    v_label text := btrim(coalesce(p_label, ''));\n"
                    'begin\n'
                    '    perform workspace._admin_require(p_email);',
                    'declare\n'
                    "    v_topic text := lower(btrim(coalesce(p_topic, '')));\n"
                    "    v_label text := btrim(coalesce(p_label, ''));\n"
                    '    v_who   workspace.principals%rowtype;\n'
                    '    v_new   boolean;\n'
                    'begin\n'
                    '    v_who := workspace._admin_require(p_email);'),
                   ('    on conflict (domain) do nothing;\n    return found;',
                    '    on conflict (domain) do nothing;\n'
                    '    v_new := found;\n'
                    '    -- 0115: the maker holds the topic they make, as an ordinary grant. Nobody else is '
                    'given it.\n'
                    '    if v_new then\n'
                    "        perform workspace._share_log_write('share', v_topic, v_who.id, null, v_who.id, "
                    'null);\n'
                    '        insert into workspace.access_grants (principal_id, domain, granted_by)\n'
                    '        values (v_who.id, v_topic, v_who.handle)\n'
                    '        on conflict (principal_id, domain) do nothing;\n'
                    '    end if;\n'
                    '    return v_new;')],
 'domains_apply': [('    v_owner_id uuid;\nbegin',
                    '    v_owner_id uuid;\n'
                    '    v_new_ids  text[] := array[]::text[];\n'
                    '    v_new_id   text;\n'
                    'begin'),
                   ('        v_ids := v_ids || v_id;\n        v_locked',
                    '        v_ids := v_ids || v_id;\n'
                    '        if not exists (select 1 from workspace.domains d where d.domain = v_id) then\n'
                    '            v_new_ids := v_new_ids || v_id;\n'
                    '        end if;\n'
                    '        v_locked'),
                   ('    return coalesce(array_length(v_ids, 1), 0);',
                    '    -- 0115: no team topic is born readable by nobody.\n'
                    '    if v_owner_id is not null then\n'
                    '        foreach v_new_id in array v_new_ids loop\n'
                    '            perform workspace._topic_born_readable(v_new_id, v_owner_id);\n'
                    '        end loop;\n'
                    '    end if;\n'
                    '    return coalesce(array_length(v_ids, 1), 0);')],
 '_admin_do_person_reactivate': [("'As an ADMINISTRATOR they will again see every topic that is not marked "
                                  "sensitive and can manage people and topics. '",
                                  "'As an ADMINISTRATOR they can manage people and topics. They read only "
                                  "the topics listed for them. '")],
 '_admin_do_role_change': [("                    'An administrator can see every topic that is not marked "
                            "sensitive and can manage people and topics. '\n"
                            "                    || 'Their pages and sources stay theirs.'",
                            "                    'An administrator can manage people and topics. '\n"
                            "                    || 'They read nothing new: only what is shared with them. "
                            "Their pages and sources stay theirs.'"),
                           ("                    then ' They stop being an administrator at once.' else '' "
                            'end,',
                            "                    then ' They stop managing people and topics at once. What "
                            "was shared with them stays shared.' else '' end,")],
 '_admin_do_person_add': [("then 'An administrator can see every topic that is not marked sensitive and can "
                           "manage people and topics. '",
                           "then 'An administrator can manage people and topics. They start with no topics; "
                           "share topics with them separately. '")],
 '_admin_do_revoke': [('    v_person workspace.principals%rowtype;\n    v_still  boolean;\nbegin',
                       '    v_person workspace.principals%rowtype;\nbegin'),
                      ("    v_still := v_person.role = 'administrator' and exists (\n"
                       '        select 1 from workspace.domains d where d.domain = v_topic and not '
                       'd.sensitive);\n',
                       ''),
                      ('            || case when v_still\n'
                       "                    then ' Note: as an administrator they will still see it, because "
                       "it is not marked sensitive.'\n"
                       "                    else ' They will no longer be able to search or read its "
                       "documents.' end,",
                       "            || ' They will no longer be able to search or read its documents.',")],
 '_admin_do_topic_merge': [('    v_who_sees := case\n'
                            '        when not coalesce((select d.sensitive from workspace.domains d where '
                            'd.domain = v_into.slug), true)\n'
                            "            then 'every administrator (it is not sensitive)'\n"
                            "        else coalesce((select string_agg(o.display_name, ', ' order by "
                            'o.display_name)\n'
                            '                       from workspace.access_grants g join workspace.principals '
                            'o on o.id = g.principal_id\n'
                            '                       where g.domain = v_into.slug and o.id <> p_who.id), '
                            "'only you') end;",
                            "    v_who_sees := coalesce((select string_agg(o.display_name, ', ' order by "
                            'o.display_name)\n'
                            '                            from workspace.access_grants g join '
                            'workspace.principals o on o.id = g.principal_id\n'
                            '                            where g.domain = v_into.slug and o.id <> p_who.id), '
                            "'only you');")],
 '_admin_do_grant': [("|| case when v_domain.sensitive then ' This topic is marked SENSITIVE.' else '' end",
                      "|| case when v_domain.sensitive then ' This topic is Restricted: it needs a second "
                      "yes to share.' else '' end"),
                     ("raise exception 'this topic is marked sensitive; granting it needs the explicit "
                      "sensitive acknowledgement'",
                      "raise exception 'this topic is Restricted; sharing it needs the explicit sensitive "
                      "acknowledgement'")],
 'app_sharing_matrix': [("                        when not s.sensitive and pe.role = 'administrator' then "
                         "'administrator'\n",
                         '')],
 'app_sharing_person': [('                                when not d.sensitive and v_p.role = '
                         "'administrator' then 'administrator'\n",
                         '')],
 '_resolve_domains_for_principal': [("    if p.role = 'administrator' then\n"
                                     '        select coalesce(array_agg(distinct d.domain), '
                                     'array[]::text[])\n'
                                     '        into v_domains\n'
                                     '        from workspace.domains d\n'
                                     '        where d.sensitive is false\n'
                                     '           or exists (\n'
                                     '               select 1 from workspace.access_grants g\n'
                                     '               where g.principal_id = p.id\n'
                                     '                 and g.domain = d.domain\n'
                                     '           );\n'
                                     '    else\n'
                                     '        select coalesce(array_agg(distinct g.domain), '
                                     'array[]::text[])\n'
                                     '        into v_domains\n'
                                     '        from workspace.access_grants g\n'
                                     '        where g.principal_id = p.id;\n'
                                     '    end if;\n',
                                     '    -- 0115: everyone reads their grant rows (an administrator too), '
                                     "plus the Engine owner's own clauses.\n"
                                     '    select coalesce(array_agg(distinct g.domain), array[]::text[])\n'
                                     '    into v_domains\n'
                                     '    from workspace.access_grants g\n'
                                     '    where g.principal_id = p.id;\n')]}

NEW = {"_admin_old_read_rule", "_admins_keep_reads", "_topic_born_readable", "engine_admins_read_by_grant"}

# The functions the read rule calls, and the one that must stay off: 0115 must not redefine any of them.
UNTOUCHED = (
    "_topic_owner _topic_implicit _topic_private _page_visible _page_readable resolve_domains_for_oauth_subject "
    "_document_visible _fileable_topics _src_held _share_log_write _access_grants_log app_source_tag_set"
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
    assert set(_now()) == set(CHANGED) | NEW, "0115 redefines a function this test does not list (or lacks one it does)"


def test_the_listed_changes_are_exactly_those_lines() -> None:
    before, now = _earlier_last(), _now()
    for name, pairs in CHANGED.items():
        expected = before[name]
        for old, new in pairs:
            assert expected.count(old) == 1, f"{name}: {old!r} is not in the earlier definition exactly once"
            expected = expected.replace(old, new)
        assert now[name] == expected, f"{name} differs beyond the listed lines"


def test_the_rest_of_the_read_rule_is_not_redefined() -> None:
    redefined = set(_now())
    for name in UNTOUCHED:
        assert name not in redefined, f"0115 must not redefine {name}"


def test_the_old_rule_copy_is_the_old_body() -> None:
    """The backfill's copy of the old rule is the 0089 body, byte for byte, under another name."""
    old = _earlier_last()["_resolve_domains_for_principal"]
    copy = _now()["_admin_old_read_rule"]
    assert copy[copy.index("as $$") :] == old[old.index("as $$") :]

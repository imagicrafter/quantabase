-- share_log_test.sql -- checks for migration 0112 (Quantabase 1.1, slice S3):
-- topics get an owner and every share is logged, with NO behaviour change.
--   1. the owner column: backfill (curator and Personal topics are the Engine
--      owner's; config and administrator-made topics stay null), never an agent or
--      a viewer, nothing changes hands when the owner is switched off or made a viewer
--   2. the log gets exactly one row, with the right actor, for each path that
--      changes a grant row: grant, revoke, grant-revoke-grant again (three rows),
--      topic delete, config apply, share via tag (page_in), unlink (page_out)
--   3. a direct insert or delete (as the superuser and as service_role) still logs,
--      with no actor; deleting a person logs "person removed"
--   4. the log cannot be updated, deleted or truncated by anyone; the engine role
--      and the support login hold no privilege on it
--   5. app_share_log: administrators only
--   6. the backfill: one share per grant, one page_in per Share-via-tag audit row,
--      all marked "before the log began"
--   7. reads do not change: what an administrator, a member and the Engine owner read
--      is identical after owners are set, moved and cleared and grants cycle
--   8. app_source_tag_set is callable by no application role
-- Run by apply_local.sh as a superuser. One transaction, rolled back.
-- Fiction only: .example domains, invented names.

begin;

create or replace function pg_temp.state_of(p_sql text)
returns text language plpgsql as $$
begin
    execute p_sql;
    return 'ok';
exception when others then
    return sqlstate;
end;
$$;

insert into workspace.domains (domain, label, sensitive) values
    ('sg-team', 'Team', false), ('sg-cur', 'Filed by the curator', false), ('sg-cfg', 'From config', false),
    ('sg-adm', 'Made by an administrator', false), ('sg-gone', 'Short lived', false), ('personal', 'Personal', true)
on conflict (domain) do nothing;
insert into workspace.topic_catalogue (slug, name, description, created_by, personal) values
    ('sg-team', 'Team', 'Shared.', 'owner', false), ('sg-cur', 'Filed by the curator', 'Curator made.', 'curator', false),
    ('sg-cfg', 'From config', 'Config.', 'owner', false), ('sg-gone', 'Short lived', 'Goes away.', 'owner', false),
    ('personal', 'Personal', 'Personal pages.', 'owner', true)
on conflict (slug) do update set personal = excluded.personal;
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('sg-eng',  'Eng Owner',  'administrator', 'eng@sg.example',  true, 'sub-sg-eng',  'tok-sg-eng'),
    ('sg-adm',  'Ann Admin',  'administrator', 'adm@sg.example',  true, 'sub-sg-adm',  'tok-sg-adm'),
    ('sg-ona',  'Ona Owner',  'reader',        'ona@sg.example',  true, 'sub-sg-ona',  'tok-sg-ona'),
    ('sg-mem',  'Mem Ashby',  'reader',        'mem@sg.example',  true, 'sub-sg-mem',  'tok-sg-mem'),
    ('sg-vic',  'Vic Viewer', 'viewer',        'vic@sg.example',  true, 'sub-sg-vic',  'tok-sg-vic');
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, kind)
values ('sg-agent', 'Agent One', 'reader', 'agent1@agent.invalid', true, 'cfst:abcdefabcdefabcdefabcdefabcdefaa.access', 'agent');
delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"eng@sg.example"}}}');

create or replace function pg_temp.pid(h text) returns uuid language sql as $$
    select id from workspace.principals where handle = h; $$;
create or replace function pg_temp.who(h text) returns workspace.principals language sql as $$
    select * from workspace.principals where handle = h; $$;
create or replace function pg_temp.n_log(p_topic text, p_kind text default null) returns bigint language sql as $$
    select count(*) from workspace.share_log where topic = p_topic and (p_kind is null or kind = p_kind) and not backfilled; $$;

-- 1. The owner column ---------------------------------------------------------------------------
do $$
declare
    v_n integer;
begin
    update workspace.domains set owner_principal_id = null;
    v_n := workspace._topic_owners_backfill();
    assert (select owner_principal_id from workspace.domains where domain = 'sg-cur') = pg_temp.pid('sg-eng'),
        'a curator-made topic is the Engine owner''s';
    assert (select owner_principal_id from workspace.domains where domain = 'personal') = pg_temp.pid('sg-eng'),
        'the Personal topic is the Engine owner''s';
    assert (select count(*) from workspace.domains where domain in ('sg-team', 'sg-cfg', 'sg-adm', 'sg-gone') and owner_principal_id is not null) = 0,
        'a config, owner-made or administrator-made topic stays a team topic (null)';
    assert not exists (select 1 from workspace.domains d
                       where d.owner_principal_id is not null
                         and not (d.domain in ('personal', 'personal-private')
                                  or exists (select 1 from workspace.topic_catalogue c where c.slug = d.domain and (c.created_by = 'curator' or c.personal)))),
        'the backfill owns nothing else';
    assert workspace._topic_owners_backfill() = 0, 'running it again changes nothing';
    assert workspace._topic_owner_of('sg-cur') = pg_temp.pid('sg-eng') and workspace._topic_owner_of('sg-team') is null, 'the internal reader';

    -- Never an agent, never a viewer.
    assert pg_temp.state_of($q$update workspace.domains set owner_principal_id = (select id from workspace.principals where handle = 'sg-agent') where domain = 'sg-team'$q$) = 'KB001',
        'an agent cannot own a topic';
    assert pg_temp.state_of($q$update workspace.domains set owner_principal_id = (select id from workspace.principals where handle = 'sg-vic') where domain = 'sg-team'$q$) = 'KB001',
        'a viewer cannot own a topic';
    assert pg_temp.state_of($q$insert into workspace.domains (domain, label, owner_principal_id) select 'sg-new', 'New', id from workspace.principals where handle = 'sg-vic'$q$) = 'KB001',
        'nor on a new topic';
    update workspace.domains set owner_principal_id = pg_temp.pid('sg-ona') where domain = 'sg-team';
    assert (select owner_principal_id from workspace.domains where domain = 'sg-team') = pg_temp.pid('sg-ona'), 'a member can own one';
    -- Nothing changes hands by itself.
    update workspace.principals set active = false where handle = 'sg-ona';
    update workspace.principals set role = 'viewer' where handle = 'sg-ona';
    assert (select owner_principal_id from workspace.domains where domain = 'sg-team') = pg_temp.pid('sg-ona'),
        'a switched-off or demoted owner keeps the topic';
    update workspace.domains set label = 'Team (renamed)' where domain = 'sg-team';
    update workspace.principals set active = true, role = 'reader' where handle = 'sg-ona';
    assert pg_temp.state_of($q$delete from workspace.principals where handle = 'sg-ona'$q$) = '23503', 'a person who owns a topic cannot be deleted';
    update workspace.domains set owner_principal_id = null where domain = 'sg-team';
    assert (select count(*) from workspace.share_log where not backfilled and kind in ('share', 'stop')) = 0,
        'switching people off and on, and owners, logged no share';
end $$;

-- 7a. What each caller reads, before anything else happens ---------------------------------------
create temp table sg_reads (who text, tool text, ids uuid[]);
insert into workspace.pages (owner_principal_id, drawer, key, title, body, topics, share_topics, content_hash) values
    (pg_temp.pid('sg-ona'), 'organisations', 'sg-one.example', 'One', 'x', array['sg-cfg'], array['sg-cfg'], 'h1'),
    (pg_temp.pid('sg-ona'), 'organisations', 'sg-two.example', 'Two', 'x', array['sg-team'], array['sg-team'], 'h2'),
    (pg_temp.pid('sg-eng'), 'organisations', 'sg-three.example', 'Three', 'x', array['sg-cur'], array['sg-cur'], 'h3');
insert into workspace.access_grants (principal_id, domain, granted_by)
select pg_temp.pid('sg-mem'), 'sg-cfg', 'sg-adm';
create or replace function pg_temp.snap(p_label text) returns void language sql as $$
    insert into sg_reads
    select w.sub, p_label, coalesce(array_agg(r.id order by r.id), array[]::uuid[])
    from (values ('sub-sg-adm'), ('sub-sg-mem'), ('sub-sg-eng'), ('sub-sg-vic')) w(sub)
    left join lateral workspace.entity_rows(w.sub, null, 5000) r on true
    group by w.sub; $$;
select pg_temp.snap('before');

-- 2. One row, the right actor, for each path ---------------------------------------------------------
do $$
declare
    v_row workspace.share_log%rowtype;
begin
    -- grant (administrator tool)
    perform workspace._admin_do_grant(pg_temp.who('sg-adm'), jsonb_build_object('topic', 'sg-team', 'person_email', 'ona@sg.example'), true);
    assert pg_temp.n_log('sg-team') = 1, 'one row for a grant, not two';
    select * into v_row from workspace.share_log where topic = 'sg-team' and not backfilled;
    assert v_row.kind = 'share' and v_row.actor_id = pg_temp.pid('sg-adm') and v_row.person_id = pg_temp.pid('sg-ona')
           and v_row.reason is null and v_row.page_id is null and v_row.actor_name like 'Ann Admin%' and v_row.person_name like 'Ona Owner%',
        format('a grant: share, by the administrator, for Ona, no reason: %s', v_row);
    -- revoke
    perform workspace._admin_do_revoke(pg_temp.who('sg-adm'), jsonb_build_object('topic', 'sg-team', 'person_email', 'ona@sg.example'), true);
    assert pg_temp.n_log('sg-team') = 2 and pg_temp.n_log('sg-team', 'stop') = 1, 'one row for a revoke';
    assert (select actor_id from workspace.share_log where topic = 'sg-team' and kind = 'stop') = pg_temp.pid('sg-adm'), 'by the administrator';
    -- grant again in the same transaction: grant, revoke, grant = three rows (nothing is consumed)
    perform workspace._admin_do_grant(pg_temp.who('sg-adm'), jsonb_build_object('topic', 'sg-team', 'person_email', 'ona@sg.example'), true);
    assert (select array_agg(kind order by id) from workspace.share_log where topic = 'sg-team' and not backfilled) = array['share', 'stop', 'share'],
        'grant, revoke, grant again: three rows, in order';
    -- a preview writes nothing
    perform workspace._admin_do_revoke(pg_temp.who('sg-adm'), jsonb_build_object('topic', 'sg-team', 'person_email', 'ona@sg.example'), false);
    assert pg_temp.n_log('sg-team') = 3, 'a preview logs nothing';
    perform workspace._admin_do_revoke(pg_temp.who('sg-adm'), jsonb_build_object('topic', 'sg-team', 'person_email', 'ona@sg.example'), true);
    assert pg_temp.n_log('sg-team') = 4;

    -- the same sequence made by direct statements (no function): also three rows, null actor
    insert into workspace.access_grants (principal_id, domain) values (pg_temp.pid('sg-mem'), 'sg-adm');
    delete from workspace.access_grants where principal_id = pg_temp.pid('sg-mem') and domain = 'sg-adm';
    insert into workspace.access_grants (principal_id, domain) values (pg_temp.pid('sg-mem'), 'sg-adm');
    assert (select array_agg(kind order by id) from workspace.share_log where topic = 'sg-adm' and not backfilled) = array['share', 'stop', 'share'],
        'direct: grant, revoke, grant again: three rows';
    assert not exists (select 1 from workspace.share_log where topic = 'sg-adm' and (actor_id is not null or reason is distinct from 'direct change')),
        'direct changes have no actor and the reason "direct change"';
    -- a function grant followed by a direct revoke and a direct grant: each real event, once
    perform workspace._admin_do_grant(pg_temp.who('sg-adm'), jsonb_build_object('topic', 'sg-cur', 'person_email', 'mem@sg.example'), true);
    delete from workspace.access_grants where principal_id = pg_temp.pid('sg-mem') and domain = 'sg-cur';
    insert into workspace.access_grants (principal_id, domain) values (pg_temp.pid('sg-mem'), 'sg-cur');
    assert (select array_agg(kind || ':' || coalesce(actor_id::text, '-') order by id) from workspace.share_log where topic = 'sg-cur' and not backfilled)
           = array['share:' || pg_temp.pid('sg-adm'), 'stop:-', 'share:-'], 'mixed: each real event once, the actor where it was known';
    delete from workspace.access_grants where domain = 'sg-cur';
end $$;

-- topic delete (the only holder is the caller): one stop by the caller
do $$
begin
    insert into workspace.access_grants (principal_id, domain, granted_by) values (pg_temp.pid('sg-eng'), 'sg-gone', 'sg-eng');
    assert pg_temp.n_log('sg-gone', 'share') = 1, 'the direct grant logged once';
    perform workspace._topic_remove(pg_temp.pid('sg-eng'), 'sg-gone', null);
    assert pg_temp.n_log('sg-gone', 'stop') = 1, 'one stop when a topic is deleted';
    assert (select actor_id from workspace.share_log where topic = 'sg-gone' and kind = 'stop') = pg_temp.pid('sg-eng'), 'by the person who deleted it';
    assert not exists (select 1 from workspace.domains where domain = 'sg-gone'), 'and the topic is gone';
end $$;

-- config apply: the unclassified grants
do $$
declare
    v_list jsonb := (select jsonb_agg(jsonb_build_object('id', d.domain, 'label', d.label, 'sensitive', d.sensitive))
                     from workspace.domains d where d.domain <> 'unclassified');
begin
    insert into workspace.access_grants (principal_id, domain) values (pg_temp.pid('sg-mem'), 'unclassified');
    delete from workspace.access_grants where principal_id = pg_temp.pid('sg-eng') and domain = 'unclassified';
    perform workspace.domains_apply(v_list);
    assert (select count(*) from workspace.share_log where topic = 'unclassified' and reason = 'config' and kind = 'stop' and person_id = pg_temp.pid('sg-mem')) = 1,
        'the config apply took it from a non-owner, logged once, reason config';
    assert (select count(*) from workspace.share_log where topic = 'unclassified' and reason = 'config' and kind = 'share' and person_id = pg_temp.pid('sg-eng')) = 1,
        'and gave it to the owner, logged once, reason config';
    assert not exists (select 1 from workspace.share_log where topic = 'unclassified' and reason = 'config' and actor_id is not null), 'no actor for the system';
    perform workspace.domains_apply(v_list);
    assert (select count(*) from workspace.share_log where topic = 'unclassified' and reason = 'config') = 2, 'a second apply changes and logs nothing';
end $$;

-- share via tag and unlink: page_in and page_out
do $$
declare
    v_item uuid;
    v_item2 uuid;
    v_page uuid;
    v_r jsonb;
begin
    insert into workspace.access_grants (principal_id, domain, granted_by) values (pg_temp.pid('sg-ona'), 'sg-team', 'sg-adm') on conflict do nothing;
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash, auto_topics, auto_personal, auto_filed_at)
    values (pg_temp.pid('sg-ona'), 'gmail', 'sg-i1', 1, 'sg-i1', 'x', '{}', 'h-i1', array['sg-team'], 'none', now()) returning id into v_item;
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    values (pg_temp.pid('sg-ona'), 'organisations', 'sg-tag.example', 'Tag', array['sg-team'], '# t', 'h-tag',
            jsonb_build_array(jsonb_build_object('item', v_item::text))) returning id into v_page;
    v_r := workspace.app_page_share_via_tag('ona@sg.example', v_page, 'sg-team',
        array(select (x->>'id')::uuid from jsonb_array_elements(workspace.app_page_share_preview('ona@sg.example', v_page, 'sg-team')->'pages') x));
    assert (v_r->>'tagged')::int = 1, format('tagged: %s', v_r);
    assert (select count(*) from workspace.share_log where kind = 'page_in' and page_id = v_page and topic = 'sg-team' and not backfilled) = 1, 'one page_in';
    assert (select actor_id from workspace.share_log where kind = 'page_in' and page_id = v_page and not backfilled) = pg_temp.pid('sg-ona'), 'by the owner';
    assert (select share_topics from workspace.pages where id = v_page) = array['sg-team'], 'the page is shared';
    v_r := workspace.app_page_source_unlink('ona@sg.example', v_page, v_item, array[]::text[]);
    assert (select count(*) from workspace.share_log where kind = 'page_out' and page_id = v_page and topic = 'sg-team') = 1,
        format('one page_out when the page leaves the shared topic: %s', v_r);
    assert (select actor_id from workspace.share_log where kind = 'page_out' and page_id = v_page) = pg_temp.pid('sg-ona'), 'by the owner';
    delete from workspace.access_grants where principal_id = pg_temp.pid('sg-ona') and domain = 'sg-team';
end $$;

-- no grant row changes: no log row
do $$
declare
    v_before bigint := (select count(*) from workspace.share_log);
begin
    update workspace.principals set active = false where handle = 'sg-mem';
    update workspace.principals set active = true where handle = 'sg-mem';
    update workspace.principals set active = false where handle = 'sg-mem';
    update workspace.principals set active = true where handle = 'sg-mem';
    assert (select count(*) from workspace.share_log) = v_before, 'switching a person off or on logs nothing';
end $$;

-- 3. service_role and a person removed ----------------------------------------------------------------------
set local role service_role;
do $$
begin
    insert into workspace.access_grants (principal_id, domain) values ((select id from workspace.principals where handle = 'sg-vic'), 'sg-team');
end $$;
reset role;
do $$
begin
    assert (select count(*) from workspace.share_log where topic = 'sg-team' and person_id = pg_temp.pid('sg-vic') and reason = 'direct change' and actor_id is null) = 1,
        'a direct write as service_role logs, with no actor';
    delete from workspace.principals where handle = 'sg-vic';
    assert (select count(*) from workspace.share_log where topic = 'sg-team' and kind = 'stop' and reason = 'person removed' and actor_id is null and person_name is null) = 1,
        'deleting a person logs "person removed" (the name is gone with them)';
end $$;

-- 4. Append only; no privilege for the engine role or the support login ---------------------------------
do $$
declare
    t text;
begin
    assert pg_temp.state_of('update workspace.share_log set topic = topic') = '42501', 'no update';
    assert pg_temp.state_of('delete from workspace.share_log') = '42501', 'no delete';
    assert pg_temp.state_of('truncate workspace.share_log') = '42501', 'no truncate';
    foreach t in array array['kb_engine', 'service_role', 'anon', 'authenticated', 'kb_support'] loop
        if exists (select 1 from pg_roles where rolname = t) then
            assert not has_table_privilege(t, 'workspace.share_log', 'select, insert, update, delete, truncate, references, trigger'),
                format('%s holds no privilege on the log', t);
        end if;
    end loop;
    assert not exists (select 1 from pg_proc p where p.pronamespace = 'workspace'::regnamespace
                       and p.proname in ('_share_log_write', '_share_log_gap', '_access_grants_log', '_topic_owner_of',
                                         '_topic_owners_backfill', '_share_log_backfill', '_share_log_append_only', '_domains_owner_check')
                       and has_function_privilege('kb_engine', p.oid, 'execute')), 'kb_engine cannot run any internal function of the log';
end $$;
set local role kb_engine;
do $$
begin
    assert pg_temp.state_of('select 1 from workspace.share_log') = '42501', 'the engine role cannot read the table';
    assert pg_temp.state_of('delete from workspace.share_log') = '42501', 'the engine role cannot delete from it';
    assert pg_temp.state_of($q$select workspace._share_log_write('share', 'x', gen_random_uuid(), null, null, null)$q$) = '42501', 'nor write a row';
    assert pg_temp.state_of('delete from workspace.access_grants') = '42501', 'the engine role has no direct way to change grants either';
end $$;
reset role;

-- 5. app_share_log: administrators only ----------------------------------------------------------------------------
do $$
declare
    r jsonb;
begin
    r := workspace.app_share_log('adm@sg.example', 5, 0);
    assert jsonb_array_length(r->'rows') = 5 and (r->>'total')::int > 5, 'an administrator reads the log, a slice';
    assert (r->'rows'->0->>'id')::bigint > (r->'rows'->1->>'id')::bigint, 'newest first';
    assert pg_temp.state_of($q$select workspace.app_share_log('mem@sg.example')$q$) = '42501', 'a member is refused';
    assert pg_temp.state_of($q$select workspace.app_share_log('nobody@sg.example')$q$) = '42501', 'a stranger is refused';
    assert has_function_privilege('kb_engine', 'workspace.app_share_log(text, integer, integer)', 'execute'), 'granted to the engine role';
end $$;

-- 6. The backfill ----------------------------------------------------------------------------------------------------
do $$
declare
    v_grants bigint;
    v_audit bigint;
begin
    alter table workspace.share_log disable trigger share_log_no_change;
    delete from workspace.share_log;
    alter table workspace.share_log enable trigger share_log_no_change;
    perform workspace._share_log_backfill();
    select count(*) into v_grants from workspace.access_grants;
    select count(*) into v_audit from workspace.source_item_tag_audit where action = 'share_via_tag' and page_id is not null and topic is not null;
    assert (select count(*) from workspace.share_log where kind = 'share') = v_grants, 'one share per grant row';
    assert (select count(*) from workspace.share_log where kind = 'page_in') = v_audit and v_audit >= 1, 'one page_in per Share-via-tag audit row';
    assert not exists (select 1 from workspace.share_log where not backfilled or reason is distinct from 'before the log began'), 'all marked before the log began';
    assert (select actor_id from workspace.share_log where topic = 'sg-cfg' and person_id = pg_temp.pid('sg-mem')) = pg_temp.pid('sg-adm'),
        'the actor comes from granted_by when it names a person';
end $$;

-- 7b. Reads are identical after owners moved, grants cycled, the backfill ran ----------------------------------------------
do $$
begin
    update workspace.domains set owner_principal_id = pg_temp.pid('sg-ona') where domain in ('sg-cfg', 'sg-adm', 'sg-team');
    update workspace.domains set owner_principal_id = pg_temp.pid('sg-adm') where domain = 'sg-cur';
    perform workspace._share_log_backfill();
    insert into workspace.access_grants (principal_id, domain) values (pg_temp.pid('sg-adm'), 'sg-team');
    delete from workspace.access_grants where principal_id = pg_temp.pid('sg-adm') and domain = 'sg-team';
    update workspace.domains set owner_principal_id = null;
    perform workspace._topic_owners_backfill();
    perform pg_temp.snap('after');
    assert not exists (
        select 1 from sg_reads a join sg_reads b on a.who = b.who and a.tool = 'before' and b.tool = 'after' and a.ids is distinct from b.ids),
        'what the administrator, the member and the Engine owner read is identical';
    assert (select count(*) from sg_reads where tool = 'before') = 4 and (select count(*) from sg_reads where tool = 'after') = 4, 'all four callers compared';
    assert (select cardinality(ids) from sg_reads where who = 'sub-sg-mem' and tool = 'after') >= 1, 'and the member does read something (the check is not empty)';
end $$;

-- 8. app_source_tag_set must never be callable again as written. It gives the caller a topic
-- by NAME (it takes the tag's text and grants the caller the topic with that name). 0063 revoked it.
do $$
declare
    r text;
begin
    foreach r in array array['kb_engine', 'service_role', 'anon', 'authenticated'] loop
        if exists (select 1 from pg_roles where rolname = r) then
            assert not has_function_privilege(r, 'workspace.app_source_tag_set(text, uuid, boolean, boolean)', 'execute'),
                format('%s must not be able to run app_source_tag_set', r);
        end if;
    end loop;
end $$;

rollback;

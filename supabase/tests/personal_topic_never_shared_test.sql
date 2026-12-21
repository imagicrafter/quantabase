-- personal_topic_never_shared_test.sql -- checks for migration 0121:
--   1  Share (the preview and the apply) refuses a Personal topic, for a person and for an agent, with and without the second yes
--   2  a document tagged with a Personal topic is read by nobody but the people who held it before (nobody who was shared it)
--   3  both directions stay closed together: a topic someone else holds cannot be marked Personal; a Personal topic cannot be shared
--   4  a share already standing on a Personal topic ends through the stop path (a stop row with its reason, a count), for anyone but
--      the topic's owner and the Engine owner; the owner's own reading stays
--   5  Who sees what says which topics are Personal, counts people apart from agents, and finds holders by name
-- Fiction only. One transaction, rolled back.
begin;

create or replace function pg_temp.eng(p_sql text) returns jsonb language plpgsql as $$
declare r jsonb;
begin
    execute 'set local role kb_engine'; execute p_sql into r; execute 'reset role'; return r;
exception when others then execute 'reset role'; return jsonb_build_object('error', sqlerrm);
end $$;

insert into workspace.domains (domain, label, sensitive) values ('pn-pers', 'Personal', true), ('pn-cur', 'Curated', true), ('pn-team', 'Team', false);
insert into workspace.topic_catalogue (slug, name, created_by, personal) values ('pn-pers', 'Personal', 'owner', true), ('pn-cur', 'Curated', 'curator', false);
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('pn-eng', 'Eng Owner',  'administrator', 'eng@pn.example', true, 'sub-pn-eng', 't1'),
    ('pn-ann', 'Ann Admin',  'administrator', 'ann@pn.example', true, 'sub-pn-ann', 't2'),
    ('pn-ona', 'Ona Example','reader',        'ona@pn.example', true, 'sub-pn-ona', 't3'),
    ('pn-bea', 'Bea Bell',   'reader',        'bea@pn.example', true, 'sub-pn-bea', 't4');
delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"eng@pn.example"}}}');
update workspace.domains set owner_principal_id = (select id from workspace.principals where handle = 'pn-eng') where domain in ('pn-pers', 'pn-cur');
insert into workspace.access_grants (principal_id, domain) select id, 'pn-pers' from workspace.principals where handle = 'pn-eng';
insert into workspace.documents (source, external_id, source_hash, title, body, domains) values
    ('wiki', 'pn-d1', 'h', 'PNPERSDOC', 'PNPERSDOC body', array['pn-pers']);

do $$
declare
    v jsonb; v_agent text;
begin
    -- 1. refused, with and without the second yes
    for v in select pg_temp.eng(format($q$select workspace.admin_grant_preview('ann@pn.example', 'bea@pn.example', 'pn-pers', %s)$q$, a)) from unnest(array['false', 'true']) a loop
        assert v->>'error' = 'A Personal topic is yours alone and cannot be shared', 'preview refused: ' || v::text;
    end loop;
    v := pg_temp.eng($q$select workspace.admin_grant_apply('ann@pn.example', 'bea@pn.example', 'pn-pers', true, 'x')$q$);
    assert v->>'error' is not null, 'apply refused: ' || v::text;
    assert not exists (select 1 from workspace.access_grants g join workspace.principals p on p.id = g.principal_id where p.handle = 'pn-bea' and g.domain = 'pn-pers'), 'no grant row';
    -- an agent
    v := pg_temp.eng($q$select workspace.admin_agent_add_preview('{"kind":"app","principal":"eng@pn.example"}'::jsonb, 'pnagent', 'Pn agent', 'a1b2c3d4e5f60718293a4b5c6d7e8f90.access')$q$);
    perform pg_temp.eng(format($q$select workspace.admin_agent_add_apply('{"kind":"app","principal":"eng@pn.example"}'::jsonb, 'pnagent', 'Pn agent', 'a1b2c3d4e5f60718293a4b5c6d7e8f90.access', %L)$q$, v->>'confirm_code'));
    v := pg_temp.eng($q$select workspace.admin_grant_preview('ann@pn.example', 'pnagent@agent.invalid', 'pn-pers', true)$q$);
    assert v->>'error' = 'A Personal topic is yours alone and cannot be shared', 'agent refused: ' || v::text;
    -- a team topic is not affected
    v := pg_temp.eng($q$select workspace.admin_grant_preview('ann@pn.example', 'bea@pn.example', 'pn-team', false)$q$);
    assert v->>'error' is null, 'a team topic still previews: ' || v::text;

    -- 2. Bea reads no document tagged with the Personal topic
    assert coalesce(pg_temp.eng($q$select to_jsonb(d) from workspace.document_get('sub-pn-bea', (select id from workspace.documents where external_id = 'pn-d1')) d$q$)::text, '') not like '%PNPERSDOC%',
        'Bea reads no document tagged Personal';

    -- 3. the other direction: a topic someone else holds cannot be marked Personal
    insert into workspace.access_grants (principal_id, domain) select id, 'pn-cur' from workspace.principals where handle = 'pn-bea';
    v := pg_temp.eng($q$select workspace.app_topic_personal_set('eng@pn.example', 'pn-cur', true)$q$);
    assert v->>'error' is not null, 'marking a held topic Personal is refused: ' || v::text;
    assert not (select personal from workspace.topic_catalogue where slug = 'pn-cur'), 'still not Personal';
end $$;

-- 4. a standing share ends through the stop path
do $$
declare v_n integer;
begin
    insert into workspace.access_grants (principal_id, domain) select id, 'pn-pers' from workspace.principals where handle in ('pn-bea', 'pn-ona');
    v_n := workspace._personal_shares_end();
    assert v_n = 2, 'two standing shares ended: ' || v_n;
    assert not exists (select 1 from workspace.access_grants where domain = 'pn-pers' and principal_id in (select id from workspace.principals where handle in ('pn-bea', 'pn-ona'))), 'rows gone';
    assert exists (select 1 from workspace.access_grants g join workspace.principals p on p.id = g.principal_id where p.handle = 'pn-eng' and g.domain = 'pn-pers'), 'the owner keeps theirs';
    assert (select count(*) from workspace.share_log where kind = 'stop' and topic = 'pn-pers' and reason = 'a Personal topic is never shared') = 2, 'two stop rows with the reason';
    assert workspace._personal_shares_end() = 0, 'a second run finds nothing';
end $$;

-- 5. the screen's numbers
do $$
declare v jsonb;
begin
    v := pg_temp.eng($q$select workspace.app_sharing_matrix('ann@pn.example')$q$);
    assert (v->>'personal_total')::int = 1, 'one Personal topic counted: ' || v::text;
    assert (select (t->>'personal')::boolean from jsonb_array_elements(v->'topics') t where t->>'slug' = 'pn-pers'), 'flagged Personal';
    assert (v->>'agents_total')::int = 1, 'one agent, counted apart';
    assert not exists (select 1 from jsonb_array_elements(v->'people') p where p->>'kind' = 'agent'), 'no agent column';
    insert into workspace.access_grants (principal_id, domain) select id, 'pn-team' from workspace.principals where handle in ('pn-bea', 'pn-ona');
    v := pg_temp.eng($q$select workspace.app_sharing_matrix('ann@pn.example', 'team', 'pn-team', 25, 0, 'bea')$q$);
    assert (v #>> '{topics,0,holders_total}')::int = 1 and (v #>> '{topics,0,holders,0,name}') = 'Bea Bell', 'holders found by name: ' || v::text;
end $$;
rollback;

-- own_topics_test.sql -- checks for migration 0113 (Quantabase 1.1, slice S4):
-- a member makes a topic of their own and shares it.
--   1  make: random slug, sensitive, no catalogue row, owner on the domains row, the maker's
--      grant, one log row; limits; two owners may both have "Clients"; viewer and agent refused
--   2  before any share nobody else reads anything: an administrator, the Engine owner, a
--      member, a viewer and an agent, through entity_rows, entity_find, app_shared_* and the lists
--   3  no name in any administrator or Engine-owner list; what they still see (the slug)
--   4  every way an administrator might come to HOLD an own topic is closed (grant tool, role
--      change, reactivate, merge, new topic with that slug, config apply, direct writes); an
--      administrator still stops a share and cannot take the owner's own grant
--   5  share: the preview lists every readable page and every blocked page with its reason;
--      a stale confirm changes nothing; the person reads exactly the shareable page
--   6  search as the person returns the caller's own pages only
--   7  the three ways to put pages in a topic work for an own topic (source rules, hand topics,
--      Share via tag)
--   8  stop, leave, the owner's own grant, a viewer leaves
--   9  a member cannot share a team topic, another person's topic or a made-up slug, with the
--      same words
--  10  owner made a viewer, switched off, and back
--  11  remove: counts, every share stops, pages and items lose the topic
--  12  one source of truth for the owner: the two columns cannot drift
--  13  the people picker; names (own, held, not held)
--  14  S3 follow-up: the log net matches the transaction by time as well as txid
-- Every claim about what an app can do runs as kb_engine (the role the engine connects as).
-- Run by apply_local.sh as a superuser. One transaction, rolled back.
-- Fiction only: .example domains, invented names.

begin;

-- Run one statement as kb_engine; 'ok' or '<sqlstate>:<message>'. The role is put back either way.
create or replace function pg_temp.eng(p_sql text) returns text language plpgsql as $$
begin
    execute 'set local role kb_engine';
    execute p_sql;
    execute 'reset role';
    return 'ok';
exception when others then
    execute 'reset role';
    return sqlstate || ':' || sqlerrm;
end $$;
-- Run one statement that returns one jsonb value, as kb_engine.
create or replace function pg_temp.engj(p_sql text) returns jsonb language plpgsql as $$
declare r jsonb;
begin
    execute 'set local role kb_engine';
    execute p_sql into r;
    execute 'reset role';
    return r;
exception when others then
    execute 'reset role';
    raise;
end $$;
-- The sqlstate of one statement run as the superuser ('ok' if it ran).
create or replace function pg_temp.state_of_sql(p_sql text) returns text language plpgsql as $$
begin
    execute p_sql;
    return 'ok';
exception when others then
    return sqlstate;
end $$;
-- Run one statement as a named role (service_role); 'ok' or '<sqlstate>:<message>'.
create or replace function pg_temp.as_role(p_role text, p_sql text) returns text language plpgsql as $$
begin
    execute format('set local role %I', p_role);
    execute p_sql;
    execute 'reset role';
    return 'ok';
exception when others then
    execute 'reset role';
    return sqlstate || ':' || sqlerrm;
end $$;

insert into workspace.domains (domain, label, sensitive) values
    ('ot-team', 'Team', false), ('ot-vault', 'Vault', true)
on conflict (domain) do nothing;
insert into workspace.topic_catalogue (slug, name, description, created_by) values
    ('ot-team', 'Team', 'Shared with the team.', 'owner'), ('ot-vault', 'Vault', 'Sensitive.', 'owner')
on conflict (slug) do nothing;
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('ot-eng', 'Eng Owner',  'administrator', 'eng@ot.example', true, 'sub-ot-eng', 'tok-ot-eng'),
    ('ot-adm', 'Ann Admin',  'administrator', 'adm@ot.example', true, 'sub-ot-adm', 'tok-ot-adm'),
    ('ot-ona', 'Ona Owner',  'reader',        'ona@ot.example', true, 'sub-ot-ona', 'tok-ot-ona'),
    ('ot-bea', 'Bea Bell',   'reader',        'bea@ot.example', true, 'sub-ot-bea', 'tok-ot-bea'),
    ('ot-dan', 'Dan Dole',   'reader',        'dan@ot.example', true, 'sub-ot-dan', 'tok-ot-dan'),
    ('ot-vic', 'Vic Viewer', 'viewer',        'vic@ot.example', true, 'sub-ot-vic', 'tok-ot-vic'),
    ('ot-off', 'Off Person', 'reader',        'off@ot.example', false, 'sub-ot-off', 'tok-ot-off');
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, kind)
values ('ot-agent', 'Agent One', 'reader', 'agent1@agent.invalid', true, 'cfst:abcdefabcdefabcdefabcdefabcdefaa.access', 'agent');
delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"eng@ot.example"}}}');
-- Dan holds the team topics (so he is a member who holds something) and nothing else.
insert into workspace.access_grants (principal_id, domain)
select p.id, 'ot-vault' from workspace.principals p where p.handle = 'ot-dan';

create or replace function pg_temp.pid(h text) returns uuid language sql as $$ select id from workspace.principals where handle = h; $$;
create or replace function pg_temp.mine(p_who text, p_sql text) returns jsonb language sql as $$ select pg_temp.engj(p_sql); $$;
-- What a person reads (ids), through the tool the engine calls.
create or replace function pg_temp.rows_of(p_sub text) returns uuid[] language plpgsql as $$
declare r jsonb;
begin
    r := pg_temp.engj(format('select to_jsonb(coalesce(array_agg(id order by id), array[]::uuid[])) from workspace.entity_rows(%L, null, 5000)', p_sub));
    return array(select (x)::uuid from jsonb_array_elements_text(r) x order by 1);
end $$;
create or replace function pg_temp.finds(p_sub text, p_key text) returns boolean language sql as $$
    select (pg_temp.engj(format('select to_jsonb(count(*) > 0) from workspace.entity_find(%L, %L, null, 20)', p_sub, p_key)))::boolean; $$;
create or replace function pg_temp.add_topic(p_email text, p_name text, p_desc text default '') returns jsonb language sql as $$
    select pg_temp.engj(format('select workspace.app_my_topic_add(%L, %L, %L)', p_email, p_name, p_desc)); $$;
create or replace function pg_temp.save(p_sub text, p_key text, p_topics jsonb) returns void language plpgsql as $$
begin
    perform pg_temp.engj(format($q$select to_jsonb(count(*)) from workspace.page_save(%L,
        jsonb_build_object('drawer', 'organisations', 'key', %L, 'title', %L, 'topics', %L::jsonb, 'body', %L), null)$q$,
        p_sub, p_key, 'Title ' || p_key, p_topics::text, '# ' || p_key || E'\n\nZanzibarquill detail.'));
end $$;
create or replace function pg_temp.page_id(p_key text, p_owner text) returns uuid language sql as $$
    select id from workspace.pages where key = p_key and owner_principal_id = pg_temp.pid(p_owner) and deleted_at is null; $$;
create or replace function pg_temp.item(p_id text, p_owner text, p_topics text[] default '{}') returns uuid language sql as $$
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash)
    values (pg_temp.pid(p_owner), 'gmail', p_id, 1, p_id, 'x', p_topics, 'h-' || p_id) returning id; $$;

-- 1. Make --------------------------------------------------------------------------------------
create temp table ot_ctx (k text primary key, v text);
do $$
declare
    r jsonb;
    s text;
    i int;
begin
    r := pg_temp.add_topic('ona@ot.example', '  Clients  ', 'My client work');
    s := r->>'topic';
    insert into ot_ctx values ('ona', s);
    assert s ~ '^t-[0-9a-f]{12}$', 'a random slug, never the name: ' || s;
    assert r->>'name' = 'Clients', 'the name is trimmed';
    assert (select sensitive and owner_principal_id = pg_temp.pid('ot-ona') and label = 'A member topic' from workspace.domains where domain = s),
        'sensitive, owner on the domains row, a label that tells nothing';
    assert not exists (select 1 from workspace.topic_catalogue c where c.slug = s), 'no catalogue row';
    assert (select name = 'Clients' and description = 'My client work' and owner_principal_id = pg_temp.pid('ot-ona') from workspace.own_topics where slug = s),
        'name and description in own_topics';
    assert exists (select 1 from workspace.access_grants g where g.domain = s and g.principal_id = pg_temp.pid('ot-ona')), 'the maker holds it by a grant row';
    assert (select count(*) from workspace.share_log l where l.topic = s) = 1
       and (select kind = 'share' and actor_id = pg_temp.pid('ot-ona') and person_id = pg_temp.pid('ot-ona') and reason is null
            from workspace.share_log l where l.topic = s), 'one share row, by themselves';
    -- Two owners, same name: both work, the slugs differ.
    r := pg_temp.add_topic('bea@ot.example', 'clients');
    insert into ot_ctx values ('bea', r->>'topic');
    assert r->>'topic' <> s, 'two people may both have Clients; the slugs differ';
    -- Same owner, same name (any case): a plain refusal.
    assert pg_temp.eng($q$select workspace.app_my_topic_add('ona@ot.example', 'CLIENTS', '')$q$) like '22023:You already have a topic with that name.',
        'the name is unique per owner';
    -- Limits
    assert pg_temp.eng($q$select workspace.app_my_topic_add('ona@ot.example', '   ', '')$q$) like '22023:A topic name is 1 to 60%', 'a name is required';
    assert pg_temp.eng(format('select workspace.app_my_topic_add(%L, %L, %L)', 'ona@ot.example', repeat('x', 61), '')) like '22023:A topic name is 1 to 60%', '60 at most';
    assert pg_temp.eng(format('select workspace.app_my_topic_add(%L, %L, %L)', 'ona@ot.example', 'Long', repeat('d', 201))) like '22023:A description is at most 200%', 'a description is 200 at most';
    assert pg_temp.eng(format('select workspace.app_my_topic_add(%L, %L, %L)', 'ona@ot.example', repeat('y', 60), repeat('d', 200))) = 'ok', '60 and 200 are fine';
    -- A viewer and an agent are refused.
    assert pg_temp.eng($q$select workspace.app_my_topic_add('vic@ot.example', 'Mine', '')$q$) = '42501:A viewer can read only.', 'a viewer is refused in plain words';
    assert pg_temp.eng($q$select workspace.app_my_topic_add('agent1@agent.invalid', 'Mine', '')$q$) like '42501:%', 'an agent is refused';
    -- 50 per person
    for i in 1 .. 48 loop
        perform pg_temp.add_topic('ona@ot.example', 'Bulk ' || i);
    end loop;
    assert (select count(*) from workspace.own_topics where owner_principal_id = pg_temp.pid('ot-ona')) = 50, 'she has 50: Clients, the long one and 48 more';
    assert pg_temp.eng($q$select workspace.app_my_topic_add('ona@ot.example', 'One too many', '')$q$) like '22023:You can have at most 50%', 'at most 50 of your own';
    -- keep her at 49 so she can make one more
    perform pg_temp.engj((select format('select workspace.app_my_topic_remove_apply(%L, %L, true)', 'ona@ot.example', t.slug)
                          from workspace.own_topics t where t.owner_principal_id = pg_temp.pid('ot-ona') and t.name = 'Bulk 1'));
    r := pg_temp.add_topic('ona@ot.example', 'Quasarname', 'secret words');
    insert into ot_ctx values ('quasar', r->>'topic');
end $$;

-- Ona's pages in her topic: shareable (hand topic), private, built from an untagged source, deleted.
do $$
declare
    s text := (select v from ot_ctx where k = 'ona');
    v_it uuid;
begin
    perform pg_temp.save('sub-ot-ona', 'ot-ok.example', jsonb_build_array(s));
    perform pg_temp.save('sub-ot-ona', 'ot-priv.example', jsonb_build_array(s));
    update workspace.pages set private = true where id = pg_temp.page_id('ot-priv.example', 'ot-ona');
    v_it := pg_temp.item('ot-untagged', 'ot-ona');
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    values (pg_temp.pid('ot-ona'), 'organisations', 'ot-src.example', 'Title ot-src.example', array[s], '# src', 'h-ot-src',
            jsonb_build_array(jsonb_build_object('item', v_it::text)));
    perform pg_temp.save('sub-ot-ona', 'ot-gone.example', jsonb_build_array(s));
    update workspace.pages set deleted_at = now() where id = pg_temp.page_id('ot-gone.example', 'ot-ona');
    assert (select share_topics = array[s] from workspace.pages where id = pg_temp.page_id('ot-ok.example', 'ot-ona')), 'the hand-topic page is shareable';
    assert (select share_topics = array[]::text[] from workspace.pages where id = pg_temp.page_id('ot-priv.example', 'ot-ona')), 'private: nothing shared';
    assert (select share_topics = array[]::text[] from workspace.pages where id = pg_temp.page_id('ot-src.example', 'ot-ona')), 'untagged source: nothing shared';
end $$;

-- 2. Before any share: nobody else reads or lists any of it ------------------------------------------
create or replace function pg_temp.ona_ids() returns uuid[] language sql as $$
    select array(select id from workspace.pages where owner_principal_id = pg_temp.pid('ot-ona') order by id); $$;
do $$
declare
    s text := (select v from ot_ctx where k = 'ona');
    sub text;
    k text;
    out_text text;
begin
    foreach sub in array array['sub-ot-adm', 'sub-ot-eng', 'sub-ot-dan', 'sub-ot-vic', 'sub-ot-bea'] loop
        assert not (pg_temp.rows_of(sub) && pg_temp.ona_ids()), format('%s reads nothing of Ona''s through entity_rows', sub);
        foreach k in array array['ot-ok.example', 'ot-priv.example', 'ot-src.example', 'ot-gone.example'] loop
            assert not pg_temp.finds(sub, k), format('%s finds nothing of Ona''s (%s)', sub, k);
        end loop;
    end loop;
    assert not (pg_temp.rows_of('cfst:abcdefabcdefabcdefabcdefabcdefaa.access') && pg_temp.ona_ids()), 'the agent reads nothing';
    foreach k in array array['adm@ot.example', 'eng@ot.example', 'dan@ot.example', 'vic@ot.example', 'bea@ot.example'] loop
        assert (pg_temp.engj(format('select workspace.app_shared_pages(%L)', k))->>'total')::int = 0, k || ' has nothing in Shared with me';
        assert pg_temp.engj(format('select workspace.app_shared_tree(%L)', k))::text not like '%' || s || '%', k || ': no tree entry';
        assert pg_temp.engj(format('select workspace.app_shared_topics(%L)', k)) = '[]'::jsonb, k || ': no held topic from others';
        assert pg_temp.engj(format('select workspace.app_topic_names(%L)', k))::text not like '%Clients (Ona%', k || ': Ona''s name is not shown to them';
    end loop;
    -- the lists an administrator and the Engine owner have
    out_text := pg_temp.engj($q$select workspace.app_topic_catalogue('eng@ot.example')$q$)::text;
    assert out_text not like '%' || s || '%' and out_text not like '%Quasarname%' and out_text not like '%Clients%',
        'the Engine owner''s topic catalogue does not list an own topic';
    assert pg_temp.engj(format('select workspace.app_topic_pages(%L, %L)', 'eng@ot.example', s)) = '[]'::jsonb, 'the Engine owner''s page list for it is empty';
    -- Names: nowhere an administrator or the Engine owner can read (the slug and the count of holders are).
    out_text := concat_ws(' ',
        pg_temp.engj($q$select workspace.app_topics_list('adm@ot.example')$q$)::text,
        pg_temp.engj($q$select workspace.admin_people_list('adm@ot.example')$q$)::text,
        pg_temp.engj($q$select workspace.engine_status('adm@ot.example')$q$)::text,
        pg_temp.engj($q$select workspace.app_health('adm@ot.example')$q$)::text,
        pg_temp.engj($q$select workspace.app_agents_list('adm@ot.example')$q$)::text,
        pg_temp.engj($q$select workspace.app_topic_catalogue('eng@ot.example')$q$)::text,
        pg_temp.engj($q$select workspace.app_topic_names('adm@ot.example')$q$)::text,
        pg_temp.engj($q$select workspace.app_topic_names('eng@ot.example')$q$)::text);
    assert out_text not like '%Quasarname%' and out_text not like '%secret words%' and out_text not like '%Clients%',
        'no name or description in any administrator or Engine-owner list';
    -- what the administrator does see: that it exists, its random slug, how many hold it, no page count
    assert pg_temp.engj($q$select workspace.app_topics_list('adm@ot.example')$q$)::text like '%' || s || '%', 'the slug is listed (existence)';
    assert (select x->>'label' from jsonb_array_elements(pg_temp.engj($q$select workspace.app_topics_list('adm@ot.example')$q$)) x where x->>'topic' = s) = 'A member topic',
        'with a label that tells nothing';
    -- the old search tools do not offer it either
    assert not exists (select 1 from workspace.topic_catalogue c where c.slug = s) and not exists (select 1 from workspace.topic_names n where n.slug = s), 'no catalogue or name row';
end $$;

-- 4. Every way an administrator might come to hold it ------------------------------------------------------
do $$
declare
    s text := (select v from ot_ctx where k = 'ona');
    v jsonb;
    m1 text;
    m2 text;
begin
    -- the grant tool answers like a made-up topic
    m1 := pg_temp.eng(format('select workspace.admin_grant_preview(%L, %L, %L)', 'adm@ot.example', 'adm@ot.example', s));
    m2 := pg_temp.eng(format('select workspace.admin_grant_preview(%L, %L, %L)', 'adm@ot.example', 'adm@ot.example', 't-000000000000'));
    assert m1 = m2 and m1 = '22023:unknown topic', 'the grant tool answers "unknown topic" for an own topic, as for a made-up one: ' || m1;
    assert (select count(*) from workspace.access_grants g where g.domain = s) = 1, 'nothing was granted';
    -- the inner step too, when called directly
    assert pg_temp.state_of_sql(format($q$select workspace._admin_do_grant((select p from workspace.principals p where handle = 'ot-adm'),
                jsonb_build_object('topic', %L, 'person_email', 'adm@ot.example', 'sensitive_ack', true), true)$q$, s)) = '22023',
        'the inner step itself answers "unknown topic" for an own topic';
    assert pg_temp.eng(format($q$select workspace._admin_do_grant((select p from workspace.principals p where handle = 'ot-adm'),
                jsonb_build_object('topic', %L, 'person_email', 'adm@ot.example'), true)$q$, s)) like '42501:%', 'kb_engine cannot call the inner step';
    -- direct writes, as the superuser and as service_role, are refused too (the guard)
    assert pg_temp.eng(format('insert into workspace.access_grants (principal_id, domain) select id, %L from workspace.principals where handle = %L', s, 'ot-adm')) like '42501:%',
        'the engine role has no table write';
    assert pg_temp.as_role('service_role', format('insert into workspace.access_grants (principal_id, domain) select id, %L from workspace.principals where handle = %L', s, 'ot-adm'))
           = '22023:unknown topic', 'service_role cannot give a grant on an own topic';
    begin
        insert into workspace.access_grants (principal_id, domain) values (pg_temp.pid('ot-adm'), s);
        assert false, 'the superuser insert must be refused too';
    exception when sqlstate '22023' then null;
    end;
    -- role change to administrator, reactivate: nothing to hold
    update workspace.principals set role = 'administrator' where handle = 'ot-bea';
    assert not (pg_temp.rows_of('sub-ot-bea') && pg_temp.ona_ids()), 'a member made administrator reads nothing of the topic';
    update workspace.principals set role = 'reader' where handle = 'ot-bea';
    -- merge: an own topic is never a source or a target
    assert pg_temp.eng(format('select workspace.app_topic_merge_preview(%L, %L, %L)', 'eng@ot.example', s, 'ot-team')) like '22023:choose two different topics%', 'not a merge source';
    assert pg_temp.eng(format('select workspace.app_topic_merge_preview(%L, %L, %L)', 'eng@ot.example', 'ot-team', s)) like '22023:choose two different topics%', 'not a merge target';
    assert pg_temp.eng(format('select workspace.app_topic_delete(%L, %L)', 'eng@ot.example', s)) = '22023:unknown topic', 'the Engine owner cannot delete it';
    assert pg_temp.eng(format('select workspace.app_topic_rename(%L, %L, %L, %L)', 'eng@ot.example', s, 'x', '')) like '22023:unknown topic%', 'nor rename it';
    -- a new team topic with that slug neither collides with nor adopts it
    assert (pg_temp.engj(format('select to_jsonb(workspace.app_topic_add(%L, %L, %L, false))', 'adm@ot.example', s, 'Mine now')))::boolean = false, 'app_topic_add does nothing for an existing slug';
    assert (select sensitive and label = 'A member topic' and owner_principal_id = pg_temp.pid('ot-ona') from workspace.domains where domain = s), 'the domain row is untouched';
    -- config apply never adopts, changes or deletes it
    begin
        perform workspace.domains_apply(jsonb_build_array(jsonb_build_object('id', s, 'label', 'Adopted', 'sensitive', true)));
        assert false, 'a config naming an own topic is refused';
    exception when sqlstate '22023' then null;
    end;
    perform workspace.domains_apply((select jsonb_agg(jsonb_build_object('id', d.domain, 'label', d.label, 'sensitive', d.sensitive))
                                     from workspace.domains d where d.domain in ('ot-team', 'ot-vault')));
    assert exists (select 1 from workspace.domains d where d.domain = s) and exists (select 1 from workspace.own_topics o where o.slug = s),
        'a config apply that does not name an own topic does not delete it, or fail on it';
    assert exists (select 1 from workspace.access_grants g where g.domain = s and g.principal_id = pg_temp.pid('ot-ona')), 'and the owner''s grant stays';
    -- nobody takes the owner's own grant: not an administrator's revoke, not a direct delete
    v := pg_temp.engj(format('select workspace.admin_revoke_preview(%L, %L, %L)', 'adm@ot.example', 'ona@ot.example', s));
    assert pg_temp.eng(format('select workspace.admin_revoke_apply(%L, %L, %L, %L)', 'adm@ot.example', 'ona@ot.example', s, v->>'confirm_code'))
           = '22023:The owner keeps their own topic. Remove the topic instead.', 'an administrator cannot take the owner''s own grant';
    assert pg_temp.as_role('service_role', format('delete from workspace.access_grants where domain = %L', s)) like '22023:The owner keeps%', 'nor a direct delete';
    assert exists (select 1 from workspace.access_grants g where g.domain = s and g.principal_id = pg_temp.pid('ot-ona')), 'still held';
end $$;

-- 5. Share with Bea: the preview, the stale confirm, the result --------------------------------------------------
do $$
declare
    s text := (select v from ot_ctx where k = 'ona');
    v jsonb;
    b uuid := pg_temp.pid('ot-bea');
    n_log bigint;
begin
    v := pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'ona@ot.example', s, b));
    assert (v->>'readable_total')::int = 1 and (v->>'blocked_total')::int = 2, format('one readable, two blocked: %s', v);
    assert (v->'rows'->0->>'id')::uuid = pg_temp.page_id('ot-ok.example', 'ot-ona'), 'the readable list is exactly the shareable page';
    assert v->'person'->>'kind' = 'Member' and v->'person'->>'name' = 'Bea Bell' and v->>'already' = 'false', 'who it is for';
    v := pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L, %L)', 'ona@ot.example', s, b, 'blocked'));
    assert jsonb_array_length(v->'rows') = 2, 'the blocked list has the private page and the untagged-source page, not the deleted one';
    assert (select x->>'reason' from jsonb_array_elements(v->'rows') x where (x->>'id')::uuid = pg_temp.page_id('ot-priv.example', 'ot-ona')) = 'It is a private page.', 'private reason';
    assert (select x->>'reason' from jsonb_array_elements(v->'rows') x where (x->>'id')::uuid = pg_temp.page_id('ot-src.example', 'ot-ona')) = 'It is built from a source that is not in this topic.', 'source reason';
    assert not exists (select 1 from jsonb_array_elements(v->'rows') x where x->>'title' like '%gone%'), 'a deleted page is in neither list';
    v := pg_temp.engj(format('select workspace.app_my_topic_not_shared(%L, %L)', 'ona@ot.example', s));
    assert (v->>'total')::int = 2 and jsonb_array_length(v->'rows') = 2, 'the not-shared list needs no person: the private page and the untagged-source page';
    assert pg_temp.eng(format('select workspace.app_my_topic_not_shared(%L, %L)', 'dan@ot.example', s)) = '22023:no such topic', 'and only the owner reads it';
    -- the preview inserted nothing and logged nothing
    assert not exists (select 1 from workspace.access_grants g where g.domain = s and g.principal_id = b), 'a preview grants nothing';
    n_log := (select count(*) from workspace.share_log l where l.topic = s);
    assert n_log = 1, 'a preview logs nothing';
    -- paging
    v := pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L, %L, 1, 1)', 'ona@ot.example', s, b, 'readable'));
    assert jsonb_array_length(v->'rows') = 0 and (v->>'readable_total')::int = 1, 'paging past the end gives an empty page and the total';
    -- the target must be an active person other than the owner
    assert pg_temp.eng(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'ona@ot.example', s, pg_temp.pid('ot-ona'))) = '22023:no such person', 'not yourself';
    assert pg_temp.eng(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'ona@ot.example', s, pg_temp.pid('ot-off'))) = '22023:no such person', 'not a switched-off person';
    -- a stale confirm does nothing
    v := pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, 5)', 'ona@ot.example', s, b));
    assert v->>'changed' = 'true' and not exists (select 1 from workspace.access_grants g where g.domain = s and g.principal_id = b), 'a stale confirm changes nothing';
    -- the share
    v := pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, 1)', 'ona@ot.example', s, b));
    assert v->>'shared' = 'true', 'shared';
    assert (select count(*) from workspace.share_log l where l.topic = s and l.kind = 'share' and l.person_id = b and l.actor_id = pg_temp.pid('ot-ona') and l.reason is null) = 1
       and (select count(*) from workspace.share_log l where l.topic = s) = 2, 'one log row, actor the owner';
    assert pg_temp.eng(format('select workspace.app_my_topic_share_apply(%L, %L, %L, 1)', 'ona@ot.example', s, b)) = '22023:That person already has this topic.', 'a second share is refused';
    -- Bea reads exactly the shareable page; nobody else changed
    assert pg_temp.finds('sub-ot-bea', 'ot-ok.example'), 'Bea reads the shareable page';
    assert not pg_temp.finds('sub-ot-bea', 'ot-priv.example') and not pg_temp.finds('sub-ot-bea', 'ot-src.example') and not pg_temp.finds('sub-ot-bea', 'ot-gone.example'),
        'but not the private, untagged-source or deleted page';
    assert pg_temp.rows_of('sub-ot-bea') && array[pg_temp.page_id('ot-ok.example', 'ot-ona')], 'in entity_rows';
    assert (pg_temp.engj(format('select workspace.app_shared_pages(%L)', 'bea@ot.example'))->>'total')::int = 1, 'Shared with me lists one page for Bea';
    assert pg_temp.engj(format('select workspace.app_shared_topics(%L)', 'bea@ot.example'))->0->>'name' = 'Clients', 'the held list names the topic';
    assert pg_temp.engj(format('select workspace.app_shared_topics(%L)', 'bea@ot.example'))->0->>'owner_name' = 'Ona Owner', 'and the owner';
    assert pg_temp.engj(format('select workspace.app_topic_names(%L)', 'bea@ot.example'))->>s = 'Clients (Ona Owner)', 'Bea sees Name (Owner name)';
    assert (pg_temp.engj(format('select workspace.app_shared_tree(%L)', 'bea@ot.example'))->'people'->0->'topics'->0->>'name') = 'Clients (Ona Owner)', 'Shared with me shows the name too';
    assert pg_temp.engj(format('select workspace.app_topic_names(%L)', 'ona@ot.example'))->>s = 'Clients', 'the owner sees the plain name';
    assert not (pg_temp.engj(format('select workspace.app_topic_names(%L)', 'dan@ot.example')) ? s), 'a slug the caller does not hold is simply absent';
    -- nobody else gained anything
    assert not (pg_temp.rows_of('sub-ot-dan') && pg_temp.ona_ids()) and not (pg_temp.rows_of('sub-ot-adm') && pg_temp.ona_ids())
       and not (pg_temp.rows_of('sub-ot-eng') && pg_temp.ona_ids()) and not (pg_temp.rows_of('sub-ot-vic') && pg_temp.ona_ids()), 'no one else reads anything';
    -- the owner still lists who it is shared with
    assert pg_temp.engj(format('select workspace.app_my_topics(%L)', 'ona@ot.example'))->'topics' @> jsonb_build_array(jsonb_build_object('topic', s, 'pages', 3, 'not_shared', 2)), 'the screen list counts 3 pages, 2 not shared';
end $$;

-- 6. Search as the person --------------------------------------------------------------------------------------------
do $$
declare
    s text := (select v from ot_ctx where k = 'ona');
    b uuid := pg_temp.pid('ot-bea');
    v jsonb;
begin
    -- Bea (who now holds the topic) cannot file a page of her own in it: the same answer as a topic she does not hold.
    -- (Section 15 tests this in full.) Whatever the answer, the page does not carry the topic.
    perform pg_temp.eng(format($q$select count(*) from workspace.page_save(%L,
        jsonb_build_object('drawer', 'organisations', 'key', 'ot-bea-page.example', 'title', 'Bea page', 'topics', %L::jsonb, 'body', '# bea Zanzibarquill'), null)$q$,
        'sub-ot-bea', jsonb_build_array(s)::text));
    v := pg_temp.engj(format('select workspace.app_my_topic_share_search(%L, %L, %L, %L)', 'ona@ot.example', s, pg_temp.pid('ot-dan'), 'zanzibarquill'));
    assert (v->>'total')::int = 1 and (v->'rows'->0->>'id')::uuid = pg_temp.page_id('ot-ok.example', 'ot-ona'), 'only the caller''s shareable page, never the private or other people''s: ' || v::text;
    assert pg_temp.engj(format('select workspace.app_my_topic_share_search(%L, %L, %L, %L)', 'ona@ot.example', s, pg_temp.pid('ot-dan'), 'nothingmatches')) ->> 'total' = '0', 'no match, no rows';
    assert pg_temp.engj(format('select workspace.app_my_topic_share_search(%L, %L, %L, %L)', 'ona@ot.example', s, pg_temp.pid('ot-dan'), '')) ->> 'total' = '0', 'an empty search returns nothing';
    -- Bea keeps a page of her own, filed nowhere.
    perform pg_temp.save('sub-ot-bea', 'ot-bea-page.example', '[]'::jsonb);
    -- An own topic carries only its owner's pages: the owner never reads a holder's page through it.
    assert not pg_temp.finds('sub-ot-ona', 'ot-bea-page.example'), 'the owner does not read a holder''s page through the topic';
    assert not pg_temp.finds('sub-ot-dan', 'ot-bea-page.example'), 'nobody else does';
end $$;

-- 7. The three ways to put pages in a topic work for an own topic -------------------------------------------------------
do $$
declare
    s text := (select v from ot_ctx where k = 'ona');
    v jsonb;
    p uuid := pg_temp.page_id('ot-src.example', 'ot-ona');
begin
    -- source rules: the held list is what the rules screen offers and checks
    assert s = any (workspace._src_held(pg_temp.pid('ot-ona'))), 'source rules: the owner holds it';
    assert not (s = any (workspace._src_held(pg_temp.pid('ot-bea')))), 'a person it is shared with is not offered it: the topic carries only the owner''s pages';
    assert not (s = any (workspace._src_held(pg_temp.pid('ot-dan')))), 'and nobody else';
    -- an administrator who makes a topic holds it too (sensitive, with a grant row)
    perform pg_temp.add_topic('adm@ot.example', 'Admin topic');
    assert exists (select 1 from workspace.own_topics o where o.owner_principal_id = pg_temp.pid('ot-adm')
                   and o.slug = any (workspace._src_held(pg_temp.pid('ot-adm')))), 'an administrator holds their own topic';
    -- hand topics: the shareable page above was filed by a save (page_save), shared by Bea reading it
    -- Share via tag: the untagged-source page becomes readable after tagging
    assert not pg_temp.finds('sub-ot-bea', 'ot-src.example'), 'before tagging: not readable';
    v := pg_temp.engj(format('select workspace.app_page_share_preview(%L, %L, %L)', 'ona@ot.example', p, s));
    v := pg_temp.engj(format('select workspace.app_page_share_via_tag(%L, %L, %L, array(select (x->>''id'')::uuid from jsonb_array_elements(%L::jsonb->''pages'') x))',
                             'ona@ot.example', p, s, v::text));
    assert coalesce((v->>'changed')::boolean, false) = false, 'share via tag went through: ' || v::text;
    assert pg_temp.finds('sub-ot-bea', 'ot-src.example'), 'after tagging: Bea reads it';
    assert (select count(*) from workspace.share_log l where l.topic = s and l.kind = 'page_in') = 1, 'a page_in row';
    assert not pg_temp.finds('sub-ot-dan', 'ot-src.example'), 'Dan still reads nothing';
end $$;

-- 8. Stop, leave ----------------------------------------------------------------------------------------------------------
do $$
declare
    s text := (select v from ot_ctx where k = 'ona');
    b uuid := pg_temp.pid('ot-bea');
    v jsonb;
    n bigint;
begin
    -- the owner's own grant cannot be stopped by the owner
    assert pg_temp.eng(format('select workspace.app_my_topic_stop(%L, %L, %L)', 'ona@ot.example', s, pg_temp.pid('ot-ona')))
           = '22023:The owner keeps their own topic. Remove the topic instead.', 'the owner cannot stop themselves';
    assert pg_temp.eng(format('select workspace.app_my_topic_stop(%L, %L, %L)', 'ona@ot.example', s, pg_temp.pid('ot-dan'))) = '22023:no such person', 'stopping a person who holds nothing';
    n := (select count(*) from workspace.share_log l where l.topic = s);
    v := pg_temp.engj(format('select workspace.app_my_topic_stop(%L, %L, %L)', 'ona@ot.example', s, b));
    assert v->>'stopped' = 'true' and (select count(*) from workspace.share_log l where l.topic = s) = n + 1, 'one log row';
    assert (select kind = 'stop' and actor_id = pg_temp.pid('ot-ona') and person_id = b from workspace.share_log l where l.topic = s order by l.id desc limit 1), 'a stop by the owner';
    assert not pg_temp.finds('sub-ot-bea', 'ot-ok.example') and not pg_temp.finds('sub-ot-bea', 'ot-src.example'), 'Bea reads nothing again';
    -- share again; an administrator stops it
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, %s)', 'ona@ot.example', s, b,
        (pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'ona@ot.example', s, b))->>'readable_total')));
    v := pg_temp.engj(format('select workspace.admin_revoke_preview(%L, %L, %L)', 'adm@ot.example', 'bea@ot.example', s));
    perform pg_temp.engj(format('select workspace.admin_revoke_apply(%L, %L, %L, %L)', 'adm@ot.example', 'bea@ot.example', s, v->>'confirm_code'));
    assert (select kind = 'stop' and actor_id = pg_temp.pid('ot-adm') and person_id = b from workspace.share_log l where l.topic = s order by l.id desc limit 1), 'an administrator stops a share, logged with them as actor';
    assert not pg_temp.finds('sub-ot-bea', 'ot-ok.example'), 'and Bea reads nothing';
    -- share again; Bea leaves
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, %s)', 'ona@ot.example', s, b,
        (pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'ona@ot.example', s, b))->>'readable_total')));
    n := (select count(*) from workspace.share_log l where l.topic = s);
    v := pg_temp.engj(format('select workspace.app_shared_leave(%L, %L)', 'bea@ot.example', s));
    assert v->>'left' = 'true' and (select count(*) from workspace.share_log l where l.topic = s) = n + 1, 'leave: one log row';
    assert (select kind = 'stop' and actor_id = b and person_id = b from workspace.share_log l where l.topic = s order by l.id desc limit 1), 'by themselves';
    assert not pg_temp.finds('sub-ot-bea', 'ot-ok.example'), 'Bea reads nothing after leaving';
    assert exists (select 1 from workspace.access_grants g where g.domain = s and g.principal_id = pg_temp.pid('ot-ona')), 'the owner''s grant is untouched';
    -- nobody leaves for someone else, an owner does not "leave" their own, a team topic is not leavable
    assert pg_temp.eng(format('select workspace.app_shared_leave(%L, %L)', 'bea@ot.example', s)) = '22023:no such topic', 'Bea cannot leave Ona''s grant (she has no grant on it now)';
    assert pg_temp.eng(format('select workspace.app_shared_leave(%L, %L)', 'ona@ot.example', s)) = '22023:no such topic', 'an owner cannot leave their own topic';
    assert pg_temp.eng(format('select workspace.app_shared_leave(%L, %L)', 'dan@ot.example', 'ot-vault')) = '22023:no such topic', 'a team topic is not left this way';
    assert exists (select 1 from workspace.access_grants g where g.domain = 'ot-vault' and g.principal_id = pg_temp.pid('ot-dan')), 'Dan keeps his team grant';
    assert pg_temp.eng(format('select workspace.app_shared_leave(%L, %L)', 'agent1@agent.invalid', s)) like '42501:%', 'an agent has no screen';
    -- a viewer can be given a share and can leave (the one write a viewer may do)
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, %s)', 'ona@ot.example', s, pg_temp.pid('ot-vic'),
        (pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'ona@ot.example', s, pg_temp.pid('ot-vic')))->>'readable_total')));
    assert pg_temp.finds('sub-ot-vic', 'ot-ok.example'), 'a viewer reads what is shared with them';
    assert pg_temp.engj(format('select workspace.app_topic_names(%L)', 'vic@ot.example'))->>s = 'Clients (Ona Owner)', 'and sees the name';
    assert pg_temp.eng(format('select workspace.app_shared_leave(%L, %L)', 'vic@ot.example', s)) = 'ok', 'a viewer may leave';
    assert not pg_temp.finds('sub-ot-vic', 'ot-ok.example'), 'and reads nothing after';
    assert pg_temp.eng(format('select workspace.app_my_topic_share_apply(%L, %L, %L, 1)', 'vic@ot.example', s, b)) = '42501:A viewer can read only.', 'a viewer cannot share';
    -- share with an agent: it reads through the same rule
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, %s)', 'ona@ot.example', s, pg_temp.pid('ot-agent'),
        (pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'ona@ot.example', s, pg_temp.pid('ot-agent')))->>'readable_total')));
    assert pg_temp.finds('cfst:abcdefabcdefabcdefabcdefabcdefaa.access', 'ot-ok.example'), 'an agent can be given a share and reads it';
    perform pg_temp.engj(format('select workspace.app_my_topic_stop(%L, %L, %L)', 'ona@ot.example', s, pg_temp.pid('ot-agent')));
end $$;

-- 9. A member cannot share what is not theirs; same words every time ------------------------------------------------------
do $$
declare
    s text := (select v from ot_ctx where k = 'ona');
    sb text := (select v from ot_ctx where k = 'bea');
    m text[];
    d uuid := pg_temp.pid('ot-dan');
    f text;
begin
    -- Dan: a team topic he holds, Bea's topic, Ona's topic, a made-up slug, an administrator's
    m := array[]::text[];
    foreach f in array array['ot-vault', 'ot-team', sb, s, 't-000000000000', 'nonsense'] loop
        m := m || pg_temp.eng(format('select workspace.app_my_topic_share_apply(%L, %L, %L, 0)', 'dan@ot.example', f, pg_temp.pid('ot-bea')));
        m := m || pg_temp.eng(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'dan@ot.example', f, pg_temp.pid('ot-bea')));
        m := m || pg_temp.eng(format('select workspace.app_my_topic_share_search(%L, %L, %L, %L)', 'dan@ot.example', f, pg_temp.pid('ot-bea'), 'x'));
        m := m || pg_temp.eng(format('select workspace.app_my_topic_stop(%L, %L, %L)', 'dan@ot.example', f, pg_temp.pid('ot-bea')));
        m := m || pg_temp.eng(format('select workspace.app_my_topic_rename(%L, %L, %L, %L)', 'dan@ot.example', f, 'Grab', ''));
        m := m || pg_temp.eng(format('select workspace.app_my_topic_remove_preview(%L, %L)', 'dan@ot.example', f));
        m := m || pg_temp.eng(format('select workspace.app_my_topic_remove_apply(%L, %L, true)', 'dan@ot.example', f));
    end loop;
    assert (select count(distinct x) from unnest(m) x) = 1 and m[1] = '22023:no such topic', 'one answer for team, other people''s and made-up topics: ' || (select string_agg(distinct x, ' | ') from unnest(m) x);
    -- An administrator too (they are not special here)
    assert pg_temp.eng(format('select workspace.app_my_topic_share_apply(%L, %L, %L, 0)', 'adm@ot.example', 'ot-team', d)) = '22023:no such topic', 'an administrator cannot share a team topic here';
    assert pg_temp.eng(format('select workspace.app_my_topic_share_apply(%L, %L, %L, 0)', 'adm@ot.example', s, d)) = '22023:no such topic', 'nor Ona''s';
    assert not exists (select 1 from workspace.access_grants g where g.principal_id = pg_temp.pid('ot-bea') and g.domain in ('ot-team', 'ot-vault', s))
       and (select count(*) from workspace.access_grants g where g.domain = sb) = 1, 'nothing was granted';
    -- Bea's own topic is separate and invisible to Ona
    assert not (pg_temp.engj(format('select workspace.app_topic_names(%L)', 'ona@ot.example')) ? sb), 'Ona does not see Bea''s topic or its name';
    assert pg_temp.engj(format('select workspace.app_my_topics(%L)', 'bea@ot.example'))->'topics'->0->>'name' = 'clients', 'Bea''s topic keeps her spelling';
end $$;

-- 10. The owner made a viewer, switched off, and back ----------------------------------------------------------------------
do $$
declare
    s text := (select v from ot_ctx where k = 'ona');
    b uuid := pg_temp.pid('ot-bea');
    v jsonb;
begin
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, %s)', 'ona@ot.example', s, b,
        (pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'ona@ot.example', s, b))->>'readable_total')));
    assert pg_temp.finds('sub-ot-bea', 'ot-ok.example'), 'shared';
    -- made a Viewer: the topic and the share stay, the owner cannot manage it, an administrator can stop it
    update workspace.principals set role = 'viewer' where handle = 'ot-ona';
    assert pg_temp.finds('sub-ot-bea', 'ot-ok.example'), 'the share stays';
    assert pg_temp.eng(format('select workspace.app_my_topic_share_apply(%L, %L, %L, 1)', 'ona@ot.example', s, pg_temp.pid('ot-dan'))) = '42501:A viewer can read only.', 'a viewer owner cannot share';
    assert pg_temp.eng(format('select workspace.app_my_topic_stop(%L, %L, %L)', 'ona@ot.example', s, b)) = '42501:A viewer can read only.', 'nor stop';
    assert pg_temp.eng(format('select workspace.app_my_topic_remove_apply(%L, %L, true)', 'ona@ot.example', s)) = '42501:A viewer can read only.', 'nor remove';
    assert pg_temp.engj(format('select workspace.app_my_topics(%L)', 'ona@ot.example'))->>'can_manage' = 'false', 'the screen knows they cannot manage';
    assert jsonb_array_length(pg_temp.engj(format('select workspace.app_my_topics(%L)', 'ona@ot.example'))->'topics') >= 1, 'and still lists their topics';
    -- back to a Member: they manage it again
    update workspace.principals set role = 'reader' where handle = 'ot-ona';
    assert pg_temp.eng(format('select workspace.app_my_topic_stop(%L, %L, %L)', 'ona@ot.example', s, pg_temp.pid('ot-dan'))) = '22023:no such person', 'a member manages it again';
    -- switched off: the pages are unreadable by the existing rule; an administrator can still stop the share
    update workspace.principals set active = false where handle = 'ot-ona';
    assert not pg_temp.finds('sub-ot-bea', 'ot-ok.example'), 'a switched-off owner''s pages are not readable';
    assert exists (select 1 from workspace.access_grants g where g.domain = s and g.principal_id = b), 'the share row stays';
    v := pg_temp.engj(format('select workspace.admin_revoke_preview(%L, %L, %L)', 'adm@ot.example', 'bea@ot.example', s));
    assert pg_temp.eng(format('select workspace.admin_revoke_apply(%L, %L, %L, %L)', 'adm@ot.example', 'bea@ot.example', s, v->>'confirm_code')) = 'ok', 'an administrator can still stop it';
    update workspace.principals set active = true where handle = 'ot-ona';
    assert pg_temp.eng(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'ona@ot.example', s, b)) = 'ok', 'switched back on: they manage it';
    assert pg_temp.finds('sub-ot-ona', 'ot-ok.example'), 'and read their own pages';
end $$;

-- 12. One source of truth for the owner ------------------------------------------------------------------------------------
do $$
declare
    s text := (select v from ot_ctx where k = 'ona');
begin
    assert pg_temp.state_of_sql(format('update workspace.domains set owner_principal_id = %L where domain = %L', pg_temp.pid('ot-bea'), s)) = '23503',
        'the owner on the domains row cannot change alone';
    assert pg_temp.state_of_sql(format('update workspace.own_topics set owner_principal_id = %L where slug = %L', pg_temp.pid('ot-dan'), s)) = '23503',
        'nor the owner in own_topics';
    assert pg_temp.state_of_sql(format('update workspace.domains set owner_principal_id = null where domain = %L', s)) = '23503', 'nor cleared';
    assert pg_temp.state_of_sql(format('insert into workspace.own_topics (slug, owner_principal_id, name) values (%L, %L, %L)', 'ot-team', pg_temp.pid('ot-bea'), 'Fake')) = '23503',
        'an own_topics row needs a domains row with the same owner';
    assert pg_temp.state_of_sql(format('delete from workspace.principals where id = %L', pg_temp.pid('ot-ona'))) = '22023', 'an owner cannot be deleted while they own a topic (the guard on their own grant answers first)';
end $$;

-- 11. Remove ------------------------------------------------------------------------------------------------------------------------
do $$
declare
    s text := (select v from ot_ctx where k = 'ona');
    b uuid := pg_temp.pid('ot-bea');
    v jsonb;
    it uuid := pg_temp.item('ot-rm-item', 'ot-ona', array[(select c.v from ot_ctx c where c.k = 'ona')]);
    n_stops bigint;
begin
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, %s)', 'ona@ot.example', s, b,
        (pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'ona@ot.example', s, b))->>'readable_total')));
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, %s)', 'ona@ot.example', s, pg_temp.pid('ot-dan'),
        (pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'ona@ot.example', s, pg_temp.pid('ot-dan')))->>'readable_total')));
    v := pg_temp.engj(format('select workspace.app_my_topic_remove_preview(%L, %L)', 'ona@ot.example', s));
    assert (v->>'shares')::int = 2 and (v->>'pages')::int = 3 and (v->>'items')::int >= 1, 'the preview states the counts: ' || v::text;
    assert pg_temp.eng(format('select workspace.app_my_topic_remove_apply(%L, %L, false)', 'ona@ot.example', s)) like '22023:Confirm%', 'the apply needs the confirm';
    assert exists (select 1 from workspace.domains where domain = s), 'nothing happened without it';
    assert pg_temp.eng(format('select workspace.app_my_topic_remove_apply(%L, %L, true)', 'bea@ot.example', s)) = '22023:no such topic', 'only the owner removes';
    n_stops := (select count(*) from workspace.share_log l where l.topic = s and l.kind = 'stop');
    v := pg_temp.engj(format('select workspace.app_my_topic_remove_apply(%L, %L, true)', 'ona@ot.example', s));
    assert not exists (select 1 from workspace.domains where domain = s) and not exists (select 1 from workspace.own_topics where slug = s)
       and not exists (select 1 from workspace.access_grants where domain = s), 'the topic, its row and every grant are gone';
    assert (select count(*) from workspace.share_log l where l.topic = s and l.kind = 'stop') = n_stops + 3, 'one stop row for each of the three grants (Bea, Dan and Ona)';
    assert (select count(*) from workspace.share_log l where l.topic = s and l.kind = 'stop' and l.actor_id = pg_temp.pid('ot-ona') and l.reason is null and l.id > (select max(id) from workspace.share_log where topic = s and kind = 'share')) = 3,
        'by the owner';
    assert not exists (select 1 from workspace.pages p where s = any (p.topics) or s = any (p.hand_topics) or s = any (p.share_topics)), 'no page carries it';
    assert not exists (select 1 from workspace.source_items i where s = any (i.topics) or s = any (i.auto_topics)), 'no source item carries it';
    assert (select count(*) from workspace.pages where owner_principal_id = pg_temp.pid('ot-ona') and deleted_at is null and key like 'ot-%') = 3, 'no page was deleted';
    assert not pg_temp.finds('sub-ot-bea', 'ot-ok.example') and pg_temp.finds('sub-ot-bea', 'ot-bea-page.example'), 'Bea keeps her own page and reads nothing of Ona''s';
    assert pg_temp.finds('sub-ot-ona', 'ot-ok.example'), 'the owner keeps her pages';
    assert pg_temp.eng(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'ona@ot.example', s, b)) = '22023:no such topic', 'the topic is gone';
end $$;

-- 13. The people picker ---------------------------------------------------------------------------------------------------------------
do $$
declare
    v jsonb;
begin
    v := pg_temp.engj($q$select workspace.app_people_for_sharing('dan@ot.example')$q$);
    assert not exists (select 1 from jsonb_array_elements(v) x where x->>'name' = 'Dan Dole'), 'the caller is not listed';
    assert not exists (select 1 from jsonb_array_elements(v) x where x->>'name' = 'Off Person'), 'a switched-off person is not listed';
    assert exists (select 1 from jsonb_array_elements(v) x where x->>'name' = 'Ona Owner' and x->>'email' = 'ona@ot.example' and x->>'kind' = 'Member'), 'a member is listed with email and kind';
    assert exists (select 1 from jsonb_array_elements(v) x where x->>'name' = 'Ann Admin' and x->>'kind' = 'Administrator'), 'an administrator';
    assert exists (select 1 from jsonb_array_elements(v) x where x->>'name' = 'Vic Viewer' and x->>'kind' = 'Viewer'), 'a viewer';
    assert exists (select 1 from jsonb_array_elements(v) x where x->>'name' = 'Agent One' and x->>'kind' = 'Agent' and x->'email' = 'null'::jsonb), 'an agent, with no email';
    assert not exists (select 1 from jsonb_array_elements(v) x, jsonb_object_keys(x) k where k not in ('id', 'name', 'email', 'kind')), 'nothing else is returned';
    assert pg_temp.eng($q$select workspace.app_people_for_sharing('vic@ot.example')$q$) = '42501:A viewer can read only.', 'a viewer cannot list people';
    assert pg_temp.eng($q$select workspace.app_people_for_sharing('agent1@agent.invalid')$q$) like '42501:%', 'an agent cannot';
    assert pg_temp.eng($q$select workspace.app_people_for_sharing('adm@ot.example')$q$) = 'ok', 'an administrator can';
end $$;

-- 14. S3 follow-up: the log net matches the transaction by time as well as txid -----------------------------------------------------------
do $$
declare
    p uuid := pg_temp.pid('ot-dan');
    n bigint;
begin
    -- An old row with the SAME txid (as after a restore, when transaction ids start again).
    insert into workspace.share_log (at, txid, kind, topic, person_id, reason)
    values (now() - interval '2 days', txid_current(), 'share', 'ot-team', p, 'direct change');
    insert into workspace.access_grants (principal_id, domain) values (p, 'ot-team');
    select count(*) into n from workspace.share_log l where l.topic = 'ot-team' and l.person_id = p and l.kind = 'share' and l.at = transaction_timestamp();
    assert n = 1, 'a stale row with the same txid does not hide a real grant; it is logged now';
    delete from workspace.access_grants where principal_id = p and domain = 'ot-team';
    assert (select count(*) from workspace.share_log l where l.topic = 'ot-team' and l.person_id = p and l.kind = 'stop' and l.at = transaction_timestamp()) = 1, 'and the stop too';
end $$;

-- 15. An own topic carries ONLY ITS OWNER'S pages (review fix 1) ---------------------------------------------------------
create temp table ot15 (k text primary key, v text);
do $$
declare
    r jsonb;
    f text;
    ona uuid := pg_temp.pid('ot-ona');
    bea uuid := pg_temp.pid('ot-bea');
    dan uuid := pg_temp.pid('ot-dan');
    v_it uuid;
    v jsonb;
    a text;
    b text;
    ids_preview uuid[];
    ids_dan uuid[];
    pg_ona uuid;
begin
    -- A fresh topic, shared with Bea. Ona has two pages in it (one of them private).
    r := pg_temp.add_topic('ona@ot.example', 'Fresh');
    f := r->>'topic';
    insert into ot15 values ('f', f);
    perform pg_temp.save('sub-ot-ona', 'f-one.example', jsonb_build_array(f));
    perform pg_temp.save('sub-ot-ona', 'f-two.example', jsonb_build_array(f));
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, 2)', 'ona@ot.example', f, bea));
    assert f = any (workspace._resolve_domains_for_principal((select p from workspace.principals p where p.id = bea))),
        'Bea holds the topic (the read rule is unchanged)';

    -- (1) source rules do not offer it to a holder; the owner is still offered it
    assert not (f = any (workspace._src_held(bea))) and f = any (workspace._src_held(ona)), 'source rules: only the owner is offered it';

    -- (2) hand topics: Bea's save and a topic she does not hold answer the same way (sqlstate), and nothing is stored with the slug
    a := pg_temp.eng(format($q$select count(*) from workspace.page_save(%L,
        jsonb_build_object('drawer', 'organisations', 'key', 'f-bea.example', 'title', 'Bea', 'topics', %L::jsonb, 'body', '# bea'), null)$q$,
        'sub-ot-bea', jsonb_build_array(f)::text));
    b := pg_temp.eng(format($q$select count(*) from workspace.page_save(%L,
        jsonb_build_object('drawer', 'organisations', 'key', 'f-bea2.example', 'title', 'Bea', 'topics', %L::jsonb, 'body', '# bea'), null)$q$,
        'sub-ot-bea', jsonb_build_array('ot-vault')::text));
    assert left(a, 5) = left(b, 5), format('hand topics: the same answer as a topic she does not hold (%s / %s)', a, b);
    assert not exists (select 1 from workspace.pages p where p.owner_principal_id = bea and f = any (p.topics)), 'and nothing carries the slug';
    -- a page of Bea's own, with no topic, so the next steps have something to try
    perform pg_temp.save('sub-ot-bea', 'f-bea-own.example', '[]'::jsonb);

    -- (3) Share via tag: the same answer as for a topic she does not hold
    a := pg_temp.eng(format('select workspace.app_page_share_via_tag(%L, %L, %L, array[]::uuid[])', 'bea@ot.example', pg_temp.page_id('f-bea-own.example', 'ot-bea'), f));
    b := pg_temp.eng(format('select workspace.app_page_share_via_tag(%L, %L, %L, array[]::uuid[])', 'bea@ot.example', pg_temp.page_id('f-bea-own.example', 'ot-bea'), 'ot-vault'));
    assert a = b and a <> 'ok', format('share via tag: the same refusal as a topic she does not hold (%s / %s)', a, b);

    -- (4) an item of Bea's tagged with the slug, and a page built from it: the slug never enters share_topics
    v_it := pg_temp.item('f-bea-item', 'ot-bea', array[f]);
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    values (bea, 'organisations', 'f-bea-src.example', 'Bea src', array[]::text[], '# s', 'h-f-bea-src',
            jsonb_build_array(jsonb_build_object('item', v_it::text)));
    assert (select share_topics = array[]::text[] from workspace.pages where key = 'f-bea-src.example' and owner_principal_id = bea),
        'a page built from an item tagged with someone else''s own topic is not shared through it';
    -- (5) a direct update of pages.topics as the superuser, hand topics on
    perform set_config('kbe.hand_topics', 'on', true);
    update workspace.pages set topics = array[f] where key = 'f-bea-own.example' and owner_principal_id = bea;
    perform set_config('kbe.hand_topics', '', true);
    assert (select topics = array[f] and share_topics = array[]::text[] from workspace.pages where key = 'f-bea-own.example' and owner_principal_id = bea),
        'a direct write: the slug is in topics but never in share_topics';
    -- and nobody reads any of Bea's pages through it
    for a in select unnest(array['f-bea.example', 'f-bea2.example', 'f-bea-own.example', 'f-bea-src.example']) loop
        assert not pg_temp.finds('sub-ot-ona', a) and not pg_temp.finds('sub-ot-dan', a), format('Ona and Dan do not read Bea''s page %s', a);
    end loop;

    -- (6) Ona's preview equals exactly what Dan then reads through the topic (ids, not counts)
    v := pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'ona@ot.example', f, dan));
    ids_preview := array(select (x->>'id')::uuid from jsonb_array_elements(v->'rows') x order by 1);
    assert cardinality(ids_preview) = 2 and (v->>'readable_total')::int = 2, 'the preview lists Ona''s two pages only: ' || v::text;
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, 2)', 'ona@ot.example', f, dan));
    ids_dan := array(select (x->>'id')::uuid from jsonb_array_elements(pg_temp.engj(format('select workspace.app_shared_pages(%L)', 'dan@ot.example'))->'rows') x
                     where exists (select 1 from workspace.pages p where p.id = (x->>'id')::uuid and f = any (p.share_topics)) order by 1);
    assert ids_dan = ids_preview, format('Dan reads exactly the previewed pages: %s vs %s', ids_dan, ids_preview);
    assert not (pg_temp.rows_of('sub-ot-dan') && array(select p.id from workspace.pages p where p.owner_principal_id = bea and p.key like 'f-bea%')), 'Dan reads none of Bea''s';

    -- (7) the remove preview counts only the owner's pages
    v := pg_temp.engj(format('select workspace.app_my_topic_remove_preview(%L, %L)', 'ona@ot.example', f));
    assert (v->>'pages')::int = 2, 'the remove preview counts only Ona''s pages (Bea''s page carries the slug in topics but is not counted): ' || v::text;
    -- the list of Ona's own topics counts only her pages too
    assert pg_temp.engj(format('select workspace.app_my_topics(%L)', 'ona@ot.example'))->'topics' @> jsonb_build_array(jsonb_build_object('topic', f, 'pages', 2)), 'Ona''s screen counts 2';
end $$;

-- 16. Review fix 2: the two transaction settings cannot be set from outside -------------------------------------------------
do $$
declare
    f text := (select v from ot15 where k = 'f');
    bad text;
begin
    -- the engine role cannot write a grant at all, so the setting is useless to it
    assert left(pg_temp.eng(format('insert into workspace.access_grants (principal_id, domain, granted_by) values (%L, %L, %L)', pg_temp.pid('ot-bea'), f, 'x')), 5) = '42501',
        'kb_engine has no privilege on access_grants';
    assert left(pg_temp.eng(format('select set_config(%L, %L, true)', 'kbe.own_topic_grant', f)), 2) in ('ok', '42') , 'it may set a setting, which does nothing without a grant write';
    -- the only writers of each setting
    assert (select string_agg(p.proname, ',' order by p.proname) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'workspace' and p.prokind = 'f' and pg_get_functiondef(p.oid) ~ 'set_config\(\s*''kbe\.own_topic_grant''')
           = 'app_my_topic_add,app_my_topic_share_apply', 'only app_my_topic_add (the maker''s own grant) and share_apply set kbe.own_topic_grant';
    assert (select string_agg(p.proname, ',' order by p.proname) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'workspace' and p.prokind = 'f' and pg_get_functiondef(p.oid) ~ 'set_config\(\s*''kbe\.own_topic_remove''')
           = 'app_my_topic_remove_apply', 'only remove_apply sets kbe.own_topic_remove';
    -- no argument goes into a setting: every such set_config takes v_t.slug (a row already matched to the caller) or an empty string
    select string_agg(distinct p.proname, ', ') into bad
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace,
         lateral regexp_matches(pg_get_functiondef(p.oid), 'set_config\(\s*''kbe\.own_topic_(?:grant|remove)''\s*,\s*([^,]+),', 'g') m
    where n.nspname = 'workspace' and p.prokind = 'f' and btrim(m[1]) not in ('v_t.slug', 'v_slug', '''''');
    assert bad is null, 'a setting is given something other than the matched topic slug: ' || coalesce(bad, '');
    assert (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'workspace' and p.prokind = 'f' and pg_get_functiondef(p.oid) ~ 'kbe\.own_topic_(grant|remove)') = 4,
        'four functions mention the settings: the guard (reads), add, share_apply and remove_apply';
end $$;

-- 17. Review fix 3: refusal words stay "no such person" (no hint) -----------------------------------------------------------
do $$
declare
    f text := (select v from ot15 where k = 'f');
    d uuid := pg_temp.pid('ot-dan');
    v jsonb;
    n int;
begin
    -- stop Dan and make the share again: still works, still the same words for a stranger
    perform pg_temp.engj(format('select workspace.app_my_topic_stop(%L, %L, %L)', 'ona@ot.example', f, d));
    assert pg_temp.eng(format('select workspace.app_my_topic_share_apply(%L, %L, %L, 2)', 'ona@ot.example', f, gen_random_uuid())) = '22023:no such person', 'a stranger: no such person';
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, 2)', 'ona@ot.example', f, d));
    -- Dan holds it again; now he is switched off between the owner's preview and confirm
    n := (pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'ona@ot.example', f, pg_temp.pid('ot-bea')))->>'readable_total')::int;
    perform pg_temp.engj(format('select workspace.app_my_topic_stop(%L, %L, %L)', 'ona@ot.example', f, d));
    update workspace.principals set active = false where id = d;
    assert pg_temp.eng(format('select workspace.app_my_topic_share_apply(%L, %L, %L, %s)', 'ona@ot.example', f, d, n)) = '22023:no such person', 'apply to a switched-off person: no such person';
    assert pg_temp.eng(format('select workspace.app_my_topic_stop(%L, %L, %L)', 'ona@ot.example', f, d)) = '22023:no such person', 'stop for a switched-off person: no such person';
    assert pg_temp.eng(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'ona@ot.example', f, d)) = '22023:no such person', 'preview too';
    update workspace.principals set active = true where id = d;
end $$;

-- Reads of the old things are unchanged: Dan still holds his team topic and reads what he did.
do $$
begin
    assert exists (select 1 from workspace.access_grants g where g.principal_id = pg_temp.pid('ot-dan') and g.domain = 'ot-vault'), 'Dan''s own grants are untouched';
end $$;

-- The invariant (0117): no page has an own-topic slug in share_topics without a hand topic or a 'yes' row.
do $$
begin
    assert not exists (
        select 1 from workspace.pages p cross join lateral unnest(p.share_topics) t
        where exists (select 1 from workspace.own_topics o where o.slug = t)
          and not (t = any (p.hand_topics))
          and not exists (select 1 from workspace.own_topic_pages x where x.page_id = p.id and x.topic = t and x.how = 'yes')),
        'invariant: an own slug is in share_topics without the owner''s yes';
end $$;

rollback;

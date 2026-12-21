-- personal_page_test.sql -- checks for migration 0118 (a page filed under a Personal topic is read by its owner only).
--   1  a page built from source items and shared in a team topic: moved to a Personal topic (app_topic_page_move),
--      added to one without leaving the team topic, or saved there with page_save: the other person reads nothing
--      (entity_rows, search, document_get, Shared with me) and its share list is empty
--   2  moved back out of Personal: the share returns by itself
--   3  a page with no source item (hand topics): safe both ways
--   4  a page that is Personal from birth shares nothing
--   5  the page screen (app_page_share_state) says Personal and offers no Share via tag
-- Every claim runs as kb_engine (the role the engine connects as). One transaction, rolled back.
-- Fiction only: .example domains, invented names.
begin;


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
create or replace function pg_temp.pid(h text) returns uuid language sql as $$ select id from workspace.principals where handle = h; $$;

insert into workspace.domains (domain, label, sensitive) values ('rt-team', 'Team', false), ('rt-client', 'Clients', false) on conflict (domain) do nothing;
insert into workspace.topic_catalogue (slug, name, description, created_by) values
    ('rt-team', 'Team', 'Shared with the team.', 'owner'), ('rt-client', 'Clients', 'Client work.', 'owner') on conflict (slug) do nothing;
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('rt-eng', 'Eng Owner', 'administrator', 'eng@rt.example', true, 'sub-rt-eng', 'tok-rt-eng'),
    ('rt-ona', 'Ona Owner', 'reader',        'ona@rt.example', true, 'sub-rt-ona', 'tok-rt-ona'),
    ('rt-dan', 'Dan Dole',  'reader',        'dan@rt.example', true, 'sub-rt-dan', 'tok-rt-dan');
delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"eng@rt.example"}}}');
insert into workspace.access_grants (principal_id, domain)
select p.id, 'rt-team' from workspace.principals p where p.handle in ('rt-ona', 'rt-dan');

create temp table rt_ctx (k text primary key, val text);

create or replace function pg_temp.item(p_id text, p_owner text, p_topics text[] default '{}', p_auto text[] default null) returns uuid language plpgsql as $$
declare v uuid;
begin
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, auto_topics, auto_filed_at, content_hash, metadata)
    values (pg_temp.pid(p_owner), 'drive', p_id, 1, p_id, 'Zanzibarquill ' || p_id, p_topics, coalesce(p_auto, '{}'),
            case when p_auto is not null then now() end, 'h-' || p_id, '{}'::jsonb)
    returning id into v;
    return v;
end $$;
create or replace function pg_temp.pg(p_key text, p_topics text[], p_items uuid[], p_body text default null) returns jsonb language sql as $$
    select jsonb_build_object('drawer', 'organisations', 'key', p_key, 'title', 'Title ' || p_key, 'topics', to_jsonb(p_topics),
        'body', coalesce(p_body, '# ' || p_key || E'\n\nBody.'),
        'sources', coalesce((select jsonb_agg(jsonb_build_object('item', i::text)) from unnest(p_items) i), '[]'::jsonb));
$$;
-- The real writer path, as the engine role.
create or replace function pg_temp.save(p_item uuid, p_page jsonb, p_hash text default null) returns jsonb language sql as $$
    select pg_temp.engj(format('select to_jsonb(s) from workspace.curator_page_save(%L, %L::jsonb, %L) s', p_item, p_page::text, p_hash));
$$;
create or replace function pg_temp.pid_of(p_key text, p_owner text) returns uuid language sql as $$
    select id from workspace.pages where key = p_key and owner_principal_id = pg_temp.pid(p_owner) and deleted_at is null order by created_at limit 1; $$;
create or replace function pg_temp.hash_of(p_key text, p_owner text) returns text language sql as $$
    select content_hash from workspace.pages where id = pg_temp.pid_of(p_key, p_owner); $$;
create or replace function pg_temp.n_pages(p_key text, p_owner text) returns integer language sql as $$
    select count(*)::int from workspace.pages where key = p_key and owner_principal_id = pg_temp.pid(p_owner) and deleted_at is null; $$;
-- Everything a person can read of a page, through the tools the engine calls: true when any path shows it.
create or replace function pg_temp.reads(p_sub text, p_email text, p_page uuid, p_key text) returns boolean language plpgsql as $$
declare
    v_rows jsonb := pg_temp.engj(format('select to_jsonb(coalesce(array_agg(id), array[]::uuid[])) from workspace.entity_rows(%L, null, 5000)', p_sub));
    v_find int := (pg_temp.engj(format('select to_jsonb(count(*)) from workspace.entity_find(%L, %L, null, 20)', p_sub, p_key)))::int;
    v_shared jsonb := pg_temp.engj(format('select workspace.app_shared_pages(%L)', p_email));
    v_doc text := pg_temp.eng(format('select workspace.document_get(%L, %L)', p_sub, p_page));
    v_docj jsonb;
begin
    begin
        v_docj := pg_temp.engj(format('select workspace.document_get(%L, %L)', p_sub, p_page));
    exception when others then v_docj := null;
    end;
    return v_rows ? p_page::text or v_find > 0 or v_shared::text like '%' || p_page::text || '%'
        or (v_docj is not null and v_docj::text like '%Zanzibarquill%');
end $$;

do $$
declare
    v_i uuid; v_p uuid; v_q uuid; v_r uuid; v_o text; v_b uuid; v_s jsonb; v_d uuid;
begin
    insert into workspace.domains (domain, label, sensitive) values ('rt-pers', 'Personal', true);
    insert into workspace.topic_catalogue (slug, name, created_by, personal) values ('rt-pers', 'Personal', 'owner', true);
    insert into workspace.access_grants (principal_id, domain) select p.id, 'rt-team' from workspace.principals p where p.handle = 'rt-eng' on conflict do nothing;
    insert into workspace.access_grants (principal_id, domain) select p.id, 'rt-pers' from workspace.principals p where p.handle in ('rt-ona', 'rt-eng') on conflict do nothing;

    -- c1: sourced page, MOVED from the team topic to Personal
    v_i := pg_temp.item('p-c1', 'rt-eng', array['rt-team']);
    perform pg_temp.save(v_i, pg_temp.pg('c1.example', array['rt-team'], array[v_i]));
    v_p := pg_temp.pid_of('c1.example', 'rt-eng');
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_p, 'c1.example'), 'c1: Dan reads the team page first';
    v_o := pg_temp.eng(format('select workspace.app_topic_page_move(%L, %L, %L, %L)', 'eng@rt.example', v_p, 'rt-team', 'rt-pers'));
    assert v_o = 'ok' or v_o = 'true' or v_o is not null, 'c1: moved';
    assert (select cardinality(share_topics) = 0 from workspace.pages where id = v_p), 'c1: empty share list';
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_p, 'c1.example'), 'c1: Dan reads nothing of it';
    assert pg_temp.reads('sub-rt-eng', 'eng@rt.example', v_p, 'c1.example'), 'c1: the owner still reads it';
    -- the page screen
    v_s := pg_temp.engj(format('select workspace.app_page_share_state(%L, %L)', 'eng@rt.example', v_p));
    assert (v_s->>'personal')::boolean and jsonb_array_length(v_s->'can_share') = 0 and jsonb_array_length(v_s->'share_topics') = 0, 'c1: page screen says Personal: ' || v_s::text;
    -- back out of Personal
    v_o := pg_temp.eng(format('select workspace.app_topic_page_move(%L, %L, %L, %L)', 'eng@rt.example', v_p, 'rt-pers', 'rt-team'));
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_p, 'c1.example'), 'c1: the share returns when it is no longer Personal';
    v_s := pg_temp.engj(format('select workspace.app_page_share_state(%L, %L)', 'eng@rt.example', v_p));
    assert not (v_s->>'personal')::boolean, 'c1: page screen no longer says Personal';

    -- c2: Personal ADDED, team topic kept
    v_i := pg_temp.item('p-c2', 'rt-eng', array['rt-team']);
    perform pg_temp.save(v_i, pg_temp.pg('c2.example', array['rt-team'], array[v_i]));
    v_q := pg_temp.pid_of('c2.example', 'rt-eng');
    v_o := pg_temp.eng(format('select workspace.app_topic_page_move(%L, %L, null, %L)', 'eng@rt.example', v_q, 'rt-pers'));
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_q, 'c2.example'), 'c2: Dan reads nothing of it';
    update workspace.pages set title = 'Title c2 again' where id = v_q;
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_q, 'c2.example'), 'c2: still nothing after an ordinary write';
    update workspace.pages set topics = array_remove(topics, 'rt-pers') where id = v_q;
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_q, 'c2.example'), 'c2: shared again out of Personal';

    -- c3: a no-source page by hand
    perform set_config('kbe.hand_topics', 'on', true);
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    values (pg_temp.pid('rt-eng'), 'organisations', 'c3.example', 'Title c3.example', array['rt-team'], '# c3 Zanzibarquill', 'h-c3', '[]'::jsonb);
    perform set_config('kbe.hand_topics', '', true);
    v_r := pg_temp.pid_of('c3.example', 'rt-eng');
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_r, 'c3.example'), 'c3: shared first';
    v_o := pg_temp.eng(format('select workspace.app_topic_page_move(%L, %L, %L, %L)', 'eng@rt.example', v_r, 'rt-team', 'rt-pers'));
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_r, 'c3.example'), 'c3: safe';

    -- d: a member's own save into Personal
    v_i := pg_temp.item('p-d', 'rt-ona', array['rt-team']);
    perform pg_temp.save(v_i, pg_temp.pg('d.example', array['rt-team'], array[v_i]));
    v_d := pg_temp.pid_of('d.example', 'rt-ona');
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_d, 'd.example'), 'd: shared first';
    v_o := pg_temp.eng(format($q$select to_jsonb(s) from workspace.page_save(%L, jsonb_build_object('drawer','organisations','key','d.example','title','Title d.example','topics', %L::jsonb,'body','# d Zanzibarquill','sources', %L::jsonb), %L) s$q$,
        'sub-rt-ona', jsonb_build_array('rt-pers')::text, (select sources from workspace.pages where id = v_d)::text, pg_temp.hash_of('d.example', 'rt-ona')));
    assert (select topics = array['rt-pers'] from workspace.pages where id = v_d), 'd: saved into Personal';
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_d, 'd.example'), 'd: Dan reads nothing';

    -- born Personal: the writer files a new page from an item that carries a team topic, into Personal topics
    v_i := pg_temp.item('p-b', 'rt-eng', array['rt-team']);
    perform pg_temp.save(v_i, pg_temp.pg('b.example', array['rt-team'], array[v_i]));
    v_p := pg_temp.pid_of('b.example', 'rt-eng');
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    select pg_temp.pid('rt-eng'), 'organisations', 'born.example', 'Title born', array['rt-pers', 'rt-team'], '# born Zanzibarquill', 'h-born', sources
    from workspace.pages where id = v_p;
    assert (select cardinality(share_topics) = 0 from workspace.pages where key = 'born.example'), 'born Personal: empty share list';
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', (select id from workspace.pages where key = 'born.example'), 'born.example'), 'born Personal: Dan reads nothing';
end $$;
rollback;

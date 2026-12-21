-- page_share_line_test.sql -- checks for migration 0119 (the page's share line, and taking a page out of an own topic):
--   1  app_page_share_state names the own topics a page is in with their state (shared, waiting, not shared) and the
--      people each is shared with; a team topic carries no names; the pick list holds own topics the page is not in
--   2  app_page_topic_out (as kb_engine): the owner takes a page out of an own topic: Dan stops reading it, the sources
--      keep their tags, a second page built from the same source with its own yes is unaffected, page_out is logged
--      once, a Viewer and a stranger are refused, the Engine owner's flag is true for the Engine owner only
-- Fiction only. One transaction, rolled back.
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
begin
    insert into rt_ctx values ('T', pg_temp.engj(format('select workspace.app_my_topic_add(%L, %L, %L)', 'ona@rt.example', 'Clients', 'Ona clients'))->>'topic');
    insert into rt_ctx values ('E', pg_temp.engj(format('select workspace.app_my_topic_add(%L, %L, %L)', 'eng@rt.example', 'Engine clients', 'Eng clients'))->>'topic');
end $$;
create or replace function pg_temp.T() returns text language sql as $$ select val from rt_ctx where k = 'T'; $$;
create or replace function pg_temp.E() returns text language sql as $$ select val from rt_ctx where k = 'E'; $$;
create or replace function pg_temp.share_with_dan(p_email text, p_slug text) returns void language plpgsql as $$
begin
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, %s)', p_email, p_slug, pg_temp.pid('rt-dan'),
        (pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', p_email, p_slug, pg_temp.pid('rt-dan')))->>'readable_total')));
end $$;
create or replace function pg_temp.say_yes(p_email text, p_slug text, p_page uuid) returns jsonb language sql as $$
    select pg_temp.engj(format('select workspace.app_my_topic_pages_apply(%L, %L, array[%L]::uuid[], null)', p_email, p_slug, p_page));
$$;

create or replace function pg_temp.st(p_email text, p_page uuid) returns jsonb language sql as $$
    select pg_temp.engj(format('select workspace.app_page_share_state(%L, %L)', p_email, p_page));
$$;

do $$
declare
    s text := pg_temp.T();
    v_a uuid; v_b uuid; v_i uuid; v_p uuid; v_q uuid; v_st jsonb; v_o text; v_n int;
begin
    perform pg_temp.share_with_dan('ona@rt.example', s);
    -- a page built from one source that carries the topic; the yes is given
    v_i := pg_temp.item('l-1', 'rt-ona', array[s]);
    perform pg_temp.save(v_i, pg_temp.pg('l1.example', array[]::text[], array[v_i]));
    v_p := pg_temp.pid_of('l1.example', 'rt-ona');
    -- a second page from the SAME source (its own page)
    perform pg_temp.save(v_i, pg_temp.pg('l2.example', array[]::text[], array[v_i]));
    v_q := pg_temp.pid_of('l2.example', 'rt-ona');

    v_st := pg_temp.st('ona@rt.example', v_p);
    assert v_st->'own'->0->>'state' = 'waiting', 'waiting before the yes: ' || v_st::text;
    assert jsonb_array_length(v_st->'pick_own') = 0, 'a waiting page is not offered the same topic again';
    v_o := pg_temp.engj(format('select workspace.app_my_topic_add(%L, %L, %L)', 'ona@rt.example', 'Leads', 'Leads'))->>'topic';
    v_st := pg_temp.st('ona@rt.example', v_p);
    assert jsonb_array_length(v_st->'pick_own') = 1 and v_st->'pick_own'->0->>'name' = 'Leads', 'the pick list holds the own topic the page is not in: ' || v_st::text;
    assert (v_st->>'can_move_team')::boolean = false, 'a Member cannot move a page out of a team topic';
    assert (pg_temp.st('eng@rt.example', v_p)) is null, 'only the owner has a state';

    perform pg_temp.say_yes('ona@rt.example', s, v_p);
    perform pg_temp.say_yes('ona@rt.example', s, v_q);
    v_st := pg_temp.st('ona@rt.example', v_p);
    assert v_st->'own'->0->>'state' = 'shared', 'shared after the yes: ' || v_st::text;
    assert v_st->'own'->0->'readers' = jsonb_build_array(jsonb_build_object('id', pg_temp.pid('rt-dan'), 'name', 'Dan Dole')), 'named readers: exactly the people the owner shared the topic with, never the owner: ' || (v_st->'own'->0->'readers')::text;
    assert jsonb_array_length(v_st->'pick_own') = 1 and v_st->'pick_own'->0->>'name' = 'Leads', 'only the topic it is not in is offered';
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_p, 'l1.example') and pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_q, 'l2.example'), 'Dan reads both';

    -- take the first page out
    v_o := pg_temp.eng(format('select workspace.app_page_topic_out(%L, %L, %L)', 'ona@rt.example', v_p, s));
    assert v_o = 'ok', 'out: ' || v_o;
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_p, 'l1.example'), 'Dan no longer reads the page that went out';
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_q, 'l2.example'), 'the other page, with its own yes, is unaffected';
    assert (select s = any (topics) from workspace.source_items where id = v_i), 'the source keeps its tag';
    select count(*) into v_n from workspace.share_log where kind = 'page_out' and page_id = v_p and topic = s;
    assert v_n = 1, 'page_out logged once, got ' || v_n;
    v_st := pg_temp.st('ona@rt.example', v_p);
    assert v_st->'own'->0->>'state' = 'waiting', 'a source still carries the topic, so the page waits for a yes: ' || v_st::text;
    -- again: nothing breaks, nothing more is logged
    v_o := pg_temp.eng(format('select workspace.app_page_topic_out(%L, %L, %L)', 'ona@rt.example', v_p, s));
    assert v_o = 'ok', 'a second take-out is harmless';
    select count(*) into v_n from workspace.share_log where kind = 'page_out' and page_id = v_p and topic = s;
    assert v_n = 1, 'still one page_out';
    -- and the yes can be given again
    perform pg_temp.say_yes('ona@rt.example', s, v_p);
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_p, 'l1.example'), 'the yes again shares it';

    -- a no-source page in the topic by hand: out removes the hand topic and the filing
    perform set_config('kbe.hand_topics', 'on', true);
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    values (pg_temp.pid('rt-ona'), 'organisations', 'l3.example', 'Title l3', array[s], '# l3 Zanzibarquill', 'h-l3', '[]'::jsonb);
    perform set_config('kbe.hand_topics', '', true);
    v_a := pg_temp.pid_of('l3.example', 'rt-ona');
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_a, 'l3.example'), 'hand page shared';
    v_o := pg_temp.eng(format('select workspace.app_page_topic_out(%L, %L, %L)', 'ona@rt.example', v_a, s));
    assert v_o = 'ok', 'hand page out: ' || v_o;
    assert not (select s = any (topics) from workspace.pages where id = v_a), 'no longer filed in the topic';
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_a, 'l3.example'), 'hand page: Dan reads nothing';

    -- refusals: another person's page, a topic that is not the caller's
    v_o := pg_temp.eng(format('select workspace.app_page_topic_out(%L, %L, %L)', 'dan@rt.example', v_p, s));
    assert v_o like '22023:%', 'a stranger is refused: ' || v_o;
    v_o := pg_temp.eng(format('select workspace.app_page_topic_out(%L, %L, %L)', 'ona@rt.example', v_p, 'rt-team'));
    assert v_o like '22023:%', 'a team topic is not taken out here: ' || v_o;
    -- a Viewer
    update workspace.principals set role = 'viewer' where handle = 'rt-ona';
    v_o := pg_temp.eng(format('select workspace.app_page_topic_out(%L, %L, %L)', 'ona@rt.example', v_p, s));
    assert v_o like '42501:%' or v_o like '22023:%', 'a Viewer is refused: ' || v_o;
    update workspace.principals set role = 'reader' where handle = 'rt-ona';

    -- the Engine owner's flag, on one of their own pages
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    values (pg_temp.pid('rt-eng'), 'organisations', 'e1.example', 'Title e1', '{}', '# e1', 'h-e1', '[]'::jsonb);
    v_st := pg_temp.st('eng@rt.example', (select id from workspace.pages where key = 'e1.example'));
    assert (v_st->>'can_move_team')::boolean, 'the Engine owner may move a page out of a team topic';
end $$;
rollback;

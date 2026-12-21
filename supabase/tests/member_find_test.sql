-- member_find_test.sql -- checks for migration 0117 (Quantabase 1.1, slice S7 part B):
-- "Find pages for this topic" and the bulk put-in-topic step, for a member and for the Engine owner.
--   1  the find: request, one open find, refusals; the writer's side reads only that owner's pages
--   2  preview in words: who reads now, blocked pages with reasons, side-effect pages
--   3  the yes: a stale list changes nothing; sourced pages get a row and tagged sources, pages.topics untouched;
--      a page with no source is shared by its hand topic; a private page is refused and listed
--   4  stopped being shared: reason, count, no automatic re-share, the bulk yes restores it, two page_in rows
--   5  the Engine owner: a page with curator topics is found, shared, and its topics stay as they were
--   6  the not-shared list uses the same preview and apply (pages the writer filed in PR-A)
--   7  the Costs line: members_usd per day
-- Every claim runs as kb_engine. One transaction, rolled back. Fiction only.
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
    ('rt-dan', 'Dan Dole',  'reader',        'dan@rt.example', true, 'sub-rt-dan', 'tok-rt-dan'),
    ('rt-vic', 'Vic Viewer', 'viewer',       'vic@rt.example', true, 'sub-rt-vic', 'tok-rt-vic'),
    ('rt-bea', 'Bea Bell',   'reader',        'bea@rt.example', true, 'sub-rt-bea', 'tok-rt-bea');
delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"eng@rt.example"}}}');
insert into workspace.access_grants (principal_id, domain)
select p.id, 'rt-team' from workspace.principals p where p.handle in ('rt-ona', 'rt-dan');
insert into workspace.access_grants (principal_id, domain) select p.id, 'rt-client' from workspace.principals p where p.handle = 'rt-eng';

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
    insert into rt_ctx values ('B', pg_temp.engj(format('select workspace.app_my_topic_add(%L, %L, %L)', 'bea@rt.example', 'Clients', 'Bea clients'))->>'topic');
    insert into rt_ctx values ('E', pg_temp.engj(format('select workspace.app_my_topic_add(%L, %L, %L)', 'eng@rt.example', 'Engine clients', 'Eng clients'))->>'topic');
end $$;
create or replace function pg_temp.T() returns text language sql as $$ select val from rt_ctx where k = 'T'; $$;
create or replace function pg_temp.E() returns text language sql as $$ select val from rt_ctx where k = 'E'; $$;

create or replace function pg_temp.B() returns text language sql as $$ select val from rt_ctx where k = 'B'; $$;
create or replace function pg_temp.sh(p_sql text) returns jsonb language sql as $$ select pg_temp.engj(p_sql); $$;

-- 1. The find ----------------------------------------------------------------------------------------------------------
do $$
declare
    s text := pg_temp.T();
    v_a uuid := pg_temp.item('f-a', 'rt-ona');
    v_sib uuid := pg_temp.item('f-sib', 'rt-ona');
    v jsonb;
    v_f uuid;
begin
    -- Ona's pages: P1 (sourced), P1b (shares P1's item), P2 (hand-written, no source), P3 (private); Bea's page
    perform pg_temp.save(v_a, pg_temp.pg('p1.example', array[]::text[], array[v_a]));
    perform pg_temp.save(v_a, pg_temp.pg('p1b.example', array[]::text[], array[v_a]));
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    values (pg_temp.pid('rt-ona'), 'organisations', 'p2.example', 'Title p2.example', '{}', '# p2', 'h-p2', '[]'::jsonb);
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources, private)
    values (pg_temp.pid('rt-ona'), 'organisations', 'p3.example', 'Title p3.example', '{}', '# p3', 'h-p3', '[]'::jsonb, true);
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    values (pg_temp.pid('rt-bea'), 'organisations', 'bea.example', 'Title bea.example', '{}', '# bea', 'h-bea', '[]'::jsonb);
    v := pg_temp.sh(format('select workspace.app_my_topic_find_request(%L, %L)', 'ona@rt.example', s));
    v_f := (v->>'find')::uuid;
    assert (v->>'pages_to_read')::int = 3, 'three pages to read (not the private one, not Bea''s): ' || v::text;
    assert pg_temp.eng(format('select workspace.app_my_topic_find_request(%L, %L)', 'ona@rt.example', s)) = '22023:A search for pages is already running.', 'one open find per person';
    assert pg_temp.eng(format('select workspace.app_my_topic_find_request(%L, %L)', 'vic@rt.example', s)) = '42501:A viewer can read only.', 'a viewer is refused';
    assert pg_temp.eng(format('select workspace.app_my_topic_find_request(%L, %L)', 'bea@rt.example', s)) = '22023:no such topic', 'not another person''s topic';
    assert pg_temp.eng(format('select workspace.app_my_topic_find_request(%L, %L)', 'ona@rt.example', 'rt-team')) = '22023:no such topic', 'not a team topic';
    assert pg_temp.sh(format('select workspace.app_my_topic_find_state(%L, %L)', 'ona@rt.example', s))->>'status' = 'waiting', 'waiting';
    -- the writer's side
    v := pg_temp.sh('select workspace.curator_member_find_next()');
    assert (v->>'id')::uuid = v_f and v->>'name' = 'Clients' and v->>'description' = 'Ona clients', 'the writer gets the topic name and description';
    assert pg_temp.sh('select workspace.curator_member_find_next()') is null, 'one writer at a time (leased)';
    assert pg_temp.sh(format('select workspace.app_my_topic_find_state(%L, %L)', 'ona@rt.example', s))->>'status' = 'running', 'running';
    v := pg_temp.sh(format('select workspace.curator_member_find_pages(%L, null, 25)', v_f));
    assert jsonb_array_length(v) = 3 and not (v::text like '%bea.example%') and not (v::text like '%p3.example%'), 'only Ona''s three live, not-private pages';
    -- the finish keeps only this owner's pages the finder may read: a foreign id and a private one are dropped
    perform pg_temp.sh(format('select to_jsonb(1) from (select workspace.curator_member_find_finish(%L, array[%L, %L, %L, %L]::uuid[], 4, true, null)) x',
        v_f, pg_temp.pid_of('p1.example', 'rt-ona'), pg_temp.pid_of('p2.example', 'rt-ona'), pg_temp.pid_of('bea.example', 'rt-bea'), pg_temp.pid_of('p3.example', 'rt-ona')));
    v := pg_temp.sh(format('select workspace.app_my_topic_find_state(%L, %L)', 'ona@rt.example', s));
    assert v->>'status' = 'done' and jsonb_array_length(v->'rows') = 2, 'done, two candidates: ' || v::text;
    assert not exists (select 1 from workspace.own_topic_pages), 'nothing is filed before the yes';
    insert into rt_ctx values ('find', v_f::text);
end $$;

-- 2/3. Preview in words, then the yes -----------------------------------------------------------------------------------
do $$
declare
    s text := pg_temp.T();
    p1 uuid := pg_temp.pid_of('p1.example', 'rt-ona');
    p1b uuid := pg_temp.pid_of('p1b.example', 'rt-ona');
    p2 uuid := pg_temp.pid_of('p2.example', 'rt-ona');
    p3 uuid := pg_temp.pid_of('p3.example', 'rt-ona');
    v jsonb;
    v_p jsonb;
    v_exp uuid[];
begin
    v := pg_temp.sh(format('select workspace.app_my_topic_pages_preview(%L, %L, array[%L, %L, %L]::uuid[])', 'ona@rt.example', s, p1, p2, p3));
    assert v->'who' = '[]'::jsonb, 'before any share: only the owner reads (who is empty)';
    assert jsonb_array_length(v->'ok') = 2 and jsonb_array_length(v->'blocked') = 1, 'two can be shared, one cannot';
    assert v->'blocked'->0->>'reason' = 'It is a private page.', 'private pages are refused and listed with the reason';
    assert jsonb_array_length(v->'others') = 1 and v->'others'->0->>'id' = p1b::text, 'the page built from the same source is listed as a side effect';
    v_exp := array[p1b];
    -- nothing is filed before the yes
    assert not exists (select 1 from workspace.own_topic_pages), 'nothing filed before the yes';
    -- the topic is shared with Dan first, so who says so
    perform pg_temp.sh(format('select workspace.app_my_topic_share_apply(%L, %L, %L, %s)', 'ona@rt.example', s, pg_temp.pid('rt-dan'),
        (pg_temp.sh(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'ona@rt.example', s, pg_temp.pid('rt-dan')))->>'readable_total')));
    v := pg_temp.sh(format('select workspace.app_my_topic_pages_preview(%L, %L, array[%L]::uuid[])', 'ona@rt.example', s, p1));
    assert v->'who' = '["Dan Dole"]'::jsonb, 'who reads them right now: Dan';
    -- the yes, with the find
    v_p := pg_temp.sh(format('select workspace.app_my_topic_pages_apply(%L, %L, array[%L, %L, %L]::uuid[], %L::uuid[], %L)', 'ona@rt.example', s, p1, p2, p3,
        format('{%s}', p1b), (select val from rt_ctx where k = 'find')));
    assert (v_p->>'shared')::int = 2 and jsonb_array_length(v_p->'failed') = 1, 'two shared, the private page listed as failed: ' || v_p::text;
    assert (select topics = array[]::text[] from workspace.pages where id = p1), 'a sourced page: pages.topics untouched';
    assert (select s = any (topics) and s = any (share_topics) from workspace.pages where id = p2), 'a page with no source: shared by its hand topic';
    assert exists (select 1 from workspace.own_topic_pages w where w.page_id = p1 and w.topic = s and w.how = 'yes'), 'a sourced page has a yes row';
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', p1, 'p1.example') and pg_temp.reads('sub-rt-dan', 'dan@rt.example', p2, 'p2.example'), 'Dan reads both';
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', p1b, 'p1b.example'), 'the side-effect page is NOT opened: it has no yes, it waits';
    assert exists (select 1 from workspace.own_topic_pages w where w.page_id = p1b and w.topic = s and w.how = 'waiting'), 'it is listed as waiting for its own yes';
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', p3, 'p3.example'), 'but never the private page';
    assert not exists (select 1 from workspace.member_topic_finds), 'the find is gone after the yes';
    assert (select count(*) from workspace.share_log l where l.kind = 'page_in' and l.page_id = p2) = 1, 'one page_in row for the hand page';
    assert (select count(*) from workspace.share_log l where l.kind = 'page_in' and l.page_id = p1) = 1, 'one page_in row for the sourced page (one source)';
end $$;

-- 4. Stopped being shared: reason, count, no automatic re-share, the yes restores it ------------------------------------
do $$
declare
    s text := pg_temp.T();
    p1 uuid := pg_temp.pid_of('p1.example', 'rt-ona');
    v_new uuid := pg_temp.item('f-new', 'rt-ona');
    v_a uuid := (select i.id from workspace.source_items i where i.source_id = 'f-a');
    v jsonb;
    v_p jsonb;
begin
    perform pg_temp.save(v_new, pg_temp.pg('p1.example', array[]::text[], array[v_a, v_new], E'# p1\n\nNew facts, Zanzibarquill.'), pg_temp.hash_of('p1.example', 'rt-ona'));
    assert pg_temp.n_pages('p1.example', 'rt-ona') = 1, 'the same page was updated';
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', p1, 'p1.example'), 'Dan no longer reads it: a new source is untagged';
    v := pg_temp.sh(format('select workspace.app_my_topic_not_shared(%L, %L)', 'ona@rt.example', s));
    assert (select x->>'reason' from jsonb_array_elements(v->'rows') x where (x->>'id')::uuid = p1)
           = 'It was shared before. A new source arrived, so it is waiting for your yes again.', 'its own reason';
    assert (select (x->>'stopped')::int from jsonb_array_elements(pg_temp.sh(format('select workspace.app_my_topics(%L)', 'ona@rt.example'))->'topics') x where x->>'topic' = s) >= 1,
        'the topic line counts pages that stopped being shared';
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', p1, 'p1.example'), 'no automatic re-share';
    v := pg_temp.sh(format('select workspace.app_my_topic_pages_preview(%L, %L, array[%L]::uuid[])', 'ona@rt.example', s, p1));
    assert jsonb_array_length(v->'ok') = 1, 'the same bulk yes covers it';
    v_p := pg_temp.sh(format('select workspace.app_my_topic_pages_apply(%L, %L, array[%L]::uuid[], %L::uuid[], null)', 'ona@rt.example', s, p1,
        format('{%s}', (select string_agg(x->>'id', ',') from jsonb_array_elements(v->'others') x))));
    assert (v_p->>'shared')::int = 1, 'restored: ' || v_p::text;
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', p1, 'p1.example'), 'Dan reads it again';
    assert (select count(*) from workspace.share_log l where l.kind = 'page_in' and l.page_id = p1 and l.topic = s) >= 2, 'the log has two page_in rows';
    assert (select topics = array[]::text[] from workspace.pages where id = p1), 'pages.topics never touched';
end $$;

-- 5. The Engine owner: a page with curator topics ----------------------------------------------------------------------
do $$
declare
    e text := pg_temp.E();
    v_c uuid := pg_temp.item('e-c', 'rt-eng', '{}', array['rt-client']);
    v_d uuid := pg_temp.item('e-d', 'rt-eng', '{}', array['rt-client']);
    q uuid;
    v jsonb;
    v_f uuid;
begin
    perform pg_temp.save(v_c, pg_temp.pg('acme.example', array['rt-client'], array[v_c]));
    q := pg_temp.pid_of('acme.example', 'rt-eng');
    assert (select topics = array['rt-client'] from workspace.pages where id = q), 'the page carries its curator topic';
    -- find, as the Engine owner
    v := pg_temp.sh(format('select workspace.app_my_topic_find_request(%L, %L)', 'eng@rt.example', e));
    v_f := (v->>'find')::uuid;
    assert (v->>'pages_to_read')::int >= 1, 'the Engine owner may find pages';
    perform pg_temp.sh('select workspace.curator_member_find_next()');
    perform pg_temp.sh(format('select to_jsonb(1) from (select workspace.curator_member_find_finish(%L, array[%L]::uuid[], 1, true, null)) x', v_f, q));
    -- share the topic with Dan, then the yes
    perform pg_temp.sh(format('select workspace.app_my_topic_share_apply(%L, %L, %L, %s)', 'eng@rt.example', e, pg_temp.pid('rt-dan'),
        (pg_temp.sh(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'eng@rt.example', e, pg_temp.pid('rt-dan')))->>'readable_total')));
    v := pg_temp.sh(format('select workspace.app_my_topic_pages_apply(%L, %L, array[%L]::uuid[], array[]::uuid[], %L)', 'eng@rt.example', e, q, v_f));
    assert (v->>'shared')::int = 1, 'shared: ' || v::text;
    assert (select topics = array['rt-client'] from workspace.pages where id = q), '(1) pages.topics is byte-identical';
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', q, 'acme.example'), 'Dan reads it';
    -- (3) re-curate the now-tagged item: same page; (2) a new auto-filed item for the same key: same page
    perform pg_temp.save(v_c, pg_temp.pg('acme.example', array['rt-client'], array[v_c], E'# acme\n\nre-curated'), pg_temp.hash_of('acme.example', 'rt-eng'));
    assert pg_temp.n_pages('acme.example', 'rt-eng') = 1, '(3) re-curating the tagged item: no second page';
    perform pg_temp.save(v_d, pg_temp.pg('acme.example', array['rt-client'], array[v_c, v_d], E'# acme\n\nnew mail'), pg_temp.hash_of('acme.example', 'rt-eng'));
    assert pg_temp.n_pages('acme.example', 'rt-eng') = 1, '(2) a new item for the same key: no second page';
    assert (select topics = array['rt-client'] from workspace.pages where id = q), 'still byte-identical';
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', q, 'acme.example'), 'the untagged new mail stopped the share in the same write';
end $$;

-- 6. The not-shared list uses the same steps (pages the writer filed in 0116) ------------------------------------------
do $$
declare
    b text := pg_temp.B();
    w uuid;
    v jsonb;
begin
    insert into workspace.own_topic_pages (topic, page_id, how)
    select b, p.id, 'writer' from workspace.pages p where p.key = 'bea.example';
    w := pg_temp.pid_of('bea.example', 'rt-bea');
    v := pg_temp.sh(format('select workspace.app_my_topic_not_shared(%L, %L)', 'bea@rt.example', b));
    assert exists (select 1 from jsonb_array_elements(v->'rows') x where (x->>'id')::uuid = w), 'a page the writer filed is listed as in the topic, not shared';
    v := pg_temp.sh(format('select workspace.app_my_topic_pages_apply(%L, %L, array[%L]::uuid[], array[]::uuid[], null)', 'bea@rt.example', b, w));
    assert (v->>'shared')::int = 1, 'the same apply shares it';
    assert (select b = any (share_topics) from workspace.pages where id = w), 'it is shared in her own topic';
    assert pg_temp.eng(format('select workspace.app_my_topic_pages_apply(%L, %L, array[%L]::uuid[], array[]::uuid[], null)', 'ona@rt.example', b, w)) = '22023:no such topic', 'never through another person''s topic';
end $$;

-- 7. The Costs line ---------------------------------------------------------------------------------------------------
do $$
declare
    v jsonb;
begin
    insert into workspace.curator_runs (mode, status, started_at, finished_at, stats)
    values ('tick', 'ok', date_trunc('month', now() at time zone 'utc') + interval '1 hour', date_trunc('month', now() at time zone 'utc') + interval '2 hours',
            jsonb_build_object('usd', 1.0, 'usd_members', 0.25));
    v := pg_temp.sh(format('select workspace.app_ledger(%L)', 'eng@rt.example'));
    assert (select sum((x->>'members_usd')::numeric) from jsonb_array_elements(v->'days') x) = 0.25, 'the members line: ' || (v->'days')::text;
    assert (select sum((x->>'other_usd')::numeric) from jsonb_array_elements(v->'days') x) = 0.75, 'other excludes it';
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

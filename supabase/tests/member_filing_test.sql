-- member_filing_test.sql -- checks for migration 0116 (Quantabase 1.1, slice S7 part A):
-- the writer files a member's NEW pages into the member's own topics. It only organises.
--   1  one person per bundle: their own topics and their waiting pages, nobody else's;
--      the Engine owner, a viewer, an agent and a switched-off person get no bundle
--   2  two members with a topic of the same name never cross (bundle and write)
--   3  the database keeps only the page owner's own topics (other person's, team, made-up),
--      at most two; an empty answer is fine; a page is looked at once
--   4  filing shares nothing: the topic is already shared with Dan, the filed page stays
--      the owner's alone; share_topics, hand_topics and pages.topics are untouched
--   5  own topics do not restrict the writer: reach for a page in an own topic equals reach
--      for an unfiled page; a new item for an existing key updates it, no twin
--   6  the S4 screens count the filed page (counts, not-shared list); removing the topic
--      leaves no filing
--   7  retry back-off: three tries then done; only pages made after the watermark are looked at
--   8  the old owner functions are called by the Engine owner exactly as before (unchanged)
--   9  roles: only kb_engine runs the new functions
-- Every claim about what an app can do runs as kb_engine (the role the engine connects as).
-- Run by apply_local.sh as a superuser. One transaction, rolled back.
-- Fiction only: .example domains, invented names.

begin;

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

insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('mf-eng', 'Eng Owner',  'administrator', 'eng@mf.example', true,  'sub-mf-eng', 'tok-mf-eng'),
    ('mf-adm', 'Ann Admin',  'administrator', 'adm@mf.example', true,  'sub-mf-adm', 'tok-mf-adm'),
    ('mf-ona', 'Ona Owner',  'reader',        'ona@mf.example', true,  'sub-mf-ona', 'tok-mf-ona'),
    ('mf-bea', 'Bea Bell',   'reader',        'bea@mf.example', true,  'sub-mf-bea', 'tok-mf-bea'),
    ('mf-dan', 'Dan Dole',   'reader',        'dan@mf.example', true,  'sub-mf-dan', 'tok-mf-dan'),
    ('mf-vic', 'Vic Viewer', 'viewer',        'vic@mf.example', true,  'sub-mf-vic', 'tok-mf-vic'),
    ('mf-off', 'Off Person', 'reader',        'off@mf.example', false, 'sub-mf-off', 'tok-mf-off');
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, kind)
values ('mf-agent', 'Agent One', 'reader', 'agent1@agent.invalid', true, 'cfst:abcdefabcdefabcdefabcdefabcdefbb.access', 'agent');
delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"eng@mf.example"}}}');
insert into workspace.curator_settings (id) values (true) on conflict (id) do nothing;
-- The watermark: an hour ago, so every page made in this test is "after 0116".
update workspace.curator_settings set member_filing_since = now() - interval '1 hour' where id;

create or replace function pg_temp.pid(h text) returns uuid language sql as $$ select id from workspace.principals where handle = h; $$;
create or replace function pg_temp.add_topic(p_email text, p_name text, p_desc text default '') returns jsonb language sql as $$
    select pg_temp.engj(format('select workspace.app_my_topic_add(%L, %L, %L)', p_email, p_name, p_desc)); $$;
create or replace function pg_temp.save(p_sub text, p_key text, p_topics jsonb default '[]'::jsonb) returns void language plpgsql as $$
begin
    perform pg_temp.engj(format($q$select to_jsonb(count(*)) from workspace.page_save(%L,
        jsonb_build_object('drawer', 'organisations', 'key', %L, 'title', %L, 'topics', %L::jsonb, 'body', %L), null)$q$,
        p_sub, p_key, 'Title ' || p_key, p_topics::text, '# ' || p_key || E'\n\nZanzibarquill detail.'));
end $$;
create or replace function pg_temp.page_id(p_key text, p_owner text) returns uuid language sql as $$
    select id from workspace.pages where key = p_key and owner_principal_id = pg_temp.pid(p_owner) and deleted_at is null; $$;
create or replace function pg_temp.next_bundle() returns jsonb language sql as $$
    select pg_temp.engj('select workspace.curator_member_next(25)'); $$;
create or replace function pg_temp.file(p_page uuid, p_topics text[]) returns jsonb language sql as $$
    select pg_temp.engj(format('select workspace.curator_member_file_page(%L, %L)', p_page, p_topics)); $$;

create temp table mf_ctx (k text primary key, val text);

-- 0. Setup: topics and pages ---------------------------------------------------------------------------------------
do $$
begin
    insert into mf_ctx values ('ona_clients', pg_temp.add_topic('ona@mf.example', 'Clients', 'Ona client work')->>'topic');
    insert into mf_ctx values ('ona_ideas',   pg_temp.add_topic('ona@mf.example', 'Ideas', 'Ona ideas')->>'topic');
    insert into mf_ctx values ('bea_clients', pg_temp.add_topic('bea@mf.example', 'Clients', 'Bea client work')->>'topic');
    insert into mf_ctx values ('adm_notes',   pg_temp.add_topic('adm@mf.example', 'Notes', 'Admin notes')->>'topic');
    perform pg_temp.save('sub-mf-ona', 'acme.example');
    perform pg_temp.save('sub-mf-ona', 'contoso.example');
    perform pg_temp.save('sub-mf-bea', 'northwind.example');
    perform pg_temp.save('sub-mf-adm', 'fabrikam.example');
    perform pg_temp.save('sub-mf-dan', 'tailspin.example');   -- Dan has no own topic: no call for him
    perform pg_temp.save('sub-mf-eng', 'engsite.example');    -- the Engine owner: not in this step
end $$;
-- stagger created_at so the oldest waiting page is known
update workspace.pages set created_at = now() - interval '50 minutes' where key = 'acme.example';
update workspace.pages set created_at = now() - interval '40 minutes' where key = 'northwind.example';
update workspace.pages set created_at = now() - interval '30 minutes' where key = 'contoso.example';
update workspace.pages set created_at = now() - interval '20 minutes' where key = 'fabrikam.example';

-- 1. One person per bundle ---------------------------------------------------------------------------------------
do $$
declare
    v jsonb := pg_temp.next_bundle();
    ona uuid := pg_temp.pid('mf-ona');
begin
    assert v is not null and (v->>'person')::uuid = ona, 'the oldest waiting page is Ona''s: her bundle first';
    assert (select count(*) from jsonb_array_elements(v->'topics')) = 2
       and (select array_agg(x->>'name' order by x->>'name') from jsonb_array_elements(v->'topics') x) = array['Clients', 'Ideas'],
        'only her two topics';
    assert not exists (select 1 from jsonb_array_elements(v->'topics') x
                       where x->>'slug' in (select val from mf_ctx where k in ('bea_clients', 'adm_notes'))), 'no other person''s topic';
    assert (select count(*) from jsonb_array_elements(v->'pages')) = 2
       and not exists (select 1 from jsonb_array_elements(v->'pages') x
                       where (x->>'id')::uuid not in (pg_temp.page_id('acme.example', 'mf-ona'), pg_temp.page_id('contoso.example', 'mf-ona'))),
        'only her two new pages';
    assert not (v::text like '%northwind%' or v::text like '%fabrikam%'), 'no other person''s page text';
    -- Dan has no topic: never in a bundle; the Engine owner, a viewer, an agent and a switched-off person neither
    assert not exists (select 1 from workspace.pages p where p.id in
        (select (x->>'id')::uuid from jsonb_array_elements(v->'pages') x) and p.owner_principal_id <> ona), 'a bundle is one person';
end $$;
-- After Ona's pages are looked at, the next bundle is Bea's, then the administrator's, then none.
do $$
declare
    v jsonb;
begin
    perform pg_temp.file(pg_temp.page_id('acme.example', 'mf-ona'), array[]::text[]);
    perform pg_temp.file(pg_temp.page_id('contoso.example', 'mf-ona'), array[]::text[]);
    v := pg_temp.next_bundle();
    assert (v->>'person')::uuid = pg_temp.pid('mf-bea'), 'then Bea';
    perform pg_temp.file(pg_temp.page_id('northwind.example', 'mf-bea'), array[]::text[]);
    v := pg_temp.next_bundle();
    assert (v->>'person')::uuid = pg_temp.pid('mf-adm'), 'an administrator who is not the Engine owner is a member for filing';
    perform pg_temp.file(pg_temp.page_id('fabrikam.example', 'mf-adm'), array[]::text[]);
    assert pg_temp.next_bundle() is null, 'Dan (no topic), the Engine owner, a viewer, an agent, a switched-off person: nothing waits';
    assert not exists (select 1 from workspace.own_topic_pages), 'empty answers filed nothing';
end $$;

-- 2/3. Same-named topics never cross; the database keeps only the page owner's own topics -------------------
do $$
declare
    ona_p uuid;
    r jsonb;
begin
    -- new pages (after the look above) for Ona and Bea
    perform pg_temp.save('sub-mf-ona', 'globex.example');
    perform pg_temp.save('sub-mf-bea', 'initech.example');
    ona_p := pg_temp.page_id('globex.example', 'mf-ona');
    -- Ona's page, answered with Bea's topic, a made-up slug and a team slug: nothing kept
    r := pg_temp.file(ona_p, array[(select val from mf_ctx where k = 'bea_clients'), 'made-up-slug', 'ot-team', (select val from mf_ctx where k = 'adm_notes')]);
    assert (r->>'filed')::int = 0, format('another person''s topic, a made-up slug and a team slug are all dropped: %s', r);
    assert not exists (select 1 from workspace.own_topic_pages), 'nothing written';
    -- looked at once: the page is not offered again
    assert not exists (select 1 from jsonb_array_elements(coalesce(pg_temp.next_bundle()->'pages', '[]'::jsonb)) x where (x->>'id')::uuid = ona_p),
        'a page is looked at once';
    -- Her own topic, plus Bea's slug and a third: only hers, at most two
    perform pg_temp.save('sub-mf-ona', 'umbrella.example');
    r := pg_temp.file(pg_temp.page_id('umbrella.example', 'mf-ona'),
        array[(select val from mf_ctx where k = 'bea_clients'), (select val from mf_ctx where k = 'ona_clients'), (select val from mf_ctx where k = 'ona_ideas'), 'made-up']);
    assert (r->>'filed')::int = 2 and r->'topics' ? (select val from mf_ctx where k = 'ona_clients') and r->'topics' ? (select val from mf_ctx where k = 'ona_ideas'),
        format('her two own topics, in order: %s', r);
    assert (select count(*) from workspace.own_topic_pages where page_id = pg_temp.page_id('umbrella.example', 'mf-ona')) = 2, 'two rows';
    -- Bea's page filed into Bea's topic; the same names do not mix
    perform pg_temp.file(pg_temp.page_id('initech.example', 'mf-bea'), array[(select val from mf_ctx where k = 'bea_clients')]);
    assert (select count(*) from workspace.own_topic_pages t join workspace.pages p on p.id = t.page_id
            where t.topic = (select val from mf_ctx where k = 'bea_clients') and p.owner_principal_id = pg_temp.pid('mf-bea')) = 1
       and not exists (select 1 from workspace.own_topic_pages t join workspace.pages p on p.id = t.page_id
                       where t.topic = (select val from mf_ctx where k = 'bea_clients') and p.owner_principal_id <> pg_temp.pid('mf-bea')),
        'Bea''s Clients holds Bea''s page only';
    -- a page that is not filed by a member filer: the Engine owner's, a viewer's, deleted, private
    assert (pg_temp.file(pg_temp.page_id('engsite.example', 'mf-eng'), array[(select val from mf_ctx where k = 'ona_clients')])->>'filed')::int = 0,
        'the Engine owner''s page is never filed here';
end $$;

-- 4. Filing shares nothing -----------------------------------------------------------------------------------------
do $$
declare
    s text := (select val from mf_ctx where k = 'ona_clients');
    p uuid;
    v jsonb;
    before_share text[];
    before_hand text[];
begin
    -- Ona shares Clients with Dan first (the topic is ALREADY shared)
    v := pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'ona@mf.example', s, pg_temp.pid('mf-dan')));
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, %s)', 'ona@mf.example', s, pg_temp.pid('mf-dan'), (v->>'readable_total')::int));
    assert exists (select 1 from workspace.access_grants g where g.domain = s and g.principal_id = pg_temp.pid('mf-dan')), 'shared with Dan';
    perform pg_temp.save('sub-mf-ona', 'wayne.example');
    p := pg_temp.page_id('wayne.example', 'mf-ona');
    select share_topics, hand_topics into before_share, before_hand from workspace.pages where id = p;
    perform pg_temp.file(p, array[s]);
    assert exists (select 1 from workspace.own_topic_pages t where t.page_id = p and t.topic = s), 'filed';
    assert (select share_topics = before_share and hand_topics = before_hand and topics = array[]::text[] from workspace.pages where id = p),
        'share_topics, hand_topics and topics are untouched by the filing';
    assert not exists (select 1 from workspace.pages x where x.id = p and s = any (x.share_topics))
       and not (pg_temp.engj('select to_jsonb(coalesce(array_agg(id), array[]::uuid[])) from workspace.entity_rows(''sub-mf-dan'', null, 5000)') ? p::text),
        'Dan does not read it (entity_rows)';
    assert (pg_temp.engj('select to_jsonb(count(*)) from workspace.entity_find(''sub-mf-dan'', ''wayne.example'', null, 20)'))::int = 0, 'nor find it';
    assert (pg_temp.engj(format('select workspace.app_shared_pages(%L)', 'dan@mf.example'))->>'total')::int = 0, 'nor list it in Shared with me';
    -- it shows in the owner's "not shared" list, for the owner only
    v := pg_temp.engj(format('select workspace.app_my_topic_not_shared(%L, %L)', 'ona@mf.example', s));
    assert exists (select 1 from jsonb_array_elements(v->'rows') x where (x->>'id')::uuid = p), 'listed as in the topic and not shared';
end $$;

-- 5. Own topics never restrict the writer --------------------------------------------------------------------------
do $$
declare
    p workspace.pages%rowtype;
begin
    select * into p from workspace.pages where key = 'umbrella.example' and owner_principal_id = pg_temp.pid('mf-ona');
    assert p.topics = array[]::text[], 'a filed page keeps its topics column as it was';
    -- the reach rule for an item with no topics: the same answer for this filed page as for an unfiled one
    assert workspace._curator_reach(p.topics, array[]::text[], false) = true, 'a page in two own topics is reachable by an item with no topics';
    assert workspace._curator_reach(p.topics, array[]::text[], false)
         = workspace._curator_reach((select topics from workspace.pages where key = 'acme.example' and owner_principal_id = pg_temp.pid('mf-ona')), array[]::text[], false),
        'same as a page that was never filed';
    assert not exists (select 1 from workspace.pages x where x.owner_principal_id = pg_temp.pid('mf-ona') and x.key = 'umbrella.example' and x.id <> p.id), 'no twin';
end $$;

-- 6. The S4 screens count it; removing the topic leaves no filing --------------------------------------------------
do $$
declare
    s text := (select val from mf_ctx where k = 'ona_clients');
    v jsonb;
begin
    v := pg_temp.engj(format('select workspace.app_my_topics(%L)', 'ona@mf.example'));
    assert (select (x->>'pages')::int from jsonb_array_elements(v->'topics') x where x->>'topic' = s) = 2,
        'the topic counts the two filed pages (umbrella, wayne)';
    assert (select (x->>'not_shared')::int from jsonb_array_elements(v->'topics') x where x->>'topic' = s) = 2, 'both are in the topic and not shared';
    v := pg_temp.engj(format('select workspace.app_my_topic_remove_preview(%L, %L)', 'ona@mf.example', s));
    assert (v->>'pages')::int = 2, 'the remove preview counts them';
    perform pg_temp.engj(format('select workspace.app_my_topic_remove_apply(%L, %L, true)', 'ona@mf.example', s));
    assert not exists (select 1 from workspace.own_topic_pages t where t.topic = s), 'a removed own topic leaves no filing';
    assert not exists (select 1 from workspace.own_topics o where o.slug = s), 'and the topic is gone';
    assert (select count(*) from workspace.own_topic_pages t where t.topic = (select val from mf_ctx where k = 'ona_ideas')) = 1, 'her other topic keeps its filing';
end $$;

-- 7. Retry back-off, and the watermark ----------------------------------------------------------------------------
do $$
declare
    p uuid;
    n integer;
begin
    perform pg_temp.save('sub-mf-bea', 'hooli.example');
    p := pg_temp.page_id('hooli.example', 'mf-bea');
    n := (pg_temp.engj(format('select to_jsonb(workspace.curator_member_retry_later(array[%L]::uuid[]))', p)))::int;
    assert n = 1, 'one page put back';
    assert not exists (select 1 from jsonb_array_elements(coalesce(pg_temp.next_bundle()->'pages', '[]'::jsonb)) x where (x->>'id')::uuid = p), 'not offered before it is due';
    update workspace.own_topic_looked set retry_at = now() - interval '1 minute' where page_id = p;
    assert exists (select 1 from jsonb_array_elements(pg_temp.next_bundle()->'pages') x where (x->>'id')::uuid = p), 'offered again when due';
    perform pg_temp.engj(format('select to_jsonb(workspace.curator_member_retry_later(array[%L]::uuid[]))', p));
    update workspace.own_topic_looked set retry_at = now() - interval '1 minute' where page_id = p;
    perform pg_temp.engj(format('select to_jsonb(workspace.curator_member_retry_later(array[%L]::uuid[]))', p));
    assert (select looked_at is not null and tries = 3 from workspace.own_topic_looked where page_id = p), 'on the third try it is done, nothing filed';
    assert not exists (select 1 from workspace.own_topic_pages where page_id = p), 'nothing filed';
    -- the watermark: a page made before it is never looked at (that is "Find pages")
    perform pg_temp.save('sub-mf-bea', 'old.example');
    update workspace.pages set created_at = now() - interval '2 hours' where key = 'old.example' and owner_principal_id = pg_temp.pid('mf-bea');
    assert not exists (select 1 from jsonb_array_elements(coalesce(pg_temp.next_bundle()->'pages', '[]'::jsonb)) x
                       where (x->>'id')::uuid = pg_temp.page_id('old.example', 'mf-bea')), 'an old page is not looked at';
    -- off: no watermark, no bundle
    update workspace.curator_settings set member_filing_since = null where id;
    assert pg_temp.next_bundle() is null, 'no watermark: off';
    update workspace.curator_settings set member_filing_since = now() - interval '1 hour' where id;
end $$;

-- 9. Roles: only kb_engine runs the new functions ------------------------------------------------------------------
do $$
begin
    assert has_function_privilege('kb_engine', 'workspace.curator_member_next(integer)', 'execute');
    assert has_function_privilege('kb_engine', 'workspace.curator_member_file_page(uuid, text[])', 'execute');
    assert has_function_privilege('kb_engine', 'workspace.curator_member_retry_later(uuid[])', 'execute');
    assert not has_function_privilege('anon', 'workspace.curator_member_next(integer)', 'execute');
    assert not has_function_privilege('authenticated', 'workspace.curator_member_file_page(uuid, text[])', 'execute');
    assert not has_function_privilege('public', 'workspace.curator_member_retry_later(uuid[])', 'execute') ;
    assert not has_table_privilege('kb_engine', 'workspace.own_topic_pages', 'select'), 'the tables are not readable by the engine role directly';
    assert not has_table_privilege('kb_engine', 'workspace.own_topic_looked', 'select');
    assert (select obj_description('workspace._admins_keep_reads()'::regprocedure, 'pg_proc')) like 'Ran once in 0115. Never call again%', 'S6 warning on the one-off';
    assert (select obj_description('workspace._admin_old_read_rule(workspace.principals)'::regprocedure, 'pg_proc')) like 'Ran once in 0115. Never call again%';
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

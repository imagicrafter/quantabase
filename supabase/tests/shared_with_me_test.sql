-- shared_with_me_test.sql -- checks for migration 0111 (Quantabase 1.1, slice S2).
--
-- "Shared with me" in the app must show a person NO MORE than the read tools
-- already return to that same person. Proven here, for six callers (a member,
-- a viewer with the same grant, an administrator, a reader with no grants, a
-- person whose grant is revoked, and the Engine owner):
--   1. the app's list is exactly what entity_rows returns for that caller that
--      is not their own page (the key test: nothing more, nothing less)
--   2. the planted pages: shared in a held topic (seen), in a topic not held,
--      private, with an untagged source, deleted, in a curator topic (the Engine
--      owner needs a real grant row), shared in two topics (once, only the held
--      topic named)
--   3. the tree counts equal the number of ids the list returns for that filter
--   4. the page view returns only the allowed columns, and null for a page the
--      caller may not read (the same answer as for one that does not exist)
--   5. the link check resolves a key only among pages the caller can read, own
--      first, and a newer unreadable page on the same key never wins or leaks
--   6. after a grant is revoked or the owner is switched off: nothing
-- Run by apply_local.sh as a superuser. One transaction, rolled back.
-- Fiction only: .example domains, invented names.

begin;

insert into workspace.domains (domain, label, sensitive) values
    ('sw-clients', 'Clients', false), ('sw-clients2', 'Clients two', false),
    ('sw-hr', 'HR', true), ('sw-cur', 'Filed by the curator', false)
on conflict (domain) do nothing;
insert into workspace.topic_catalogue (slug, name, description, created_by) values
    ('sw-clients', 'Clients', 'Client work.', 'owner'),
    ('sw-clients2', 'Clients two', 'More client work.', 'owner'),
    ('sw-hr', 'HR', 'People matters.', 'owner'),
    ('sw-cur', 'Filed by the curator', 'A curator-made topic.', 'curator')
on conflict (slug) do nothing;
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('sw-ona',  'Ona Owner',  'reader',        'ona@sw.example',  true, 'sub-sw-ona',  'tok-sw-ona'),
    ('sw-dan',  'Dan Other',  'reader',        'dan@sw.example',  true, 'sub-sw-dan',  'tok-sw-dan'),
    ('sw-eng',  'Eng Owner',  'administrator', 'eng@sw.example',  true, 'sub-sw-eng',  'tok-sw-eng'),
    ('sw-boss', 'Boss Marrow','administrator', 'boss@sw.example', true, 'sub-sw-boss', 'tok-sw-boss'),
    ('sw-bea',  'Bea Member', 'reader',        'bea@sw.example',  true, 'sub-sw-bea',  'tok-sw-bea'),
    ('sw-vic',  'Vic Viewer', 'viewer',        'vic@sw.example',  true, 'sub-sw-vic',  'tok-sw-vic'),
    ('sw-nog',  'Nog Nogrant','reader',        'nog@sw.example',  true, 'sub-sw-nog',  'tok-sw-nog'),
    ('sw-rev',  'Rev Revoked','reader',        'rev@sw.example',  true, 'sub-sw-rev',  'tok-sw-rev');
insert into workspace.access_grants (principal_id, domain)
select p.id, g.d from workspace.principals p
join (values ('sw-bea', 'sw-clients'), ('sw-vic', 'sw-clients'), ('sw-rev', 'sw-clients'),
             ('sw-ona', 'sw-clients'), ('sw-dan', 'sw-clients')) g(h, d) on g.h = p.handle;
delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"eng@sw.example"}}}');
-- 0115: administrators read by grant. The state right after the migration (the Engine owner is configured): each administrator holds a grant for every plain
-- topic they read before (the migration's own backfill, run here over the planted data).
select workspace._admins_keep_reads();

create or replace function pg_temp.who(h text) returns workspace.principals language sql as $$
    select * from workspace.principals where handle = h; $$;
create or replace function pg_temp.pid(h text) returns uuid language sql as $$
    select id from workspace.principals where handle = h; $$;
create or replace function pg_temp.addpage(p_owner text, p_key text, p_topics text[], p_share text[],
                                           p_private boolean default false, p_deleted boolean default false,
                                           p_title text default null) returns uuid language plpgsql as $$
declare v uuid;
begin
    insert into workspace.pages (owner_principal_id, drawer, key, title, description, body, topics, share_topics, private, deleted_at, fields, content_hash)
    values (pg_temp.pid(p_owner), 'organisations', p_key, coalesce(p_title, initcap(p_key)), 'About ' || p_key,
            '# ' || p_key || E'\n\nQuillbrook detail.', p_topics, p_share, p_private,
            case when p_deleted then now() end, '{"city": "Quillbrook"}'::jsonb, 'h-' || gen_random_uuid()::text)
    returning id into v;
    return v;
end $$;

-- The share list is derived from sources by a trigger (0093). This test plants it by hand,
-- so the trigger is off for this transaction only (it is rolled back).
alter table workspace.pages disable trigger pages_share_topics;

-- Ona's pages (the sharer) ----------------------------------------------------
create temp table sw_p (k text primary key, id uuid);
insert into sw_p select k, pg_temp.addpage('sw-ona', k, t, s, pr, dl) from (values
    ('sw-ok',    array['sw-clients'],               array['sw-clients'],               false, false),
    ('sw-hr',    array['sw-hr'],                    array['sw-hr'],                    false, false),
    ('sw-priv',  array['sw-clients'],               array['sw-clients'],               true,  false),
    ('sw-untag', array['sw-clients'],               array[]::text[],                   false, false),
    ('sw-del',   array['sw-clients'],               array['sw-clients'],               false, true),
    ('sw-cur',   array['sw-cur'],                   array['sw-cur'],                   false, false),
    ('sw-two',   array['sw-clients', 'sw-clients2'], array['sw-clients', 'sw-clients2'], false, false)
) v(k, t, s, pr, dl);
-- Bea's own page on the key Ona also holds, a newer unreadable page of Dan's on
-- another key, and keys held by two sharers.
insert into sw_p select 'bea-ok', pg_temp.addpage('sw-bea', 'sw-ok', array['sw-clients'], array[]::text[]);
insert into sw_p select 'dan-dup', pg_temp.addpage('sw-dan', 'sw-dup', array['sw-hr'], array['sw-hr']);
insert into sw_p select 'ona-dup', pg_temp.addpage('sw-ona', 'sw-dup', array['sw-clients'], array['sw-clients']);
insert into sw_p select 'ona-twin', pg_temp.addpage('sw-ona', 'sw-twin', array['sw-clients'], array['sw-clients']);
insert into sw_p select 'dan-twin', pg_temp.addpage('sw-dan', 'sw-twin', array['sw-clients'], array['sw-clients']);
update workspace.pages set updated_at = now() + interval '1 hour' where id in (select id from sw_p where k in ('dan-dup', 'dan-twin'));

-- The app's ids for a caller, and the read tools' ids for the same caller (other people's pages).
create or replace function pg_temp.app_ids(p_email text) returns uuid[] language sql as $$
    select coalesce(array_agg((r->>'id')::uuid order by (r->>'id')), array[]::uuid[])
    from jsonb_array_elements(workspace.app_shared_pages(p_email, null, null, null, 'updated', 0, 200)->'rows') r $$;
create or replace function pg_temp.tool_ids(p_sub text) returns uuid[] language sql as $$
    select coalesce(array_agg(r.id order by r.id), array[]::uuid[])
    from workspace.entity_rows(p_sub, null, 5000) r where not r.is_own $$;
create or replace function pg_temp.keys_of(p_ids uuid[]) returns text[] language sql as $$
    select coalesce(array_agg(p.key || ':' || o.handle order by p.key, o.handle), array[]::text[])
    from workspace.pages p join workspace.principals o on o.id = p.owner_principal_id where p.id = any (p_ids) $$;

-- 1. THE KEY TEST: the app lists exactly what the read tools return, for every caller ----------
do $$
declare
    c record;
begin
    for c in select * from (values
        ('bea@sw.example', 'sub-sw-bea'), ('vic@sw.example', 'sub-sw-vic'), ('boss@sw.example', 'sub-sw-boss'),
        ('nog@sw.example', 'sub-sw-nog'), ('eng@sw.example', 'sub-sw-eng'), ('rev@sw.example', 'sub-sw-rev'),
        ('ona@sw.example', 'sub-sw-ona'), ('dan@sw.example', 'sub-sw-dan')) v(email, sub)
    loop
        assert pg_temp.app_ids(c.email) = pg_temp.tool_ids(c.sub),
            format('%s: the app lists %s, the tools return %s', c.email,
                   pg_temp.keys_of(pg_temp.app_ids(c.email)), pg_temp.keys_of(pg_temp.tool_ids(c.sub)));
    end loop;
end $$;

-- 2. The planted pages ------------------------------------------------------------------------
do $$
declare
    v_bea text[] := pg_temp.keys_of(pg_temp.app_ids('bea@sw.example'));
begin
    assert v_bea = array['sw-dup:sw-ona', 'sw-ok:sw-ona', 'sw-twin:sw-dan', 'sw-twin:sw-ona', 'sw-two:sw-ona'],
        format('a member sees exactly the pages shared in a topic they hold: %s', v_bea);
    assert pg_temp.keys_of(pg_temp.app_ids('vic@sw.example')) = v_bea, 'a viewer with the same grant sees the same pages';
    assert pg_temp.app_ids('nog@sw.example') = array[]::uuid[], 'a reader with no grants sees nothing';
    assert pg_temp.app_ids('dan@sw.example') <> array[]::uuid[], 'a sharer sees the others (Ona) in a topic they hold';
    assert not 'sw-hr:sw-ona' = any (pg_temp.keys_of(pg_temp.app_ids('boss@sw.example'))),
        'an administrator does not see a restricted topic without a grant';
    assert 'sw-ok:sw-ona' = any (pg_temp.keys_of(pg_temp.app_ids('boss@sw.example'))),
        'an administrator reaches a plain topic through the grant the migration kept for them (0115: administrators read by grant)';
    assert not 'sw-priv:sw-ona' = any (v_bea) and not 'sw-untag:sw-ona' = any (v_bea) and not 'sw-del:sw-ona' = any (v_bea)
           and not 'sw-cur:sw-ona' = any (v_bea) and not 'sw-hr:sw-ona' = any (v_bea),
        'private, untagged, deleted, curator-topic and not-held pages are not listed';
    assert not 'bea-ok' = any (select k from sw_p where id = any (pg_temp.app_ids('bea@sw.example'))),
        'a person''s own page is not in Shared with me';
    -- A page shared in two topics shows once, and only the held topic is named.
    assert (select count(*) from jsonb_array_elements(workspace.app_shared_pages('bea@sw.example', null, null, null, 'updated', 0, 200)->'rows') r
            where r->>'id' = (select id::text from sw_p where k = 'sw-two')) = 1, 'a page shared in two held topics shows once';
    assert (select r->'topics' from jsonb_array_elements(workspace.app_shared_pages('bea@sw.example', null, null, null, 'updated', 0, 200)->'rows') r
            where r->>'id' = (select id::text from sw_p where k = 'sw-two')) = '["sw-clients"]'::jsonb,
        'only the topic the caller holds is named';
end $$;

-- 2b. The Engine owner: a curator-made topic counts only with a real grant row -----------------
do $$
begin
    assert not 'sw-cur:sw-ona' = any (pg_temp.keys_of(pg_temp.app_ids('eng@sw.example'))),
        'the Engine owner does not see a curator-topic page without a grant row';
    assert 'sw-cur:sw-ona' = any (pg_temp.keys_of(pg_temp.app_ids('boss@sw.example'))),
        'another administrator does, through the grant the migration kept for them (the clause is the Engine owner''s only)';
    insert into workspace.access_grants (principal_id, domain) values (pg_temp.pid('sw-eng'), 'sw-cur');
    assert 'sw-cur:sw-ona' = any (pg_temp.keys_of(pg_temp.app_ids('eng@sw.example'))),
        'with a real grant row the Engine owner sees it';
    assert pg_temp.app_ids('eng@sw.example') = pg_temp.tool_ids('sub-sw-eng'), 'and still exactly what the tools return';
    delete from workspace.access_grants where principal_id = pg_temp.pid('sw-eng') and domain = 'sw-cur';
end $$;

-- 3. The tree counts equal the list for the same filter ------------------------------------------
do $$
declare
    c text;
    pr jsonb;
    tp jsonb;
    n int;
begin
    foreach c in array array['bea@sw.example', 'vic@sw.example', 'boss@sw.example', 'eng@sw.example'] loop
        for pr in select * from jsonb_array_elements(workspace.app_shared_tree(c)->'people') loop
            select (workspace.app_shared_pages(c, pr->>'handle', null, null, 'updated', 0, 200)->>'total')::int into n;
            assert n = (pr->>'pages')::int, format('%s: %s pages in the tree, %s in the list', c, pr->>'pages', n);
            for tp in select * from jsonb_array_elements(pr->'topics') loop
                select (workspace.app_shared_pages(c, pr->>'handle', tp->>'topic', null, 'updated', 0, 200)->>'total')::int into n;
                assert n = (tp->>'pages')::int,
                    format('%s: %s / %s: %s in the tree, %s in the list', c, pr->>'handle', tp->>'topic', tp->>'pages', n);
            end loop;
        end loop;
        assert (select coalesce(sum((p->>'pages')::int), 0) from jsonb_array_elements(workspace.app_shared_tree(c)->'people') p)
               = cardinality(pg_temp.app_ids(c)), format('%s: the people add up to the list', c);
    end loop;
    assert workspace.app_shared_tree('nog@sw.example') = '{"people": []}'::jsonb, 'nothing shared: an empty tree';
    assert (select string_agg(p->>'handle', ',' order by p->>'handle') from jsonb_array_elements(workspace.app_shared_tree('bea@sw.example')->'people') p)
           = 'sw-dan,sw-ona', 'the people are the two sharers';
    assert (select (p->>'pages')::int from jsonb_array_elements(workspace.app_shared_tree('bea@sw.example')->'people') p where p->>'handle' = 'sw-ona') = 4,
        'Ona: four pages (a page in two topics counts once)';
    assert workspace.app_shared_tree('bea@sw.example')->'people'->0->>'handle' = 'sw-dan', 'newest person first';
end $$;

-- 4. The page view -----------------------------------------------------------------------------
do $$
declare
    v jsonb;
    c text;
begin
    v := workspace.app_shared_page_view('bea@sw.example', (select id from sw_p where k = 'sw-ok'));
    assert v is not null, 'a readable page opens';
    assert (select array_agg(k order by k) from jsonb_object_keys(v) k)
        = array['body','description','drawer','fields','id','key','owner_handle','owner_name','related','reviewed','status','template','title','topics','updated_at'],
        'exactly the allowed columns (none of sources, history, share list, private flag, pins, hash, created)';
    assert v->>'owner_name' = 'Ona Owner' and v->>'title' = 'Sw-Ok', 'the owner''s name and the title';
    foreach c in array array['sw-hr', 'sw-priv', 'sw-untag', 'sw-del', 'sw-cur'] loop
        assert workspace.app_shared_page_view('bea@sw.example', (select id from sw_p where k = c)) is null,
            format('%s: not readable, so null', c);
    end loop;
    assert workspace.app_shared_page_view('bea@sw.example', gen_random_uuid()) is null, 'a page that does not exist: the same null';
    assert workspace.app_shared_page_view('bea@sw.example', (select id from sw_p where k = 'bea-ok')) is null, 'your own page is not opened here';
    assert workspace.app_shared_page_view('nog@sw.example', (select id from sw_p where k = 'sw-ok')) is null, 'no grant: null';
    assert workspace.app_shared_page_view('vic@sw.example', (select id from sw_p where k = 'sw-ok')) is not null, 'a viewer opens it';
    assert workspace.app_shared_page_view('eng@sw.example', (select id from sw_p where k = 'sw-cur')) is null, 'the Engine owner without a grant row: null';
end $$;

-- 5. The link check ------------------------------------------------------------------------------
do $$
declare
    r jsonb;
begin
    r := workspace.app_shared_link_check('bea@sw.example', array['sw-ok', 'sw-dup', 'sw-priv', 'sw-none', 'sw-twin', 'sw-hr', 'SW-OK ']);
    assert (select count(*) from jsonb_array_elements(r)) = 3, format('three keys resolve, once each: %s', r);
    assert (select (e->>'id')::uuid from jsonb_array_elements(r) e where e->>'key' = 'sw-ok') = (select id from sw_p where k = 'bea-ok'),
        'your own page on a key comes first';
    assert (select (e->>'own')::boolean from jsonb_array_elements(r) e where e->>'key' = 'sw-ok'), 'and says it is yours';
    assert (select (e->>'id')::uuid from jsonb_array_elements(r) e where e->>'key' = 'sw-dup') = (select id from sw_p where k = 'ona-dup'),
        'a newer page the caller may not read never wins the key';
    assert (select (e->>'id')::uuid from jsonb_array_elements(r) e where e->>'key' = 'sw-twin') = (select id from sw_p where k = 'dan-twin'),
        'two readable pages on a key: the newest, one row';
    assert not exists (select 1 from jsonb_array_elements(r) e where e->>'key' in ('sw-priv', 'sw-none', 'sw-hr')),
        'unreadable and missing keys are simply absent (no hint a page exists)';
    assert workspace.app_shared_link_check('nog@sw.example', array['sw-ok', 'sw-twin']) = '[]'::jsonb, 'no grant: nothing resolves';
    assert workspace.app_shared_link_check('bea@sw.example', null) = '[]'::jsonb, 'no keys: nothing';
end $$;

-- 6. Revoked and switched off ---------------------------------------------------------------------
do $$
begin
    assert pg_temp.app_ids('rev@sw.example') <> array[]::uuid[], 'before: Rev reads Ona''s pages';
    delete from workspace.access_grants where principal_id = pg_temp.pid('sw-rev');
    assert pg_temp.app_ids('rev@sw.example') = array[]::uuid[], 'grant revoked: nothing';
    assert workspace.app_shared_tree('rev@sw.example') = '{"people": []}'::jsonb, 'grant revoked: empty tree';
    update workspace.principals set active = false where handle = 'sw-ona';
    assert not 'sw-ok:sw-ona' = any (pg_temp.keys_of(pg_temp.app_ids('bea@sw.example'))), 'owner switched off: their pages are gone';
    assert pg_temp.app_ids('bea@sw.example') = pg_temp.tool_ids('sub-sw-bea'), 'and the app still equals the tools';
    update workspace.principals set active = true where handle = 'sw-ona';
end $$;

-- 7. Search and paging -------------------------------------------------------------------------------
do $$
declare
    r jsonb;
begin
    r := workspace.app_shared_pages('bea@sw.example', null, null, 'sw-two', 'updated', 0, 50);
    assert (r->>'total')::int = 1 and r->'rows'->0->>'id' = (select id::text from sw_p where k = 'sw-two'), 'search finds the page by its key';
    r := workspace.app_shared_pages('bea@sw.example', null, null, 'Quillbrook', 'title', 0, 2);
    assert (r->>'total')::int = 5 and jsonb_array_length(r->'rows') = 2, 'search finds words in the text; paging returns a slice, total is whole';
    r := workspace.app_shared_pages('bea@sw.example', null, null, 'hr', 'updated', 0, 50);
    assert not exists (select 1 from jsonb_array_elements(r->'rows') e where e->>'id' = (select id::text from sw_p where k = 'sw-hr')),
        'search never reaches a page the caller may not read';
    assert (workspace.app_shared_pages('bea@sw.example', 'sw-nobody', null, null, 'updated', 0, 50)->>'total')::int = 0, 'unknown person: empty';
end $$;

-- 8. Plumbing ---------------------------------------------------------------------------------------------
do $$
declare
    f text;
begin
    foreach f in array array['app_shared_tree', 'app_shared_pages', 'app_shared_page_view', 'app_shared_link_check'] loop
        assert exists (select 1 from pg_proc p where p.pronamespace = 'workspace'::regnamespace and p.proname = f
                       and p.prosecdef and p.provolatile = 's' and has_function_privilege('kb_engine', p.oid, 'execute')
                       and not has_function_privilege('anon', p.oid, 'execute') and not has_function_privilege('authenticated', p.oid, 'execute')),
            format('%s: security definer, stable, kb_engine only', f);
    end loop;
    assert not exists (select 1 from pg_proc p where p.proname = '_shared_pages' and has_function_privilege('kb_engine', p.oid, 'execute')),
        'the internal helper is not granted';
end $$;

-- 9. Fixes from review: the key cap, topic names, and the view reads one page --------------------
do $$
declare
    r jsonb;
    v_keys text[];
begin
    -- 60 readable pages on 60 keys; asking for all 60 looks up at most 50 (the first 50 given).
    insert into sw_p select 'k' || lpad(i::text, 2, '0'),
           pg_temp.addpage('sw-ona', 'sw-k' || lpad(i::text, 2, '0'), array['sw-clients'], array['sw-clients'])
    from generate_series(1, 60) i;
    select array_agg('sw-k' || lpad(i::text, 2, '0') order by i) into v_keys from generate_series(1, 60) i;
    r := workspace.app_shared_link_check('bea@sw.example', v_keys);
    assert jsonb_array_length(r) = 50, format('at most 50 keys are looked up, got %s', jsonb_array_length(r));
    assert not exists (select 1 from jsonb_array_elements(r) e where e->>'key' > 'sw-k50'), 'the first 50 given, not the last';
    assert jsonb_array_length(workspace.app_shared_link_check('bea@sw.example', v_keys || v_keys)) = 50, 'duplicates do not count twice';
    assert jsonb_array_length(workspace.app_shared_link_check('bea@sw.example', array[v_keys[60], v_keys[1]])) = 2, 'a short list is fine';

    -- A topic made by an administrator lives in domains only: the label, not the slug.
    insert into workspace.domains (domain, label, sensitive) values ('sw-adm', 'Admin Made', false) on conflict (domain) do nothing;
    insert into workspace.access_grants (principal_id, domain) values (pg_temp.pid('sw-bea'), 'sw-adm');
    insert into sw_p select 'adm', pg_temp.addpage('sw-ona', 'sw-adm-page', array['sw-adm'], array['sw-adm']);
    assert exists (select 1 from jsonb_array_elements(workspace.app_shared_tree('bea@sw.example')->'people') p,
                                 jsonb_array_elements(p->'topics') t where t->>'topic' = 'sw-adm' and t->>'name' = 'Admin Made'),
        'an administrator-made topic shows its label';
    assert exists (select 1 from jsonb_array_elements(workspace.app_shared_tree('bea@sw.example')->'people') p,
                                 jsonb_array_elements(p->'topics') t where t->>'topic' = 'sw-clients' and t->>'name' = 'Clients'),
        'a catalogue topic still shows its name';
    delete from workspace.access_grants where principal_id = pg_temp.pid('sw-bea') and domain = 'sw-adm';
    assert not exists (select 1 from jsonb_array_elements(workspace.app_shared_tree('bea@sw.example')->'people') p,
                                     jsonb_array_elements(p->'topics') t where t->>'topic' = 'sw-adm'),
        'a topic the caller does not hold is not named';

    -- The list carries no text, the view does, and the helper filtered by id returns only that page.
    assert not (workspace.app_shared_pages('bea@sw.example', null, null, null, 'updated', 0, 5)->'rows'->0) ? 'body', 'the list has no text';
    assert (workspace.app_shared_page_view('bea@sw.example', (select id from sw_p where k = 'sw-ok'))->>'body') like '%Quillbrook detail.%', 'the view has the text';
    assert (select count(*) from workspace._shared_pages(pg_temp.who('sw-bea'), (select id from sw_p where k = 'sw-ok'), false, false)) = 1,
        'filtered by id: one page';
    assert (select count(*) from workspace._shared_pages(pg_temp.who('sw-bea'), (select id from sw_p where k = 'sw-hr'), true, false)) = 0,
        'filtered by id: an unreadable page is not returned';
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

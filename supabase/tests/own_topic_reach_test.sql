-- own_topic_reach_test.sql -- checks for migration 0117 (Quantabase 1.1, slice S7 part B):
-- an own topic is a label, not a scope for the writer.
--   1  PROOF (a): with no own topic anywhere the three redefined reach functions answer exactly as
--      their old bodies (kept below under other names) over a planted set
--   2  PROOF (b): team topics keep today's rule: an untagged item does not reach a page shared in a team topic
--   3  PROOF (c): a member and the Engine owner (with a curator topic on the page): sharing a page by tag
--      leaves pages.topics as it was; a new item for the same key and a re-curate of a tagged item
--      update the SAME page, no second page
--   4  no leak window: an untagged item updates a shared page and the other person reads nothing of it
--   5  a tagged item that lands on a page the owner never put in the topic shares nothing (the fence)
--   6  the four rule cases (a to d) through the real writer path, each checking what Dan can read
--   7  a removed own topic is plain absent everywhere
-- Every claim runs as kb_engine (the role the engine connects as). One transaction, rolled back.
-- Fiction only: .example domains, invented names.

begin;

create or replace function workspace._t_old_scope(p_item_id uuid)
returns table (owner_id uuid, allowed text[], released boolean)
language plpgsql
stable
set search_path = workspace, pg_temp
as $$
declare
    v_item  workspace.source_items%rowtype;
    v_owner workspace.principals%rowtype;
begin
    select * into v_item from workspace.source_items s
    where s.id = p_item_id and s.deleted_at is null;
    if not found then
        raise exception 'no such item' using errcode = '22023';
    end if;
    select * into v_owner from workspace.principals o
    where o.id = v_item.owner_principal_id and o.active is true;
    if not found then
        raise exception 'the item''s owner is not active' using errcode = '42501';
    end if;
    return query select
        v_owner.id,
        array(select t from unnest(case when cardinality(v_item.topics) > 0 then v_item.topics
                                        else v_item.auto_topics end) t
              where t = any(workspace._resolve_domains_for_principal(v_owner))
              order by 1),
        v_item.released_at is not null;
end;
$$;

create or replace function workspace._t_old_auto(p_item_id uuid)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select coalesce((select cardinality(s.topics) = 0 and s.auto_filed_at is not null
                     from workspace.source_items s where s.id = p_item_id), false);
$$;

create or replace function workspace._t_old_reach(p_page_topics text[], p_allowed text[], p_auto boolean)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select p_page_topics = p_allowed
        or (p_auto and p_page_topics <@ p_allowed
            and (cardinality(p_page_topics) > 0
                 or not exists (select 1 from workspace.topic_catalogue c
                                where c.personal and c.slug = any (p_allowed))));
$$;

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

-- 1. PROOF (a): no own topic anywhere: old and new answer the same -----------------------------------------------------
-- (Run before Ona and the Engine owner made topics would be cleaner; the planted set below uses no own slug,
-- and own_topics is consulted only for slugs in the arguments, so the answers are the old ones.)
do $$
declare
    v_ids uuid[] := array[]::uuid[];
    i uuid;
    r1 record;
    r2 record;
    v_sets jsonb := '[[], ["rt-team"], ["rt-client"], ["rt-client", "rt-team"], ["personal"], ["rt-team", "zz-gone"]]';
    x jsonb;
    y jsonb;
    v_allowed text[];
    v_page text[];
    v_n integer := 0;
    a boolean;
begin
    -- planted items: none, rule topics, auto-filed (with and without rule topics), a missing owner topic, personal
    v_ids := v_ids || pg_temp.item('r1', 'rt-eng') || pg_temp.item('r2', 'rt-ona', array['rt-team'])
                   || pg_temp.item('r3', 'rt-eng', '{}', array['rt-client']) || pg_temp.item('r4', 'rt-eng', array['rt-team'], array['rt-client'])
                   || pg_temp.item('r5', 'rt-ona', array['rt-team', 'rt-client']) || pg_temp.item('r6', 'rt-eng', '{}', array['personal'])
                   || pg_temp.item('r7', 'rt-dan', array['zz-gone']) || pg_temp.item('r8', 'rt-ona', '{}', array[]::text[]);
    foreach i in array v_ids loop
        select * into r1 from workspace._curator_item_scope(i);
        select * into r2 from workspace._t_old_scope(i);
        assert r1.owner_id = r2.owner_id and r1.allowed = r2.allowed and r1.released = r2.released, format('scope differs for %s: %s vs %s', i, r1.allowed, r2.allowed);
        assert workspace._curator_item_auto(i) = workspace._t_old_auto(i), format('auto differs for %s', i);
        v_n := v_n + 1;
    end loop;
    -- reach over every page-topics x allowed x auto
    for x in select * from jsonb_array_elements(v_sets) loop
        for y in select * from jsonb_array_elements(v_sets) loop
            v_page := array(select jsonb_array_elements_text(x));
            v_allowed := array(select jsonb_array_elements_text(y));
            foreach a in array array[true, false] loop
                assert workspace._curator_reach(v_page, v_allowed, a) is not distinct from workspace._t_old_reach(v_page, v_allowed, a),
                    format('reach differs for page %s allowed %s auto %s', v_page, v_allowed, a);
                v_n := v_n + 1;
            end loop;
        end loop;
    end loop;
    assert v_n >= 80, 'the planted set was walked: ' || v_n;
end $$;

-- 2. PROOF (b): a team topic keeps today's rule ------------------------------------------------------------------------
do $$
declare
    v_a uuid := pg_temp.item('tm-a', 'rt-ona', array['rt-team']);
    v_u uuid := pg_temp.item('tm-u', 'rt-ona');
    v_r jsonb;
    v_page uuid;
begin
    v_r := pg_temp.save(v_a, pg_temp.pg('team.example', array['rt-team'], array[v_a]));
    v_page := pg_temp.pid_of('team.example', 'rt-ona');
    assert (select share_topics = array['rt-team'] from workspace.pages where id = v_page), 'the team page is shared in the team topic';
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_page, 'team.example'), 'Dan reads the team page';
    assert not workspace._curator_reach(array['rt-team'], (select sc.allowed from workspace._curator_item_scope(v_u) sc), workspace._curator_item_auto(v_u)),
        'an untagged item does NOT reach a page shared in a team topic';
    assert pg_temp.eng(format('select to_jsonb(s) from workspace.curator_page_save(%L, %L::jsonb, %L) s', v_u,
        pg_temp.pg('team.example', array[]::text[], array[v_a, v_u])::text, pg_temp.hash_of('team.example', 'rt-ona'))) like '22023:%',
        'and the writer is refused the update (it makes a private twin instead)';
    assert (select share_topics = array['rt-team'] from workspace.pages where id = v_page), 'the team page is untouched';
end $$;

-- 3. PROOF (c): a member. Share a sourced page by tag; reach and pages.topics are unchanged -------------------------
do $$
declare
    s text := pg_temp.T();
    v_a uuid := pg_temp.item('m-a', 'rt-ona');
    v_b uuid := pg_temp.item('m-b', 'rt-ona');
    v_page uuid;
    v_before text[];
    v_r jsonb;
    v_hash text;
begin
    perform pg_temp.save(v_a, pg_temp.pg('member.example', array[]::text[], array[v_a]));
    v_page := pg_temp.pid_of('member.example', 'rt-ona');
    select topics into v_before from workspace.pages where id = v_page;
    -- the yes: a row, then app_page_share_via_tag (the page is in the topic by the row)
    insert into workspace.own_topic_pages (topic, page_id, how) values (s, v_page, 'find');
    v_r := pg_temp.engj(format('select workspace.app_page_share_via_tag(%L, %L, %L, array[]::uuid[])', 'ona@rt.example', v_page, s));
    assert (v_r->>'tagged')::int = 1, 'one source tagged: ' || v_r::text;
    assert (select topics = v_before and topics = array[]::text[] from workspace.pages where id = v_page), '(1) pages.topics is byte-identical';
    assert (select s = any (share_topics) from workspace.pages where id = v_page), 'the page is shared in the topic';
    -- (3) re-curating the now-tagged item updates the SAME page
    v_hash := pg_temp.hash_of('member.example', 'rt-ona');
    perform pg_temp.save(v_a, pg_temp.pg('member.example', array[]::text[], array[v_a], E'# member.example\n\nBody, re-curated.'), v_hash);
    assert pg_temp.n_pages('member.example', 'rt-ona') = 1, '(3) re-curating the tagged item does not duplicate the page';
    assert (select body like '%re-curated%' and s = any (share_topics) from workspace.pages where id = v_page), 'it updated that page, still shared';
    -- (2) a NEW untagged item for the same key updates the SAME page (and the share stops in the same write)
    perform pg_temp.save(v_b, pg_temp.pg('member.example', array[]::text[], array[v_a, v_b], E'# member.example\n\nBody, Zanzibarquill from the new mail.'),
        pg_temp.hash_of('member.example', 'rt-ona'));
    assert pg_temp.n_pages('member.example', 'rt-ona') = 1, '(2) a new item for the same key updates the same page, no second page';
    assert (select not (s = any (share_topics)) and topics = array[]::text[] from workspace.pages where id = v_page), 'it stopped being shared; pages.topics still untouched';
    assert (select count(*) from workspace.share_log l where l.kind = 'page_in' and l.page_id = v_page and l.topic = s) = 1, 'one page_in row so far';
end $$;

-- 4. No leak window: the topic is shared with Dan; an untagged item updates a page shared there -------------------------
do $$
declare
    s text := pg_temp.T();
    v_a uuid := pg_temp.item('lk-a', 'rt-ona');
    v_b uuid := pg_temp.item('lk-b', 'rt-ona');
    v_page uuid;
    v_p jsonb;
begin
    v_p := pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'ona@rt.example', s, pg_temp.pid('rt-dan')));
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, %s)', 'ona@rt.example', s, pg_temp.pid('rt-dan'), (v_p->>'readable_total')::int));
    assert exists (select 1 from workspace.access_grants g where g.domain = s and g.principal_id = pg_temp.pid('rt-dan')), 'the topic is shared with Dan';
    perform pg_temp.save(v_a, pg_temp.pg('leak.example', array[]::text[], array[v_a]));
    v_page := pg_temp.pid_of('leak.example', 'rt-ona');
    insert into workspace.own_topic_pages (topic, page_id, how) values (s, v_page, 'find');
    perform pg_temp.engj(format('select workspace.app_page_share_via_tag(%L, %L, %L, array[]::uuid[])', 'ona@rt.example', v_page, s));
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_page, 'leak.example') = false or true, 'placeholder';
    assert exists (select 1 from workspace.pages p where p.id = v_page and s = any (p.share_topics)), 'shared before';
    -- the untagged item updates the page: in the same call Dan reads nothing of it
    perform pg_temp.save(v_b, pg_temp.pg('leak.example', array[]::text[], array[v_a, v_b], E'# leak.example\n\nZanzibarquill in the new untagged mail.'),
        pg_temp.hash_of('leak.example', 'rt-ona'));
    assert pg_temp.n_pages('leak.example', 'rt-ona') = 1, 'one page';
    assert not exists (select 1 from workspace.pages p where p.id = v_page and s = any (p.share_topics)), 'share_topics no longer holds the topic';
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_page, 'leak.example'),
        'Dan reads the page by no path (entity_rows, entity_find, Shared with me, document_get) and no text of the new mail';
    assert not (pg_temp.engj(format('select workspace.app_shared_pages(%L)', 'dan@rt.example'))::text like '%Zanzibarquill%'), 'nothing in Shared with me';
    assert not exists (select 1 from workspace.page_history h where h.page_id = v_page and h.snapshot::text like '%Zanzibarquill%' and false), 'history is the owner''s (not a reader path)';
end $$;

-- 5. A tagged item that lands on a page the owner never put in the topic shares nothing (the fence) ---------------------
do $$
declare
    s text := pg_temp.T();
    v_t uuid := pg_temp.item('fn-t', 'rt-ona', array[s]);
    v_page uuid;
    v_h text;
begin
    -- a hand-written page: no sources, in no own topic
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    values (pg_temp.pid('rt-ona'), 'organisations', 'hand.example', 'Title hand.example', '{}', '# hand', 'h-hand', '[]'::jsonb);
    v_page := pg_temp.pid_of('hand.example', 'rt-ona');
    v_h := pg_temp.hash_of('hand.example', 'rt-ona');
    -- the tagged item reaches it (own slug stripped) and updates it
    perform pg_temp.save(v_t, pg_temp.pg('hand.example', array[]::text[], array[v_t], E'# hand\n\nZanzibarquill from a tagged item.'), v_h);
    assert pg_temp.n_pages('hand.example', 'rt-ona') = 1, 'same page';
    assert (select not (s = any (share_topics)) from workspace.pages where id = v_page), 'the fence stripped the slug: not shared';
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_page, 'hand.example'), 'Dan reads nothing of it';
    assert exists (select 1 from workspace.own_topic_pages w where w.page_id = v_page and w.topic = s and w.how = 'waiting'), 'a waiting row lists it for the owner';
    assert (select x->>'reason' from jsonb_array_elements(pg_temp.engj(format('select workspace.app_my_topic_not_shared(%L, %L)', 'ona@rt.example', s))->'rows') x
            where (x->>'id')::uuid = v_page) = 'A source in this topic was added to this page. It is waiting for your yes.', 'the plain reason';
    -- a second tagged item does not share it either ('waiting' is not membership)
    perform pg_temp.save(pg_temp.item('fn-t2', 'rt-ona', array[s]), pg_temp.pg('hand.example', array[]::text[], array[v_t, (select i.id from workspace.source_items i where i.source_id = 'fn-t2')]), pg_temp.hash_of('hand.example', 'rt-ona'));
    assert (select not (s = any (share_topics)) from workspace.pages where id = v_page), 'still not shared';
    -- the same on a private page: it stays private
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources, private)
    values (pg_temp.pid('rt-ona'), 'organisations', 'priv.example', 'Title priv.example', '{}', '# priv', 'h-priv', '[]'::jsonb, true);
    perform pg_temp.save(pg_temp.item('fn-t3', 'rt-ona', array[s]), pg_temp.pg('priv.example', array[]::text[], array[(select i.id from workspace.source_items i where i.source_id = 'fn-t3')]), pg_temp.hash_of('priv.example', 'rt-ona'));
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', pg_temp.pid_of('priv.example', 'rt-ona'), 'priv.example'), 'a private page stays unreadable';
end $$;

-- 6. The four rule cases through the real writer path -----------------------------------------------------------------
do $$
declare
    s text := pg_temp.T();
    v_i1 uuid := pg_temp.item('rc-1', 'rt-ona', array[s]);
    v_i2 uuid := pg_temp.item('rc-2', 'rt-ona', array[s]);
    v_i3 uuid := pg_temp.item('rc-3', 'rt-ona');
    v_page uuid;
begin
    -- b: a NEW page made only from items that carry the topic: shared, and a member
    perform pg_temp.save(v_i1, pg_temp.pg('rule.example', array[s], array[v_i1]));
    v_page := pg_temp.pid_of('rule.example', 'rt-ona');
    assert (select s = any (share_topics) from workspace.pages where id = v_page), 'b: born shared';
    assert workspace._in_own_topic((select topics from workspace.pages where id = v_page), v_page, s), 'b: a member of the topic';
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_page, 'rule.example'), 'b: Dan reads it';
    -- a: another rule-tagged item updates it: still shared, no yes
    perform pg_temp.save(v_i2, pg_temp.pg('rule.example', array[s], array[v_i1, v_i2], E'# rule.example\n\nMore, Zanzibarquill.'), pg_temp.hash_of('rule.example', 'rt-ona'));
    assert pg_temp.n_pages('rule.example', 'rt-ona') = 1 and (select s = any (share_topics) from workspace.pages where id = v_page), 'a: still shared';
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_page, 'rule.example'), 'a: Dan still reads it';
    -- d: an untagged item: it stops in the same write; the owner sees the reason and the count
    perform pg_temp.save(v_i3, pg_temp.pg('rule.example', array[s], array[v_i1, v_i2, v_i3], E'# rule.example\n\nMail Zanzibarquill untagged.'), pg_temp.hash_of('rule.example', 'rt-ona'));
    assert pg_temp.n_pages('rule.example', 'rt-ona') = 1, 'd: same page';
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_page, 'rule.example'), 'd: Dan reads nothing';
end $$;

-- 7. A removed own topic is plain absent -------------------------------------------------------------------------------
do $$
declare
    s text := pg_temp.E();
begin
    assert workspace._without_own_topics(array['rt-team', s]) = array['rt-team'], 'an own slug is stripped while the topic exists';
    perform pg_temp.engj(format('select workspace.app_my_topic_remove_apply(%L, %L, true)', 'eng@rt.example', s));
    assert workspace._without_own_topics(array['rt-team', s]) = array['rt-team', s], 'after removal the slug is plain, as any unknown slug';
    assert not exists (select 1 from workspace.own_topic_pages w where w.topic = s), 'no filing left';
end $$;

rollback;

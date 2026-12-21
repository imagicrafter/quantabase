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
-- HONEST SCOPE: old = new holds when NO item or page in the set carries an own-topic slug (own_topics is consulted only for
-- slugs in the arguments). With an own slug on an item the answers differ ON PURPOSE: see section 3 (stated behaviour).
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


-- Helpers for the matrix --------------------------------------------------------------------------------------------
-- The invariant: no page has an own slug in share_topics without a hand topic or a 'yes' row.
create or replace function pg_temp.invariant_ok() returns boolean language sql as $$
    select not exists (
        select 1 from workspace.pages p cross join lateral unnest(p.share_topics) t
        where exists (select 1 from workspace.own_topics o where o.slug = t)
          and not (t = any (p.hand_topics))
          and not exists (select 1 from workspace.own_topic_pages x where x.page_id = p.id and x.topic = t and x.how = 'yes'));
$$;
-- After the write that is being tested: nothing, then the summary write, an owner edit, topics_filed_at and a change to an
-- UNRELATED source item. After EACH step: what Dan reads, and the invariant.
create or replace function pg_temp.follow(p_page uuid, p_key text, p_dan boolean, p_label text) returns void language plpgsql as $$
declare
    v_un uuid := pg_temp.item('un-' || p_label || '-' || p_key, 'rt-ona');
    v_step text;
    v_q timestamptz;
begin
    foreach v_step in array array['write', 'summary', 'edit', 'filed', 'unrelated'] loop
        if v_step = 'summary' then
            select summary_queued_at into v_q from workspace.pages where id = p_page;
            perform pg_temp.engj(format('select to_jsonb(1) from (select workspace.curator_summary_write(%L, %L::timestamptz, %L, null)) x', p_page, v_q, 'A summary'));
        elsif v_step = 'edit' then
            update workspace.pages set title = title || '.' where id = p_page;
        elsif v_step = 'filed' then
            update workspace.pages set topics_filed_at = now() where id = p_page;
        elsif v_step = 'unrelated' then
            update workspace.source_items set topics = array['rt-team'] where id = v_un;
        end if;
        assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', p_page, p_key) = p_dan, format('%s, after %s: Dan reads = %s expected', p_label, v_step, p_dan);
        assert pg_temp.invariant_ok(), format('%s, after %s: the invariant broke', p_label, v_step);
    end loop;
end $$;
create or replace function pg_temp.share_with_dan(p_email text, p_slug text) returns void language plpgsql as $$
begin
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, %s)', p_email, p_slug, pg_temp.pid('rt-dan'),
        (pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', p_email, p_slug, pg_temp.pid('rt-dan')))->>'readable_total')));
end $$;
create or replace function pg_temp.say_yes(p_email text, p_slug text, p_page uuid) returns jsonb language sql as $$
    select pg_temp.engj(format('select workspace.app_my_topic_pages_apply(%L, %L, array[%L]::uuid[], null)', p_email, p_slug, p_page));
$$;

-- 3. STATED BEHAVIOUR (finding 4): an auto-filed item tagged ONLY with an own topic now reaches a team-shared page ----------
-- Before 0117 it made a twin. Now it updates the SAME page, and that page stops being shared with the team, exactly as
-- an untagged auto item already does (every source must carry the team topic).
do $$
declare
    s text := pg_temp.T();
    v_a uuid := pg_temp.item('sb-a', 'rt-ona', array['rt-team']);
    v_b uuid := pg_temp.item('sb-b', 'rt-ona', array[s], array['rt-team']);
    v_page uuid;
begin
    perform pg_temp.save(v_a, pg_temp.pg('sb.example', array['rt-team'], array[v_a]));
    v_page := pg_temp.pid_of('sb.example', 'rt-ona');
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_page, 'sb.example'), 'the team reads it first';
    perform pg_temp.save(v_b, pg_temp.pg('sb.example', array['rt-team'], array[v_a, v_b]), pg_temp.hash_of('sb.example', 'rt-ona'));
    assert pg_temp.n_pages('sb.example', 'rt-ona') = 1, 'no twin: the own-tagged auto item updated the same page';
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_page, 'sb.example'), 'and the team no longer reads it (one source is not in the team topic)';
    assert pg_temp.invariant_ok(), 'invariant';
end $$;

-- 4. T1: the cases, each followed by summary / edit / topics_filed_at / unrelated item, Dan checked after EACH --------------
do $$
declare
    s text := pg_temp.T();
    v_t uuid; v_t2 uuid; v_u uuid; v_r uuid; v_x uuid;
    v_c1 uuid; v_c2 uuid; v_c3 uuid; v_c4 uuid; v_c5 uuid; v_c6 uuid;
    v_p2 uuid;
    v jsonb;
begin
    perform pg_temp.share_with_dan('ona@rt.example', s);

    -- case 1: a tagged item lands on a page the owner never put in the topic
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    values (pg_temp.pid('rt-ona'), 'organisations', 'c1.example', 'Title c1.example', '{}', '# c1', 'h-c1', '[]'::jsonb);
    v_c1 := pg_temp.pid_of('c1.example', 'rt-ona');
    v_t := pg_temp.item('c1-t', 'rt-ona', array[s]);
    perform pg_temp.save(v_t, pg_temp.pg('c1.example', array[]::text[], array[v_t], E'# c1\n\nZanzibarquill tagged.'), pg_temp.hash_of('c1.example', 'rt-ona'));
    assert pg_temp.n_pages('c1.example', 'rt-ona') = 1, 'case 1: same page';
    perform pg_temp.follow(v_c1, 'c1.example', false, 'case1');
    assert exists (select 1 from workspace.own_topic_pages w where w.page_id = v_c1 and w.topic = s and w.how = 'waiting'), 'case 1: waiting row';

    -- case 2: a NEW page made from tagged items only
    v_t2 := pg_temp.item('c2-t', 'rt-ona', array[s]);
    perform pg_temp.save(v_t2, pg_temp.pg('c2.example', array[]::text[], array[v_t2]));
    v_c2 := pg_temp.pid_of('c2.example', 'rt-ona');
    assert (select topics = array[]::text[] from workspace.pages where id = v_c2), 'case 2: the writer wrote no own slug into pages.topics';
    perform pg_temp.follow(v_c2, 'c2.example', false, 'case2');
    assert (select x->>'reason' from jsonb_array_elements(pg_temp.engj(format('select workspace.app_my_topic_not_shared(%L, %L)', 'ona@rt.example', s))->'rows') x
            where (x->>'id')::uuid = v_c2) = 'A source in this topic was added to this page. It is waiting for your yes.', 'case 2: listed with the plain reason';

    -- case 5 (before 3 and 4): the yes on a WAITING page (all its sources already carry the topic)
    v := pg_temp.say_yes('ona@rt.example', s, v_c2);
    assert (v->>'shared')::int = 1, 'case 5: the yes worked: ' || v::text;
    assert exists (select 1 from workspace.own_topic_pages w where w.page_id = v_c2 and w.topic = s and w.how = 'yes'), 'case 5: a yes row';
    assert (select count(*) from workspace.share_log l where l.kind = 'page_in' and l.page_id = v_c2 and l.topic = s) = 1, 'case 5: one page_in row';
    perform pg_temp.follow(v_c2, 'c2.example', true, 'case5');

    -- case 4: a rule-tagged item arrives on a page that has a yes: it stays shared
    v_c4 := pg_temp.item('c4-t', 'rt-ona', array[s]);
    perform pg_temp.save(v_c4, pg_temp.pg('c2.example', array[]::text[], array[v_t2, v_c4], E'# c2\n\nZanzibarquill more.'), pg_temp.hash_of('c2.example', 'rt-ona'));
    assert pg_temp.n_pages('c2.example', 'rt-ona') = 1, 'case 4: same page';
    perform pg_temp.follow(v_c2, 'c2.example', true, 'case4');

    -- case 3: an UNTAGGED item arrives on a page that has a yes: it stops being shared at once
    v_c3 := pg_temp.item('c3-u', 'rt-ona');
    perform pg_temp.save(v_c3, pg_temp.pg('c2.example', array[]::text[], array[v_t2, v_c4, v_c3], E'# c2\n\nZanzibarquill untagged.'), pg_temp.hash_of('c2.example', 'rt-ona'));
    assert pg_temp.n_pages('c2.example', 'rt-ona') = 1, 'case 3: same page';
    perform pg_temp.follow(v_c2, 'c2.example', false, 'case3');
    assert (select x->>'reason' from jsonb_array_elements(pg_temp.engj(format('select workspace.app_my_topics(%L)', 'ona@rt.example')) -> 'topics') y,
                 jsonb_array_elements(pg_temp.engj(format('select workspace.app_my_topic_not_shared(%L, %L)', 'ona@rt.example', s))->'rows') x
            where y->>'topic' = s and (x->>'id')::uuid = v_c2) = 'It was shared before. A new source arrived that is not in this topic yet. Say yes to put it in, or add a source rule.', 'case 3: the shared-before reason';
    assert (select (y->>'stopped')::int >= 1 and (y->>'waiting')::int >= 2 from jsonb_array_elements(pg_temp.engj(format('select workspace.app_my_topics(%L)', 'ona@rt.example'))->'topics') y where y->>'topic' = s), 'case 3: the counts';
    -- the yes restores it; the log has two page_in rows
    v := pg_temp.say_yes('ona@rt.example', s, v_c2);
    assert (v->>'shared')::int = 1, 'case 3: restored';
    assert (select count(*) from workspace.share_log l where l.kind = 'page_in' and l.page_id = v_c2 and l.topic = s) = 2, 'case 3: two page_in rows';
    perform pg_temp.follow(v_c2, 'c2.example', true, 'case3b');

    -- case 6: a source tagged by a bulk yes on page X is re-curated into a NEW page Y: Y waits, X stays shared
    v_x := pg_temp.item('c6-x', 'rt-ona');
    perform pg_temp.save(v_x, pg_temp.pg('c6x.example', array[]::text[], array[v_x]));
    v_c6 := pg_temp.pid_of('c6x.example', 'rt-ona');
    v := pg_temp.say_yes('ona@rt.example', s, v_c6);
    assert (v->>'shared')::int = 1, 'case 6: X shared';
    assert (select s = any (topics) from workspace.source_items where id = v_x), 'case 6: the yes tagged the source';
    perform pg_temp.save(v_x, pg_temp.pg('c6y.example', array[]::text[], array[v_x]));
    v_p2 := pg_temp.pid_of('c6y.example', 'rt-ona');
    assert v_p2 is not null and v_p2 <> v_c6, 'case 6: a new page Y';
    perform pg_temp.follow(v_p2, 'c6y.example', false, 'case6y');
    perform pg_temp.follow(v_c6, 'c6x.example', true, 'case6x');

    -- S4's single-page share-by-tag on a WAITING page writes one page_in row and a yes row
    declare v_w uuid; v_wi2 uuid := pg_temp.item('c9-t', 'rt-ona', array[s]); v_via jsonb;
    begin
        perform pg_temp.save(v_wi2, pg_temp.pg('c9.example', array[s], array[v_wi2]));
        v_w := pg_temp.pid_of('c9.example', 'rt-ona');
        assert exists (select 1 from workspace.own_topic_pages w where w.page_id = v_w and w.how = 'waiting'), 'c9: waiting';
        update workspace.pages set topics = array[s] where id = v_w;  -- S4's "put this page in a topic" came first
        v_via := pg_temp.engj(format('select workspace.app_page_share_via_tag(%L, %L, %L, array[]::uuid[])', 'ona@rt.example', v_w, s));
        assert coalesce((v_via->>'changed')::boolean, false) = false, 'c9: went through: ' || v_via::text;
        assert (select count(*) from workspace.share_log l where l.kind = 'page_in' and l.page_id = v_w and l.topic = s) = 1, 'c9: one page_in row';
        assert exists (select 1 from workspace.own_topic_pages w where w.page_id = v_w and w.how = 'yes'), 'c9: a yes row';
        assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_w, 'c9.example'), 'c9: Dan reads it';
    end;

    -- the no-source page (a hand topic) is shared by the hand act and keeps it through every write
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    values (pg_temp.pid('rt-ona'), 'organisations', 'c7.example', 'Title c7.example', '{}', '# c7 Zanzibarquill', 'h-c7', '[]'::jsonb);
    v_r := pg_temp.pid_of('c7.example', 'rt-ona');
    v := pg_temp.say_yes('ona@rt.example', s, v_r);
    assert (v->>'shared')::int = 1, 'hand page: shared';
    assert (select s = any (hand_topics) from workspace.pages where id = v_r), 'hand page: by its hand topic';
    perform pg_temp.follow(v_r, 'c7.example', true, 'hand');
    -- BUG 1: the writer updates a page whose pages.topics carries the owner's own slug (the hand move put it there),
    -- sending the page's own current topics, with an item that carries the topic: same page, still shared.
    assert (select s = any (topics) from workspace.pages where id = v_r), 'the hand move put the slug into pages.topics';
    v_x := pg_temp.item('c7-w', 'rt-ona', array[s]);
    perform pg_temp.save(v_x, pg_temp.pg('c7.example', (select topics from workspace.pages where id = v_r), array[v_x], E'# c7\n\nZanzibarquill writer.'), pg_temp.hash_of('c7.example', 'rt-ona'));
    assert pg_temp.n_pages('c7.example', 'rt-ona') = 1, 'bug 1: the writer updated the same page';
    assert (select s = any (topics) from workspace.pages where id = v_r), 'bug 1: the page keeps the own slug it carried';
    perform pg_temp.follow(v_r, 'c7.example', true, 'hand-after-writer');
    -- the same for an UNTAGGED item from the same key: the page stops being shared (the hand topic only covers a page with no source)
    -- (not asserted here: a page with sources needs every source in the topic)

    -- PERSONAL: a page with a yes that is later filed under a Personal topic keeps no own slug in share_topics
    insert into workspace.domains (domain, label, sensitive) values ('rt-pers', 'Personal', true);
    insert into workspace.topic_catalogue (slug, name, created_by, personal) values ('rt-pers', 'Personal', 'owner', true);
    update workspace.pages set topics = topics || array['rt-pers'] where id = v_r;
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_r, 'c7.example'), 'personal: Dan reads nothing of a hand-yes page filed Personal';
    assert pg_temp.invariant_ok(), 'personal: invariant';
    update workspace.pages set topics = array_remove(topics, 'rt-pers') where id = v_r;
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_r, 'c7.example'), 'personal: and back when it is no longer Personal (the yes stands)';
    update workspace.pages set topics = topics || array['rt-pers'] where id = v_c6;
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_c6, 'c6x.example'), 'personal: the same for a sourced page with a yes';
    update workspace.pages set topics = array_remove(topics, 'rt-pers') where id = v_c6;
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_c6, 'c6x.example'), 'personal: restored for a sourced page';

    -- a no-source page already filed in the topic by something other than a hand act: the yes makes it a hand topic
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    values (pg_temp.pid('rt-ona'), 'organisations', 'c8.example', 'Title c8.example', array[s], '# c8 Zanzibarquill', 'h-c8', '[]'::jsonb);
    v_r := pg_temp.pid_of('c8.example', 'rt-ona');
    assert not (select s = any (hand_topics) from workspace.pages where id = v_r), 'c8: not a hand topic yet';
    v := pg_temp.say_yes('ona@rt.example', s, v_r);
    assert (v->>'shared')::int = 1 and (select s = any (hand_topics) from workspace.pages where id = v_r), 'c8: the yes made it a hand topic: ' || v::text;
    perform pg_temp.follow(v_r, 'c8.example', true, 'c8');
end $$;

-- 5. The Engine owner: curator topics, the same page, and the edge that used to raise -----------------------------------
do $$
declare
    e text := pg_temp.E();
    v_c uuid := pg_temp.item('e-c', 'rt-eng', '{}', array['rt-client']);
    v_d uuid := pg_temp.item('e-d', 'rt-eng', '{}', array['rt-client']);
    v_n uuid;
    q uuid;
    v_new uuid;
begin
    insert into workspace.access_grants (principal_id, domain) select p.id, 'rt-client' from workspace.principals p where p.handle = 'rt-eng' on conflict do nothing;
    perform pg_temp.save(v_c, pg_temp.pg('acme.example', array['rt-client'], array[v_c]));
    q := pg_temp.pid_of('acme.example', 'rt-eng');
    perform pg_temp.share_with_dan('eng@rt.example', e);
    -- the yes tags the (auto-filed) source; pages.topics is byte-identical
    assert (pg_temp.say_yes('eng@rt.example', e, q)->>'shared')::int = 1, 'the Engine owner may say yes';
    assert (select topics = array['rt-client'] from workspace.pages where id = q), 'pages.topics byte-identical';
    -- (1) re-curate the tagged item: same page; (2) a new auto item for the same key: same page, and the share stops
    perform pg_temp.save(v_c, pg_temp.pg('acme.example', array['rt-client'], array[v_c], E'# acme\n\nre-curated'), pg_temp.hash_of('acme.example', 'rt-eng'));
    assert pg_temp.n_pages('acme.example', 'rt-eng') = 1, 're-curating the tagged item: no second page';
    assert pg_temp.reads('sub-rt-dan', 'dan@rt.example', q, 'acme.example'), 'still shared';
    perform pg_temp.save(v_d, pg_temp.pg('acme.example', array['rt-client'], array[v_c, v_d], E'# acme\n\nnew mail'), pg_temp.hash_of('acme.example', 'rt-eng'));
    assert pg_temp.n_pages('acme.example', 'rt-eng') = 1, 'a new item for the same key: no second page';
    assert (select topics = array['rt-client'] from workspace.pages where id = q), 'still byte-identical';
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', q, 'acme.example'), 'the untagged new mail stopped the share in the same write';
    -- the edge that used to raise: an auto-filed item, then own-tagged, creating a NEW page
    v_n := pg_temp.item('e-n', 'rt-eng', array[e], array['rt-client']);
    perform pg_temp.save(v_n, pg_temp.pg('newco.example', array[e], array[v_n]));
    v_new := pg_temp.pid_of('newco.example', 'rt-eng');
    assert v_new is not null, 'the page was created (no raise)';
    assert (select topics = array['rt-client'] from workspace.pages where id = v_new), 'with its automatic topic, no own slug';
    assert not pg_temp.reads('sub-rt-dan', 'dan@rt.example', v_new, 'newco.example'), 'unshared';
    assert exists (select 1 from workspace.own_topic_pages w where w.page_id = v_new and w.topic = e and w.how = 'waiting'), 'waiting';
    assert pg_temp.invariant_ok(), 'invariant';
end $$;

-- 6. T4: removing an own topic takes everything with it ---------------------------------------------------------------------
do $$
declare
    s text := pg_temp.T();
    v_find uuid;
begin
    perform pg_temp.engj(format('select workspace.app_my_topic_find_request(%L, %L)', 'ona@rt.example', s));
    assert exists (select 1 from workspace.member_topic_finds where topic = s), 'a find exists';
    assert exists (select 1 from workspace.source_items where s = any (topics)), 'items carry the tag';
    assert exists (select 1 from workspace.own_topic_pages where topic = s), 'rows exist';
    perform pg_temp.engj(format('select workspace.app_my_topic_remove_apply(%L, %L, true)', 'ona@rt.example', s));
    assert not exists (select 1 from workspace.source_items where s = any (topics) or s = any (auto_topics)), 'item tags gone';
    assert not exists (select 1 from workspace.own_topic_pages where topic = s), 'rows gone';
    assert not exists (select 1 from workspace.member_topic_finds where topic = s), 'finds gone';
    assert not exists (select 1 from workspace.access_grants where domain = s), 'grants gone';
    assert not exists (select 1 from workspace.pages where s = any (share_topics) or s = any (hand_topics)), 'no page shares it any more';
    assert not exists (select 1 from workspace.pages p where pg_temp.reads('sub-rt-dan', 'dan@rt.example', p.id, p.key) and p.owner_principal_id = pg_temp.pid('rt-ona')
                       and p.key in ('c1.example', 'c2.example', 'c6x.example', 'c6y.example', 'c7.example')), 'Dan reads none of them';
    assert pg_temp.invariant_ok(), 'invariant';
end $$;

rollback;

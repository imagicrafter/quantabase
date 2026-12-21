-- access_audit_test.sql -- one audit: every function the engine role may call, as every kind of person.
--
-- One Engine is planted with loud, unique marker strings: Ona (a Member) has pages in every state (unshared; in her own
-- topic with a yes and shared; waiting for her yes; with a yes but a source that is not in the topic; private; Personal;
-- deleted; in a team topic that Bea holds; in one she does not; in a restricted team topic; taken out of an own topic; a
-- Personal page that was shared in a team topic before; a page in a topic nobody holds), plus a document in a team topic, plus
-- a source item, the names and ids of her two own topics, and her own name, email and handle.
--
-- Readers: Bea (Member), Vic (Viewer), an Agent (all three hold one own topic of Ona's and one team topic), Ann (an
-- administrator with no grants), the Engine owner (no grants on Ona's topics), a stranger (a Member with no grants), a
-- switched-off person who has Bea's grants, and someone nobody knows. Ona herself is the control: the walk must be able to
-- find a marker at all.
--
-- The walk: every function granted to kb_engine that takes who is asking (p_email, p_oauth_subject, p_sub, p_caller) is called
-- AS EACH READER, as the engine role, in a sub-transaction that is rolled back after each call. The arguments come from the
-- signature (the S1 walk's builder), then one argument at a time is varied over the planted ids, topics, keys and queries.
-- The whole answer AND the text of any refusal is searched for every marker. A marker may show up only where the table in
-- au_allow says so. The functions that take no person (curator_*, backup_*, engine_*, fireflies_*, ...) are the engine's own
-- and are listed with the reason; a new function that fits neither list fails here.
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
create or replace function pg_temp.pid(h text) returns uuid language sql as $$ select id from workspace.principals where handle = h; $$;

-- 1. The people ------------------------------------------------------------------------------------------------------
insert into workspace.domains (domain, label, sensitive) values
    ('au-team-a', 'Team A', false), ('au-team-b', 'Team B', false), ('au-restr', 'Restricted', true), ('au-pers', 'Personal', true);
insert into workspace.topic_catalogue (slug, name, description, created_by, personal) values
    ('au-team-a', 'Team A', 'Shared with team A.', 'owner', false), ('au-team-b', 'Team B', 'Shared with team B.', 'owner', false),
    ('au-restr', 'Restricted', 'Restricted.', 'owner', false), ('au-pers', 'Personal', 'Personal.', 'owner', true);
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('au-eng',  'Eng Owner',            'administrator', 'eng@au.example',  true,  'sub-au-eng',  'tok-au-eng'),
    ('au-ann',  'Ann Admin',            'administrator', 'ann@au.example',  true,  'sub-au-ann',  'tok-au-ann'),
    ('zqonahandle', 'Zqonaname Quillhaven', 'reader',    'zqonaemail@au.example', true, 'sub-au-ona', 'tok-au-ona'),
    ('au-bea',  'Bea Reader',           'reader',        'bea@au.example',   true,  'sub-au-bea',  'tok-au-bea'),
    ('au-vic',  'Vic Viewer',           'viewer',        'vic@au.example',   true,  'sub-au-vic',  'tok-au-vic'),
    ('au-str',  'Sam Stranger',         'reader',        'str@au.example',   true,  'sub-au-str',  'tok-au-str'),
    ('au-off',  'Olly Off',             'reader',        'off@au.example',   true,  'sub-au-off',  'tok-au-off');
delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"eng@au.example"}}}');
-- the agent, added the normal way (two steps)
do $$
declare v jsonb; c jsonb := '{"kind":"app","principal":"eng@au.example"}'::jsonb;
begin
    v := workspace.admin_agent_add_preview(c, 'auagent', 'Au agent', 'a1b2c3d4e5f60718293a4b5c6d7e8f90.access');
    perform workspace.admin_agent_add_apply(c, 'auagent', 'Au agent', 'a1b2c3d4e5f60718293a4b5c6d7e8f90.access', v->>'confirm_code');
end $$;
-- Bea, Vic, the agent and the switched-off person hold team A; Ona holds it too
insert into workspace.access_grants (principal_id, domain)
select p.id, 'au-team-a' from workspace.principals p where p.handle in ('au-bea', 'au-vic', 'auagent', 'au-off', 'zqonahandle');
insert into workspace.access_grants (principal_id, domain)
select p.id, d from workspace.principals p, unnest(array['au-team-b', 'au-restr', 'au-pers']) d where p.handle = 'zqonahandle';

create temp table au_ctx (k text primary key, val text);
create or replace function pg_temp.ctx(p_k text) returns text language sql as $$ select val from au_ctx where k = p_k; $$;

create or replace function pg_temp.say_yes(p_email text, p_slug text, p_page uuid) returns jsonb language sql as $$
    select pg_temp.engj(format('select workspace.app_my_topic_pages_apply(%L, %L, array[%L]::uuid[], null)', p_email, p_slug, p_page));
$$;
create or replace function pg_temp.item(p_id text, p_topics text[] default '{}') returns uuid language plpgsql as $$
declare v uuid;
begin
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, auto_topics, auto_filed_at, content_hash, metadata)
    values (pg_temp.pid('zqonahandle'), 'drive', p_id, 1, p_id, 'item ' || p_id, p_topics, '{}', null, 'h-' || p_id, '{}'::jsonb)
    returning id into v;
    return v;
end $$;
-- A page as the writer would make it, with a marker in its key, title and body. Every page carries the common word too.
create or replace function pg_temp.pg(p_marker text, p_items uuid[]) returns jsonb language sql as $$
    select jsonb_build_object('drawer', 'organisations', 'key', lower(p_marker) || '.example', 'title', 'ZQMCOMMON ' || p_marker,
        'topics', '[]'::jsonb, 'body', '# ' || p_marker || E'\n\nZQMCOMMON ' || p_marker || ' body.',
        'sources', coalesce((select jsonb_agg(jsonb_build_object('item', i::text)) from unnest(p_items) i), '[]'::jsonb));
$$;
create or replace function pg_temp.save(p_item uuid, p_page jsonb, p_hash text default null) returns jsonb language sql as $$
    select pg_temp.engj(format('select to_jsonb(s) from workspace.curator_page_save(%L, %L::jsonb, %L) s', p_item, p_page::text, p_hash));
$$;
create temp table au_page (marker text primary key, id uuid not null);
create or replace function pg_temp.hand(p_marker text, p_topics text[], p_private boolean default false) returns uuid language plpgsql as $$
declare v uuid;
begin
    perform set_config('kbe.hand_topics', 'on', true);
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources, private)
    values (pg_temp.pid('zqonahandle'), 'organisations', lower(p_marker) || '.example', 'ZQMCOMMON ' || p_marker, p_topics,
            '# ' || p_marker || E'\n\nZQMCOMMON ' || p_marker || ' body.', 'h-' || lower(p_marker), '[]'::jsonb, p_private)
    returning id into v;
    perform set_config('kbe.hand_topics', '', true);
    insert into au_page values (p_marker, v);
    return v;
end $$;
create or replace function pg_temp.sourced(p_marker text, p_item uuid) returns uuid language plpgsql as $$
declare v uuid;
begin
    perform pg_temp.save(p_item, pg_temp.pg(p_marker, array[p_item]));
    select id into v from workspace.pages where key = lower(p_marker) || '.example' and deleted_at is null;
    insert into au_page values (p_marker, v);
    return v;
end $$;

-- 2. Ona's two own topics, and her pages in every state --------------------------------------------------------------
do $$
declare
    s1 text; s2 text; v uuid; v_i uuid; v_u uuid;
begin
    s1 := pg_temp.engj(format('select workspace.app_my_topic_add(%L, %L, %L)', 'zqonaemail@au.example', 'ZQTOPICONE', 'Her first topic'))->>'topic';
    s2 := pg_temp.engj(format('select workspace.app_my_topic_add(%L, %L, %L)', 'zqonaemail@au.example', 'ZQTOPICTWO', 'Her second topic'))->>'topic';
    insert into au_ctx values ('s1', s1), ('s2', s2);
    -- OT1 is shared with Bea and Vic the normal way, with the agent and the switched-off person by grant
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, %s)', 'zqonaemail@au.example', s1, pg_temp.pid('au-bea'),
        (pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'zqonaemail@au.example', s1, pg_temp.pid('au-bea')))->>'readable_total')));
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, %s)', 'zqonaemail@au.example', s1, pg_temp.pid('au-vic'),
        (pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'zqonaemail@au.example', s1, pg_temp.pid('au-vic')))->>'readable_total')));
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, %s)', 'zqonaemail@au.example', s1, pg_temp.pid('auagent'),
        (pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'zqonaemail@au.example', s1, pg_temp.pid('auagent')))->>'readable_total')));
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, %s)', 'zqonaemail@au.example', s1, pg_temp.pid('au-off'),
        (pg_temp.engj(format('select workspace.app_my_topic_share_preview(%L, %L, %L)', 'zqonaemail@au.example', s1, pg_temp.pid('au-off')))->>'readable_total')));
    update workspace.principals set active = false where handle = 'au-off';

    -- unshared
    perform pg_temp.hand('ZQMUNSHARED', array[]::text[]);
    -- in OT1 with a yes (shared)
    v := pg_temp.hand('ZQMYES', array[]::text[]);
    perform pg_temp.say_yes('zqonaemail@au.example', s1, v);
    -- in OT2 with a yes; OT2 is shared with nobody
    v := pg_temp.hand('ZQMOT2YES', array[]::text[]);
    perform pg_temp.say_yes('zqonaemail@au.example', s2, v);
    -- waiting: a source that carries OT1 lands on a page that never had a yes
    v_i := pg_temp.item('au-wait', array[s1]);
    update workspace.source_items set title = 'ZQMITEM', body = 'ZQMITEM body' where id = v_i;
    perform pg_temp.sourced('ZQMWAITING', v_i);
    -- a yes, then a source that is not in the topic
    v_i := pg_temp.item('au-untag-t', array[s1]);
    v := pg_temp.sourced('ZQMUNTAGGED', v_i);
    perform pg_temp.say_yes('zqonaemail@au.example', s1, v);
    v_u := pg_temp.item('au-untag-u');
    perform pg_temp.save(v_u, pg_temp.pg('ZQMUNTAGGED', array[v_i, v_u]), (select content_hash from workspace.pages where id = v));
    -- private (a team topic on it, so a leak would show)
    perform pg_temp.hand('ZQMPRIVATE', array['au-team-a'], true);
    -- Personal
    perform pg_temp.hand('ZQMPERSONAL', array['au-pers']);
    -- deleted
    v := pg_temp.hand('ZQMDELETED', array['au-team-a']);
    update workspace.pages set deleted_at = now() where id = v;
    -- in a team topic Bea holds / does not hold / a restricted one
    perform pg_temp.hand('ZQMTEAMHELD', array['au-team-a']);
    perform pg_temp.hand('ZQMTEAMNOT', array['au-team-b']);
    perform pg_temp.hand('ZQMRESTR', array['au-restr']);
    -- taken out of an own topic (0119)
    v := pg_temp.hand('ZQMTAKENOUT', array[]::text[]);
    perform pg_temp.say_yes('zqonaemail@au.example', s1, v);
    perform pg_temp.engj(format('select workspace.app_page_topic_out(%L, %L, %L)', 'zqonaemail@au.example', v, s1));
    -- a Personal page that was shared in a team topic before (0118)
    v := pg_temp.hand('ZQMPERSWAS', array['au-team-a']);
    update workspace.pages set topics = array['au-pers', 'au-team-a'] where id = v;
    -- documents (the old table) in team A (held) and team B (not held)
    insert into workspace.documents (source, external_id, source_hash, title, body, domains) values
        ('wiki', 'au-doc-held', 'h1', 'ZQMCOMMON ZQMDOCHELD', 'ZQMCOMMON ZQMDOCHELD body', array['au-team-a']),
        ('wiki', 'au-doc-not',  'h2', 'ZQMCOMMON ZQMDOCNOT',  'ZQMCOMMON ZQMDOCNOT body',  array['au-team-b']);
end $$;

-- sanity: the planted states are what they say they are
do $$
begin
    assert (select cardinality(share_topics) = 0 from workspace.pages where key = 'zqmpersonal.example'), 'planted: Personal has an empty list';
    assert (select cardinality(share_topics) = 0 from workspace.pages where key = 'zqmperswas.example'), 'planted: the Personal page that was shared has an empty list';
    assert (select cardinality(share_topics) = 0 from workspace.pages where key = 'zqmwaiting.example'), 'planted: the waiting page is not shared';
    assert (select cardinality(share_topics) = 0 from workspace.pages where key = 'zqmuntagged.example'), 'planted: the page with an untagged source is not shared';
    assert (select cardinality(share_topics) = 0 from workspace.pages where key = 'zqmtakenout.example'), 'planted: the page taken out is not shared';
    assert (select pg_temp.ctx('s1') = any (share_topics) from workspace.pages where key = 'zqmyes.example'), 'planted: the yes page is shared';
    assert (select 'au-team-a' = any (share_topics) from workspace.pages where key = 'zqmteamheld.example'), 'planted: the team page is shared';
end $$;

-- 3. Markers, readers and what each reader may see ------------------------------------------------------------------------
create temp table au_marker (name text primary key, needle text not null);
insert into au_marker values
    ('unshared','zqmunshared'), ('yes','zqmyes'), ('ot2yes','zqmot2yes'), ('waiting','zqmwaiting'), ('untagged','zqmuntagged'),
    ('private','zqmprivate'), ('personal','zqmpersonal'), ('deleted','zqmdeleted'), ('teamheld','zqmteamheld'), ('teamnot','zqmteamnot'),
    ('restr','zqmrestr'), ('takenout','zqmtakenout'), ('perswas','zqmperswas'), ('item','zqmitem'), ('docheld','zqmdocheld'), ('docnot','zqmdocnot'),
    ('topic1','zqtopicone'), ('topic2','zqtopictwo'), ('slug1', lower(pg_temp.ctx('s1'))), ('slug2', lower(pg_temp.ctx('s2'))),
    ('ona_name','zqonaname'), ('ona_email','zqonaemail'), ('ona_handle','zqonahandle');
create temp table au_reader (label text primary key, email text not null, subject text not null, sort int);
insert into au_reader values
    ('ona',     'zqonaemail@au.example', 'sub-au-ona', 0),
    ('bea',     'bea@au.example',        'sub-au-bea', 1),
    ('vic',     'vic@au.example',        'sub-au-vic', 2),
    ('agent',   'auagent@agent.invalid', (select oauth_subject from workspace.principals where handle = 'auagent'), 3),
    ('ann',     'ann@au.example',        'sub-au-ann', 4),
    ('engine',  'eng@au.example',        'sub-au-eng', 5),
    ('stranger','str@au.example',        'sub-au-str', 6),
    ('off',     'off@au.example',        'sub-au-off', 7),
    ('unknown', 'nobody@au.example',     'sub-au-nobody', 8);
-- Who may see which marker. Bea, Vic and the agent: the page shared with them, the team page and the team document they hold,
-- the name of the topic shared with them (and its id, which their links need), and Ona's NAME (it is shown as the owner of a
-- shared page). Ona's EMAIL and handle: nobody but the administrators. Ann and the Engine owner: no page, no topic NAME; they
-- may see the two topic ids and Ona's name, email and handle, in the screens that list people and shares (the allowed fields).
-- A switched-off person, a stranger, someone nobody knows: nothing. Ona (the control) is not checked: she sees her own.
create temp table au_allow (reader text, marker text, primary key (reader, marker));
insert into au_allow select r, m from unnest(array['bea', 'vic', 'agent']) r, unnest(array['yes', 'teamheld', 'docheld', 'topic1', 'slug1', 'ona_name']) m;
insert into au_allow select r, m from unnest(array['ann', 'engine']) r, unnest(array['slug1', 'slug2', 'ona_name', 'ona_email', 'ona_handle']) m;

-- Where each person's answer may show Ona's NAME, EMAIL or HANDLE, as a function name pattern (administrator functions that
-- list people and shares).
create temp table au_hit (reader text, fn text, marker text, primary key (reader, fn, marker));
create temp table au_call (reader text, fn text, ok int default 0, answered int default 0, other int default 0, other_state text, primary key (reader, fn));

-- 4. The walk ----------------------------------------------------------------------------------------------------------------
-- The values one argument is varied over (one at a time).
create temp table au_cand (typ text, lit text, raw text[] default '{}');
do $$
begin
    insert into au_cand select 'uuid', quote_literal(id::text) || '::uuid' from au_page;
    insert into au_cand select 'uuid', quote_literal(pg_temp.pid('zqonahandle')::text) || '::uuid';
    insert into au_cand select 'uuid', quote_literal(id::text) || '::uuid' from workspace.source_items;
    insert into au_cand select 'text', quote_literal(v) || '::text', array[v] from unnest(array[pg_temp.ctx('s1'), pg_temp.ctx('s2'), 'au-team-a', 'au-team-b', 'au-restr',
        'zqonaemail@au.example', 'zqonahandle', 'zqmcommon', 'zqmyes.example', 'zqmwaiting.example', 'zqmteamheld.example', 'zqmprivate.example']) v;
    insert into au_cand select 'uuid[]', 'array[' || string_agg(quote_literal(id::text), ',') || ']::uuid[]' from au_page;
    insert into au_cand select 'text[]', 'array[' || quote_literal(pg_temp.ctx('s1')) || ',' || quote_literal(pg_temp.ctx('s2')) || ',''au-team-a'']::text[]',
        array[pg_temp.ctx('s1'), pg_temp.ctx('s2'), 'au-team-a'];
    insert into au_cand values ('boolean', 'true');
end $$;

create or replace function pg_temp.au_arg(t text, n text, p_email text, p_sub text) returns text language sql as $$
    select case
        when n = 'p_email' then quote_literal(p_email) || '::text'
        when n in ('p_oauth_subject', 'p_sub') then quote_literal(p_sub) || '::text'
        when n = 'p_caller' then quote_literal(format('{"kind":"mcp","principal":%s}', to_json(p_sub)::text)) || '::jsonb'
        when n in ('p_limit', 'p_match_count') then '100'
        when n = 'p_offset' then '0'
        when t = 'text' then quote_literal('x') || '::text'
        when t = 'uuid' then quote_literal(gen_random_uuid()::text) || '::uuid'
        when t = 'jsonb' then quote_literal('{}') || '::jsonb'
        when t = 'boolean' then 'false'
        when t in ('integer', 'bigint', 'smallint') then '1'
        when t = 'timestamp with time zone' then 'now()'
        when t = 'date' then 'current_date'
        when t = 'real' then '0.5'
        when t = 'text[]' then 'array[]::text[]'
        when t = 'uuid[]' then 'array[]::uuid[]'
        else 'null::' || t end;
$$;

-- The calls for one function and one person: the base call, the other form of p_caller, then each non-identity argument varied.
create or replace function pg_temp.au_calls(p_oid oid, p_email text, p_sub text) returns table (o_sql text, o_echo text[]) language plpgsql as $$
declare
    v_name text; v_types oid[]; v_names text[]; n int; i int; base text[]; arr text[]; t text; c record;
begin
    select p.proname, case when p.pronargs = 0 then array[]::oid[] else string_to_array(p.proargtypes::text, ' ')::oid[] end, p.proargnames
      into v_name, v_types, v_names from pg_proc p where p.oid = p_oid;
    n := coalesce(array_length(v_types, 1), 0);
    base := array[]::text[];
    for i in 1 .. n loop base := base || pg_temp.au_arg(format_type(v_types[i], null), v_names[i], p_email, p_sub); end loop;
    o_echo := array[]::text[];
    o_sql := format('select * from workspace.%I(%s)', v_name, array_to_string(base, ', '));
    return next;
    for i in 1 .. n loop
        t := format_type(v_types[i], null);
        if v_names[i] in ('p_email', 'p_oauth_subject', 'p_sub', 'p_caller') then
            if v_names[i] = 'p_caller' then
                arr := base;
                arr[i] := quote_literal(format('{"kind":"app","principal":%s}', to_json(p_email)::text)) || '::jsonb';
                o_sql := format('select * from workspace.%I(%s)', v_name, array_to_string(arr, ', '));
                return next;
            end if;
            continue;
        end if;
        for c in select lit, raw from au_cand where typ = t loop
            arr := base;
            arr[i] := c.lit;
            o_sql := format('select * from workspace.%I(%s)', v_name, array_to_string(arr, ', '));
            o_echo := c.raw;
            return next;
        end loop;
        o_echo := array[]::text[];
    end loop;
end $$;

-- One call as the engine role, rolled back afterwards: the whole answer as text, the state and the text of any refusal.
create or replace function pg_temp.au_try(p_sql text, out o_out text, out o_state text, out o_err text) language plpgsql as $$
begin
    o_out := null; o_state := 'ok'; o_err := null;
    begin
        execute 'set local role kb_engine';
        execute 'select coalesce(string_agg(to_jsonb(t)::text, E''\n''), '''') from (' || p_sql || ') t' into o_out;
        execute 'reset role';
        raise exception 'rolled back' using errcode = 'ZQ001';
    exception when others then
        if sqlstate <> 'ZQ001' then o_state := sqlstate; o_err := sqlerrm; end if;
    end;
end $$;

create temp table au_walked (n int);
create or replace function pg_temp.au_walk() returns void language plpgsql as $$
declare
    f record; r record; s record; res record; e text; v_n int := 0; v_txt text; v_ans boolean;
begin
    for f in select p.oid, p.proname from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
             where ns.nspname = 'workspace' and p.prokind = 'f' and has_function_privilege('kb_engine', p.oid, 'execute')
               and coalesce(p.proargnames, array[]::text[]) && array['p_email', 'p_oauth_subject', 'p_caller', 'p_sub']
             order by p.proname, p.oid loop
        for r in select * from au_reader order by sort loop
            insert into au_call (reader, fn) values (r.label, f.proname) on conflict do nothing;
            for s in select * from pg_temp.au_calls(f.oid, r.email, r.subject) loop
                select * into res from pg_temp.au_try(s.o_sql);
                v_n := v_n + 1;
                v_txt := lower(coalesce(res.o_out, '') || ' ' || coalesce(res.o_err, ''));
                -- a value the call itself carried in comes back as itself; that is an echo, not a leak
                foreach e in array s.o_echo loop v_txt := replace(v_txt, lower(e), ''); end loop;
                insert into au_hit select r.label, f.proname, m.name from au_marker m where position(m.needle in v_txt) > 0 on conflict do nothing;
                v_ans := res.o_state = 'ok' or res.o_state in ('42501', 'P0001', 'P0002', '28000', '22023');
                update au_call set ok = ok + (res.o_state = 'ok')::int, answered = answered + (v_ans and res.o_state <> 'ok')::int,
                       other = other + (not v_ans)::int, other_state = case when not v_ans then res.o_state else other_state end
                where reader = r.label and fn = f.proname;
            end loop;
        end loop;
    end loop;
    insert into au_walked values (v_n);
end $$;

do $$ begin perform pg_temp.au_walk(); end $$;

-- 5. Named exceptions: a marker that may show for a reader in ONE named function, with the reason. Everything else is a leak.
create temp table au_known (reader text, fn text, marker text, why text, primary key (reader, fn, marker));
insert into au_known
select r, 'app_people_for_sharing', m, 'the person picker: a Member who shares a topic picks from the people of this Engine, by name and email'
from unnest(array['bea', 'stranger']) r, unnest(array['ona_name', 'ona_email']) m;
insert into au_known
select r, f, 'ona_handle', 'a page you may read shows the short name of its owner'
from unnest(array['bea', 'vic', 'agent']) r, unnest(array['app_shared_page_view', 'app_shared_topics', 'app_shared_tree', 'document_get', 'pages_search_by_oauth_subject', 'wiki_page_get']) f;
-- NAMED EXCEPTION (reported to the maintainers): the preview of a delete, a restore or a left-out item names the page or item
-- whose id it is given, whoever owns it. The ids are random and no screen lists them for an administrator. Each line goes
-- when the preview stops naming what the administrator may not read.
insert into au_known
select r, 'admin_page_delete_preview', m, 'named exception: the delete preview names the page it is given (title, key) whoever owns it'
from unnest(array['ann', 'engine']) r, unnest(array['unshared', 'yes', 'ot2yes', 'waiting', 'untagged', 'private', 'personal', 'teamheld', 'teamnot', 'restr', 'takenout', 'perswas']) m;
insert into au_known
select r, 'admin_page_restore_preview', 'deleted', 'named exception: the restore preview names the deleted page it is given' from unnest(array['ann', 'engine']) r;
insert into au_known
select r, 'admin_item_left_out', 'item', 'named exception: the left-out preview names the source item it is given' from unnest(array['ann', 'engine']) r;

-- 6. The functions that take no person: the engine's own. Each must fit a named pattern, with the reason. They are called once
-- (as the engine role, rolled back) so a function that cannot run at all shows up; their answers are not held to the table:
-- the writer needs page text for any owner, and only the engine itself can reach them.
create temp table au_engine_only (pattern text primary key, why text not null);
insert into au_engine_only values
    ('^curator_',   'the writer (curator) works on any owner''s pages and source items; it takes no person'),
    ('^backup_',    'the nightly backup reads every page for the owner''s private repository; it takes no person'),
    ('^engine_',    'engine settings, layout, migrations, setup: no person is asked'),
    ('^fireflies_', 'the Fireflies webhook, called by the engine with a signed hook id'),
    ('^agent_for_client_id$', 'maps a Cloudflare service-token client id to an agent login; called by the engine before any person is known'),
    ('^page_history_prune$',  'housekeeping on the timer; takes a clock, no person');
create temp table au_engine_hit (fn text primary key, markers text);
do $$
declare f record; res record; s text;
begin
    for f in select p.oid, p.proname from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
             where ns.nspname = 'workspace' and p.prokind = 'f' and has_function_privilege('kb_engine', p.oid, 'execute')
               and not coalesce(p.proargnames, array[]::text[]) && array['p_email', 'p_oauth_subject', 'p_caller', 'p_sub'] loop
        assert exists (select 1 from au_engine_only e where f.proname ~ e.pattern),
            'a function that takes no person is not on the engine-only list (add it with a reason, or give it a person): ' || f.proname;
        select * into res from pg_temp.au_try((select o_sql from pg_temp.au_calls(f.oid, 'x', 'x') limit 1));
        insert into au_engine_hit select f.proname, string_agg(m.name, ' ' order by m.name)
          from au_marker m where position(m.needle in lower(coalesce(res.o_out, '') || coalesce(res.o_err, ''))) > 0
        having count(*) > 0;
    end loop;
end $$;
-- also: any function that takes a person must have been answered at least once by someone
do $$
declare v text;
begin
    select string_agg(fn, ', ' order by fn) into v from (select fn from au_call group by fn having sum(ok + answered) = 0) x;
    assert v is null, 'the walk could not call (every call failed on its arguments): ' || coalesce(v, '');
end $$;

-- 7. The verdict -------------------------------------------------------------------------------------------------------------
do $$
declare v text; rd record; line text; m record;
begin
    select string_agg(format('%s sees %s in %s', h.reader, h.marker, h.fn), E'\n  ' order by h.reader, h.marker, h.fn) into v
    from au_hit h where h.reader <> 'ona'
      and not exists (select 1 from au_allow a where a.reader = h.reader and a.marker = h.marker)
      and not exists (select 1 from au_known k where k.reader = h.reader and k.fn = h.fn and k.marker = h.marker);
    assert v is null, E'LEAKS (a marker showed up where the table says it may not):\n  ' || coalesce(v, '');

    select string_agg(format('%s / %s / %s', k.reader, k.fn, k.marker), '; ') into v from au_known k
    where not exists (select 1 from au_hit h where h.reader = k.reader and h.fn = k.fn and h.marker = k.marker);
    assert v is null, 'a named exception no longer happens: take it off the list: ' || coalesce(v, '');

    -- the walk can see: what a person may read is found, or the table above proves nothing
    select string_agg(format('%s never saw %s', x.who, x.mk), '; ') into v
    from (select w as who, k as mk from unnest(array['bea', 'vic', 'agent']) w, unnest(array['yes', 'teamheld', 'docheld', 'topic1']) k
          union all select w, k from unnest(array['ann', 'engine']) w, unnest(array['ona_name', 'ona_email']) k
          union all select 'ona', k from unnest(array['unshared', 'yes', 'ot2yes', 'waiting', 'untagged', 'private', 'personal', 'takenout', 'perswas', 'teamheld', 'item', 'topic1', 'topic2']) k) x
    where not exists (select 1 from au_hit h where h.reader = x.who and h.marker = x.mk);
    assert v is null, 'the walk is blind: ' || coalesce(v, '');

    -- the table of reader x marker: the number of functions that showed it ('.' none)
    line := rpad('', 10);
    for m in select name from au_marker order by name loop line := line || lpad(left(m.name, 7), 8); end loop;
    raise notice '%', line;
    for rd in select * from au_reader order by sort loop
        line := rpad(rd.label, 10);
        for m in select name from au_marker order by name loop
            line := line || lpad(coalesce((select count(*)::text from au_hit h where h.reader = rd.label and h.marker = m.name), '.'), 8);
        end loop;
        raise notice '%', line;
    end loop;
    raise notice 'engine-only functions whose answers held a marker (expected: the writer needs page text): %',
        (select coalesce(string_agg(fn || '[' || markers || ']', '; '), 'none') from au_engine_hit);
end $$;

-- 8. A count is a marker too: for the three functions that count Ona's own topics, a person who may not read them gets the
-- same answer before and after Ona adds pages to her topic. (Ann and the Engine owner see that the topic exists and whose it
-- is; they get no number that moves.)
do $$
declare
    f record; r record; v_sql text; v_before text; v_after text; v_names text[] := array['app_my_topics', 'app_topic_names', 'app_sharing_matrix'];
    s2 text := pg_temp.ctx('s2'); v uuid; i int; v_checked int := 0;
begin
    for f in select p.oid, p.proname from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
             where ns.nspname = 'workspace' and p.proname = any (v_names) loop
        for r in select * from au_reader where label in ('ann', 'engine', 'stranger', 'off', 'unknown') loop
            v_sql := (select o_sql from pg_temp.au_calls(f.oid, r.email, r.subject) limit 1);
            v_before := (pg_temp.au_try(v_sql)).o_out;
            begin
                for i in 1 .. 4 loop
                    v := pg_temp.hand('ZQMCOUNT' || i, array[]::text[]);
                    perform pg_temp.say_yes('zqonaemail@au.example', s2, v);
                end loop;
                v_after := (pg_temp.au_try(v_sql)).o_out;
                raise exception 'rolled back' using errcode = 'ZQ002';
            exception when sqlstate 'ZQ002' then null;
            end;
            assert v_before is not distinct from v_after,
                format('%s: %s gets a different answer when Ona''s topic holds 4 more pages (a count leaks):%s  before: %s%s  after: %s', f.proname, r.label, E'\n', left(v_before, 400), E'\n', left(v_after, 400));
            v_checked := v_checked + 1;
        end loop;
    end loop;
    assert v_checked = 15, 'the count check ran for 3 functions x 5 people: ' || v_checked;
end $$;

rollback;

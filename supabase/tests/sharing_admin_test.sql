-- sharing_admin_test.sql -- checks for migration 0114 (Quantabase 1.1, slice S5):
-- the administrator's "Who sees what" views and the People overview. Read functions only.
--   1  the matrix equals the read rule (_resolve_domains_for_principal) per person: grant rows,
--      plus today's administrator rule, plus the Engine owner's implicit topics; "via" says which
--   2  a member's own topic shows only its owner and holders: the JSON keys are fixed and its
--      name, description and page count are nowhere in any answer
--   3  by person equals the read rule for that person
--   4  see as = the intersection of what the administrator and the person can read (ids equal to the
--      intersection of entity_rows), never a page the administrator cannot read, never a member's own topic
--   5  a member, a viewer, an agent and a stranger are refused every function
--   6  the changes in display form: no own-topic slug or name, backfilled rows say so
--   7  the people overview: people only, counts equal the rule, capped at 50, connected = login claimed
--   8  the matrix asks the read rule once per person (one pass)
-- Every claim about what the app can do runs as kb_engine. One transaction, rolled back.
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

insert into workspace.domains (domain, label, sensitive) values
    ('sa-team', 'Team', false), ('sa-vault', 'Vault', true), ('sa-other', 'Other', false)
on conflict (domain) do nothing;
insert into workspace.topic_catalogue (slug, name, description, created_by) values
    ('sa-team', 'Team', 'Shared with the team.', 'owner'), ('sa-vault', 'Vault', 'Sensitive.', 'owner'),
    ('sa-other', 'Other', 'Nobody holds it.', 'owner')
on conflict (slug) do nothing;
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('sa-eng', 'Eng Owner',  'administrator', 'eng@sa.example', true, 'sub-sa-eng', 'tok-sa-eng'),
    ('sa-ann', 'Ann Admin',  'administrator', 'ann@sa.example', true, 'sub-sa-ann', 'tok-sa-ann'),
    ('sa-ona', 'Ona Owner',  'reader',        'ona@sa.example', true, 'sub-sa-ona', 'tok-sa-ona'),
    ('sa-bea', 'Bea Bell',   'reader',        'bea@sa.example', true, 'sub-sa-bea', 'tok-sa-bea'),
    ('sa-dan', 'Dan Dole',   'reader',        'dan@sa.example', true, 'sub-sa-dan', 'tok-sa-dan'),
    ('sa-vic', 'Vic Viewer', 'viewer',        'vic@sa.example', true, 'sub-sa-vic', 'tok-sa-vic');
-- A person who has not connected Claude yet (no login claimed), and one who is switched off.
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('sa-new', 'New Person', 'reader', 'new@sa.example', true, null, 'tok-sa-new'),
    ('sa-off', 'Off Person', 'reader', 'off@sa.example', false, 'sub-sa-off', 'tok-sa-off');
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, kind)
values ('sa-agent', 'Agent One', 'reader', 'agent1@agent.invalid', true, 'cfst:abcdefabcdefabcdefabcdefabcdefaa.access', 'agent');
delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"eng@sa.example"}}}');
insert into workspace.access_grants (principal_id, domain)
select p.id, g.d from (values ('sa-bea', 'sa-team'), ('sa-dan', 'sa-vault'), ('sa-dan', 'sa-team'), ('sa-ona', 'sa-team'), ('sa-ona', 'sa-vault')) g(h, d)
join workspace.principals p on p.handle = g.h;
-- 0115: administrators read by grant. The state right after the migration (its own backfill, run over the planted data).
select workspace._admins_keep_reads();

create or replace function pg_temp.pid(h text) returns uuid language sql as $$ select id from workspace.principals where handle = h; $$;
create or replace function pg_temp.who(h text) returns workspace.principals language sql as $$ select * from workspace.principals where handle = h; $$;
create or replace function pg_temp.rows_of(p_sub text) returns uuid[] language plpgsql as $$
declare r jsonb;
begin
    r := pg_temp.engj(format('select to_jsonb(coalesce(array_agg(id order by id), array[]::uuid[])) from workspace.entity_rows(%L, null, 5000)', p_sub));
    return array(select (x)::uuid from jsonb_array_elements_text(r) x order by 1);
end $$;
create or replace function pg_temp.save(p_sub text, p_key text, p_topics jsonb, p_body text) returns void language plpgsql as $$
begin
    perform pg_temp.engj(format($q$select to_jsonb(count(*)) from workspace.page_save(%L,
        jsonb_build_object('drawer', 'organisations', 'key', %L, 'title', %L, 'topics', %L::jsonb, 'body', %L), null)$q$,
        p_sub, p_key, 'Title ' || p_key, p_topics::text, p_body));
end $$;
create or replace function pg_temp.page_id(p_key text) returns uuid language sql as $$ select id from workspace.pages where key = p_key and deleted_at is null; $$;

-- Pages: a team page (Ann reads it as an administrator, Bea by grant), a sensitive page (Dan reads it, Ann does not).
do $$
begin
    perform pg_temp.save('sub-sa-ona', 'sa-team-page.example', '["sa-team"]'::jsonb, '# t' || E'\n\nquasarword team');
    perform pg_temp.save('sub-sa-ona', 'sa-vault-page.example', '["sa-vault"]'::jsonb, '# v' || E'\n\nquasarword vault');
    perform pg_temp.save('sub-sa-ona', 'sa-private-page.example', '[]'::jsonb, '# p' || E'\n\nquasarword private');
end $$;
-- Ona makes a topic of her own with a recognisable name and shares it with Bea; a page in it.
create temp table sa_ctx (k text primary key, v text);
do $$
declare
    r jsonb;
    s text;
begin
    r := pg_temp.engj($q$select workspace.app_my_topic_add('ona@sa.example', 'Zebra Clients', 'secretdescription')$q$);
    s := r->>'topic';
    insert into sa_ctx values ('own', s);
    perform pg_temp.save('sub-sa-ona', 'sa-own-page.example', jsonb_build_array(s), '# o' || E'\n\nquasarword own');
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, 1)', 'ona@sa.example', s, pg_temp.pid('sa-bea')));
    -- A second own topic, shared and then removed (its log rows stay).
    r := pg_temp.engj($q$select workspace.app_my_topic_add('ona@sa.example', 'Gone Topic', '')$q$);
    insert into sa_ctx values ('gone', r->>'topic');
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, 0)', 'ona@sa.example', r->>'topic', pg_temp.pid('sa-dan')));
    perform pg_temp.engj(format('select workspace.app_my_topic_remove_apply(%L, %L, true)', 'ona@sa.example', r->>'topic'));
end $$;

-- 1. The matrix equals the read rule ---------------------------------------------------------------------------------
do $$
declare
    m jsonb := pg_temp.engj($q$select workspace.app_sharing_matrix('ann@sa.example', 'team', null, 100, 0)$q$);
    t jsonb;
    h jsonb;
    p workspace.principals;
    n_cells int := 0;
begin
    assert (m->>'total')::int >= 3, 'the team topics are listed';
    -- every holder in the matrix holds it by the rule, and every holder by the rule is in the matrix
    for t in select x from jsonb_array_elements(m->'topics') x loop
        for p in select * from workspace.principals loop
            if (t->>'slug') = any (workspace._resolve_domains_for_principal(p)) then
                assert exists (select 1 from jsonb_array_elements(t->'holders') x where (x->>'id')::uuid = p.id),
                    format('%s should be listed as reading %s', p.handle, t->>'slug');
                n_cells := n_cells + 1;
            else
                assert not exists (select 1 from jsonb_array_elements(t->'holders') x where (x->>'id')::uuid = p.id),
                    format('%s must not be listed as reading %s', p.handle, t->>'slug');
            end if;
        end loop;
    end loop;
    assert n_cells > 5, 'there were cells to compare';
    -- via
    assert (select x->>'via' from jsonb_array_elements((select y->'holders' from jsonb_array_elements(m->'topics') y where y->>'slug' = 'sa-team')) x
            where (x->>'id')::uuid = pg_temp.pid('sa-bea')) = 'grant', 'Bea reads sa-team by a grant row';
    assert (select x->>'via' from jsonb_array_elements((select y->'holders' from jsonb_array_elements(m->'topics') y where y->>'slug' = 'sa-team')) x
            where (x->>'id')::uuid = pg_temp.pid('sa-ann')) = 'grant', 'Ann reads sa-team by a grant row (kept for her by the migration)';
    assert not exists (select 1 from jsonb_array_elements((select y->'holders' from jsonb_array_elements(m->'topics') y where y->>'slug' = 'sa-vault')) x
                       where (x->>'id')::uuid = pg_temp.pid('sa-ann')), 'Ann does not read the sensitive sa-vault without a grant';
    -- paging
    m := pg_temp.engj($q$select workspace.app_sharing_matrix('ann@sa.example', 'team', null, 1, 1)$q$);
    assert jsonb_array_length(m->'topics') = 1 and (m->>'total')::int >= 3, 'paging gives one topic and the total';
    m := pg_temp.engj($q$select workspace.app_sharing_matrix('ann@sa.example', 'team', 'sa-vault', 25, 0)$q$);
    assert jsonb_array_length(m->'topics') = 1 and m->'topics'->0->>'slug' = 'sa-vault', 'one topic by name';
    assert (m->'topics'->0->>'holders_total')::int = 2, 'its holder count (Dan and Ona)';
    -- one topic: its holders are paged
    m := pg_temp.engj($q$select workspace.app_sharing_matrix('ann@sa.example', 'team', 'sa-team', 2, 1)$q$);
    assert jsonb_array_length(m->'topics'->0->'holders') = 2 and (m->'topics'->0->>'holders_total')::int > 3, 'holders are paged on a one-topic page';
    -- a small team gets the columns; the switched-off person is in the holders only if they hold something
    -- 0121: columns are people only (agents are not columns), and only up to 6 people
    assert jsonb_array_length(m->'people') = (select case when count(*) <= 6 then count(*) else 0 end
                                              from workspace.principals where active and kind <> 'agent')::int,
        'a small team: every active person is a column, agents are not';
end $$;

-- 2. A member's own topic: owner and holders only ----------------------------------------------------------------------
do $$
declare
    own text := (select v from sa_ctx where k = 'own');
    m jsonb := pg_temp.engj($q$select workspace.app_sharing_matrix('ann@sa.example', 'person', null, 100, 0)$q$);
    t jsonb := (select x from jsonb_array_elements(m->'topics') x where x->>'slug' = own);
    keys text[];
begin
    assert t is not null, 'the topic is listed';
    keys := array(select k from jsonb_object_keys(t) k order by 1);
    assert keys = array['holders', 'holders_total', 'label', 'owner_id', 'owner_name', 'personal', 'sensitive', 'slug']::text[], 'fixed keys: ' || array_to_string(keys, ',');
    assert t->>'owner_name' = 'Ona Owner' and t->'label' = 'null'::jsonb and t->'sensitive' = 'null'::jsonb, 'owner named; no label or flag';
    assert (t->>'holders_total')::int = 2, 'Ona and Bea hold it';
    assert (select bool_and(coalesce((x->>'owner')::boolean, false)) from jsonb_array_elements(t->'holders') x where x->>'name' = 'Ona Owner'), 'Ona is marked as the owner';
    assert (select x->>'via' from jsonb_array_elements(t->'holders') x where x->>'name' = 'Bea Bell') = 'grant', 'Bea by a grant row';
    assert (select x->>'since' from jsonb_array_elements(t->'holders') x where x->>'name' = 'Bea Bell') is not null, 'since: the log knows when';
    -- the team list does not hold it; and its name and description are in no answer an administrator gets
    assert not exists (select 1 from jsonb_array_elements(pg_temp.engj($q$select workspace.app_sharing_matrix('ann@sa.example', 'team', null, 100, 0)$q$)->'topics') x where x->>'slug' = own),
        'not in the team list';
    assert m::text !~* 'zebra|secretdescription', 'no name or description in the matrix';
    assert pg_temp.engj($q$select workspace.app_sharing_person('ann@sa.example', $q$ || quote_literal(pg_temp.pid('sa-bea')) || $q$)$q$)::text !~* 'zebra|secretdescription', 'nor by person';
    assert pg_temp.engj($q$select workspace.app_sharing_changes('ann@sa.example', 200, 0)$q$)::text !~* 'zebra|secretdescription|gone topic', 'nor in the changes';
    assert pg_temp.engj($q$select workspace.app_people_overview('ann@sa.example')$q$)::text !~* 'zebra|secretdescription', 'nor in the people list';
    assert pg_temp.engj(format('select workspace.app_sharing_see_as(%L, %L, %L)', 'ann@sa.example', pg_temp.pid('sa-bea'), 'quasarword'))::text !~* 'zebra|secretdescription', 'nor in see as';
end $$;

-- 3. By person equals the read rule ------------------------------------------------------------------------------------------
do $$
declare
    h text;
    v jsonb;
begin
    foreach h in array array['sa-ann', 'sa-bea', 'sa-dan', 'sa-eng', 'sa-ona', 'sa-off'] loop
        v := pg_temp.engj(format('select workspace.app_sharing_person(%L, %L)', 'ann@sa.example', pg_temp.pid(h)));
        assert array(select x->>'slug' from jsonb_array_elements(v->'topics') x order by 1)
             = array(select t from unnest(workspace._resolve_domains_for_principal(pg_temp.who(h))) t where t <> 'unclassified' order by 1),
            format('by person equals the read rule for %s', h);
    end loop;
    v := pg_temp.engj(format('select workspace.app_sharing_person(%L, %L)', 'ann@sa.example', pg_temp.pid('sa-bea')));
    assert (select count(*) from jsonb_array_elements(v->'topics') x where x->>'kind' = 'person') = 1, 'Bea reads one topic of a person';
    assert (select x->>'owner_name' from jsonb_array_elements(v->'topics') x where x->>'kind' = 'person') = 'Ona Owner', 'with the owner named';
    assert pg_temp.eng(format('select workspace.app_sharing_person(%L, %L)', 'ann@sa.example', gen_random_uuid())) = '22023:no such person', 'unknown person';
end $$;

-- 4. See as: the intersection ---------------------------------------------------------------------------------------------------
do $$
declare
    v jsonb;
    ids uuid[];
    expect uuid[];
    ann_rows uuid[] := pg_temp.rows_of('sub-sa-ann');
    bea_rows uuid[] := pg_temp.rows_of('sub-sa-bea');
    dan_rows uuid[] := pg_temp.rows_of('sub-sa-dan');
begin
    -- Bea: she reads the team page and (through her own-topic share) Ona's own-topic page. Ann reads the team page only.
    v := pg_temp.engj(format('select workspace.app_sharing_see_as(%L, %L, %L)', 'ann@sa.example', pg_temp.pid('sa-bea'), 'quasarword'));
    ids := array(select (x->>'id')::uuid from jsonb_array_elements(v->'rows') x order by 1);
    expect := array(select id from unnest(ann_rows) id where id = any (bea_rows)
                    and id in (select p.id from workspace.pages p where p.body like '%quasarword%' and p.share_topics && array['sa-team', 'sa-vault', 'sa-other']) order by 1);
    assert ids = expect and cardinality(ids) = 1 and ids[1] = pg_temp.page_id('sa-team-page.example'),
        format('as Bea: exactly the team page both can read: %s vs %s', ids, expect);
    assert (v->>'total')::int = 1, 'the total counts only what the administrator can also read';
    -- Dan reads the sensitive page; Ann does not: it must not appear, and must not be counted.
    assert pg_temp.page_id('sa-vault-page.example') = any (dan_rows) and not (pg_temp.page_id('sa-vault-page.example') = any (ann_rows)),
        'planted: Dan reads the sensitive page, Ann does not';
    v := pg_temp.engj(format('select workspace.app_sharing_see_as(%L, %L, %L)', 'ann@sa.example', pg_temp.pid('sa-dan'), 'quasarword'));
    ids := array(select (x->>'id')::uuid from jsonb_array_elements(v->'rows') x order by 1);
    assert ids = array[pg_temp.page_id('sa-team-page.example')] and (v->>'total')::int = 1, format('as Dan: the sensitive page is not shown or counted: %s', v);
    assert not (v::text like '%sa-vault-page%') and not (v::text like '%Title sa-vault%'), 'no title of a page the administrator cannot read';
    -- the member's own-topic page (Bea reads it) is never in see as, and Ona's private page is nobody's
    assert not (pg_temp.page_id('sa-own-page.example') = any (ids)) and not (pg_temp.page_id('sa-private-page.example') = any (ids)), 'own topic and private pages never';
    assert (pg_temp.engj(format('select workspace.app_sharing_see_as(%L, %L, %L)', 'ann@sa.example', pg_temp.pid('sa-bea'), 'nothingmatchesthis'))->>'total') = '0', 'no match';
    assert (pg_temp.engj(format('select workspace.app_sharing_see_as(%L, %L, %L)', 'ann@sa.example', pg_temp.pid('sa-bea'), ''))->>'total') = '0', 'an empty search finds nothing';
    assert pg_temp.eng(format('select workspace.app_sharing_see_as(%L, %L, %L)', 'ann@sa.example', pg_temp.pid('sa-off'), 'x')) = '22023:no such person', 'a switched-off person';
    -- Eng owner as the administrator: same rule, own intersection
    v := pg_temp.engj(format('select workspace.app_sharing_see_as(%L, %L, %L)', 'eng@sa.example', pg_temp.pid('sa-dan'), 'quasarword'));
    assert (v->>'total')::int = 1, 'the answer follows the asking administrator, not a fixed list';
end $$;

-- 5. Everyone else is refused ---------------------------------------------------------------------------------------------------
do $$
declare
    who text;
    sql text;
begin
    foreach who in array array['ona@sa.example', 'vic@sa.example', 'agent1@agent.invalid', 'nobody@sa.example'] loop
        foreach sql in array array[
            'select workspace.app_sharing_matrix(%L)',
            format('select workspace.app_sharing_person(%%L, %L)', pg_temp.pid('sa-bea')),
            format('select workspace.app_sharing_see_as(%%L, %L, %L)', pg_temp.pid('sa-bea'), 'x'),
            'select workspace.app_sharing_changes(%L)',
            'select workspace.app_people_overview(%L)'] loop
            assert left(pg_temp.eng(format(sql, who)), 5) = '42501', format('%s is refused: %s', who, sql);
        end loop;
    end loop;
end $$;

-- 6. The changes, in display form ---------------------------------------------------------------------------------------------------
do $$
declare
    own text := (select v from sa_ctx where k = 'own');
    gone text := (select v from sa_ctx where k = 'gone');
    c jsonb;
begin
    insert into workspace.share_log (kind, topic, person_id, person_name, reason, backfilled)
    values ('share', 'sa-team', pg_temp.pid('sa-off'), 'Off Person', 'before the log began', true);
    c := pg_temp.engj($q$select workspace.app_sharing_changes('ann@sa.example', 200, 0)$q$);
    assert c::text not like '%' || own || '%' and c::text not like '%' || gone || '%', 'no own-topic slug in any row';
    assert exists (select 1 from jsonb_array_elements(c->'rows') x where x->>'topic_kind' = 'person' and x->>'topic_owner' = 'Ona Owner' and x->'topic' = 'null'::jsonb),
        'a live own topic: "a topic of Ona Owner", no slug';
    assert exists (select 1 from jsonb_array_elements(c->'rows') x where x->>'topic_kind' = 'person' and x->'topic_owner' = 'null'::jsonb and x->'topic' = 'null'::jsonb),
        'a removed own topic: still no slug, owner unknown';
    assert exists (select 1 from jsonb_array_elements(c->'rows') x where x->>'topic' = 'sa-team' and (x->>'backfilled')::boolean and x->>'reason' = 'before the log began'),
        'a row from before the log began says so';
    assert (c->>'total')::int = (select count(*) from workspace.share_log), 'total';
    assert jsonb_array_length(pg_temp.engj($q$select workspace.app_sharing_changes('ann@sa.example', 2, 1)$q$)->'rows') = 2, 'paging';
    -- the rows are newest first
    assert (select bool_and((x->>'id')::bigint > coalesce(lead_id, 0)) from (select x, lead((x->>'id')::bigint) over (order by ord) as lead_id
            from jsonb_array_elements(c->'rows') with ordinality as t(x, ord)) q), 'newest first';
end $$;

-- 7. The people overview ---------------------------------------------------------------------------------------------------------------
do $$
declare
    o jsonb := pg_temp.engj($q$select workspace.app_people_overview('ann@sa.example')$q$);
    r jsonb;
    i int;
begin
    assert (o->>'agents')::int = 1 and not exists (select 1 from jsonb_array_elements(o->'rows') x where x->>'name' = 'Agent One'), 'agents are not listed; they are counted';
    assert (o->>'total')::int = (select count(*) from workspace.principals where coalesce(kind, 'person') <> 'agent'), 'total people';
    for r in select x from jsonb_array_elements(o->'rows') x loop
        assert (r->>'topics_read')::int = cardinality(array(select t from unnest(workspace._resolve_domains_for_principal(pg_temp.who((select handle from workspace.principals where id = (r->>'id')::uuid)))) t where t <> 'unclassified')),
            format('topics_read equals the rule for %s', r->>'name');
    end loop;
    assert (select (x->>'connected')::boolean from jsonb_array_elements(o->'rows') x where x->>'name' = 'New Person') = false, 'no login claimed: not connected';
    assert (select (x->>'connected')::boolean from jsonb_array_elements(o->'rows') x where x->>'name' = 'Bea Bell') = true, 'login claimed: connected';
    assert (select (x->>'active')::boolean from jsonb_array_elements(o->'rows') x where x->>'name' = 'Off Person') = false, 'switched off';
    assert (select x->>'name' from jsonb_array_elements(o->'rows') x limit 1) <> 'Off Person', 'active people first';
    -- capped at 50 a page
    for i in 1 .. 60 loop
        insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash)
        values ('sa-bulk' || i, 'Bulk ' || lpad(i::text, 2, '0'), 'reader', 'bulk' || i || '@sa.example', true, 'sub-sa-bulk' || i, 'tok-sa-bulk' || i);
    end loop;
    o := pg_temp.engj($q$select workspace.app_people_overview('ann@sa.example', 500, 0)$q$);
    assert jsonb_array_length(o->'rows') = 50, 'a page is at most 50 people';
    assert jsonb_array_length(pg_temp.engj($q$select workspace.app_people_overview('ann@sa.example', 50, 50)$q$)->'rows') >= 10, 'the next page';
    -- more than 12 people: the matrix gives no columns (the screen draws one line per topic)
    assert jsonb_array_length(pg_temp.engj($q$select workspace.app_sharing_matrix('ann@sa.example')$q$)->'people') = 0, 'many people: no columns';
    assert (pg_temp.engj($q$select workspace.app_sharing_matrix('ann@sa.example')$q$)->>'people_total')::int > 12, 'and the count says why';
end $$;

-- 8. One pass: the matrix and the overview ask the read rule once per person -------------------------------------------------------------------
do $$
begin
    assert (select (length(p.prosrc) - length(replace(p.prosrc, '_resolve_domains_for_principal(', ''))) / length('_resolve_domains_for_principal(')
            from pg_proc p where p.proname = 'app_sharing_matrix') = 1, 'the matrix names the rule exactly once, inside one materialized pass';
    assert (select position('materialized' in p.prosrc) > 0 from pg_proc p where p.proname = 'app_sharing_matrix'), 'and the pass is materialized';
end $$;

-- 9. Stop works for a switched-off person: the share must not come back when they are switched on ---------------------------
do $$
declare
    own text := (select v from sa_ctx where k = 'own');
    pv jsonb;
    held text[];
begin
    insert into workspace.access_grants (principal_id, domain) values (pg_temp.pid('sa-off'), 'sa-team') on conflict do nothing;
    perform set_config('kbe.own_topic_grant', own, true);
    insert into workspace.access_grants (principal_id, domain) values (pg_temp.pid('sa-off'), own);
    perform set_config('kbe.own_topic_grant', '', true);
    assert not (select active from workspace.principals where handle = 'sa-off'), 'the person is switched off';
    -- the administrator takes a team topic away from them
    pv := pg_temp.engj($q$select workspace.admin_revoke_preview('ann@sa.example', 'off@sa.example', 'sa-team')$q$);
    perform pg_temp.engj(format('select workspace.admin_revoke_apply(%L, %L, %L, %L)', 'ann@sa.example', 'off@sa.example', 'sa-team', pv->>'confirm_code'));
    assert not exists (select 1 from workspace.access_grants where principal_id = pg_temp.pid('sa-off') and domain = 'sa-team'),
        'the administrator stopped a switched-off holder';
    -- the owner takes her own topic away from them
    perform pg_temp.engj(format('select workspace.app_my_topic_stop(%L, %L, %L)', 'ona@sa.example', own, pg_temp.pid('sa-off')));
    assert not exists (select 1 from workspace.access_grants where principal_id = pg_temp.pid('sa-off') and domain = own),
        'the owner stopped a switched-off holder';
    -- switched on again, they read neither
    update workspace.principals set active = true where handle = 'sa-off';
    held := workspace._resolve_domains_for_principal(pg_temp.who('sa-off'));
    assert not ('sa-team' = any (held)) and not (own = any (held)), 'switched on again: they read neither topic';
end $$;

rollback;

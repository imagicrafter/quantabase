-- admins_read_by_grant_test.sql -- checks for migration 0115 (Quantabase 1.1, slice S6):
-- administrators read only what is shared with them.
--   1  before = after: the OLD rule kept here under another name (pg_temp._old_resolve), the real read paths run once with the
--      old rule in place and once with the new rule after the backfill, for EVERY principal (two administrators, one switched
--      off; the Engine owner; members; a viewer with grants; an agent with grants; a stranger): resolved sets, entity_rows,
--      app_shared_pages, documents (document_get, documents_search_by_oauth_subject) are identical. Then the switched-off
--      administrator is switched on and the same holds.
--   2  never more: with the new rule and NO backfill, nobody reads more than before, and the administrators read less.
--   3  the backfill: exactly "old rule minus grant rows minus the Engine owner's own clauses"; idempotent; one share_log row per
--      grant with the new reason and no actor; never a member's own topic or a restricted topic.
--   4  after: Stop on an administrator's grant really stops their reading (pages, search, documents); a new administrator reads
--      nothing; Member to Administrator gains nothing; Administrator to Member loses nothing.
--   5  a team topic is never born unreadable: the maker of a topic holds it (others do not); a topic from config goes to the
--      Engine owner; a curator-made topic is read by the Engine owner already; a restricted topic from config stays unread.
-- Every claim about what the app reads runs as kb_engine. One transaction, rolled back. Fiction only: .example domains.
-- The migration's own _admin_old_read_rule (used only by its backfill) is checked equal to the copy here.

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

-- Like engj, but a refusal (a switched-off person is refused by the app) is recorded as the text "refused".
create or replace function pg_temp.engs(p_sql text, p_default jsonb) returns jsonb language plpgsql as $$
begin
    return pg_temp.engj(p_sql);
exception when others then
    return p_default;
end $$;

-- The OLD rule, as 0089 had it (the rule 0115 replaces). Kept here only to compare.
create or replace function pg_temp._old_resolve(p workspace.principals) returns text[] language plpgsql stable as $$
declare
    v_domains text[];
begin
    if p.role = 'administrator' then
        select coalesce(array_agg(distinct d.domain), array[]::text[])
        into v_domains
        from workspace.domains d
        where d.sensitive is false
           or exists (select 1 from workspace.access_grants g where g.principal_id = p.id and g.domain = d.domain);
    else
        select coalesce(array_agg(distinct g.domain), array[]::text[])
        into v_domains
        from workspace.access_grants g
        where g.principal_id = p.id;
    end if;
    v_domains := array(select distinct x from unnest(v_domains || workspace._topic_implicit(p)) x order by 1);
    return v_domains;
end $$;

-- ── The Engine, as it was the moment BEFORE the migration: administrators hold no grant row for plain topics. ──────────────
insert into workspace.domains (domain, label, sensitive) values
    ('ag-team', 'Team', false), ('ag-team2', 'Team two', false), ('ag-vault', 'Vault', true), ('ag-cur', 'Curator made', false)
on conflict (domain) do nothing;
insert into workspace.topic_catalogue (slug, name, description, created_by) values
    ('ag-team', 'Team', 'Shared.', 'owner'), ('ag-team2', 'Team two', 'Nobody asked.', 'owner'),
    ('ag-vault', 'Vault', 'Restricted.', 'owner'), ('ag-cur', 'Curator made', 'Made by the curator.', 'curator')
on conflict (slug) do nothing;
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('ag-eng',  'Eng Owner',  'administrator', 'eng@ag.example',  true,  'sub-ag-eng',  'tok-ag-eng'),
    ('ag-ann',  'Ann Admin',  'administrator', 'ann@ag.example',  true,  'sub-ag-ann',  'tok-ag-ann'),
    ('ag-off',  'Off Admin',  'administrator', 'off@ag.example',  false, 'sub-ag-off',  'tok-ag-off'),
    ('ag-mia',  'Mia Member', 'reader',        'mia@ag.example',  true,  'sub-ag-mia',  'tok-ag-mia'),
    ('ag-non',  'Non Member', 'reader',        'non@ag.example',  true,  'sub-ag-non',  'tok-ag-non'),
    ('ag-vic',  'Vic Viewer', 'viewer',        'vic@ag.example',  true,  'sub-ag-vic',  'tok-ag-vic');
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, kind)
values ('ag-agt', 'Agent One', 'reader', 'agt@agent.invalid', true, 'cfst:abcdefabcdefabcdefabcdefabcdefbb.access', 'agent');
delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"eng@ag.example"}}}');
-- Ordinary grants that already exist: members, the viewer, the agent, and Ann holds the restricted topic by a real grant.
insert into workspace.access_grants (principal_id, domain)
select p.id, g.d from (values ('ag-mia', 'ag-team'), ('ag-mia', 'ag-vault'), ('ag-vic', 'ag-team'), ('ag-agt', 'ag-team'),
                              ('ag-ann', 'ag-vault')) g(h, d)
join workspace.principals p on p.handle = g.h;

create or replace function pg_temp.pid(h text) returns uuid language sql as $$ select id from workspace.principals where handle = h; $$;
create or replace function pg_temp.who(h text) returns workspace.principals language sql as $$ select * from workspace.principals where handle = h; $$;
create or replace function pg_temp.save(p_sub text, p_key text, p_topics jsonb, p_body text) returns void language plpgsql as $$
begin
    perform pg_temp.engj(format($q$select to_jsonb(count(*)) from workspace.page_save(%L,
        jsonb_build_object('drawer', 'organisations', 'key', %L, 'title', %L, 'topics', %L::jsonb, 'body', %L), null)$q$,
        p_sub, p_key, 'Title ' || p_key, p_topics::text, p_body));
end $$;

create temp table ag_ctx (k text primary key, v text);
do $$
declare
    r jsonb;
    s text;
begin
    perform pg_temp.save('sub-ag-mia', 'ag-team-page.example', '["ag-team"]'::jsonb, '# t' || E'\n\nzebraword team');
    perform pg_temp.save('sub-ag-mia', 'ag-vault-page.example', '["ag-vault"]'::jsonb, '# v' || E'\n\nzebraword vault');
    perform pg_temp.save('sub-ag-mia', 'ag-private-page.example', '[]'::jsonb, '# p' || E'\n\nzebraword private');
    -- The Engine owner holds the curator topic through its own clause, and files a page in it.
    perform pg_temp.save('sub-ag-eng', 'ag-cur-page.example', '["ag-cur"]'::jsonb, '# c' || E'\n\nzebraword curator');
    -- A member's own topic, shared with the viewer.
    r := pg_temp.engj($q$select workspace.app_my_topic_add('mia@ag.example', 'Zebra Clients', 'secretdescription')$q$);
    s := r->>'topic';
    insert into ag_ctx values ('own', s);
    perform pg_temp.save('sub-ag-mia', 'ag-own-page.example', jsonb_build_array(s), '# o' || E'\n\nzebraword own');
    perform pg_temp.engj(format('select workspace.app_my_topic_share_apply(%L, %L, %L, 1)', 'mia@ag.example', s, pg_temp.pid('ag-vic')));
end $$;
-- One document in a plain team topic, one in the restricted topic (owned by Mia).
do $$
declare
    v_mia uuid := pg_temp.pid('ag-mia');
    v_vec vector(384) := array_fill(0.1::real, array[384])::vector;
begin
    insert into workspace.documents (source, external_id, source_hash, title, body, distillation, domains, review_status,
                                     owner_principal_id, embedding, deleted_at)
    values ('drive', 'ag-doc-team', 'h', 'zebra budget team', 'zebra budget words', 'zebra budget', '{ag-team}', 'unreviewed', v_mia, v_vec, null),
           ('drive', 'ag-doc-vault', 'h', 'zebra budget vault', 'zebra budget words', 'zebra budget', '{ag-vault}', 'unreviewed', v_mia, v_vec, null);
    perform workspace.refresh_documents_term_stats();
end $$;
create temp table ag_docs as select d.id, d.external_id from workspace.documents d where d.source_hash = 'h' and d.external_id like 'ag-doc-%';
grant select on ag_docs to kb_engine;

-- ── What a principal reads, through the real paths, as kb_engine ───────────────────────────────────────────────────────────
create temp table ag_snap (round text, handle text, what text, val text, primary key (round, handle, what));
grant all on ag_snap to kb_engine;

create or replace function pg_temp.snap(p_round text) returns void language plpgsql as $$
declare
    p workspace.principals;
begin
    for p in select * from workspace.principals where handle like 'ag-%' order by handle loop
        insert into ag_snap values (p_round, p.handle, 'resolved',
            array_to_string(array(select x from unnest(workspace._resolve_domains_for_principal(p)) x order by 1), ','));
        insert into ag_snap values (p_round, p.handle, 'entity_rows', coalesce(array_to_string(array(
            select (x)::text from jsonb_array_elements_text(pg_temp.engs(format(
                'select to_jsonb(coalesce(array_agg(id order by id), array[]::uuid[])) from workspace.entity_rows(%L, null, 5000)', p.oauth_subject), '["refused"]'::jsonb)) x order by 1), ','), ''));
        insert into ag_snap values (p_round, p.handle, 'shared_pages', coalesce(array_to_string(array(
            select r->>'id' from jsonb_array_elements(pg_temp.engs(format(
                'select workspace.app_shared_pages(%L, null, null, null, ''updated'', 0, 200)', p.email), '{"rows":[{"id":"refused"}]}'::jsonb)->'rows') r order by 1), ','), ''));
        insert into ag_snap values (p_round, p.handle, 'doc_get', coalesce(array_to_string(array(
            select (x)::text from jsonb_array_elements_text(pg_temp.engs(format(
                $q$select to_jsonb(coalesce(array_agg(g.external_id order by g.external_id), array[]::text[]))
                   from ag_docs d cross join lateral workspace.document_get(%L, d.id) g$q$, p.oauth_subject), '["refused"]'::jsonb)) x order by 1), ','), ''));
        insert into ag_snap values (p_round, p.handle, 'doc_search', coalesce(array_to_string(array(
            select (x)::text from jsonb_array_elements_text(pg_temp.engs(format(
                $q$select to_jsonb(coalesce(array_agg(s.external_id order by s.external_id), array[]::text[]))
                   from workspace.documents_search_by_oauth_subject(%L, 'budget', array_fill(0.1::real, array[384])::vector,
                        100, 200, 60, 365, array[1.30, 1.15, 1.00, 0.85], 1.25, false) s$q$, p.oauth_subject), '["refused"]'::jsonb)) x order by 1), ','), ''));
    end loop;
end $$;

-- The new rule's definition, taken from the database as it is NOW (so it can be put back after the old rule is swapped in).
create temp table ag_def as select pg_get_functiondef('workspace._resolve_domains_for_principal(workspace.principals)'::regprocedure) as def;
-- The old rule as the real function (the one the read paths call), for the "before" rounds only.
create or replace function pg_temp.old_rule_def() returns text language sql as $$
select $f$
create or replace function workspace._resolve_domains_for_principal(p workspace.principals)
returns text[] language plpgsql stable security definer set search_path = workspace, pg_temp as $b$
declare v_domains text[];
begin
    if p.role = 'administrator' then
        select coalesce(array_agg(distinct d.domain), array[]::text[]) into v_domains from workspace.domains d
        where d.sensitive is false or exists (select 1 from workspace.access_grants g where g.principal_id = p.id and g.domain = d.domain);
    else
        select coalesce(array_agg(distinct g.domain), array[]::text[]) into v_domains from workspace.access_grants g where g.principal_id = p.id;
    end if;
    v_domains := array(select distinct x from unnest(v_domains || workspace._topic_implicit(p)) x order by 1);
    return v_domains;
end $b$ $f$ $$;
create or replace function pg_temp.use_old() returns void language plpgsql as $$ begin execute pg_temp.old_rule_def(); end $$;
create or replace function pg_temp.use_new() returns void language plpgsql as $$ begin execute (select def from ag_def); end $$;

-- ── 1. Before = after ─────────────────────────────────────────────────────────────────────────────────────────────────
do $$
declare
    n int;
begin
    -- the copy in the test and the migration's own copy agree for everyone
    assert not exists (select 1 from workspace.principals p where p.handle like 'ag-%'
                       and pg_temp._old_resolve(p) is distinct from workspace._admin_old_read_rule(p)),
        'the migration''s old-rule copy equals the old rule';
    perform pg_temp.use_old();
    perform pg_temp.snap('before');                       -- every path, with the OLD rule in place, off administrator switched off
    perform pg_temp.use_new();
    -- 2. never more: new rule WITHOUT the backfill
    perform pg_temp.snap('nobackfill');
    assert not exists (select 1 from ag_snap a join ag_snap b on a.handle = b.handle and a.what = b.what
                       where a.round = 'before' and b.round = 'nobackfill' and a.what = 'resolved'
                         and exists (select 1 from unnest(string_to_array(b.val, ',')) x where x <> '' and not x = any (string_to_array(a.val, ',')))),
        'with no backfill nobody resolves to more than before';
    assert not exists (select 1 from ag_snap a join ag_snap b on a.handle = b.handle and a.what = b.what
                       where a.round = 'before' and b.round = 'nobackfill' and a.what in ('entity_rows', 'shared_pages', 'doc_get', 'doc_search')
                         and exists (select 1 from unnest(string_to_array(b.val, ',')) x where x <> '' and not x = any (string_to_array(a.val, ',')))),
        'with no backfill nobody reads more through any path';
    assert exists (select 1 from ag_snap a join ag_snap b on a.handle = b.handle and a.what = b.what
                   where a.round = 'before' and b.round = 'nobackfill' and a.handle = 'ag-ann' and a.what = 'resolved' and a.val <> b.val),
        'the new rule alone narrows an administrator (so the equality below is the backfill''s doing)';
    -- the backfill
    n := workspace._admins_keep_reads();
    assert n > 0, 'the backfill added grants';
    perform pg_temp.snap('after');
    assert not exists (select 1 from ag_snap a full join ag_snap b on a.handle = b.handle and a.what = b.what
                       where a.round = 'before' and b.round = 'after' and a.val is distinct from b.val),
        'everyone reads exactly what they read before, through every path';
    assert (select count(*) from ag_snap where round = 'after') = (select count(*) from ag_snap where round = 'before'), 'same cells';
    assert (select count(*) from ag_snap where round = 'before' and handle = 'ag-ann' and what = 'resolved' and val like '%ag-team%') = 1,
        'a plain topic is in Ann''s set (now by her grant row)';
    assert (select val from ag_snap where round = 'after' and handle = 'ag-ann' and what = 'doc_get') like '%ag-doc-team%',
        'Ann opens the planted team document, before and after';
    assert (select val from ag_snap where round = 'after' and handle = 'ag-ann' and what = 'doc_search') like '%ag-doc-team%',
        'and finds it by search';
    assert (select val from ag_snap where round = 'after' and handle = 'ag-ann' and what = 'doc_get') like '%ag-doc-vault%',
        'Ann holds the restricted topic by a real grant: she opens that document too (unchanged)';
    assert (select val from ag_snap where round = 'after' and handle = 'ag-eng' and what = 'doc_get') not like '%ag-doc-vault%',
        'the Engine owner does not read a restricted topic (unchanged)';
    assert (select val from ag_snap where round = 'after' and handle = 'ag-vic' and what = 'resolved') = 'ag-team,' || (select v from ag_ctx where k = 'own'),
        'the viewer with grants reads what was shared with them, no more';
    assert (select val from ag_snap where round = 'after' and handle = 'ag-agt' and what = 'resolved') = 'ag-team', 'the agent with a grant';
    assert (select val from ag_snap where round = 'after' and handle = 'ag-non' and what = 'resolved') = '', 'a stranger reads nothing';
    -- The switched-off administrator, switched on: still equal
    update workspace.principals set active = true where handle = 'ag-off';
    perform pg_temp.use_old();
    perform pg_temp.snap('before-on');
    perform pg_temp.use_new();
    perform pg_temp.snap('after-on');
    assert not exists (select 1 from ag_snap a full join ag_snap b on a.handle = b.handle and a.what = b.what
                       where a.round = 'before-on' and b.round = 'after-on' and a.val is distinct from b.val),
        'switched on again, every person still reads exactly what they read under the old rule';
    assert (select val from ag_snap where round = 'after-on' and handle = 'ag-off' and what = 'resolved') like '%ag-team%',
        'the administrator who was switched off kept their reach (a grant row), switched on they read it';
    update workspace.principals set active = false where handle = 'ag-off';
end $$;

-- ── 3. The backfill ─────────────────────────────────────────────────────────────────────────────────────────────────
do $$
declare
    own text := (select v from ag_ctx where k = 'own');
begin
    -- exactly: the old rule, minus grant rows (the existing vault grant is not repeated), minus the Engine owner's own clauses
    assert (select array_agg(g.domain order by g.domain) from workspace.access_grants g where g.principal_id = pg_temp.pid('ag-ann') and g.granted_by = 'engine_migration')
         = array['ag-cur', 'ag-team', 'ag-team2'], 'Ann got the plain topics she read (including the curator-made one): not the restricted one she holds already';
    assert (select array_agg(g.domain order by g.domain) from workspace.access_grants g where g.principal_id = pg_temp.pid('ag-eng') and g.granted_by = 'engine_migration')
         = array['ag-team', 'ag-team2'], 'the Engine owner got the plain team topics but not ag-cur (their own clause gives it)';
    assert (select count(*) from workspace.access_grants g where g.principal_id = pg_temp.pid('ag-off') and g.granted_by = 'engine_migration') = 3,
        'a switched-off administrator is kept too';
    assert not exists (select 1 from workspace.access_grants g where g.granted_by = 'engine_migration' and g.domain = own), 'never a member''s own topic';
    assert not exists (select 1 from workspace.access_grants g where g.granted_by = 'engine_migration' and g.domain = 'ag-vault'), 'never a restricted topic';
    assert not exists (select 1 from workspace.access_grants g join workspace.principals p on p.id = g.principal_id
                       where g.granted_by = 'engine_migration' and p.role <> 'administrator'), 'only administrators';
    -- logged: one row per grant, new reason, no actor
    assert (select count(*) from workspace.share_log l where l.reason = 'kept when administrators began to read by grant' and l.kind = 'share')
         = (select count(*) from workspace.access_grants g where g.granted_by = 'engine_migration'), 'one log row per grant';
    assert not exists (select 1 from workspace.share_log l where l.reason = 'kept when administrators began to read by grant' and (l.actor_id is not null or l.backfilled)),
        'logged with no actor';
    -- idempotent
    assert workspace._admins_keep_reads() = 0, 'a second run adds nothing';
    assert (select count(*) from workspace.share_log l where l.reason = 'kept when administrators began to read by grant')
         = (select count(*) from workspace.access_grants g where g.granted_by = 'engine_migration'), 'and logs nothing more';
    -- the internal helpers are granted to nobody
    assert not has_function_privilege('kb_engine', 'workspace._admin_old_read_rule(workspace.principals)', 'execute');
    assert not has_function_privilege('kb_engine', 'workspace._admins_keep_reads()', 'execute');
    assert not has_function_privilege('kb_engine', 'workspace._topic_born_readable(text, uuid)', 'execute');
    assert has_function_privilege('kb_engine', 'workspace.engine_admins_read_by_grant()', 'execute');
    assert pg_temp.engj('select to_jsonb(workspace.engine_admins_read_by_grant())') = 'true'::jsonb;
end $$;

-- ── 4. After: Stop, a new administrator, role changes ───────────────────────────────────────────────────────────────
do $$
declare
    v jsonb;
    before_ann text[];
    after_ann text[];
begin
    -- Stop on an administrator's plain topic stops the reading, through the app's own two-step, by the Engine owner
    v := pg_temp.engj($q$select workspace.admin_revoke_preview('eng@ag.example', 'ann@ag.example', 'ag-team')$q$);
    perform pg_temp.engj(format('select workspace.admin_revoke_apply(%L, %L, %L, %L)', 'eng@ag.example', 'ann@ag.example', 'ag-team', v->>'confirm_code'));
    assert not 'ag-team' = any (workspace._resolve_domains_for_principal(pg_temp.who('ag-ann'))), 'Stop took the topic out of Ann''s set';
    assert not exists (select 1 from workspace.entity_rows('sub-ag-ann', null, 5000) r join workspace.pages pg on pg.id = r.id where pg.key = 'ag-team-page.example'),
        'Ann no longer reads the page';
    assert pg_temp.engj($q$select to_jsonb(coalesce(array_agg(g.external_id), array[]::text[]))
        from ag_docs d cross join lateral workspace.document_get('sub-ag-ann', d.id) g$q$) = '["ag-doc-vault"]'::jsonb, 'nor the document (the restricted one she holds is still hers)';
    assert pg_temp.engj($q$select to_jsonb(coalesce(array_agg(s.external_id), array[]::text[]))
        from workspace.documents_search_by_oauth_subject('sub-ag-ann', 'budget', array_fill(0.1::real, array[384])::vector,
             100, 200, 60, 365, array[1.30, 1.15, 1.00, 0.85], 1.25, false) s$q$) = '["ag-doc-vault"]'::jsonb, 'nor does search find it';
    -- the engine owner stops reading a plain topic the same way
    -- A new administrator reads nothing (added by the Engine owner, two steps)
    v := pg_temp.engj($q$select workspace.admin_person_add_preview('eng@ag.example', 'newadm@ag.example', 'New Admin', 'administrator', true)$q$);
    perform pg_temp.engj(format($q$select workspace.admin_person_add_apply(%L, %L, %L, %L, true, %L)$q$, 'eng@ag.example', 'newadm@ag.example', 'New Admin', 'administrator', v->>'confirm_code'));
    assert workspace._resolve_domains_for_principal(pg_temp.who('newadm')) = array[]::text[], 'a new administrator reads nothing';
    -- Member to Administrator gains nothing
    before_ann := workspace._resolve_domains_for_principal(pg_temp.who('ag-non'));
    v := pg_temp.engj($q$select workspace.admin_role_change_preview('eng@ag.example', 'non@ag.example', 'administrator', true)$q$);
    perform pg_temp.engj(format($q$select workspace.admin_role_change_apply(%L, %L, %L, true, %L)$q$, 'eng@ag.example', 'non@ag.example', 'administrator', v->>'confirm_code'));
    assert (select role from workspace.principals where handle = 'ag-non') = 'administrator';
    assert workspace._resolve_domains_for_principal(pg_temp.who('ag-non')) = before_ann, 'Member to Administrator gains nothing';
    -- Administrator to Member loses nothing
    before_ann := workspace._resolve_domains_for_principal(pg_temp.who('ag-ann'));
    v := pg_temp.engj($q$select workspace.admin_role_change_preview('eng@ag.example', 'ann@ag.example', 'reader', false)$q$);
    assert v->>'preview' like '%stays shared%' and v->>'preview' not like '%every topic%', v->>'preview';
    perform pg_temp.engj(format($q$select workspace.admin_role_change_apply(%L, %L, %L, false, %L)$q$, 'eng@ag.example', 'ann@ag.example', 'reader', v->>'confirm_code'));
    assert (select role from workspace.principals where handle = 'ag-ann') = 'reader';
    after_ann := workspace._resolve_domains_for_principal(pg_temp.who('ag-ann'));
    assert after_ann = before_ann, format('Administrator to Member loses nothing: %s vs %s', before_ann, after_ann);
    update workspace.principals set role = 'administrator' where handle = 'ag-ann';
end $$;

-- ── 5. No team topic is born unreadable ─────────────────────────────────────────────────────────────────────────────
do $$
declare
    v_slug text;
    v_r jsonb;
begin
    -- an administrator makes a topic: the maker holds it, no other administrator does
    assert pg_temp.engj($q$select to_jsonb(workspace.app_topic_add('ann@ag.example', 'ann-made', 'Ann made', false))$q$) = 'true'::jsonb;
    assert 'ann-made' = any (workspace._resolve_domains_for_principal(pg_temp.who('ag-ann'))), 'the maker reads it';
    assert not 'ann-made' = any (workspace._resolve_domains_for_principal(pg_temp.who('ag-eng'))), 'the Engine owner does not (it is not theirs by default)';
    assert not 'ann-made' = any (workspace._resolve_domains_for_principal(pg_temp.who('ag-off'))), 'no other administrator does';
    assert (select actor_id from workspace.share_log where topic = 'ann-made' and kind = 'share') = pg_temp.pid('ag-ann'), 'logged with the maker as actor';
    assert pg_temp.engj($q$select to_jsonb(workspace.app_topic_add('ann@ag.example', 'ann-made', 'Again', false))$q$) = 'false'::jsonb, 'making it again does nothing';
    assert (select count(*) from workspace.access_grants where domain = 'ann-made') = 1;
    -- a restricted topic made by an administrator: held by the maker too (the maker asked for it)
    perform pg_temp.engj($q$select to_jsonb(workspace.app_topic_add('ann@ag.example', 'ann-vault', 'Ann vault', true))$q$);
    assert 'ann-vault' = any (workspace._resolve_domains_for_principal(pg_temp.who('ag-ann')));
    -- a topic from config goes to the Engine owner (all topics must be listed: the others are kept)
    perform workspace.domains_apply('[{"id":"ag-team","label":"Team"},{"id":"ag-team2","label":"Team two"},{"id":"ag-vault","label":"Vault","sensitive":true},
        {"id":"ag-cur","label":"Curator made"},{"id":"ann-made","label":"Ann made"},{"id":"ann-vault","label":"Ann vault","sensitive":true},
        {"id":"ag-conf","label":"From config"},{"id":"ag-conf-r","label":"Restricted from config","sensitive":true}]'::jsonb);
    assert 'ag-conf' = any (workspace._resolve_domains_for_principal(pg_temp.who('ag-eng'))), 'a plain topic from config is read by the Engine owner';
    assert not 'ag-conf' = any (workspace._resolve_domains_for_principal(pg_temp.who('ag-ann'))), 'and by no other administrator';
    assert (select actor_id is null and reason = 'config' from workspace.share_log where topic = 'ag-conf' and kind = 'share'), 'logged: config, no actor';
    assert not exists (select 1 from workspace.access_grants where domain = 'ag-conf-r'), 'a restricted topic from config stays unread until someone shares it';
    -- applying the same config again changes nothing (no new grant)
    perform workspace.domains_apply('[{"id":"ag-team","label":"Team"},{"id":"ag-team2","label":"Team two"},{"id":"ag-vault","label":"Vault","sensitive":true},
        {"id":"ag-cur","label":"Curator made"},{"id":"ann-made","label":"Ann made"},{"id":"ann-vault","label":"Ann vault","sensitive":true},
        {"id":"ag-conf","label":"From config"},{"id":"ag-conf-r","label":"Restricted from config","sensitive":true}]'::jsonb);
    assert (select count(*) from workspace.access_grants where domain = 'ag-conf') = 1;
    -- a curator-made topic: the Engine owner reads it by their own clause, with no grant row; no other administrator does
    update workspace.curator_settings set topic_min_pages = 2 where id;
    for i in 1..2 loop
        perform workspace.page_save('sub-ag-eng', jsonb_build_object('drawer', 'organisations', 'key', format('kiln-%s.example', i),
            'title', format('Kiln %s', i), 'topics', '[]'::jsonb, 'body', '# Kiln'), null);
    end loop;
    v_r := workspace.curator_topic_create('Kiln Work', 'Firing and glazes.',
        array(select id from workspace.pages where key like 'kiln-%.example' order by key));
    v_slug := v_r->>'slug';
    assert v_slug is not null;
    assert v_slug = any (workspace._resolve_domains_for_principal(pg_temp.who('ag-eng'))), 'the Engine owner reads a curator-made topic';
    assert not exists (select 1 from workspace.access_grants where domain = v_slug), 'with no grant row';
    assert not v_slug = any (workspace._resolve_domains_for_principal(pg_temp.who('ag-ann'))), 'another administrator does not';
end $$;

rollback;

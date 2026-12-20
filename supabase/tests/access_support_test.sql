-- access_support_test.sql -- checks for migrations 0035, 0036, 0037 and 0108.
-- Run by apply_local.sh against a throwaway database, as a superuser (it uses
-- `set role` to act as each role). Any failed check raises and stops the run.
-- Everything happens in one transaction that is rolled back.

begin;

create or replace function pg_temp.raises(p_sql text, p_state text default null)
returns boolean
language plpgsql
as $$
begin
    execute p_sql;
    return false;
exception when others then
    if p_state is not null and sqlstate <> p_state then
        raise exception 'expected SQLSTATE % but got % (%) for: %',
            p_state, sqlstate, sqlerrm, p_sql;
    end if;
    return true;
end;
$$;

-- 1. Who may run the two access functions: kb_ingest, and nobody else.
do $$
begin
    assert has_function_privilege('kb_ingest', 'workspace.engine_access_status()', 'execute');
    assert has_function_privilege('kb_ingest', 'workspace.engine_access_adopt(jsonb)', 'execute');
    assert not has_function_privilege('kb_engine', 'workspace.engine_access_status()', 'execute');
    assert not has_function_privilege('kb_engine', 'workspace.engine_access_adopt(jsonb)', 'execute');
    assert not has_function_privilege('anon', 'workspace.engine_access_status()', 'execute');
    assert not has_function_privilege('anon', 'workspace.engine_access_adopt(jsonb)', 'execute');
    assert not has_function_privilege('authenticated', 'workspace.engine_access_adopt(jsonb)', 'execute');
    assert not has_function_privilege('kb_support', 'workspace.engine_access_status()', 'execute');
    assert not has_function_privilege('kb_support', 'workspace.engine_access_adopt(jsonb)', 'execute');
end $$;

-- 2. A new database: setup is open, no code, no sign-in settings.
set local role kb_ingest;
do $$
declare
    v jsonb := workspace.engine_access_status();
begin
    assert v->>'setup_state' = 'open';
    assert (v->>'setup_code_set')::boolean = false;
    assert v->'access' = 'null'::jsonb;
    assert not (v ? 'setup_code_hash'), 'the code hash must never be returned';
end $$;

-- 3. A setup code is stored as its hash; status says only that one is set.
select workspace.engine_setup_reopen(encode(sha256(convert_to('a-long-random-setup-code', 'UTF8')), 'hex'));
do $$
declare
    v jsonb := workspace.engine_access_status();
begin
    assert v->>'setup_state' = 'open' and (v->>'setup_code_set')::boolean;
    assert v->>'setup_opened_at' is not null;
    assert position(encode(sha256(convert_to('a-long-random-setup-code', 'UTF8')), 'hex') in v::text) = 0;
end $$;

-- 4. Adopt refuses settings that could not work, and changes nothing.
do $$
begin
    assert pg_temp.raises('select workspace.engine_access_adopt(null)', '22023');
    assert pg_temp.raises($q$select workspace.engine_access_adopt('[]'::jsonb)$q$, '22023');
    assert pg_temp.raises($q$select workspace.engine_access_adopt(
        '{"team_domain": "https://team.example.com", "aud": "a", "host": "engine.example.com"}')$q$, '22023');
    assert pg_temp.raises($q$select workspace.engine_access_adopt(
        '{"team_domain": "https://acme.cloudflareaccess.com", "aud": "", "host": "engine.example.com"}')$q$, '22023');
    assert pg_temp.raises($q$select workspace.engine_access_adopt(
        '{"team_domain": "https://acme.cloudflareaccess.com", "aud": "a", "host": "https://engine.example.com"}')$q$, '22023');
    assert pg_temp.raises($q$select workspace.engine_access_adopt(
        '{"team_domain": "https://acme.cloudflareaccess.com", "aud": "a", "status_aud": "a", "host": "engine.example.com"}')$q$, '22023');
    assert pg_temp.raises($q$select workspace.engine_access_adopt(
        '{"team_domain": "https://acme.cloudflareaccess.com", "aud": "a", "host": "engine.example.com", "level": "everyone"}')$q$, '22023');
    assert pg_temp.raises($q$select workspace.engine_access_adopt(
        '{"team_domain": "https://acme.cloudflareaccess.com", "aud": "a", "host": "engine.example.com", "api_token": "x"}')$q$, '22023');
    assert pg_temp.raises($q$select workspace.engine_access_adopt(
        '{"team_domain": "https://acme.cloudflareaccess.com", "aud": 5, "host": "engine.example.com"}')$q$, '22023');
    assert pg_temp.raises($q$select workspace.engine_access_adopt(
        '{"team_domain": "https://acme.cloudflareaccess.com", "aud": "a", "host": "engine.example.com", "resource_url": "https://elsewhere.example.com/mcp"}')$q$, '22023');
    assert pg_temp.raises($q$select workspace.engine_access_adopt(
        '{"team_domain": "https://acme.cloudflareaccess.com", "aud": "a", "status_aud": " ", "host": "engine.example.com"}')$q$, '22023');
    assert workspace.engine_access_status()->>'setup_state' = 'open';
    assert workspace.engine_access_status()->'access' = 'null'::jsonb;
end $$;

-- 5. Adopt stores the settings, completes setup, erases the code and any lock.
reset role;
update workspace.engine_settings
set setup_failed_at = array[now()], setup_locked_until = now() + interval '1 hour',
    setup_code_ok_at = now();
set local role kb_ingest;
do $$
declare
    v jsonb := workspace.engine_access_adopt(
        '{"team_domain": "https://acme.cloudflareaccess.com", "aud": "aud-mcp",
          "status_aud": "aud-status", "host": "engine.example.com", "level": "people"}');
begin
    assert v->>'setup_state' = 'complete' and not (v->>'setup_code_set')::boolean;
    assert v #>> '{access,host}' = 'engine.example.com';
    assert v #>> '{access,resource_url}' = 'https://engine.example.com/mcp';
    assert v #>> '{access,level}' = 'people';
end $$;
reset role;
do $$
begin
    assert (select setup_code_hash is null and setup_state = 'complete'
                   and setup_failed_at = '{}' and setup_locked_until is null
                   and setup_code_ok_at is null
            from workspace.engine_settings), 'adopt must clear the code and the lockout';
end $$;

-- The service sees the adopted settings through its own function.
set local role kb_engine;
do $$
begin
    assert workspace.engine_settings_public() #>> '{access,aud}' = 'aud-mcp';
    assert workspace.engine_settings_public() ->> 'setup_state' = 'complete';
    assert pg_temp.raises('select workspace.engine_access_status()', '42501');
end $$;
reset role;

-- 6. The support role: the inbox view and the two issue functions, nothing else.
insert into workspace.issues (category, title, detail, source, dedupe_key)
values ('source_failure', 'wiki run failed', 'HTTP 500', 'wiki', 'run-wiki');
insert into workspace.documents (source, external_id, source_hash, title, body, domains)
values ('wiki', 'support-probe', 'x', 'Private title', 'Private body', array['unclassified']);

do $$
declare
    v_can_run text[];
begin
    assert (select not rolcanlogin from pg_roles where rolname = 'kb_support'),
        'kb_support itself must not be able to log in';
    assert (select count(*) from information_schema.role_table_grants
            where grantee = 'kb_support') = 5, 'kb_support holds five grants: the inbox and four views (0108)';
    assert has_table_privilege('kb_support', 'workspace.v_support_inbox', 'select');
    assert not has_table_privilege('kb_support', 'workspace.v_support_inbox', 'insert');
    assert not has_table_privilege('kb_support', 'workspace.issues', 'select');
    assert not has_table_privilege('kb_support', 'workspace.documents', 'select');
    assert not has_table_privilege('kb_support', 'workspace.principals', 'select');
    assert not has_table_privilege('kb_support', 'workspace.access_grants', 'select');
    assert not has_table_privilege('kb_support', 'workspace.domains', 'select');
    assert not has_table_privilege('kb_support', 'workspace.engine_settings', 'select');
    assert not has_table_privilege('kb_support', 'workspace.raw_captures', 'select');
    assert not has_table_privilege('kb_support', 'workspace.events', 'select');
    -- Every function it may run, by name: exactly four (0108 added the ticket note and the ledger helper the version view calls).
    select array_agg(p.proname::text order by p.proname) into v_can_run
    from pg_proc p
    where p.pronamespace = 'workspace'::regnamespace
      and has_function_privilege('kb_support', p.oid, 'execute');
    if v_can_run is distinct from array['_support_migrations', 'issue_set_card', 'issue_set_status', 'support_ticket_note'] then
        raise exception 'kb_support may run _support_migrations, issue_set_card, issue_set_status and support_ticket_note only, but can run: %',
            v_can_run;
    end if;
end $$;

set local role kb_support;
do $$
declare
    v_id uuid;
begin
    select id into v_id from workspace.v_support_inbox where title = 'wiki run failed';
    assert v_id is not null, 'the support role must see the inbox';
    perform workspace.issue_set_card(v_id, 'support-acme-1');
    perform workspace.issue_set_status(v_id, 'in_progress');
    assert (select card_id || '/' || status from workspace.v_support_inbox where id = v_id)
           = 'support-acme-1/in_progress';

    assert pg_temp.raises('select * from workspace.documents', '42501');
    assert pg_temp.raises('select * from workspace.principals', '42501');
    assert pg_temp.raises('select * from workspace.access_grants', '42501');
    assert pg_temp.raises('select * from workspace.engine_settings', '42501');
    assert pg_temp.raises('select * from workspace.issues', '42501');
    assert pg_temp.raises('select workspace.engine_settings_public()', '42501');
    assert pg_temp.raises('select workspace.engine_config_get()', '42501');
    assert pg_temp.raises('select workspace.engine_access_status()', '42501');
    assert pg_temp.raises('select workspace.admin_people_list(''owner@example.com'')', '42501');
    assert pg_temp.raises(
        'update workspace.v_support_inbox set title = ''x''', '42501');
    assert pg_temp.raises(
        'select workspace.issue_upsert(''source_failure'', ''t'')', '42501');
end $$;
reset role;

-- 6b. The support views (0108): ids, codes, counts, times and money only.
-- Seed loud made-up content in every place content can live, then read
-- everything the role can reach, found from the catalog (not a list in this
-- file), and look for it.
insert into workspace.principals (handle, display_name, role, email, active, page_name)
values ('zz-zelda', 'Zelda Quux', 'administrator', 'zelda@example.com', true, 'ZZTOP-SECRET page name');

insert into workspace.domains (domain, label, description)
values ('zz-topic', 'ZZTOP-SECRET topic name', 'ZZTOP-SECRET topic note');

insert into workspace.pages (owner_principal_id, drawer, key, title, body, topics, content_hash, distillation)
select p.id, 'organisations', 'zz-acme-merger', 'ZZTOP-SECRET Acme merger', 'ZZTOP-SECRET page body',
       array['zz-topic'], 'zz-h1', 'ZZTOP-SECRET summary'
from workspace.principals p where p.handle = 'zz-zelda';

-- a Drive file card and a mail, in the way the pullers and the Mailroom store them
insert into workspace.documents (source, external_id, source_hash, title, body, domains, url, author)
values ('drive', 'zz-file-1', 'zz', 'ZZTOP-SECRET file card Q3-merger.xlsx', 'ZZTOP-SECRET file text',
        array['unclassified'], 'https://files.example.com/ZZTOP-SECRET', 'zelda@example.com');
insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, content_hash, metadata)
select p.id, 'gmail', 'zz-m1', 1, 'ZZTOP-SECRET mail subject', 'ZZTOP-SECRET mail body from zelda@example.com',
       'zz-h2', '{"from": "zelda@example.com"}'
from workspace.principals p where p.handle = 'zz-zelda';

-- an owner-made shelf, its "when" line, the house style note and a history note
insert into workspace.engine_layout_versions (version, layout, house_style, note, created_by)
values (1, '{"shelves": {"zz": {"name": "ZZTOP-SECRET shelf name", "when": "ZZTOP-SECRET when line"}}}',
        'ZZTOP-SECRET house style note', 'ZZTOP-SECRET layout history note', 'zelda@example.com');

-- tickets, with a note; a connector that failed with a loud error; a curator
-- run that cost money and failed with a loud error; a backup to a named repository
insert into workspace.pipeline_tickets (step, kind, dedupe_key, title, what_happened, what_to_do, link, closed_by)
values ('author', 'curator_failed', 'zz-key ZZTOP-SECRET', 'ZZTOP-SECRET ticket title',
        'ZZTOP-SECRET what happened', 'ZZTOP-SECRET what to do', '/setup/ZZTOP-SECRET', 'zelda@example.com');
insert into workspace.pipeline_ticket_notes (ticket_id, by, body)
select id, 'zelda@example.com', 'ZZTOP-SECRET ticket note' from workspace.pipeline_tickets where dedupe_key like 'zz-key%';
insert into workspace.connector_state (source, last_run_at, last_error, consecutive_failures)
values ('wiki', now(), 'ZZTOP-SECRET connector error', 3);
insert into workspace.curator_runs (mode, status, started_at, finished_at, stats)
values ('tick', 'failed', now(), now(),
        '{"usd": 5, "usd:acme-model-1": 0.5, "tokens_in:acme-model-1": 1000, "tokens_out:acme-model-1": 200,
          "usd:ZZTOP-SECRET model key": 9, "error": "ZZTOP-SECRET run error", "writer_model": "ZZTOP-SECRET writer"}');
update workspace.backup_settings
   set repo = 'zz-owner/ZZTOP-SECRET-backup', enabled = true, last_status = 'done', last_finished_at = now(),
       last_error = 'ZZTOP-SECRET backup error', last_commit = 'ZZTOP-SECRET commit', last_files = 42;
insert into workspace.events (service, component, event, commit_sha, attrs)
values ('kb-engine', 'run', 'run.finished', 'abc1234def', '{"note": "ZZTOP-SECRET event"}');
-- an issue message: the inbox keeps what the scrub removes out, so seed an
-- address and a link with a query, which the scrub strips before it is stored
select workspace.issue_upsert('source_failure', 'drive run failed', 'zelda@example.com read https://files.example.com/a?token=ZZTOP-SECRET',
                              'drive', 'HttpError', 'run-drive');
-- the migration ledger table exists on a database set up with the CLI
create table workspace.kbe_migrations (filename text primary key, checksum text not null,
                                       applied_at timestamptz not null default now(), kb_schema text);
insert into workspace.kbe_migrations (filename, checksum) values
    ('0107_admin_layout.sql', 'x'), ('0108_support_views.sql', 'x');

-- Walk what kb_support can read, from the catalog; read every readable column
-- as text; no loud string may appear. Reachable relations are checked outside
-- the Engine's own schema too (PUBLIC rights are the limit named in 0036).
do $$
declare
    r record;
    v_rels text[] := '{}';
    v_mine text[] := '{}';
    v_cols text;
    v_text text;
    v_loud text[] := array['ZZTOP', 'Acme merger', 'Zelda', 'Quux', 'zelda@example.com', 'zz-acme',
                           'zz-topic', 'Q3-merger', 'zz-owner', 'zz-key', 'ZZ-SECRET'];
    v_one text;
    v_seen integer := 0;
begin
    for r in
        select c.oid, n.nspname, c.relname, (c.relnamespace = 'workspace'::regnamespace) as mine
        from pg_class c join pg_namespace n on n.oid = c.relnamespace
        where c.relkind in ('r', 'v', 'm', 'f', 'p')
          and n.nspname not like 'pg\_%' and n.nspname <> 'information_schema'
          and has_schema_privilege('kb_support', n.oid, 'usage')
          and exists (select 1 from pg_attribute a
                      where a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
                        and has_column_privilege('kb_support', c.oid, a.attnum, 'select'))
        order by n.nspname, c.relname
    loop
        select string_agg(format('coalesce(%I::text, '''')', a.attname), ' || ''|'' || ' order by a.attnum) into v_cols
        from pg_attribute a
        where a.attrelid = r.oid and a.attnum > 0 and not a.attisdropped
          and has_column_privilege('kb_support', r.oid, a.attnum, 'select');
        execute 'set local role kb_support';
        execute format('select coalesce(string_agg(%s, E''\n''), '''') from %I.%I', v_cols, r.nspname, r.relname) into v_text;
        execute 'reset role';
        v_rels := v_rels || (r.nspname || '.' || r.relname);
        if r.mine then v_mine := v_mine || r.relname::text; end if;
        v_seen := v_seen + 1;
        foreach v_one in array v_loud loop
            if position(lower(v_one) in lower(v_text)) > 0 then
                raise exception 'kb_support can read "%" in %.%', v_one, r.nspname, r.relname;
            end if;
        end loop;
    end loop;
    raise notice 'kb_support can read % relations: %', v_seen, v_rels;
    -- Inside the Engine's schema: exactly the inbox and the four views.
    assert (select array_agg(x order by x) from unnest(v_mine) x) =
        array['v_support_health', 'v_support_inbox', 'v_support_ledger', 'v_support_tickets', 'v_support_version'],
        format('kb_support may read five relations of the Engine only, but can read: %s', v_rels);
    -- The functions it may run in the Engine's schema: exactly four.
    assert (select array_agg(p.proname::text order by p.proname)
            from pg_proc p
            where p.pronamespace = 'workspace'::regnamespace and has_function_privilege('kb_support', p.oid, 'execute'))
        = array['_support_migrations', 'issue_set_card', 'issue_set_status', 'support_ticket_note'],
        'kb_support may run four functions only';
end $$;

-- No privilege of any kind on the tables that hold content or settings.
do $$
declare
    t text;
begin
    foreach t in array array['pages', 'documents', 'source_items', 'principals', 'access_grants', 'domains', 'issues',
                             'pipeline_tickets', 'pipeline_ticket_notes', 'engine_settings', 'engine_layout_versions',
                             'curator_runs', 'curator_settings', 'pipeline_settings', 'backup_settings', 'connector_state',
                             'events', 'kbe_migrations', 'share_log', 'own_topics'] loop
        assert not has_table_privilege('kb_support', format('workspace.%I', t), 'select, insert, update, delete, truncate, references, trigger'),
            format('kb_support must hold no privilege on %s', t);
    end loop;
end $$;

-- The views are useful: each returns rows for this Engine, as the role.
set local role kb_support;
do $$
declare
    v record;
begin
    assert (select count(*) = 1 and bool_and(ref ~ '^QB-[0-9]{4}$' and step = 'author' and kind = 'curator_failed'
                                              and status = 'open' and note_count = 1)
            from workspace.v_support_tickets), 'tickets view';
    assert (select state = 'down' and code = 'failing' and problems = 3
            from workspace.v_support_health where part = 'connector:wiki'), 'health: failing connector';
    assert (select state = 'down' and code = 'last_run_failed' from workspace.v_support_health where part = 'curator');
    assert (select state = 'up' and code = 'ok' from workspace.v_support_health where part = 'backup');
    assert (select state = 'down' and code = 'open_tickets' and problems = 1 from workspace.v_support_health where part = 'tickets');
    select * into v from workspace.v_support_version;
    assert v.migrations_applied = 2 and v.latest_migration = '0108', 'version: migrations';
    assert v.engine_commit = 'abc1234def' and v.backup_status = 'done' and v.backup_last_files = 42
       and v.backup_enabled and v.budget_paused = false, 'version: commit, backup, pause';
    assert (select count(*) = 1 and bool_and(model = 'acme-model-1' and runs = 1 and tokens_in = 1000
                                              and tokens_out = 200 and cost_usd = 0.5 and budget_usd is not null
                                              and budget_rule is not null)
            from workspace.v_support_ledger), 'ledger: one clean model row, the odd key dropped';
    -- a note: written, never readable
    perform workspace.support_ticket_note((select ref from workspace.v_support_tickets), 'checked the timer, looks fine');
    assert (select note_count = 2 from workspace.v_support_tickets);
    assert pg_temp.raises('select * from workspace.pipeline_ticket_notes', '42501');
    assert pg_temp.raises('select * from workspace.pipeline_tickets', '42501');
    assert pg_temp.raises($q$select workspace.support_ticket_note('QB-9999', 'x')$q$, 'P0002');
    assert pg_temp.raises($q$select workspace.support_ticket_note('not a ref', 'x')$q$, '22023');
    assert pg_temp.raises($q$select workspace.support_ticket_note('QB-0001', '   ')$q$, '22023');
    -- a view cannot be used as a door to the table underneath
    assert pg_temp.raises('update workspace.v_support_tickets set status = ''closed''', '42501');
    assert pg_temp.raises('delete from workspace.v_support_tickets', '42501');
end $$;
reset role;
-- the pause flag in the view is the rule of _budget_paused(), in both states
do $$
begin
    update workspace.pipeline_settings set budget_action = 'pause', budget_usd = 1, budget_pct = 100;
    assert workspace._budget_paused(), 'the seeded run has spent over the tiny budget';
    assert (select budget_paused from workspace.v_support_version) = true, 'view says paused';
    update workspace.pipeline_settings set budget_action = 'warn';
    assert workspace._budget_paused() = false and (select budget_paused from workspace.v_support_version) = false;
    update workspace.pipeline_settings set budget_action = 'pause', budget_usd = 1000;
    assert workspace._budget_paused() = false and (select budget_paused from workspace.v_support_version) = false;
end $$;
-- the note is stored as written by "support", capped, with no address
do $$
begin
    perform workspace.support_ticket_note((select ref from workspace.pipeline_tickets limit 1),
                                          repeat('y', 900) || ' mail zelda@example.com');
    assert (select count(*) = 2 and bool_and(length(body) <= 500 and body not like '%@%')
            from workspace.pipeline_ticket_notes where by = 'support');
end $$;

-- 7. The lock and statistics functions: the pullers keep them, nobody else gets them.
do $$
begin
    assert has_function_privilege('kb_ingest', 'workspace.acquire_connector_lock(text, text, integer)', 'execute');
    assert has_function_privilege('kb_ingest', 'workspace.release_connector_lock(text)', 'execute');
    assert has_function_privilege('kb_ingest', 'workspace.refresh_documents_term_stats()', 'execute');
    assert not has_function_privilege('anon', 'workspace.acquire_connector_lock(text, text, integer)', 'execute');
    assert not has_function_privilege('anon', 'workspace.release_connector_lock(text)', 'execute');
    assert not has_function_privilege('authenticated', 'workspace.refresh_documents_term_stats()', 'execute');
    assert not has_function_privilege('kb_engine', 'workspace.acquire_connector_lock(text, text, integer)', 'execute');
end $$;
set local role kb_ingest;
do $$
begin
    assert workspace.acquire_connector_lock('wiki', 'access-support-test', 60);
    perform workspace.release_connector_lock('wiki');
end $$;
reset role;
-- Triggers still fire for a role that may not run the trigger function itself.
set local role kb_ingest;
update workspace.documents set title = 'Private title 2' where external_id = 'support-probe';
reset role;

rollback;

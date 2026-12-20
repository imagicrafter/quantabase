-- agents_screen_test.sql -- checks for migration 0109 (the Agents screen).
--
--   * app_agents_list: administrators only; one row per agent; the client id is
--     only its last 6 characters before ".access"; topics are labels;
--   * app_agent_set_active: agents only, administrators only, idempotent, logged;
--     a switched-off agent is refused by agent_for_client_id and reads nothing
--     (no topics resolve, no search rows); switching it on again gives back
--     exactly the topics it had;
--   * last_used_at moves on a call and not again within 5 minutes;
--   * added_by is the administrator who added it;
--   * the care plan check ignores the migration role that is a member of kb_support on 16+.
-- Rolled back at the end. Fiction only.

begin;

create or replace function pg_temp.state_of(p_sql text)
returns text language plpgsql as $$
begin
    execute p_sql;
    return 'ok';
exception when others then
    return sqlstate;
end;
$$;

insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('as-boss', 'Boss Quillhaven', 'administrator', 'as-boss@example.com', true, 'sub-as-boss', 'tok-as-boss'),
    ('as-ann',  'Ann Reader',      'reader',        'as-ann@example.com',  true, 'sub-as-ann',  'tok-as-ann');
insert into workspace.domains (domain, label) values ('as-clients', 'Acme clients'), ('as-ops', 'Northwind operations');

create or replace function pg_temp.boss() returns jsonb language sql as $$
    select '{"kind":"app","principal":"as-boss@example.com"}'::jsonb;
$$;

-- an agent added the normal way (two steps), then topics granted
do $$
declare
    v jsonb;
begin
    v := workspace.admin_agent_add_preview(pg_temp.boss(), 'craft', 'Craft agent', '0123456789abcdef0123456789abcdef.access');
    perform workspace.admin_agent_add_apply(pg_temp.boss(), 'craft', 'Craft agent', '0123456789abcdef0123456789abcdef.access', v->>'confirm_code');
    insert into workspace.access_grants (principal_id, domain)
    select p.id, d from workspace.principals p, unnest(array['as-clients', 'as-ops']) d where p.handle = 'craft';
    assert (select added_by = (select id from workspace.principals where handle = 'as-boss')
            from workspace.principals where handle = 'craft'), 'added_by is the administrator who added it';
end $$;

-- 1. The list --------------------------------------------------------------
do $$
declare
    v jsonb;
begin
    assert pg_temp.state_of($q$select workspace.app_agents_list('as-ann@example.com')$q$) = '42501', 'a reader may not list agents';
    assert pg_temp.state_of($q$select workspace.app_agents_list('stranger@example.com')$q$) = '42501';
    v := workspace.app_agents_list('as-boss@example.com');
    assert jsonb_array_length(v) = 1, 'one agent, no people';
    assert v->0->>'handle' = 'craft' and v->0->>'name' = 'Craft agent';
    assert v->0->>'client_tail' = 'abcdef', 'only the last 6 characters before .access';
    assert (v->0)::text not like '%0123456789abcdef0123%', 'never the whole client id';
    assert (v->0)::text not like '%cfst:%' and (v->0)::text not like '%.access%', 'no subject, no suffix';
    assert (v->0->>'active')::boolean;
    assert v->0->>'added_by' = 'Boss Quillhaven';
    assert v->0->'topics' = '["Acme clients", "Northwind operations"]'::jsonb, 'topic labels, in order';
    assert v->0->>'last_used_at' is null, 'never used yet';
end $$;

-- 2. last_used_at: moves on a call, once per 5 minutes ---------------------
do $$
declare
    t1 timestamptz;
    t2 timestamptz;
begin
    assert (select count(*) from workspace.agent_for_client_id('0123456789abcdef0123456789abcdef.access')) = 1, 'a known agent is found';
    select last_used_at into t1 from workspace.principals where handle = 'craft';
    assert t1 is not null, 'last_used_at is set on the first call';
    perform workspace.agent_for_client_id('0123456789abcdef0123456789abcdef.access');
    select last_used_at into t2 from workspace.principals where handle = 'craft';
    assert t2 = t1, 'a second call within 5 minutes does not move it';
    update workspace.principals set last_used_at = now() - interval '6 minutes' where handle = 'craft';
    perform workspace.agent_for_client_id('0123456789abcdef0123456789abcdef.access');
    assert (select last_used_at > now() - interval '1 minute' from workspace.principals where handle = 'craft'),
        'after 5 minutes it moves again';
    -- unknown ids and a person's subject write nothing and find nothing
    assert (select count(*) from workspace.agent_for_client_id('ffffffffffffffffffffffffffffffff.access')) = 0;
    assert (select count(*) from workspace.agent_for_client_id(null)) = 0;
    assert (select last_used_at is null from workspace.principals where handle = 'as-ann'), 'a person is never touched';
end $$;

-- 3. Switch off: refused at once, nothing readable, topics kept ------------
do $$
declare
    v jsonb;
begin
    assert pg_temp.state_of($q$select workspace.app_agent_set_active('as-ann@example.com', 'craft', false)$q$) = '42501', 'a reader may not switch';
    assert pg_temp.state_of($q$select workspace.app_agent_set_active('as-boss@example.com', 'as-ann', false)$q$) = 'P0002', 'a person is not an agent';
    assert pg_temp.state_of($q$select workspace.app_agent_set_active('as-boss@example.com', 'nobody', false)$q$) = 'P0002';
    assert pg_temp.state_of($q$select workspace.app_agent_set_active('as-boss@example.com', 'craft', null)$q$) = '22023';
    assert (select active from workspace.principals where handle = 'as-ann'), 'the person was not touched';

    assert array_length(workspace.resolve_domains_for_oauth_subject('cfst:0123456789abcdef0123456789abcdef.access'), 1) = 2,
        'before: the agent reads its two topics';

    v := workspace.app_agent_set_active('as-boss@example.com', 'craft', false);
    assert v = '{"handle": "craft", "active": false, "changed": true}'::jsonb, v::text;
    assert (select count(*) from workspace.agent_for_client_id('0123456789abcdef0123456789abcdef.access')) = 0,
        'a switched-off agent is not found, so /mcp answers 401';
    assert coalesce(array_length(workspace.resolve_domains_for_oauth_subject('cfst:0123456789abcdef0123456789abcdef.access'), 1), 0) = 0,
        'and no topic resolves for its subject: nothing readable';
    assert (select count(*) from workspace.access_grants g join workspace.principals p on p.id = g.principal_id where p.handle = 'craft') = 2,
        'its topics are kept';
    assert (workspace.app_agents_list('as-boss@example.com')->0->>'active')::boolean = false;

    -- again: nothing changes, nothing is logged twice
    v := workspace.app_agent_set_active('as-boss@example.com', 'craft', false);
    assert (v->>'changed')::boolean = false;
    assert (select count(*) from workspace.events where event = 'admin.agent_switch') = 1, 'one log line for one change';
end $$;

-- 4. Switch on: exactly its topics are back -------------------------------
do $$
declare
    v jsonb;
begin
    v := workspace.app_agent_set_active('as-boss@example.com', 'craft', true);
    assert (v->>'changed')::boolean and (v->>'active')::boolean;
    assert (select count(*) from workspace.agent_for_client_id('0123456789abcdef0123456789abcdef.access')) = 1, 'found again';
    assert (select array_agg(d order by d) from unnest(workspace.resolve_domains_for_oauth_subject('cfst:0123456789abcdef0123456789abcdef.access')) d)
         = array['as-clients', 'as-ops'], 'exactly the topics it had';
    assert (select attrs ->> 'actor' = 'as-boss' and attrs ->> 'target' = 'craft'
            from workspace.events where event = 'admin.agent_switch' order by id desc limit 1), 'logged with the actor';
    assert (select count(*) from workspace.events where event = 'admin.agent_switch') = 2;
end $$;

-- 5. Who may run what ------------------------------------------------------
do $$
begin
    assert has_function_privilege('kb_engine', 'workspace.app_agents_list(text)', 'execute');
    assert has_function_privilege('kb_engine', 'workspace.app_agent_set_active(text, text, boolean)', 'execute');
    assert has_function_privilege('kb_engine', 'workspace.agent_for_client_id(text)', 'execute');
    assert not has_function_privilege('anon', 'workspace.app_agents_list(text)', 'execute');
    assert not has_function_privilege('authenticated', 'workspace.app_agent_set_active(text, text, boolean)', 'execute');
    assert not has_function_privilege('kb_support', 'workspace.app_agents_list(text)', 'execute');
    assert not has_function_privilege('kb_ingest', 'workspace.agent_for_client_id(text)', 'execute');
end $$;

-- 6. The care plan is on for a real support login only (PostgreSQL 16 and later
--    make the migration role a login member of kb_support; that must not count).
do $$
begin
    assert (workspace._status_issues() ->> 'care_plan_enabled')::boolean = false,
        'no support login: the care plan is off, whatever else is a member';
    create role kb_support_probe login;
    grant kb_support to kb_support_probe;
    assert (workspace._status_issues() ->> 'care_plan_enabled')::boolean = true, 'a support login: on';
    revoke kb_support from kb_support_probe;
    drop role kb_support_probe;
end $$;

rollback;

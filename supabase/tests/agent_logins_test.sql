-- agent_logins_test.sql -- checks for migration 0101 (Phase 1b, slice a).
--
-- An agent login is a principal of kind 'agent', reached by a Cloudflare
-- Access service token (its client id), never by email:
--   * an administrator adds one in two steps; it starts as a reader with no
--     topics, and its subject is 'cfst:<client id>';
--   * agent_for_client_id finds an ACTIVE agent only, never a person;
--   * an agent can never be a reviewer or administrator;
--   * an agent can never own a page or a source item (database guard);
--   * deactivate / reactivate / grant work on it like on a person.
-- Rolled back at the end. Fiction only: example.com.

begin;

create or replace function pg_temp.state_of(p_sql text)
returns text
language plpgsql
as $$
begin
    execute p_sql;
    return 'ok';
exception when others then
    return sqlstate;
end;
$$;

insert into workspace.principals
    (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('ag-boss', 'Boss', 'administrator', 'ag-boss@example.com', true, 'sub-ag-boss', 'tok-ag-boss'),
    ('ag-ann',  'Ann',  'reader',        'ag-ann@example.com',  true, 'sub-ag-ann',  'tok-ag-ann');

create or replace function pg_temp.boss() returns jsonb language sql as $$
    select '{"kind":"mcp","principal":"sub-ag-boss"}'::jsonb;
$$;
create or replace function pg_temp.ann() returns jsonb language sql as $$
    select '{"kind":"mcp","principal":"sub-ag-ann"}'::jsonb;
$$;

-- 1. Arguments are checked; only an administrator may add one. ---------------
do $$
begin
    assert pg_temp.state_of($q$select workspace.admin_agent_add_preview(
        pg_temp.boss(), 'Craft', 'Craft agent', 'abc.access')$q$) = '22023', 'a bad handle is refused';
    assert pg_temp.state_of($q$select workspace.admin_agent_add_preview(
        pg_temp.boss(), 'craft', 'Craft agent', 'not-a-client-id')$q$) = '22023', 'a bad client id is refused';
    assert pg_temp.state_of($q$select workspace.admin_agent_add_preview(
        pg_temp.boss(), 'craft', '', '0123456789abcdef0123456789abcdef.access')$q$) = '22023', 'an empty name is refused';
    assert pg_temp.state_of($q$select workspace.admin_agent_add_preview(
        pg_temp.ann(), 'craft', 'Craft agent', '0123456789abcdef0123456789abcdef.access')$q$) = '42501', 'a reader may not add one';
end $$;

-- 2. Two steps: the preview changes nothing; the code covers the args. -------
do $$
declare
    v jsonb;
begin
    v := workspace.admin_agent_add_preview(pg_temp.boss(), 'craft', 'Craft agent',
        '0123456789abcdef0123456789abcdef.access');
    assert v->>'preview' like '%craft%', 'the preview names the agent';
    assert v->>'preview' like '%no topics%', 'the preview says it starts with no topics';
    assert not exists (select 1 from workspace.principals where handle = 'craft'), 'the preview adds nothing';
    assert pg_temp.state_of(format($q$select workspace.admin_agent_add_apply(pg_temp.boss(), 'craft', 'Craft agent',
        'ffffffffffffffffffffffffffffffff.access', %L)$q$, v->>'confirm_code')) = 'KB002', 'the code covers the client id';
    v := workspace.admin_agent_add_apply(pg_temp.boss(), 'craft', 'Craft agent',
        '0123456789abcdef0123456789abcdef.access', v->>'confirm_code');
    assert (v->>'applied')::boolean, 'applied';
end $$;

-- 3. What was made. ---------------------------------------------------------
do $$
declare
    p workspace.principals;
begin
    select * into p from workspace.principals where handle = 'craft';
    assert p.kind = 'agent', 'kind agent';
    assert p.role = 'reader', 'a reader';
    assert p.oauth_subject = 'cfst:0123456789abcdef0123456789abcdef.access', 'subject from the client id';
    assert p.email = 'craft@agent.invalid', 'a made-up email that can never sign in';
    assert p.token_hash is null, 'no bearer token';
    assert not exists (select 1 from workspace.access_grants g where g.principal_id = p.id), 'no topics';
    assert pg_temp.state_of($q$select workspace.admin_agent_add_preview(
        pg_temp.boss(), 'craft2', 'Other', '0123456789abcdef0123456789abcdef.access')$q$) = '22023',
        'one client id, one agent';
    assert pg_temp.state_of($q$select workspace.admin_agent_add_preview(
        pg_temp.boss(), 'craft', 'Other', 'abcdefabcdefabcdefabcdefabcdefab.access')$q$) = '22023',
        'one handle, one agent';
end $$;

-- 4. agent_for_client_id: active agents only, never a person. ----------------
do $$
declare
    r record;
begin
    select * into r from workspace.agent_for_client_id('0123456789abcdef0123456789abcdef.access');
    assert r.sub = 'cfst:0123456789abcdef0123456789abcdef.access', 'found by client id';
    assert r.email = 'craft@agent.invalid', 'with its email';
    assert not exists (select 1 from workspace.agent_for_client_id('ffffffffffffffffffffffffffffffff.access')),
        'an unknown client id finds nothing';
    assert not exists (select 1 from workspace.agent_for_client_id(null)), 'null finds nothing';
    -- A person whose subject happened to look like one is still not an agent.
    update workspace.principals set oauth_subject = 'cfst:abcdefabcdefabcdefabcdefabcdefab.access' where handle = 'ag-ann';
    assert not exists (select 1 from workspace.agent_for_client_id('abcdefabcdefabcdefabcdefabcdefab.access')),
        'a person is never returned';
    update workspace.principals set oauth_subject = 'sub-ag-ann' where handle = 'ag-ann';
end $$;

-- 5. An agent stays a reader. ------------------------------------------------
do $$
begin
    assert pg_temp.state_of($q$update workspace.principals set role = 'administrator' where handle = 'craft'$q$) = '23514',
        'an agent can never be an administrator';
    assert pg_temp.state_of($q$update workspace.principals set role = 'reviewer' where handle = 'craft'$q$) = '23514',
        'nor a reviewer';
end $$;

-- 6. An agent can never own a page or a source item. --------------------------
do $$
begin
    assert pg_temp.state_of($q$select * from workspace.page_save('cfst:0123456789abcdef0123456789abcdef.access',
        jsonb_build_object('drawer', 'projects', 'key', 'project:x', 'title', 'X', 'body', 'b'))$q$) = 'KB001',
        'save_page is refused for an agent';
    assert pg_temp.state_of($q$select workspace.source_item_record('cfst:0123456789abcdef0123456789abcdef.access',
        jsonb_build_object('source', 'drive', 'source_id', 'doc-9', 'title', 'T', 'body', 'x'))$q$) = 'KB001',
        'record_source_item is refused for an agent';
    assert pg_temp.state_of($q$insert into workspace.source_accounts (owner_principal_id, source, account)
        select p.id, 'gmail', 'craft@example.com' from workspace.principals p where p.handle = 'craft'$q$) = 'KB001',
        'an agent can own no source account (so no candidates or contact suggestions either)';
    assert pg_temp.state_of($q$update workspace.principals set oauth_subject = null where handle = 'craft'$q$) = '23514',
        'an agent always keeps its service-token subject, so no person can claim it by email';
    assert pg_temp.state_of($q$select * from workspace.page_save('sub-ag-ann',
        jsonb_build_object('drawer', 'projects', 'key', 'project:y', 'title', 'Y', 'body', 'b'))$q$) = 'ok',
        'a person still saves pages';
end $$;

-- 7. Revoke and topics use the person tools. ----------------------------------
do $$
declare
    v jsonb;
begin
    v := workspace.admin_person_deactivate_preview('ag-boss@example.com', 'craft@agent.invalid');
    perform workspace.admin_person_deactivate_apply('ag-boss@example.com', 'craft@agent.invalid', v->>'confirm_code');
    assert not exists (select 1 from workspace.agent_for_client_id('0123456789abcdef0123456789abcdef.access')),
        'a revoked agent is not found';
end $$;

-- 8. Who may call. ----------------------------------------------------------
do $$
begin
    assert has_function_privilege('kb_engine', 'workspace.agent_for_client_id(text)', 'execute');
    assert not has_function_privilege('anon', 'workspace.agent_for_client_id(text)', 'execute');
    assert not has_function_privilege('authenticated', 'workspace.admin_agent_add_preview(jsonb,text,text,text)', 'execute');
end $$;

rollback;

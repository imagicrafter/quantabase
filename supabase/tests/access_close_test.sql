-- access_close_test.sql -- checks for migration 0082.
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

-- 1. Who may run it: kb_ingest, and nobody else.
do $$
begin
    assert has_function_privilege('kb_ingest', 'workspace.engine_access_close()', 'execute');
    assert not has_function_privilege('kb_engine', 'workspace.engine_access_close()', 'execute');
    assert not has_function_privilege('anon', 'workspace.engine_access_close()', 'execute');
    assert not has_function_privilege('authenticated', 'workspace.engine_access_close()', 'execute');
end $$;

-- 2. With no sign-in settings stored there is nothing to keep: refused.
update workspace.engine_settings set access = null, setup_state = 'open';
set local role kb_ingest;
do $$
begin
    assert pg_temp.raises('select workspace.engine_access_close()', '22023');
end $$;
reset role;

-- 3. A reopened setup (code set, a lock) is closed; every stored setting,
--    the session length included, stays exactly as it was.
update workspace.engine_settings
set access = '{"team_domain": "https://acme.cloudflareaccess.com", "aud": "aud-mcp",
               "status_aud": "aud-status", "host": "engine.example.com",
               "resource_url": "https://engine.example.com/mcp", "level": "people",
               "session": "8760h"}',
    setup_state = 'open',
    setup_code_hash = repeat('a', 64),
    setup_failed_at = array[now()],
    setup_locked_until = now() + interval '1 hour',
    setup_code_ok_at = now();
set local role kb_ingest;
do $$
declare
    v jsonb := workspace.engine_access_close();
begin
    assert v->>'setup_state' = 'complete' and not (v->>'setup_code_set')::boolean;
    assert v #>> '{access,session}' = '8760h', 'the session length must be kept';
    assert v #>> '{access,level}' = 'people';
end $$;
reset role;
do $$
begin
    assert (select setup_code_hash is null and setup_state = 'complete'
                   and setup_failed_at = '{}' and setup_locked_until is null
                   and setup_code_ok_at is null
                   and access = '{"team_domain": "https://acme.cloudflareaccess.com", "aud": "aud-mcp",
                                  "status_aud": "aud-status", "host": "engine.example.com",
                                  "resource_url": "https://engine.example.com/mcp", "level": "people",
                                  "session": "8760h"}'::jsonb
            from workspace.engine_settings), 'close must keep access and clear the code and the lockout';
end $$;

rollback;

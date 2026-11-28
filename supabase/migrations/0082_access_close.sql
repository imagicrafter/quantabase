-- 0082_access_close.sql
--
-- One function for the setup command line (`kbe access close`), SECURITY
-- DEFINER and executable by kb_ingest only, in the manner of 0035.
--
--   engine_access_close()   kb_ingest   end a reopened setup and keep the
--                                       sign-in settings exactly as stored
--
-- `kbe access reopen` opens the setup page again with a new code while the
-- stored sign-in settings stay in force. Until now the only way to end that
-- window without running the page was engine_access_adopt(), which REPLACES
-- the settings with the ones typed on the command line: anything it does not
-- take (the session length the setup page stored, for example 8760h) was
-- dropped. engine_access_close() changes nothing in `access`: it marks setup
-- complete, erases the setup code and clears the lockout, as
-- engine_setup_complete() and engine_access_adopt() do.
--
-- It refuses when no sign-in settings are stored (there is nothing to keep:
-- the setup page or `kbe access setup` must run first).

create or replace function workspace.engine_access_close()
returns jsonb
language plpgsql
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_access jsonb;
begin
    select s.access into v_access from workspace.engine_settings s where s.id for update;
    if not found then
        raise exception 'engine settings row is missing' using errcode = 'P0002';
    end if;
    if v_access is null
       or jsonb_typeof(v_access) <> 'object'
       or coalesce(btrim(v_access->>'team_domain'), '') = ''
       or coalesce(btrim(v_access->>'aud'), '') = ''
       or coalesce(btrim(v_access->>'host'), '') = ''
    then
        raise exception 'no sign-in settings are stored: run the setup page or kbe access setup'
            using errcode = '22023';
    end if;

    update workspace.engine_settings
    set setup_state = 'complete',
        setup_code_hash = null,
        setup_failed_at = '{}',
        setup_locked_until = null,
        setup_code_ok_at = null
    where id;

    return workspace.engine_access_status();
end;
$$;

comment on function workspace.engine_access_close() is
    'End a reopened setup: mark setup complete and erase the setup code, '
    'keeping the stored sign-in settings exactly as they are.';

revoke all on function workspace.engine_access_close() from public;
revoke all on function workspace.engine_access_close() from anon, authenticated;
grant execute on function workspace.engine_access_close() to kb_ingest;


-- VERIFY ------------------------------------------------------------------
-- select has_function_privilege('kb_engine',
--   'workspace.engine_access_close()', 'execute');                 -- expect false
-- select has_function_privilege('kb_ingest',
--   'workspace.engine_access_close()', 'execute');                 -- expect true


-- ROLLBACK ------------------------------------------------------------------
-- drop function if exists workspace.engine_access_close();

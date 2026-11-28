-- 0083_pooler_host.sql
--
-- The Supabase session pooler's host name for this project, for the
-- Database screen's "Set it up for me" (automatic database updates). The
-- screen builds the migrate-db job's connection string from it, the
-- project ref and the database password the owner types; only the host is
-- kept here. It is not a secret: Supabase shows it in the project's Connect
-- dialog.
--
-- WRITTEN by the Database screens through the Management API (as the
-- database owner), from GET /v1/projects/{ref}/config/database/pooler.
-- READ by the service with engine_pooler_host(), kb_engine only.

alter table workspace.engine_settings add column if not exists pooler_host text;

do $$
begin
    if not exists (select 1 from pg_constraint
                   where conname = 'engine_settings_pooler_host_shape'
                     and conrelid = 'workspace.engine_settings'::regclass) then
        alter table workspace.engine_settings
            add constraint engine_settings_pooler_host_shape
            check (pooler_host is null or pooler_host ~ '^[a-z0-9-]+\.pooler\.supabase\.com$');
    end if;
end;
$$;

create or replace function workspace.engine_pooler_host()
returns text
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$
    select s.pooler_host from workspace.engine_settings s where s.id;
$$;

revoke all on function workspace.engine_pooler_host() from public;
revoke all on function workspace.engine_pooler_host() from anon, authenticated;
grant execute on function workspace.engine_pooler_host() to kb_engine;

-- ROLLBACK
-- drop function if exists workspace.engine_pooler_host();
-- alter table workspace.engine_settings drop constraint if exists engine_settings_pooler_host_shape;
-- alter table workspace.engine_settings drop column if exists pooler_host;

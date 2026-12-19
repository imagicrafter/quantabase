-- 0107_admin_layout.sql
--
-- The owner's layout for the owner's Claude (brief 13b). The Layouts screen
-- calls app_layout_* (0106) with the signed-in email; an MCP tool may not
-- name app-only functions, and its caller is an OAuth subject. These four
-- are the same functions seen by a tool: each resolves the caller through
-- _caller_admin (an active administrator, or 42501) and hands the work to the
-- 0106 function, so every rule (owner only, stale version, refused whole)
-- stays in ONE place.
--
--   admin_layout_get / _version_get      administrators read
--   admin_layout_apply / _restore        the Engine OWNER only (0106 checks)
--
-- ROLLBACK: drop function workspace.admin_layout_get(jsonb);
--           drop function workspace.admin_layout_version_get(jsonb, integer);
--           drop function workspace.admin_layout_apply(jsonb, jsonb, text, integer, text);
--           drop function workspace.admin_layout_restore(jsonb, integer, integer);

create or replace function workspace.admin_layout_get(p_caller jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
begin
    return workspace.app_layout_get((workspace._caller_admin(p_caller)).email);
end;
$$;

create or replace function workspace.admin_layout_version_get(p_caller jsonb, p_version integer)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
begin
    return workspace.app_layout_version_get((workspace._caller_admin(p_caller)).email, p_version);
end;
$$;

create or replace function workspace.admin_layout_apply(
    p_caller           jsonb,
    p_layout           jsonb,
    p_house_style      text,
    p_expected_version integer,
    p_note             text default null
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
begin
    return workspace.app_layout_apply((workspace._caller_admin(p_caller)).email, p_layout, p_house_style, p_expected_version, p_note);
end;
$$;

create or replace function workspace.admin_layout_restore(p_caller jsonb, p_version integer, p_expected_version integer)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
begin
    return workspace.app_layout_restore((workspace._caller_admin(p_caller)).email, p_version, p_expected_version);
end;
$$;

revoke all on function workspace.admin_layout_get(jsonb) from public, anon, authenticated;
grant execute on function workspace.admin_layout_get(jsonb) to kb_engine;
revoke all on function workspace.admin_layout_version_get(jsonb, integer) from public, anon, authenticated;
grant execute on function workspace.admin_layout_version_get(jsonb, integer) to kb_engine;
revoke all on function workspace.admin_layout_apply(jsonb, jsonb, text, integer, text) from public, anon, authenticated;
grant execute on function workspace.admin_layout_apply(jsonb, jsonb, text, integer, text) to kb_engine;
revoke all on function workspace.admin_layout_restore(jsonb, integer, integer) from public, anon, authenticated;
grant execute on function workspace.admin_layout_restore(jsonb, integer, integer) to kb_engine;

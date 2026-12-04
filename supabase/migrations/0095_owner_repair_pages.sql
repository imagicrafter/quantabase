-- 0095_owner_repair_pages.sql
--
-- Phase 0, slice 1: owner repair tools, starting with page delete and restore.
--
-- ONE CALLER SHAPE. Every function added here takes p_caller jsonb:
--     {"kind": "app", "principal": "<Access email>"}
--     {"kind": "mcp", "principal": "<OAuth subject>"}
--     {"kind": "cli", "principal": "<the person's own bearer token>"}
-- The adapter proves who is calling (Access assertion, OAuth token, or the
-- person's own token) and passes it on; _caller_admin turns it into the
-- principal row and lets in only an active administrator. A cli token is
-- hashed here and compared with the stored hash; it is never stored or logged.
--
-- PAGE DELETE / RESTORE use the admin preview/apply pattern (0033): preview
-- changes nothing and returns a one-time code bound to the caller and the
-- exact arguments; apply needs that code. The caller's kind is part of the
-- arguments, so it is bound to the code and written to the audit event.
--
-- SQLSTATEs: 42501 not an active administrator | 22023 bad argument |
--            KB001 refused by a guard | KB002 confirmation code not valid

-- ── The caller ──────────────────────────────────────────────────────────────

create or replace function workspace._caller_admin(p_caller jsonb)
returns workspace.principals
language plpgsql
stable
set search_path = workspace, pg_temp
as $$
declare
    v_kind      text;
    v_principal text;
    v_id        uuid;
    v_who       workspace.principals%rowtype;
begin
    if p_caller is null or jsonb_typeof(p_caller) <> 'object' then
        raise exception 'caller is required' using errcode = '22023';
    end if;
    v_kind := p_caller->>'kind';
    if v_kind is null or v_kind not in ('app', 'mcp', 'cli') then
        raise exception 'caller kind must be app, mcp or cli' using errcode = '22023';
    end if;
    v_principal := nullif(btrim(coalesce(p_caller->>'principal', '')), '');

    -- FAIL CLOSED: no principal, unknown, inactive and non-administrator
    -- callers are all refused the same way.
    if v_principal is not null then
        v_id := case v_kind
            when 'app' then (workspace._active_principal_by_email(v_principal)).id
            when 'mcp' then workspace._principal_id_for_oauth_subject(v_principal)
            when 'cli' then workspace._principal_id_for_token_hash(
                encode(sha256(convert_to(v_principal, 'UTF8')), 'hex'))
        end;
    end if;
    if v_id is not null then
        select * into v_who from workspace.principals p where p.id = v_id;
    end if;
    if v_who.id is null or v_who.active is not true or v_who.role is distinct from 'administrator'
       or v_who.email is null then
        raise exception 'administrators only' using errcode = '42501';
    end if;
    return v_who;
end;
$$;

comment on function workspace._caller_admin(jsonb) is
    'Internal: the active administrator behind {kind, principal} (app = Access email, '
    'mcp = OAuth subject, cli = own bearer token, hashed here), or 42501.';

-- ── Page delete / restore steps ─────────────────────────────────────────────

create or replace function workspace._admin_page_row(p_args jsonb)
returns workspace.pages
language plpgsql
stable
set search_path = workspace, pg_temp
as $$
declare
    v_page workspace.pages%rowtype;
begin
    select * into v_page from workspace.pages p where p.id = (p_args->>'page_id')::uuid;
    if v_page.id is null then
        raise exception 'no page with that id' using errcode = '22023';
    end if;
    return v_page;
end;
$$;

create or replace function workspace._admin_do_page_delete(
    p_who workspace.principals, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_page workspace.pages%rowtype := workspace._admin_page_row(p_args);
begin
    if v_page.deleted_at is not null then
        raise exception 'that page is already deleted' using errcode = 'KB001';
    end if;
    if p_apply then
        update workspace.pages p set deleted_at = now() where p.id = v_page.id;
    end if;
    return jsonb_build_object(
        'text', format('Delete the page "%s" (%s). It is hidden from every read and search, '
                       'and can be restored.', v_page.title, v_page.key),
        'audit', jsonb_build_object('page_id', v_page.id, 'key', v_page.key,
                                    'caller_kind', p_args->>'caller_kind'));
end;
$$;

create or replace function workspace._admin_do_page_restore(
    p_who workspace.principals, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_page workspace.pages%rowtype := workspace._admin_page_row(p_args);
begin
    if v_page.deleted_at is null then
        raise exception 'that page is not deleted' using errcode = 'KB001';
    end if;
    if exists (select 1 from workspace.pages p
               where p.owner_principal_id = v_page.owner_principal_id
                 and p.key = v_page.key
                 and p.topics = v_page.topics
                 and p.deleted_at is null
                 and p.id <> v_page.id) then
        raise exception 'another live page already holds the key %; delete or merge it first', v_page.key
            using errcode = 'KB001';
    end if;
    if p_apply then
        update workspace.pages p set deleted_at = null where p.id = v_page.id;
    end if;
    return jsonb_build_object(
        'text', format('Restore the page "%s" (%s), deleted %s.',
                       v_page.title, v_page.key, to_char(v_page.deleted_at, 'YYYY-MM-DD HH24:MI')),
        'audit', jsonb_build_object('page_id', v_page.id, 'key', v_page.key,
                                    'caller_kind', p_args->>'caller_kind'));
end;
$$;

-- _admin_run as in 0089, plus the page steps.
create or replace function workspace._admin_run(
    p_who workspace.principals, p_action text, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
begin
    case p_action
        when 'person_add'        then return workspace._admin_do_person_add(p_who, p_args, p_apply);
        when 'grant'             then return workspace._admin_do_grant(p_who, p_args, p_apply);
        when 'revoke'            then return workspace._admin_do_revoke(p_who, p_args, p_apply);
        when 'person_deactivate' then return workspace._admin_do_person_deactivate(p_who, p_args, p_apply);
        when 'person_reactivate' then return workspace._admin_do_person_reactivate(p_who, p_args, p_apply);
        when 'topic_merge'       then return workspace._admin_do_topic_merge(p_who, p_args, p_apply);
        when 'page_delete'       then return workspace._admin_do_page_delete(p_who, p_args, p_apply);
        when 'page_restore'      then return workspace._admin_do_page_restore(p_who, p_args, p_apply);
        else raise exception 'unknown admin action' using errcode = '22023';
    end case;
end;
$$;

-- ── Public surface ──────────────────────────────────────────────────────────

-- The arguments a code is bound to: the page and the caller's kind.
create or replace function workspace._repair_args(p_caller jsonb, p_page_id uuid)
returns jsonb
language sql
immutable
set search_path = workspace, pg_temp
as $$
    select jsonb_build_object('page_id', p_page_id, 'caller_kind', p_caller->>'kind');
$$;

create or replace function workspace.admin_page_delete_preview(p_caller jsonb, p_page_id uuid)
returns jsonb language plpgsql security definer set search_path = workspace, pg_temp
as $$
begin
    return workspace._admin_preview((workspace._caller_admin(p_caller)).email, 'page_delete',
                                    workspace._repair_args(p_caller, p_page_id));
end;
$$;

create or replace function workspace.admin_page_delete_apply(p_caller jsonb, p_page_id uuid, p_code text)
returns jsonb language plpgsql security definer set search_path = workspace, pg_temp
as $$
begin
    return workspace._admin_apply((workspace._caller_admin(p_caller)).email, 'page_delete',
                                  workspace._repair_args(p_caller, p_page_id), p_code);
end;
$$;

create or replace function workspace.admin_page_restore_preview(p_caller jsonb, p_page_id uuid)
returns jsonb language plpgsql security definer set search_path = workspace, pg_temp
as $$
begin
    return workspace._admin_preview((workspace._caller_admin(p_caller)).email, 'page_restore',
                                    workspace._repair_args(p_caller, p_page_id));
end;
$$;

create or replace function workspace.admin_page_restore_apply(p_caller jsonb, p_page_id uuid, p_code text)
returns jsonb language plpgsql security definer set search_path = workspace, pg_temp
as $$
begin
    return workspace._admin_apply((workspace._caller_admin(p_caller)).email, 'page_restore',
                                  workspace._repair_args(p_caller, p_page_id), p_code);
end;
$$;

-- ── Grants ──────────────────────────────────────────────────────────────────

-- Internal helpers: no role may run them.
revoke all on function workspace._caller_admin(jsonb) from public, anon, authenticated;
revoke all on function workspace._admin_page_row(jsonb) from public, anon, authenticated;
revoke all on function workspace._admin_do_page_delete(workspace.principals, jsonb, boolean) from public, anon, authenticated;
revoke all on function workspace._admin_do_page_restore(workspace.principals, jsonb, boolean) from public, anon, authenticated;
revoke all on function workspace._admin_run(workspace.principals, text, jsonb, boolean) from public, anon, authenticated;
revoke all on function workspace._repair_args(jsonb, uuid) from public, anon, authenticated;

-- kb_engine only: it serves the app, MCP and (through the Engine, with the
-- person's own token) the CLI. kb_ingest never runs admin functions (0033).
revoke all on function workspace.admin_page_delete_preview(jsonb, uuid) from public, anon, authenticated;
grant execute on function workspace.admin_page_delete_preview(jsonb, uuid) to kb_engine;
revoke all on function workspace.admin_page_delete_apply(jsonb, uuid, text) from public, anon, authenticated;
grant execute on function workspace.admin_page_delete_apply(jsonb, uuid, text) to kb_engine;
revoke all on function workspace.admin_page_restore_preview(jsonb, uuid) from public, anon, authenticated;
grant execute on function workspace.admin_page_restore_preview(jsonb, uuid) to kb_engine;
revoke all on function workspace.admin_page_restore_apply(jsonb, uuid, text) from public, anon, authenticated;
grant execute on function workspace.admin_page_restore_apply(jsonb, uuid, text) to kb_engine;

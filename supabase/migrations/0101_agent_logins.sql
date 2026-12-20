-- 0101_agent_logins.sql
--
-- Phase 1b, slice a: agent logins.
--
-- A software agent (a Hermes agent, an Archon run) reaches /mcp with a
-- Cloudflare Access SERVICE TOKEN, which carries no email: only its client id
-- (the `common_name` claim). It is a principal of kind 'agent':
--
--   * oauth_subject = 'cfst:<client id>', so every existing read path (search,
--     pages, documents) works for it unchanged, through its topic grants;
--   * email = '<handle>@agent.invalid': never a real address, never a sign-in;
--   * always a reader: it can never be a reviewer or an administrator;
--   * it starts with NO topics. The owner grants topics with the person tools
--     (admin_grant_*), and revokes it with admin_person_deactivate_*;
--   * it can never own a page, a source item or a source account: a guard on
--     those tables refuses the row (KB001), whatever function writes it.
--     Candidates and contact suggestions hang off a source account, so they
--     are covered too. (An agent may still report an issue: issues have no
--     owner and hold only its own words.)
--   * it always keeps its 'cfst:' subject, so claim_oauth_subject (which
--     pins only a row with no subject) can never hand it to a person.
--
--   admin_agent_add_preview / _apply   add one (two steps, an administrator)
--   agent_for_client_id                the Engine maps a client id to an
--                                      ACTIVE agent (never a person)
--
-- Error codes as in 0033: 22023 bad argument, 42501 not allowed, KB001
-- refused by a guard, KB002 code not valid.

alter table workspace.principals
    add column if not exists kind text not null default 'person';

do $$
begin
    if not exists (select 1 from pg_constraint where conname = 'principals_kind_values') then
        alter table workspace.principals
            add constraint principals_kind_values check (kind in ('person', 'agent'));
    end if;
    if not exists (select 1 from pg_constraint where conname = 'principals_agent_reader') then
        alter table workspace.principals
            add constraint principals_agent_reader check (kind = 'person' or role = 'reader');
    end if;
    if not exists (select 1 from pg_constraint where conname = 'principals_agent_subject') then
        alter table workspace.principals
            add constraint principals_agent_subject
            check (kind = 'person' or (oauth_subject is not null and oauth_subject like 'cfst:%'));
    end if;
end $$;

comment on column workspace.principals.kind is
    'person: signs in with email. agent: a Cloudflare Access service token (oauth_subject cfst:<client id>); always a reader; never owns pages or source items.';


-- ── The guard: an agent owns nothing ────────────────────────────────────────

create or replace function workspace._refuse_agent_owner()
returns trigger
language plpgsql
set search_path = workspace, pg_temp
as $$
begin
    if exists (select 1 from workspace.principals p
               where p.id = new.owner_principal_id and p.kind = 'agent') then
        raise exception 'an agent login cannot own pages, source items or source accounts' using errcode = 'KB001';
    end if;
    return new;
end;
$$;

drop trigger if exists pages_refuse_agent_owner on workspace.pages;
create trigger pages_refuse_agent_owner
    before insert or update of owner_principal_id on workspace.pages
    for each row execute function workspace._refuse_agent_owner();

drop trigger if exists source_items_refuse_agent_owner on workspace.source_items;
create trigger source_items_refuse_agent_owner
    before insert or update of owner_principal_id on workspace.source_items
    for each row execute function workspace._refuse_agent_owner();

drop trigger if exists source_accounts_refuse_agent_owner on workspace.source_accounts;
create trigger source_accounts_refuse_agent_owner
    before insert or update of owner_principal_id on workspace.source_accounts
    for each row execute function workspace._refuse_agent_owner();


-- ── Add one ─────────────────────────────────────────────────────────────────

create or replace function workspace._admin_do_agent_add(
    p_who workspace.principals, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_handle text := p_args->>'handle';
    v_name   text := btrim(coalesce(p_args->>'display_name', ''));
    v_client text := p_args->>'client_id';
    v_sub    text;
    v_email  text;
begin
    if v_handle is null or v_handle !~ '^[a-z][a-z0-9-]{1,39}$' then
        raise exception 'handle must be 2 to 40 lowercase letters, digits or dashes' using errcode = '22023';
    end if;
    if length(v_name) < 1 or length(v_name) > 120 or v_name ~ '[[:cntrl:]]' then
        raise exception 'display name must be 1 to 120 characters' using errcode = '22023';
    end if;
    if v_client is null or v_client !~ '^[A-Za-z0-9]{16,64}\.access$' then
        raise exception 'that is not a Cloudflare service token client id (it ends in .access)' using errcode = '22023';
    end if;
    v_sub := 'cfst:' || v_client;
    v_email := v_handle || '@agent.invalid';
    if exists (select 1 from workspace.principals p where p.oauth_subject = v_sub) then
        raise exception 'that service token already belongs to an agent' using errcode = '22023';
    end if;
    if exists (select 1 from workspace.principals p where p.handle = v_handle or lower(p.email) = v_email) then
        raise exception 'that handle is taken' using errcode = '22023';
    end if;

    if p_apply then
        insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, kind)
        values (v_handle, v_name, 'reader', v_email, true, v_sub, 'agent');
    end if;

    return jsonb_build_object(
        'text', format('Add the agent login "%s" (%s) for the service token %s. It can search and read '
                       || 'only the topics you grant it, starting with no topics, and it can never '
                       || 'write pages or source items. Grant topics to %s; revoke it by deactivating %s.',
                       v_handle, v_name, v_client, v_email, v_email),
        'audit', jsonb_build_object('handle', v_handle, 'caller_kind', p_args->>'caller_kind'));
end;
$$;


-- _admin_run as in 0099, plus agent_add.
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
        when 'item_recurate'     then return workspace._admin_do_item_rebuild(p_who, p_args, p_apply);
        when 'meeting_refetch'   then return workspace._admin_do_meeting_rebuild(p_who, p_args, p_apply);
        when 'page_rule_add'     then return workspace._admin_do_page_rule_add(p_who, p_args, p_apply);
        when 'page_rule_delete'  then return workspace._admin_do_page_rule_delete(p_who, p_args, p_apply);
        when 'agent_add'         then return workspace._admin_do_agent_add(p_who, p_args, p_apply);
        else raise exception 'unknown admin action' using errcode = '22023';
    end case;
end;
$$;

create or replace function workspace._agent_args(p_caller jsonb, p_handle text, p_name text, p_client text)
returns jsonb language sql immutable
as $$
    select jsonb_build_object('handle', btrim(p_handle), 'display_name', btrim(coalesce(p_name, '')),
                              'client_id', btrim(p_client), 'caller_kind', p_caller->>'kind');
$$;

create or replace function workspace.admin_agent_add_preview(
    p_caller jsonb, p_handle text, p_display_name text, p_client_id text
)
returns jsonb language plpgsql security definer set search_path = workspace, pg_temp
as $$
begin
    return workspace._admin_preview((workspace._caller_admin(p_caller)).email, 'agent_add',
        workspace._agent_args(p_caller, p_handle, p_display_name, p_client_id));
end;
$$;

create or replace function workspace.admin_agent_add_apply(
    p_caller jsonb, p_handle text, p_display_name text, p_client_id text, p_code text
)
returns jsonb language plpgsql security definer set search_path = workspace, pg_temp
as $$
begin
    return workspace._admin_apply((workspace._caller_admin(p_caller)).email, 'agent_add',
        workspace._agent_args(p_caller, p_handle, p_display_name, p_client_id), p_code);
end;
$$;


-- ── The Engine's lookup ─────────────────────────────────────────────────────

create or replace function workspace.agent_for_client_id(p_client_id text)
returns table (sub text, email text)
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$
    select p.oauth_subject, p.email
    from workspace.principals p
    where p_client_id is not null
      and p.kind = 'agent'
      and p.active is true
      and p.oauth_subject = 'cfst:' || p_client_id;
$$;

revoke all on function workspace._refuse_agent_owner() from public, anon, authenticated;
revoke all on function workspace._admin_do_agent_add(workspace.principals, jsonb, boolean) from public, anon, authenticated;
revoke all on function workspace._agent_args(jsonb, text, text, text) from public, anon, authenticated;
revoke all on function workspace.agent_for_client_id(text) from public, anon, authenticated;
grant execute on function workspace.agent_for_client_id(text) to kb_engine;
revoke all on function workspace.admin_agent_add_preview(jsonb, text, text, text) from public, anon, authenticated;
revoke all on function workspace.admin_agent_add_apply(jsonb, text, text, text, text) from public, anon, authenticated;
grant execute on function workspace.admin_agent_add_preview(jsonb, text, text, text) to kb_engine;
grant execute on function workspace.admin_agent_add_apply(jsonb, text, text, text, text) to kb_engine;


-- ROLLBACK -------------------------------------------------------------------
-- drop function if exists workspace.admin_agent_add_apply(jsonb, text, text, text, text);
-- drop function if exists workspace.admin_agent_add_preview(jsonb, text, text, text);
-- drop function if exists workspace.agent_for_client_id(text);
-- drop function if exists workspace._agent_args(jsonb, text, text, text);
-- (restore _admin_run from 0099), then:
-- drop function if exists workspace._admin_do_agent_add(workspace.principals, jsonb, boolean);
-- drop trigger if exists source_accounts_refuse_agent_owner on workspace.source_accounts;
-- drop trigger if exists source_items_refuse_agent_owner on workspace.source_items;
-- drop trigger if exists pages_refuse_agent_owner on workspace.pages;
-- drop function if exists workspace._refuse_agent_owner();
-- delete from workspace.principals where kind = 'agent';
-- alter table workspace.principals drop constraint if exists principals_agent_subject;
-- alter table workspace.principals drop constraint if exists principals_agent_reader;
-- alter table workspace.principals drop constraint if exists principals_kind_values;
-- alter table workspace.principals drop column if exists kind;

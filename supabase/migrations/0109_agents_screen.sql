-- 0109_agents_screen.sql
--
-- The Agents screen (Settings > Agents, brief 9) and two support-role fixes.
--
--   principals.added_by       the administrator who added an agent ("answers
--                             for it"). Agents added before this migration
--                             are filled in from the event log when it holds
--                             the addition, else stay unknown.
--   agent_for_client_id       as 0101, plus one cheap write: last_used_at is
--                             set when the Engine accepts the agent's token,
--                             at most once per agent per 5 minutes (the check
--                             is in the UPDATE itself). Same result, same
--                             grant. An inactive agent still gets no row.
--   app_agents_list(email)    administrators: every agent, what it may read
--                             (topic labels), whether it is on, when it was
--                             added and by whom, when it last called. Of the
--                             client id only the last 6 characters before
--                             ".access"; never a secret (the Engine holds none).
--   app_agent_set_active(email, handle, on)
--                             switch an agent off or on in one step. Reversible
--                             and it keeps the agent's topics, so it needs no
--                             preview. Agents only; a person is refused. Logged
--                             as admin.agent_switch like other admin changes.
--
-- Switching off sets principals.active = false, which is exactly what
-- agent_for_client_id (0101) and every read path test, so the agent's very
-- next call is refused. The person deactivate and reactivate functions are
-- NOT reused: they ask for a preview and a code, the person reactivation also
-- clears a person's token and talks about sign-in, none of which fits an agent.
--
-- SUPPORT ROLE (0036, 0108). On PostgreSQL 16 and later the role that creates
-- kb_support is made a member of it, and that member can log in, so the
-- status page's "care plan on" check (_status_issues, 0041) read true on a
-- fresh database. Removing the membership is not possible from here when the
-- database's own admin made it (a hosted project: "permission denied to
-- revoke privileges granted by role ..."), so the check is made exact
-- instead: a support login is one `qbe support enable` made, and those are
-- always named kb_support_<name>. Nothing is granted or revoked; on
-- PostgreSQL 15 the answer is the same as before.

alter table workspace.principals
    add column if not exists added_by uuid references workspace.principals (id) on delete set null;

comment on column workspace.principals.added_by is
    'The administrator who added this agent login (shown as "answers for it"). Null: a person, or unknown.';

update workspace.principals p
set added_by = a.id
from workspace.events e
join workspace.principals a on a.handle = e.attrs ->> 'actor'
where p.kind = 'agent' and p.added_by is null
  and e.event = 'admin.agent_add' and e.attrs ->> 'handle' = p.handle;

-- ── add one: the same checks as 0101, now remembering who ───────────────────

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
        insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, kind, added_by)
        values (v_handle, v_name, 'reader', v_email, true, v_sub, 'agent', p_who.id);
    end if;

    return jsonb_build_object(
        'text', format('Add the agent login "%s" (%s) for the service token %s. It can search and read '
                       || 'only the topics you grant it, starting with no topics, and it can never '
                       || 'write pages or source items. Grant topics to %s; revoke it by deactivating %s.',
                       v_handle, v_name, v_client, v_email, v_email),
        'audit', jsonb_build_object('handle', v_handle, 'caller_kind', p_args->>'caller_kind'));
end;
$$;

-- ── the Engine's lookup, with the last-used time ────────────────────────────

create or replace function workspace.agent_for_client_id(p_client_id text)
returns table (sub text, email text)
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
#variable_conflict use_column
begin
    -- One write per agent per 5 minutes, decided by the UPDATE itself.
    update workspace.principals p
    set last_used_at = now()
    where p_client_id is not null
      and p.kind = 'agent'
      and p.active is true
      and p.oauth_subject = 'cfst:' || p_client_id
      and (p.last_used_at is null or p.last_used_at < now() - interval '5 minutes');

    return query
    select p.oauth_subject, p.email
    from workspace.principals p
    where p_client_id is not null
      and p.kind = 'agent'
      and p.active is true
      and p.oauth_subject = 'cfst:' || p_client_id;
end;
$$;

-- ── the list ────────────────────────────────────────────────────────────────

create or replace function workspace.app_agents_list(p_email text)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
begin
    perform workspace._admin_require(p_email);
    return coalesce((
        select jsonb_agg(jsonb_build_object(
            'handle', a.handle,
            'name', a.display_name,
            'client_tail', right(regexp_replace(substr(a.oauth_subject, 6), '\.access$', ''), 6),
            'active', a.active,
            'added_at', a.created_at,
            'added_by', (select b.display_name from workspace.principals b where b.id = a.added_by),
            'last_used_at', a.last_used_at,
            'topics', coalesce((
                select jsonb_agg(d.label order by d.label)
                from workspace.access_grants g
                join workspace.domains d on d.domain = g.domain
                where g.principal_id = a.id), '[]'::jsonb))
            order by a.active desc, lower(a.display_name), a.handle)
        from workspace.principals a
        where a.kind = 'agent'), '[]'::jsonb);
end;
$$;

-- ── switch off, switch on ───────────────────────────────────────────────────

create or replace function workspace.app_agent_set_active(p_email text, p_handle text, p_active boolean)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who   workspace.principals%rowtype;
    v_agent workspace.principals%rowtype;
begin
    v_who := workspace._admin_require(p_email);
    if p_active is null then
        raise exception 'say whether to switch it on or off' using errcode = '22023';
    end if;
    select * into v_agent from workspace.principals p where p.handle = p_handle and p.kind = 'agent';
    if not found then
        raise exception 'there is no agent with that handle' using errcode = 'P0002';
    end if;
    if v_agent.active is distinct from p_active then
        update workspace.principals set active = p_active where id = v_agent.id;
        insert into workspace.events (service, component, event, level, status, attrs)
        values ('kb-engine', 'admin', 'admin.agent_switch', 'info', 'ok',
                jsonb_build_object('target', v_agent.handle, 'active', p_active, 'actor', v_who.handle));
    end if;
    return jsonb_build_object('handle', v_agent.handle, 'active', p_active,
                              'changed', v_agent.active is distinct from p_active);
end;
$$;

revoke all on function workspace.app_agents_list(text) from public, anon, authenticated;
revoke all on function workspace.app_agent_set_active(text, text, boolean) from public, anon, authenticated;
revoke all on function workspace._admin_do_agent_add(workspace.principals, jsonb, boolean) from public, anon, authenticated;
revoke all on function workspace.agent_for_client_id(text) from public, anon, authenticated;
grant execute on function workspace.app_agents_list(text) to kb_engine;
grant execute on function workspace.app_agent_set_active(text, text, boolean) to kb_engine;
grant execute on function workspace.agent_for_client_id(text) to kb_engine;

-- ── status page: the care plan is on only for a real support login ────────

create or replace function workspace._status_issues()
returns jsonb
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$
    select jsonb_build_object(
        'open', coalesce((
            select jsonb_agg(jsonb_build_object(
                'category', i.category, 'source', i.source, 'title', i.title,
                'status', i.status, 'opened_at', i.opened_at,
                'occurrences', i.occurrences, 'has_card', i.card_id is not null)
                order by i.opened_at desc)
            from workspace.issues i
            where i.status <> 'closed'), '[]'::jsonb),
        'fixed_last_30_days', (
            select count(*) from workspace.issues i
            where i.status = 'closed'
              and i.closed_at > now() - interval '30 days'),
        'care_plan_enabled', exists (
            select 1
            from pg_catalog.pg_auth_members m
            join pg_catalog.pg_roles g on g.oid = m.roleid
            join pg_catalog.pg_roles r on r.oid = m.member
            where g.rolname = 'kb_support'
              and r.rolcanlogin
              and r.rolname ~ '^kb_support_[a-z0-9_]+$')
    );
$$;

revoke all on function workspace._status_issues() from public;
revoke all on function workspace._status_issues() from anon, authenticated;


-- ROLLBACK ------------------------------------------------------------------
-- revoke execute on function workspace.app_agent_set_active(text, text, boolean) from kb_engine;
-- drop function if exists workspace.app_agent_set_active(text, text, boolean);
-- drop function if exists workspace.app_agents_list(text);
-- (restore agent_for_client_id and _admin_do_agent_add from 0101), then:
-- alter table workspace.principals drop column if exists added_by;

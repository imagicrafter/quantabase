-- 0108_support_views.sql
--
-- What a support login can see about an Engine, and still never read what is in
-- it. kb_support (0036) read one view, v_support_inbox. This adds four more,
-- all read only, and one small write:
--
--   v_support_tickets   one row per pipeline ticket (0072): ref, step, kind,
--                       status, times, how many notes. No title, no text.
--   v_support_health    one row per part of the Engine: name, up or down, a
--                       fixed code, how many things are wrong, when last seen.
--   v_support_version   one row: migrations applied and the latest, the commit
--                       the Engine last reported, the last page backup (status
--                       and time) and whether the budget pause is on.
--   v_support_ledger    cost by day and by model against the budget.
--   support_ticket_note(ref, text)
--                       add a note to a ticket. The role can write one and can
--                       never read one back (notes may quote content).
--
-- THE RULE. Ids, codes, counts, times and money only. A column that a person
-- or a model may have written (a title, a subject, a file name, a name, an
-- address, a key, a topic, an error message, free text) is not in any view:
-- it is left out, not "cleaned". Columns left out on purpose:
--   tickets   title, what_happened, what_to_do, link, dedupe_key, closed_by,
--             and every note
--   health    connectors' last_error, the timer's job messages, any title
--   version   the backup repository name, branch, last commit and last error
--   ledger    prompts, item ids, run ids, the error text of a run
--
-- WHY THE VIEWS CANNOT REACH THE TABLES. Each view runs with its owner's
-- rights (security_invoker = false, written out so a change of default never
-- decides it), so kb_support needs no grant on any table. Functions are the
-- exception: PostgreSQL checks EXECUTE for a function called inside a view
-- against the person reading it. So the views call no function the role may
-- not run, and the one helper they do need (_support_migrations, which returns
-- a count and a four digit number) is granted to the role below. A view shows only
-- the columns it names. security_barrier stops a function the caller writes
-- from being pushed below the view and seeing rows the view filters. The
-- migration ledger (kbe_migrations) may not exist, so it is read by a small
-- internal function that checks first. Behaviour is the same on PostgreSQL 15
-- and 17: the options are older than both, and nothing here creates a role
-- (since 16 the role that creates one is made a member of it; 0036 created
-- kb_support and this migration does not touch that).

-- ── the migration ledger, read safely ───────────────────────────────────────

create or replace function workspace._support_migrations()
returns table (applied integer, latest text)
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
begin
    -- Unqualified on purpose: the tracking table lives in the Engine's schema,
    -- which is first on the search path above. A database set up by hand has none.
    if to_regclass('kbe_migrations') is null then
        return query select null::integer, null::text;
        return;
    end if;
    return query execute
        'select count(*)::integer, '
        || 'case when max(filename) ~ ''^[0-9]{4}_'' then left(max(filename), 4) end '
        || 'from kbe_migrations';
end;
$$;

revoke all on function workspace._support_migrations() from public;
revoke all on function workspace._support_migrations() from anon, authenticated;

-- ── tickets ─────────────────────────────────────────────────────────────────

create or replace view workspace.v_support_tickets
    with (security_invoker = false, security_barrier = true) as
    select t.ref, t.step, t.kind, t.status,
           t.opened_at, t.last_seen_at, t.cleared_at, t.closed_at,
           (select count(*) from workspace.pipeline_ticket_notes n where n.ticket_id = t.id)::integer
               as note_count
    from workspace.pipeline_tickets t;

-- ── health ──────────────────────────────────────────────────────────────────
-- state is 'up', 'down' or 'unknown'. code is one of: ok, failing, never_ran,
-- last_run_failed, run_stuck, no_runs, off, config_rejected, open_issues,
-- open_tickets. problems counts what is wrong (0 when up).

create or replace view workspace.v_support_health
    with (security_invoker = false, security_barrier = true) as
    select 'connector:' || c.source as part,
           case when c.last_run_at is null then 'unknown'
                when c.consecutive_failures > 0 then 'down' else 'up' end as state,
           case when c.last_run_at is null then 'never_ran'
                when c.consecutive_failures > 0 then 'failing' else 'ok' end as code,
           c.consecutive_failures::integer as problems,
           c.last_run_at as last_seen_at
    from workspace.connector_state c
  union all
    select 'curator',
           case when s.stuck then 'down' when l.status is null then 'unknown'
                when l.status = 'failed' then 'down' else 'up' end,
           case when s.stuck then 'run_stuck' when l.status is null then 'no_runs'
                when l.status = 'failed' then 'last_run_failed' else 'ok' end,
           case when s.stuck or l.status = 'failed' then 1 else 0 end,
           l.started_at
    from (select 1) one
    left join lateral (select r.status, r.started_at from workspace.curator_runs r
                       where r.status in ('ok', 'failed')
                       order by r.started_at desc limit 1) l on true
    cross join lateral (select exists (select 1 from workspace.curator_runs r
                                       where r.status = 'running'
                                         and (r.lease_until < now() - interval '5 minutes'
                                              or r.started_at < now() - interval '30 minutes')) as stuck) s
  union all
    select 'backup',
           case when not b.enabled then 'unknown' when b.last_status = 'failed' then 'down' else 'up' end,
           case when not b.enabled then 'off' when b.last_status = 'failed' then 'last_run_failed' else 'ok' end,
           case when b.enabled and b.last_status = 'failed' then 1 else 0 end,
           b.last_finished_at
    from workspace.backup_settings b
  union all
    select 'config',
           case when x.rejected then 'down' else 'up' end,
           case when x.rejected then 'config_rejected' else 'ok' end,
           case when x.rejected then 1 else 0 end,
           e.config_applied_at
    from workspace.engine_settings e
    cross join lateral (select exists (select 1 from workspace.issues i
                                       where i.category = 'config_invalid'
                                         and i.status <> 'closed') as rejected) x
  union all
    select 'issues',
           case when n.open_count > 0 then 'down' else 'up' end,
           case when n.open_count > 0 then 'open_issues' else 'ok' end,
           n.open_count::integer, n.last_seen
    from (select count(*) as open_count, max(i.last_seen_at) as last_seen
          from workspace.issues i where i.status <> 'closed') n
  union all
    select 'tickets',
           case when n.open_count > 0 then 'down' else 'up' end,
           case when n.open_count > 0 then 'open_tickets' else 'ok' end,
           n.open_count::integer, n.last_seen
    from (select count(*) as open_count, max(t.last_seen_at) as last_seen
          from workspace.pipeline_tickets t where t.status = 'open') n;

-- ── version ─────────────────────────────────────────────────────────────────
-- The database knows which migrations it has run, not which files a release
-- ships, so it cannot say how many are pending: compare latest_migration with
-- the release (qbe db migrate --dry-run lists them). engine_commit is the
-- newest commit the pullers reported in the event log, or null.

create or replace view workspace.v_support_version
    with (security_invoker = false, security_barrier = true) as
    select m.applied as migrations_applied,
           m.latest as latest_migration,
           (select e.commit_sha from workspace.events e
            where e.commit_sha ~ '^[0-9a-f]{7,40}$'
            order by e.ts desc limit 1) as engine_commit,
           b.enabled as backup_enabled,
           b.last_status as backup_status,
           b.last_finished_at as backup_last_finished_at,
           b.last_files as backup_last_files,
           -- The rule of _budget_paused() (0104) written out: a function called in a
           -- view is checked against the CALLER, and the role may not run it.
           coalesce((select p.budget_action = 'pause'
                            and coalesce((select sum((r.stats ->> 'usd')::numeric)
                                          from workspace.curator_runs r
                                          where r.started_at >= date_trunc('month', now() at time zone 'utc') at time zone 'utc'
                                            and jsonb_typeof(r.stats -> 'usd') = 'number'), 0)
                                >= p.budget_usd * p.budget_pct / 100.0
                     from workspace.pipeline_settings p where p.id), false) as budget_paused
    from workspace._support_migrations() m
    cross join workspace.backup_settings b;

-- ── ledger ──────────────────────────────────────────────────────────────────
-- The last 90 days of model cost, from the numbers each curator run records
-- under "usd:<model>" and "tokens_in:/tokens_out:<model>". runs counts the
-- runs that used the model that day. The budget and its rule repeat on each
-- row so one read is enough.

create or replace view workspace.v_support_ledger
    with (security_invoker = false, security_barrier = true) as
    select d.day, d.model, d.runs, d.tokens_in, d.tokens_out, d.cost_usd,
           s.budget_usd, s.budget_pct, s.budget_action as budget_rule
    from (
        select (r.started_at at time zone 'utc')::date as day,
               substr(k.key, 5) as model,
               count(*)::integer as runs,
               coalesce(sum(case when jsonb_typeof(r.stats -> ('tokens_in:' || substr(k.key, 5))) = 'number'
                                 then (r.stats ->> ('tokens_in:' || substr(k.key, 5)))::numeric end), 0)::bigint as tokens_in,
               coalesce(sum(case when jsonb_typeof(r.stats -> ('tokens_out:' || substr(k.key, 5))) = 'number'
                                 then (r.stats ->> ('tokens_out:' || substr(k.key, 5)))::numeric end), 0)::bigint as tokens_out,
               round(sum((k.value)::text::numeric), 4) as cost_usd
        from workspace.curator_runs r
        cross join lateral jsonb_each(r.stats) k
        where r.started_at >= now() - interval '90 days'
          and k.key like 'usd:%'
          and jsonb_typeof(k.value) = 'number'
          and substr(k.key, 5) ~ '^[A-Za-z0-9._:/-]{1,80}$'
        group by 1, 2
    ) d
    cross join workspace.pipeline_settings s;

-- ── one write: a note on a ticket ───────────────────────────────────────────

create or replace function workspace.support_ticket_note(p_ref text, p_text text)
returns void
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_id   bigint;
    v_body text := workspace._issue_scrub(p_text, 500);
begin
    if p_ref is null or p_ref !~ '^QB-[0-9]{4,}$' then
        raise exception 'ticket reference is not valid' using errcode = '22023';
    end if;
    if v_body is null then
        raise exception 'a note needs some text' using errcode = '22023';
    end if;
    select t.id into v_id from workspace.pipeline_tickets t where t.ref = p_ref;
    if v_id is null then
        raise exception 'ticket not found' using errcode = 'P0002';
    end if;
    insert into workspace.pipeline_ticket_notes (ticket_id, by, body) values (v_id, 'support', v_body);
end;
$$;

comment on function workspace.support_ticket_note(text, text) is
    'The support login''s one write on tickets: a note, stored as written by "support" '
    '(never as a person), at most 500 characters, emails and link queries removed. Returns nothing.';

-- ── grants: the five relations and the functions, nothing else ──────────────

revoke all on workspace.v_support_tickets, workspace.v_support_health,
              workspace.v_support_version, workspace.v_support_ledger from public;
revoke all on workspace.v_support_tickets, workspace.v_support_health,
              workspace.v_support_version, workspace.v_support_ledger from anon, authenticated;
revoke all on function workspace.support_ticket_note(text, text) from public;
revoke all on function workspace.support_ticket_note(text, text) from anon, authenticated;

do $$
begin
    -- kb_support is made by 0036; skip on a database that never ran it.
    if exists (select 1 from pg_roles where rolname = 'kb_support') then
        grant select on workspace.v_support_tickets, workspace.v_support_health,
                        workspace.v_support_version, workspace.v_support_ledger to kb_support;
        grant execute on function workspace.support_ticket_note(text, text) to kb_support;
        grant execute on function workspace._support_migrations() to kb_support;
    end if;
end $$;


-- VERIFY ------------------------------------------------------------------
-- select count(*) from information_schema.role_table_grants
--  where grantee = 'kb_support';                          -- expect 5
-- select has_table_privilege('kb_support', 'workspace.pipeline_tickets', 'select');  -- false


-- ROLLBACK ------------------------------------------------------------------
-- revoke execute on function workspace._support_migrations() from kb_support;
-- revoke execute on function workspace.support_ticket_note(text, text) from kb_support;
-- drop function if exists workspace.support_ticket_note(text, text);
-- drop view if exists workspace.v_support_ledger, workspace.v_support_version,
--                     workspace.v_support_health, workspace.v_support_tickets;
-- drop function if exists workspace._support_migrations();

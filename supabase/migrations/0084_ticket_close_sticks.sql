-- 0084_ticket_close_sticks.sql
--
-- A closed ticket stays closed for the cause it was about.
--
-- Before: the open-key unique index (0072) only blocks a second OPEN ticket,
-- so when a person closed a ticket whose cause was still there (the same
-- failed run still the latest), the next _tickets_sync opened a fresh copy
-- seconds later. Closing did nothing from the owner's view.
--
-- Now:
--   * curator_failed is keyed on the run ('curator_failed:<run id>'). While
--     runs keep failing, the ONE open ticket moves on to the latest run (its
--     text and last_seen_at refresh); it is cleared only when a run succeeds.
--     Closing it is final for that run; a later failed run opens one new one.
--   * _ticket_raise skips a key whose closed ticket is still "live": closed
--     while its cause was there (cleared_at null) and the cause has not been
--     seen gone since. _ticket_clear now also stamps cleared_at on closed
--     tickets whose cause has gone, so the next time the cause appears it is
--     a new occurrence and gets a new ticket.
--   * the 8-argument _ticket_raise takes p_since, when the newest instance of
--     the cause happened. Newer than the close means a new occurrence.
--   * source_items gets curator_failed_at and flagged_at, stamped by a
--     trigger when an item fails or is held (items fail and are held long
--     after they arrive, so received_at cannot say which failure is new).
--   * _summary_run also returns finished_at.
--
-- The rule per kind (repeats with no close never make a second open ticket:
-- the key stays the same, or moves with the open ticket for curator_failed):
--   curator_failed   key per run id; the open one follows the latest failed run
--   stuck_run        closed until no run is stuck, then a new stuck run opens one
--   timer_failed:job closed until that job's last run is not failed
--   poke_failed      closed until the poke failures drop below the bar
--   budget_warn:YYYY-MM   closed until spending is back under the rule; a new
--                    month is a new key
--   budget_switch:YYYY-MM closed until the switch is undone (Author set back
--                    to Best); switched again, even the same month, opens one
--   reviews_waiting  p_since = newest pending change's created_at
--   items_failed     p_since = newest curator_failed_at (else received_at)
--   summary_failed / index_failed   p_since = that summary run's finished_at
--   held_mail        p_since = newest flagged_at (else received_at)
--   (and for all of these: once the cause is gone, it opens again when it comes back)
--
-- Also a one-time cleanup of tickets made under the old keys (see
-- _tickets_close_dupes_0084 below): an open curator_failed copy of a ticket a
-- person already closed for the same (still latest) failed run is closed by
-- the Engine, and closed tickets the old sync already re-raised stop counting.
--
-- Every function: SECURITY DEFINER, fixed search_path, no grant to anon,
-- authenticated or kb_engine (all internal; callers are unchanged).

-- ── when an item failed, when it was held ──────────────────────────────────
-- An item fails, or is held, long after it arrives, so received_at cannot
-- tell a new failure from an old one. Both are stamped when they happen (on
-- the change, not on a retry that fails the same way). Older rows keep null
-- and fall back to received_at.

alter table workspace.source_items
    add column if not exists curator_failed_at timestamptz,
    add column if not exists flagged_at        timestamptz;

create or replace function workspace._source_items_stamp_0084()
returns trigger
language plpgsql
set search_path = workspace, pg_temp
as $$
begin
    if new.curator_outcome = 'failed'
       and (tg_op = 'INSERT' or old.curator_outcome is distinct from 'failed') then
        new.curator_failed_at := clock_timestamp();
    end if;
    if new.flagged is true and (tg_op = 'INSERT' or old.flagged is not true) then
        new.flagged_at := clock_timestamp();
    end if;
    return new;
end;
$$;

drop trigger if exists source_items_stamp_0084 on workspace.source_items;
create trigger source_items_stamp_0084
    before insert or update of curator_outcome, flagged on workspace.source_items
    for each row execute function workspace._source_items_stamp_0084();

-- ── the latest summary run: 0075's _summary_run, plus finished_at ─────────
-- A run that starts before a close and fails after it is a new occurrence,
-- so summary_failed / index_failed compare the close with when it finished.

create or replace function workspace._summary_run()
returns jsonb
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$
    select jsonb_build_object(
        'started_at', r.started_at,
        'finished_at', coalesce(r.finished_at, r.started_at),
        'summaries', coalesce((r.stats->>'summaries')::numeric, 0),
        'summary_failed', coalesce((r.stats->>'summary_failed')::numeric, 0),
        'index_failed', coalesce((r.stats->>'index_failed')::numeric, 0))
    from workspace.curator_runs r
    where r.status in ('ok', 'failed')
      and (r.stats ? 'summaries' or r.stats ? 'summary_failed' or r.stats ? 'index_failed'
           or r.stats ? 'summary_raced')
    order by r.started_at desc
    limit 1;
$$;

-- ── raise ──────────────────────────────────────────────────────────────────

create or replace function workspace._ticket_raise(
    p_key text, p_kind text, p_step text, p_title text, p_what text, p_todo text, p_link text,
    p_since timestamptz)
returns text
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_ref text;
begin
    update workspace.pipeline_tickets
       set last_seen_at = now(), cleared_at = null,
           what_happened = coalesce(workspace._issue_scrub(p_what, 500), what_happened)
     where dedupe_key = p_key and status = 'open'
     returning ref into v_ref;
    if v_ref is not null then return v_ref; end if;

    -- a person closed this one and its cause has not gone since: stay closed,
    -- unless the newest instance of the cause came after the close
    if exists (select 1 from workspace.pipeline_tickets t
               where t.dedupe_key = p_key and t.status = 'closed' and t.cleared_at is null
                 and (p_since is null or p_since <= t.closed_at)) then
        return null;
    end if;

    insert into workspace.pipeline_tickets
        (step, kind, dedupe_key, title, what_happened, what_to_do, link)
    values (p_step, p_kind, p_key,
            workspace._issue_scrub(p_title, 120),
            coalesce(workspace._issue_scrub(p_what, 500), ''),
            coalesce(workspace._issue_scrub(p_todo, 500), ''),
            p_link)
    on conflict (dedupe_key) where status = 'open' do nothing
    returning ref into v_ref;
    if v_ref is null then
        select ref into v_ref from workspace.pipeline_tickets where dedupe_key = p_key and status = 'open';
    end if;
    return v_ref;
end;
$$;

-- The 7-argument form (0072's signature) for kinds with no instance time.
create or replace function workspace._ticket_raise(
    p_key text, p_kind text, p_step text, p_title text, p_what text, p_todo text, p_link text default null)
returns text
language sql
volatile
security definer
set search_path = workspace, pg_temp
as $$
    select workspace._ticket_raise(p_key, p_kind, p_step, p_title, p_what, p_todo, p_link, null::timestamptz);
$$;

-- ── clear ──────────────────────────────────────────────────────────────────
-- 0073's body, plus: closed tickets of this kind (not in p_keep) whose cause
-- was still there when closed now record that it has gone.

create or replace function workspace._ticket_clear(p_kind text, p_keep text[] default '{}')
returns void
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
begin
    update workspace.pipeline_tickets
       set cleared_at = now()
     where kind = p_kind and status = 'closed' and cleared_at is null
       and not (dedupe_key = any (p_keep));
    if workspace._ticket_is_work_item(p_kind) then
        with closed as (
            update workspace.pipeline_tickets
               set status = 'closed', closed_at = now(), closed_by = 'the Engine',
                   cleared_at = coalesce(cleared_at, now())
             where kind = p_kind and status = 'open'
               and not (dedupe_key = any (p_keep))
            returning id)
        insert into workspace.pipeline_ticket_notes (ticket_id, by, body)
        select id, 'the Engine', 'Closed by itself: nothing left waiting.' from closed;
        return;
    end if;
    update workspace.pipeline_tickets
       set cleared_at = now()
     where kind = p_kind and status = 'open' and cleared_at is null
       and not (dedupe_key = any (p_keep));
end;
$$;

-- ── sync: 0075's checks; curator_failed per run, p_since where it exists ────

create or replace function workspace._tickets_sync()
returns void
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_run   record;
    v_s     workspace.pipeline_settings%rowtype;
    v_spent numeric;
    v_month text := to_char(now() at time zone 'utc', 'YYYY-MM');
    v_keep  text[];
    v_held  bigint;
    v_job   jsonb;
    v_key   text;
    v_sum   jsonb;
    v_since timestamptz;
begin
    -- the curator's latest finished run
    select r.id, r.status, r.stats->>'error' as error, r.started_at into v_run
      from workspace.curator_runs r where r.status in ('ok', 'failed')
     order by r.started_at desc limit 1;
    if found and v_run.status = 'failed' then
        v_key := 'curator_failed:' || v_run.id;
        -- runs keep failing: the one open ticket moves on to the latest run,
        -- so there is never more than one while the curator is failing
        update workspace.pipeline_tickets t
           set dedupe_key = v_key
         where t.id = (select o.id from workspace.pipeline_tickets o
                        where o.kind = 'curator_failed' and o.status = 'open' and o.dedupe_key <> v_key
                        order by o.opened_at desc limit 1)
           and not exists (select 1 from workspace.pipeline_tickets o
                           where o.dedupe_key = v_key and o.status = 'open');
        perform workspace._ticket_raise(v_key, 'curator_failed', 'author',
            'The curator''s last run failed',
            'The run that started ' || to_char(v_run.started_at at time zone 'utc', 'YYYY-MM-DD HH24:MI') || ' UTC stopped with an error'
                || coalesce(': ' || v_run.error, '') || '. New mail waits in the Mailroom until a run succeeds.',
            'Open Engine > Pipeline and look at the Engine room details. If the next run (within the hour) also fails, ask Claude for help with this ticket.',
            '/setup/pipeline');
    else
        perform workspace._ticket_clear('curator_failed');
    end if;

    -- a run that stopped renewing its lease
    if exists (select 1 from workspace.curator_runs r where r.status = 'running'
               and (r.lease_until < now() - interval '5 minutes' or r.started_at < now() - interval '30 minutes')) then
        perform workspace._ticket_raise('stuck_run', 'stuck_run', 'mailroom',
            'A curator run looks stuck',
            'A run stopped checking in, so the curator may not pick up new mail.',
            'Usually the next run clears it by itself within the hour. If this stays, restart the Engine service.',
            '/setup/timer');
    else
        perform workspace._ticket_clear('stuck_run');
    end if;

    -- the timer's cron jobs
    v_keep := '{}';
    for v_job in select * from jsonb_array_elements(coalesce(workspace._curator_health()->'jobs', '[]'::jsonb)) loop
        if v_job->>'last_status' = 'failed' then
            v_key := 'timer_failed:' || (v_job->>'name');
            v_keep := v_keep || v_key;
            perform workspace._ticket_raise(v_key, 'timer_failed', 'new_mail_alert',
                'The new mail alert failed',
                'The timer job ' || (v_job->>'name') || ' failed its last run'
                    || coalesce(': ' || split_part(v_job->>'last_message', E'\n', 1), '') || '.',
                'Open Engine > Timer and save it again with the curator on. If it still fails, ask Claude for help with this ticket.',
                '/setup/timer');
        end if;
    end loop;
    perform workspace._ticket_clear('timer_failed', v_keep);

    -- timer pokes that did not reach the Engine (3 or more in 24 hours, the
    -- latest in the last 2 hours)
    v_job := workspace._curator_health()->'pokes_24h';
    if jsonb_typeof(v_job) = 'object'
       and coalesce((v_job->>'failed')::integer, 0) >= 3
       and (v_job->>'last_failure_at')::timestamptz > now() - interval '2 hours' then
        perform workspace._ticket_raise('poke_failed', 'poke_failed', 'new_mail_alert',
            'The new mail alert cannot reach the Engine',
            (v_job->>'failed') || ' of ' || coalesce(v_job->>'total', '?') || ' timer pokes in the last 24 hours did not reach the Engine'
                || coalesce(': ' || split_part(v_job->>'last_error', E'\n', 1), '') || '.',
            'Check the Engine is running and its address on Engine > Timer is right. If it still fails, ask Claude for help with this ticket.',
            '/setup/timer');
    else
        perform workspace._ticket_clear('poke_failed');
    end if;

    -- the budget rule, this month
    select * into v_s from workspace.pipeline_settings where id;
    if found then
        v_spent := workspace._month_spend();
        v_key := 'budget_warn:' || v_month;
        if v_spent >= v_s.budget_usd * v_s.budget_pct / 100.0 then
            perform workspace._ticket_raise(v_key, 'budget_warn', 'author',
                'Spending passed the budget rule',
                'This month the curator has spent $' || to_char(v_spent, 'FM999990.00') || ' of the $'
                    || to_char(v_s.budget_usd, 'FM999990.00') || ' budget (the rule acts at ' || v_s.budget_pct || '%).',
                'Open Engine > Ledger. Raise the budget, or set the Author to Budget on the Pipeline screen.',
                '/setup/ledger');
            perform workspace._ticket_clear('budget_warn', array[v_key]);
        else
            perform workspace._ticket_clear('budget_warn');
        end if;
        v_key := 'budget_switch:' || v_month;
        if v_s.budget_switched_month = date_trunc('month', now() at time zone 'utc')::date
           and exists (select 1 from workspace.curator_settings c where c.id and c.writer_model = 'anthropic-claude-5.5-haiku') then
            perform workspace._ticket_raise(v_key, 'budget_switch', 'author',
                'The budget rule switched the Author to Budget',
                'Spending reached the budget rule, so the Author now writes with the Budget model for the rest of the month.',
                'If that is fine, close this ticket. To switch back, choose Best on the Author card.',
                '/setup/pipeline');
            perform workspace._ticket_clear('budget_switch', array[v_key]);
        else
            perform workspace._ticket_clear('budget_switch');
        end if;
    end if;

    -- changes waiting for a person's yes
    select count(*), max(r.created_at) into v_held, v_since from workspace.curator_reviews r where r.status = 'pending';
    if v_held > 0 then
        perform workspace._ticket_raise('reviews_waiting', 'reviews_waiting', 'publisher',
            'Changes are waiting for your yes',
            v_held || case when v_held = 1 then ' change waits' else ' changes wait' end
                || ' for a person to approve before the Publisher saves it.',
            'Open Changes to approve, read each one, then say yes or no.',
            '/app/reviews', v_since);
    else
        perform workspace._ticket_clear('reviews_waiting');
    end if;

    -- items the curator gave up on (0073)
    select count(*), max(coalesce(s.curator_failed_at, s.received_at)) into v_held, v_since from workspace.source_items s
     where s.deleted_at is null and s.curator_outcome = 'failed';
    if v_held > 0 then
        perform workspace._ticket_raise('items_failed', 'items_failed', 'author',
            'Some items could not be turned into pages',
            v_held || case when v_held = 1 then ' item' else ' items' end
                || ' failed after the curator tried several times, so nothing from them is on a page yet.',
            'Open Engine > Pipeline, then Details for experts, to see each item and its last error. If you are not sure what to do, ask Claude for help with this ticket.',
            '/setup/pipeline', v_since);
    else
        perform workspace._ticket_clear('items_failed');
    end if;

    -- summaries and the search index (0075): the latest run that wrote
    -- summaries. Those pages stay queued and are tried again, so a backlog
    -- alone is never a fault; and once no page waits (the failing ones were
    -- written, deleted or saved again), the cause is gone.
    v_sum := case when exists (select 1 from workspace.pages p
                               where p.deleted_at is null and p.summary_queued_at is not null)
                  then coalesce(workspace._summary_run(), '{}'::jsonb) else '{}'::jsonb end;
    if coalesce((v_sum->>'summary_failed')::numeric, 0) > 0 then
        perform workspace._ticket_raise('summary_failed', 'summary_failed', 'cataloguer',
            'Some page summaries could not be written',
            'The run that started ' || to_char((v_sum->>'started_at')::timestamptz at time zone 'utc', 'YYYY-MM-DD HH24:MI')
                || ' UTC could not write ' || (v_sum->>'summary_failed')
                || case when (v_sum->>'summary_failed')::numeric = 1 then ' summary' else ' summaries' end
                || '. Those pages keep their old summary and are tried again on the next run.',
            'If the next run also fails, open Engine > Pipeline, then Details for experts, to see the summary model. If you are not sure what to do, ask Claude for help with this ticket.',
            '/setup/pipeline', (v_sum->>'finished_at')::timestamptz);
    else
        perform workspace._ticket_clear('summary_failed');
    end if;
    if coalesce((v_sum->>'index_failed')::numeric, 0) > 0 then
        perform workspace._ticket_raise('index_failed', 'index_failed', 'index_clerk',
            'Some pages could not be filed in the search index',
            'The run that started ' || to_char((v_sum->>'started_at')::timestamptz at time zone 'utc', 'YYYY-MM-DD HH24:MI')
                || ' UTC wrote a summary but could not file ' || (v_sum->>'index_failed')
                || case when (v_sum->>'index_failed')::numeric = 1 then ' page' else ' pages' end
                || ' in the search index, so Claude may not find them yet. They are tried again on the next run.',
            'If the next run also fails, the search model may be down: check Engine > Health. If you are not sure what to do, ask Claude for help with this ticket.',
            '/setup/pipeline', (v_sum->>'finished_at')::timestamptz);
    else
        perform workspace._ticket_clear('index_failed');
    end if;

    -- held mail
    select count(*), max(coalesce(s.flagged_at, s.received_at)) into v_held, v_since from workspace.source_items s
     where s.flagged is true and s.released_at is null and s.curated_at is null and s.deleted_at is null;
    if v_held > 0 then
        perform workspace._ticket_raise('held_mail', 'held_mail', 'mailroom',
            'Mail is held for you',
            v_held || case when v_held = 1 then ' item looks' else ' items look' end
                || ' like it was giving orders, so the curator held it and did nothing with it.',
            'Open Held mail, read each item, then release it or discard it.',
            '/app/flagged', v_since);
    else
        perform workspace._ticket_clear('held_mail');
    end if;
end;
$$;


-- ── one-time cleanup ───────────────────────────────────────────────────────
-- Tickets made before 0084 carry the old keys. Safe to run again.
--   1. When the latest finished run failed: a closed 'curator_failed' ticket
--      closed after that run started moves to the run's key. If one did, an
--      open 'curator_failed' ticket is a copy the old sync made after the
--      close: the Engine closes it. Otherwise the open one moves to the run's
--      key, so the next sync sees it again instead of opening another.
--      (When the latest run was ok, an open old-key ticket keeps its key:
--      _ticket_clear works by kind, so it still clears as before.)
--   2. A closed ticket with no cleared_at that has a NEWER ticket with the
--      same key was re-raised by the old sync; the newer one now carries the
--      state, so the old one is marked cleared and never blocks a raise.

create or replace function workspace._tickets_close_dupes_0084()
returns void
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_run    record;
    v_key    text;
    v_closed text;
begin
    select r.id, r.status, r.started_at into v_run
      from workspace.curator_runs r where r.status in ('ok', 'failed')
     order by r.started_at desc limit 1;
    if found and v_run.status = 'failed' then
        v_key := 'curator_failed:' || v_run.id;

        update workspace.pipeline_tickets
           set dedupe_key = v_key
         where dedupe_key = 'curator_failed' and status = 'closed' and closed_at >= v_run.started_at;

        select ref into v_closed from workspace.pipeline_tickets
         where dedupe_key = v_key and status = 'closed' and cleared_at is null
         order by closed_at desc limit 1;

        if v_closed is not null then
            with closed as (
                update workspace.pipeline_tickets
                   set status = 'closed', closed_at = now(), closed_by = 'the Engine', dedupe_key = v_key
                 where kind = 'curator_failed' and status = 'open'
                   and dedupe_key in ('curator_failed', v_key)
                returning id)
            insert into workspace.pipeline_ticket_notes (ticket_id, by, body)
            select id, 'the Engine', 'Closed by itself: a copy of ' || v_closed || ', which was already closed for this run.'
              from closed;
        elsif not exists (select 1 from workspace.pipeline_tickets where dedupe_key = v_key and status = 'open') then
            update workspace.pipeline_tickets
               set dedupe_key = v_key
             where dedupe_key = 'curator_failed' and status = 'open';
        end if;
    end if;

    update workspace.pipeline_tickets t
       set cleared_at = coalesce(t.closed_at, now())
     where t.status = 'closed' and t.cleared_at is null
       and exists (select 1 from workspace.pipeline_tickets n
                   where n.dedupe_key = t.dedupe_key and n.id > t.id);
end;
$$;

select workspace._tickets_close_dupes_0084();

-- ── grants ─────────────────────────────────────────────────────────────────

revoke all on function workspace._ticket_raise(text, text, text, text, text, text, text, timestamptz) from public, anon, authenticated;
revoke all on function workspace._ticket_raise(text, text, text, text, text, text, text) from public, anon, authenticated;
revoke all on function workspace._ticket_clear(text, text[]) from public, anon, authenticated;
revoke all on function workspace._tickets_sync() from public, anon, authenticated;
revoke all on function workspace._tickets_close_dupes_0084() from public, anon, authenticated;
revoke all on function workspace._source_items_stamp_0084() from public, anon, authenticated;
revoke all on function workspace._summary_run() from public, anon, authenticated;

-- VERIFY ------------------------------------------------------------------
-- select dedupe_key, status, cleared_at from workspace.pipeline_tickets
--  where kind = 'curator_failed' order by id desc limit 5;   -- curator_failed:<run id>
--
-- ROLLBACK (by hand) ------------------------------------------------------
-- re-apply 0072's _ticket_raise (7 args), 0073's _ticket_clear and 0075's
--   _tickets_sync and _summary_run;
-- drop trigger source_items_stamp_0084 on workspace.source_items;
-- drop function workspace._source_items_stamp_0084();
-- (the two source_items columns can stay; nothing else reads them)
-- drop function workspace._ticket_raise(text, text, text, text, text, text, text, timestamptz),
--   workspace._tickets_close_dupes_0084();
-- (per-run curator_failed keys can stay; 0075's sync opens 'curator_failed')

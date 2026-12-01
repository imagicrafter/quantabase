-- ticket_kind_matrix_test.sql -- every ticket kind _tickets_sync raises (0084).
-- Run by apply_local.sh as a superuser. One transaction, rolled back.
--
-- For each of the 11 kinds:
--   * the cause repeats (more failures, more syncs) with no close: exactly
--     ONE open ticket
--   * a person closes it and the same cause stays: zero open over N syncs
--   * a new occurrence after the close: exactly ONE new ticket
--
-- Inside one transaction now() does not move, so a close is dated with
-- clock_timestamp() where the test needs "this happened before the close".
-- cron and pg_net are not in the test image: small stand-in tables give
-- _curator_health() its job runs and pokes.

begin;

insert into workspace.principals
    (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('mx-boss', 'Matrix Admin', 'administrator', 'mx-boss@example.com', true, 'sub-mx-boss', 'tok-mx-boss');

create schema if not exists cron;
create table cron.job (jobid bigint, jobname text, schedule text, active boolean);
create table cron.job_run_details (jobid bigint, start_time timestamptz, status text, return_message text);
create schema if not exists net;
create table net._http_response (created timestamptz, timed_out boolean, error_msg text, status_code integer);

-- A time p_ago before now, squeezed into this UTC month (the window
-- _month_start and the ledger use), keeping the order of the times: right
-- after midnight UTC on the 1st, a fixed "1 hour ago" is last month.
create or replace function pg_temp.this_month(p_ago interval) returns timestamptz language sql as $$
    select now() - p_ago * least(1.0, extract(epoch from now() - workspace._month_start()) / 7200.0);
$$;

do $$
declare
    i      integer;
    v_boss uuid;
    v_ref  text;
    v_run  uuid;
    v_a    uuid;
    v_b    uuid;
    v_page uuid;
    v_month date := date_trunc('month', now() at time zone 'utc')::date;
begin
    delete from workspace.pipeline_tickets;
    delete from workspace.curator_runs;
    delete from workspace.curator_reviews;
    update workspace.source_items set flagged = false where flagged is true;
    update workspace.source_items set curator_outcome = null where curator_outcome = 'failed';
    update workspace.pages set summary_queued_at = null where summary_queued_at is not null;
    select id into v_boss from workspace.principals where handle = 'mx-boss';

    -- ── 1 curator_failed ─────────────────────────────────────────────────
    for i in 1..3 loop
        insert into workspace.curator_runs (status, started_at, finished_at, stats)
        values ('failed', now() - interval '3 hours' + i * interval '10 minutes',
                now() - interval '3 hours' + i * interval '10 minutes' + interval '1 minute',
                jsonb_build_object('error', 'boom ' || i));
        perform workspace.curator_tickets_sync();
    end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open') = 1,
        'curator_failed: three failed runs, one open ticket';
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed') = 1,
        'curator_failed: no extra rows while failing';
    assert (select what_happened from workspace.pipeline_tickets where kind = 'curator_failed') like '%boom 3%',
        'curator_failed: says what the latest run did';
    assert (select cleared_at from workspace.pipeline_tickets where kind = 'curator_failed') is null,
        'curator_failed: still needs you while failing';
    select ref into v_ref from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open';
    perform workspace.app_ticket_close('mx-boss@example.com', v_ref, null);
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open') = 0,
        'curator_failed: closed for that run';
    for i in 4..6 loop
        insert into workspace.curator_runs (status, started_at, finished_at, stats)
        values ('failed', now() - interval '3 hours' + i * interval '10 minutes',
                now() - interval '3 hours' + i * interval '10 minutes' + interval '1 minute', '{}');
        perform workspace.curator_tickets_sync();
    end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open') = 1,
        'curator_failed: new failures after close, exactly one new ticket';
    insert into workspace.curator_runs (status, started_at, finished_at, stats)
    values ('ok', now() - interval '1 minute', now(), '{}');
    perform workspace.curator_tickets_sync();
    assert (select cleared_at from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open') is not null,
        'curator_failed: an ok run clears it';

    -- ── 2 stuck_run ──────────────────────────────────────────────────────
    insert into workspace.curator_runs (status, started_at, lease_until)
    values ('running', now() - interval '40 minutes', now() - interval '20 minutes') returning id into v_run;
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'stuck_run' and status = 'open') = 1, 'stuck_run: one';
    select ref into v_ref from workspace.pipeline_tickets where kind = 'stuck_run' and status = 'open';
    perform workspace.app_ticket_close('mx-boss@example.com', v_ref, null);
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'stuck_run' and status = 'open') = 0, 'stuck_run: stays closed';
    update workspace.curator_runs set status = 'failed', finished_at = now() - interval '30 minutes' where id = v_run;
    perform workspace.curator_tickets_sync();
    insert into workspace.curator_runs (status, started_at, lease_until)
    values ('running', now() - interval '40 minutes', now() - interval '20 minutes');
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'stuck_run' and status = 'open') = 1, 'stuck_run: one new';
    delete from workspace.curator_runs where status = 'running';
    perform workspace.curator_tickets_sync();

    -- ── 3 timer_failed ───────────────────────────────────────────────────
    insert into cron.job values (1, 'kbe-curator-tick', '0 * * * *', true);
    for i in 1..3 loop
        insert into cron.job_run_details values (1, now() - interval '3 hours' + i * interval '1 minute', 'failed', 'oops');
        perform workspace.curator_tickets_sync();
    end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'timer_failed' and status = 'open') = 1, 'timer_failed: one';
    select ref into v_ref from workspace.pipeline_tickets where kind = 'timer_failed' and status = 'open';
    perform workspace.app_ticket_close('mx-boss@example.com', v_ref, null);
    insert into cron.job_run_details values (1, now() - interval '2 hours', 'failed', 'oops');
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'timer_failed' and status = 'open') = 0, 'timer_failed: stays closed';
    insert into cron.job_run_details values (1, now() - interval '90 minutes', 'succeeded', null);
    perform workspace.curator_tickets_sync();
    insert into cron.job_run_details values (1, now() - interval '1 hour', 'failed', 'oops');
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'timer_failed' and status = 'open') = 1, 'timer_failed: one new';
    delete from cron.job_run_details;
    delete from cron.job;
    perform workspace.curator_tickets_sync();

    -- ── 4 poke_failed ────────────────────────────────────────────────────
    for i in 1..5 loop
        insert into net._http_response values (now() - interval '1 hour' + i * interval '1 minute', false, 'refused', null);
        perform workspace.curator_tickets_sync();
    end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'poke_failed' and status = 'open') = 1, 'poke_failed: one';
    select ref into v_ref from workspace.pipeline_tickets where kind = 'poke_failed' and status = 'open';
    perform workspace.app_ticket_close('mx-boss@example.com', v_ref, null);
    insert into net._http_response values (now() - interval '1 minute', false, 'refused', null);
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'poke_failed' and status = 'open') = 0, 'poke_failed: stays closed';
    delete from net._http_response;
    perform workspace.curator_tickets_sync();
    for i in 1..3 loop insert into net._http_response values (now() - interval '1 minute', false, 'refused', null); end loop;
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'poke_failed' and status = 'open') = 1, 'poke_failed: one new';
    delete from net._http_response;
    perform workspace.curator_tickets_sync();

    -- ── 5 budget_warn ────────────────────────────────────────────────────
    update workspace.pipeline_settings set budget_usd = 10, budget_pct = 80 where id;
    for i in 1..3 loop
        insert into workspace.curator_runs (status, started_at, finished_at, stats)
        values ('ok', pg_temp.this_month(interval '20 minutes' - i * interval '1 minute'), pg_temp.this_month(interval '19 minutes' - i * interval '1 minute'),
                jsonb_build_object('usd', 3));
        perform workspace.curator_tickets_sync();
    end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'budget_warn' and status = 'open') = 1, 'budget_warn: one';
    select ref into v_ref from workspace.pipeline_tickets where kind = 'budget_warn' and status = 'open';
    perform workspace.app_ticket_close('mx-boss@example.com', v_ref, null);
    insert into workspace.curator_runs (status, started_at, finished_at, stats)
    values ('ok', pg_temp.this_month(interval '10 minutes'), pg_temp.this_month(interval '9 minutes'), jsonb_build_object('usd', 1));
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'budget_warn' and status = 'open') = 0, 'budget_warn: stays closed';
    -- (a new month is a new key: budget_warn:YYYY-MM)
    update workspace.pipeline_settings set budget_usd = 10000 where id;
    perform workspace.curator_tickets_sync();
    update workspace.pipeline_settings set budget_usd = 10 where id;
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'budget_warn' and status = 'open') = 1,
        'budget_warn: under the rule then over again, one new';
    update workspace.pipeline_settings set budget_usd = 10000 where id;
    perform workspace.curator_tickets_sync();

    -- ── 6 budget_switch ──────────────────────────────────────────────────
    update workspace.pipeline_settings set budget_switched_month = v_month where id;
    update workspace.curator_settings set writer_model = 'anthropic-claude-5.5-haiku' where id;
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'budget_switch' and status = 'open') = 1, 'budget_switch: one';
    select ref into v_ref from workspace.pipeline_tickets where kind = 'budget_switch' and status = 'open';
    perform workspace.app_ticket_close('mx-boss@example.com', v_ref, null);
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'budget_switch' and status = 'open') = 0, 'budget_switch: stays closed';
    update workspace.curator_settings set writer_model = 'anthropic-claude-sonnet-5.5' where id;
    perform workspace.curator_tickets_sync();
    update workspace.curator_settings set writer_model = 'anthropic-claude-5.5-haiku' where id;
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'budget_switch' and status = 'open') = 1,
        'budget_switch: undone then switched again, one new';
    update workspace.pipeline_settings set budget_switched_month = null where id;
    perform workspace.curator_tickets_sync();

    -- ── 7 reviews_waiting ────────────────────────────────────────────────
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash, received_at)
    values (v_boss, 'gmail', 'mx-r', 1, 'Mail', 'x', array[]::text[], 'mx-hr', now() - interval '3 hours')
    returning id into v_a;
    for i in 1..3 loop
        insert into workspace.curator_reviews (owner_principal_id, item_id, page_key, kind, proposal, created_at)
        values (v_boss, v_a, 'mx-page-' || i, 'update', '{}', now() - interval '1 hour');
        perform workspace.curator_tickets_sync();
    end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'reviews_waiting' and status = 'open') = 1, 'reviews_waiting: one';
    select ref into v_ref from workspace.pipeline_tickets where kind = 'reviews_waiting' and status = 'open';
    perform workspace.app_ticket_close('mx-boss@example.com', v_ref, null);
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'reviews_waiting' and status = 'open') = 0, 'reviews_waiting: stays closed';
    insert into workspace.curator_reviews (owner_principal_id, item_id, page_key, kind, proposal, created_at)
    values (v_boss, v_a, 'mx-page-new', 'update', '{}', clock_timestamp());
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'reviews_waiting' and status = 'open') = 1, 'reviews_waiting: one new';
    update workspace.curator_reviews set status = 'approved' where status = 'pending';
    perform workspace.curator_tickets_sync();

    -- ── 8 items_failed: items fail long after they arrive ────────────────
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash, received_at)
    values (v_boss, 'gmail', 'mx-fa', 1, 'A', 'x', array[]::text[], 'mx-hfa', now() - interval '3 hours') returning id into v_a;
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash, received_at)
    values (v_boss, 'gmail', 'mx-fb', 1, 'B', 'x', array[]::text[], 'mx-hfb', now() - interval '3 hours') returning id into v_b;
    perform workspace.curator_item_done(v_a, 'failed', null, 'writer timed out');
    for i in 1..3 loop
        perform workspace.curator_item_done(v_a, 'failed', null, 'writer timed out again');
        perform workspace.curator_tickets_sync();
    end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'items_failed' and status = 'open') = 1, 'items_failed: one';
    select ref into v_ref from workspace.pipeline_tickets where kind = 'items_failed' and status = 'open';
    perform workspace.app_ticket_close('mx-boss@example.com', v_ref, null);
    update workspace.pipeline_tickets set closed_at = clock_timestamp() where ref = v_ref;
    perform workspace.curator_item_done(v_a, 'failed', null, 'A again');
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'items_failed' and status = 'open') = 0,
        'items_failed: the same item failing again stays closed';
    perform workspace.curator_item_done(v_b, 'failed', null, 'B broke');
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'items_failed' and status = 'open') = 1,
        'items_failed: a new item failing after the close, one new ticket';
    update workspace.source_items set deleted_at = now() where id in (v_a, v_b);
    perform workspace.curator_tickets_sync();

    -- ── 9 summary_failed and 10 index_failed ─────────────────────────────
    insert into workspace.pages (owner_principal_id, drawer, key, title, body, topics, content_hash, summary_queued_at)
    values (v_boss, 'organisations', 'mx-page', 'Matrix Page', 'x', array['mx'], 'mx-hp', now())
    returning id into v_page;
    for i in 1..3 loop
        insert into workspace.curator_runs (status, started_at, finished_at, stats)
        values ('ok', now() - interval '2 hours' + i * interval '1 minute', now() - interval '2 hours' + i * interval '1 minute' + interval '30 seconds',
                jsonb_build_object('summaries', 1, 'summary_failed', 1, 'index_failed', 1));
        perform workspace.curator_tickets_sync();
    end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'summary_failed' and status = 'open') = 1, 'summary_failed: one';
    assert (select count(*) from workspace.pipeline_tickets where kind = 'index_failed' and status = 'open') = 1, 'index_failed: one';
    select ref into v_ref from workspace.pipeline_tickets where kind = 'summary_failed' and status = 'open';
    perform workspace.app_ticket_close('mx-boss@example.com', v_ref, null);
    select ref into v_ref from workspace.pipeline_tickets where kind = 'index_failed' and status = 'open';
    perform workspace.app_ticket_close('mx-boss@example.com', v_ref, null);
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind in ('summary_failed', 'index_failed') and status = 'open') = 0,
        'summary/index: stay closed for that run';
    -- a run that STARTED before the close and FAILED after it is a new occurrence
    insert into workspace.curator_runs (status, started_at, finished_at, stats)
    values ('ok', now() - interval '1 minute', now() + interval '1 minute',
            jsonb_build_object('summaries', 1, 'summary_failed', 1, 'index_failed', 1));
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'summary_failed' and status = 'open') = 1,
        'summary_failed: run finished after the close, one new';
    assert (select count(*) from workspace.pipeline_tickets where kind = 'index_failed' and status = 'open') = 1,
        'index_failed: run finished after the close, one new';
    update workspace.pages set summary_queued_at = null where id = v_page;
    perform workspace.curator_tickets_sync();

    -- ── 11 held_mail: mail is held long after it arrives ─────────────────
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash, received_at)
    values (v_boss, 'gmail', 'mx-ha', 1, 'A', 'x', array[]::text[], 'mx-hha', now() - interval '3 hours') returning id into v_a;
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash, received_at)
    values (v_boss, 'gmail', 'mx-hb', 1, 'B', 'x', array[]::text[], 'mx-hhb', now() - interval '3 hours') returning id into v_b;
    perform workspace.curator_flag(v_a, 'giving orders');
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'held_mail' and status = 'open') = 1, 'held_mail: one';
    select ref into v_ref from workspace.pipeline_tickets where kind = 'held_mail' and status = 'open';
    perform workspace.app_ticket_close('mx-boss@example.com', v_ref, null);
    update workspace.pipeline_tickets set closed_at = clock_timestamp() where ref = v_ref;
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'held_mail' and status = 'open') = 0, 'held_mail: stays closed';
    perform workspace.curator_flag(v_b, 'giving orders too');
    for i in 1..3 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'held_mail' and status = 'open') = 1,
        'held_mail: newly held after the close, one new ticket';

    -- every open key is unique (the partial index holds)
    assert not exists (select dedupe_key from workspace.pipeline_tickets where status = 'open'
                       group by dedupe_key having count(*) > 1), 'no duplicate open keys';
end;
$$;

rollback;

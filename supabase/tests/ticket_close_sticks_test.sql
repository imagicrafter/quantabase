-- ticket_close_sticks_test.sql -- checks for migration 0084.
-- Run by apply_local.sh as a superuser. One transaction, rolled back.
--
--   * curator_failed: closing it is final for that run; the same failed run
--     never opens a second ticket; a NEW failed run opens a new one
--   * a later ok run still marks the open one "looks fixed"
--   * a fault with no instance (stuck run): stays closed while the cause is
--     still there; once the cause has gone and comes back, a new ticket
--   * a month key (budget switch): closed means closed for that month
--   * a work item (changes waiting): a person's close holds until a NEWER
--     change waits
--   * N syncs in a row: one ticket; after close zero open; fixed -> cleared;
--     a new cause -> exactly one new ticket (curator_failed and held_mail)
--   * the one-time cleanup closes an open duplicate of a closed ticket

begin;

insert into workspace.principals
    (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('cs-boss', 'Close Admin', 'administrator', 'cs-boss@example.com', true, 'sub-cs-boss', 'tok-cs-boss');

do $$
declare
    v_run1  uuid;
    v_run2  uuid;
    v_stuck uuid;
    v_ref   text;
    v_ref2  text;
    v_boss  uuid;
    v_item  uuid;
    i       integer;
    v_month date := date_trunc('month', now() at time zone 'utc')::date;
begin
    delete from workspace.pipeline_tickets;
    delete from workspace.curator_runs;
    delete from workspace.curator_reviews;
    select id into v_boss from workspace.principals where handle = 'cs-boss';

    -- ── curator_failed ─────────────────────────────────────────────────────
    insert into workspace.curator_runs (status, started_at, finished_at, stats)
    values ('failed', now() - interval '10 minutes', now() - interval '9 minutes', '{"error": "service restarted during the run"}')
    returning id into v_run1;
    perform workspace.curator_tickets_sync();
    select ref into v_ref from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open';
    assert v_ref is not null, 'failed run opened a ticket';
    assert (select dedupe_key from workspace.pipeline_tickets where ref = v_ref) = 'curator_failed:' || v_run1,
        'keyed on the run';

    assert workspace.app_ticket_close('cs-boss@example.com', v_ref, 'seen it'), 'owner closed it';
    perform workspace.curator_tickets_sync();
    perform workspace.app_tickets_list('cs-boss@example.com', 'open');
    assert not exists (select 1 from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open'),
        'same failed run: no new ticket after close';
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed') = 1, 'still one ticket';

    -- a new failed run is a new occurrence
    insert into workspace.curator_runs (status, started_at, finished_at, stats)
    values ('failed', now() - interval '5 minutes', now() - interval '4 minutes', '{}')
    returning id into v_run2;
    perform workspace.curator_tickets_sync();
    select ref into v_ref2 from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open';
    assert v_ref2 is not null and v_ref2 <> v_ref, 'new failed run: new ticket';
    perform workspace.curator_tickets_sync();
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open') = 1,
        'no duplicate while open';

    -- an ok run clears it (looks fixed, still open)
    insert into workspace.curator_runs (status, started_at, finished_at, stats)
    values ('ok', now() - interval '1 minute', now(), '{}');
    perform workspace.curator_tickets_sync();
    assert (select status from workspace.pipeline_tickets where ref = v_ref2) = 'open', 'still open';
    assert (select cleared_at from workspace.pipeline_tickets where ref = v_ref2) is not null, 'looks fixed';
    perform workspace.app_ticket_close('cs-boss@example.com', v_ref2, null);

    -- ── stuck_run: no instance id; close holds while the cause stays ───────
    insert into workspace.curator_runs (status, started_at, lease_until)
    values ('running', now() - interval '40 minutes', now() - interval '20 minutes')
    returning id into v_stuck;
    perform workspace.curator_tickets_sync();
    select ref into v_ref from workspace.pipeline_tickets where kind = 'stuck_run' and status = 'open';
    assert v_ref is not null, 'stuck run ticket';
    perform workspace.app_ticket_close('cs-boss@example.com', v_ref, null);
    perform workspace.curator_tickets_sync();
    assert not exists (select 1 from workspace.pipeline_tickets where kind = 'stuck_run' and status = 'open'),
        'stuck: closed stays closed while still stuck';
    -- the cause goes, then comes back: a new ticket
    update workspace.curator_runs set status = 'ok', finished_at = now() where id = v_stuck;
    perform workspace.curator_tickets_sync();
    insert into workspace.curator_runs (status, started_at, lease_until)
    values ('running', now() - interval '40 minutes', now() - interval '20 minutes');
    perform workspace.curator_tickets_sync();
    assert (select count(*) from workspace.pipeline_tickets where kind = 'stuck_run' and status = 'open') = 1,
        'stuck again after it cleared: new ticket';
    delete from workspace.curator_runs where status = 'running';

    -- ── budget_switch: keyed on the month ─────────────────────────────────
    update workspace.pipeline_settings set budget_switched_month = v_month where id;
    update workspace.curator_settings set writer_model = 'anthropic-claude-5.5-haiku' where id;
    perform workspace.curator_tickets_sync();
    select ref into v_ref from workspace.pipeline_tickets where kind = 'budget_switch' and status = 'open';
    assert v_ref is not null, 'budget switch ticket';
    perform workspace.app_ticket_close('cs-boss@example.com', v_ref, null);
    perform workspace.curator_tickets_sync();
    assert not exists (select 1 from workspace.pipeline_tickets where kind = 'budget_switch' and status = 'open'),
        'budget switch: closed for the month';

    -- ── reviews_waiting: a work item; a newer change re-opens ─────────────
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash)
    values (v_boss, 'gmail', 'cs-m1', 1, 'Mail', 'x', array[]::text[], 'cs-h1')
    returning id into v_item;
    insert into workspace.curator_reviews (owner_principal_id, item_id, page_key, kind, proposal, created_at)
    values (v_boss, v_item, 'cs-page', 'update', '{}', now() - interval '1 hour');
    perform workspace.curator_tickets_sync();
    select ref into v_ref from workspace.pipeline_tickets where kind = 'reviews_waiting' and status = 'open';
    assert v_ref is not null, 'reviews ticket';
    perform workspace.app_ticket_close('cs-boss@example.com', v_ref, null);
    perform workspace.curator_tickets_sync();
    assert not exists (select 1 from workspace.pipeline_tickets where kind = 'reviews_waiting' and status = 'open'),
        'reviews: same waiting change does not re-open';
    insert into workspace.curator_reviews (owner_principal_id, item_id, page_key, kind, proposal, created_at)
    values (v_boss, v_item, 'cs-page-2', 'update', '{}', now() + interval '1 second');
    perform workspace.curator_tickets_sync();
    assert exists (select 1 from workspace.pipeline_tickets where kind = 'reviews_waiting' and status = 'open'),
        'reviews: a newer change opens a new ticket';

    -- ── idempotence: N syncs in a row ─────────────────────────────────────
    delete from workspace.pipeline_tickets where kind = 'curator_failed';
    insert into workspace.curator_runs (status, started_at, finished_at, stats)
    values ('failed', now() + interval '10 seconds', now() + interval '20 seconds', '{}')
    returning id into v_run1;
    for i in 1..5 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed') = 1, 'N syncs: one ticket';
    select ref into v_ref from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open';
    perform workspace.app_ticket_close('cs-boss@example.com', v_ref, null);
    for i in 1..5 loop
        perform workspace.curator_tickets_sync();
        perform workspace.app_tickets_list('cs-boss@example.com', 'open');
    end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open') = 0, 'N syncs after close: zero open';
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed') = 1, 'N syncs after close: still one';
    -- the cause is fixed: the closed one records it
    insert into workspace.curator_runs (status, started_at, finished_at, stats)
    values ('ok', now() + interval '30 seconds', now() + interval '40 seconds', '{}');
    for i in 1..5 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select cleared_at from workspace.pipeline_tickets where ref = v_ref) is not null, 'cause fixed: cleared';
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed') = 1, 'nothing new while ok';
    -- a new cause: exactly one new ticket
    insert into workspace.curator_runs (status, started_at, finished_at, stats)
    values ('failed', now() + interval '50 seconds', now() + interval '60 seconds', '{}');
    for i in 1..5 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open') = 1, 'new cause: one new ticket';
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed') = 2, 'two in all';

    -- held mail (a work item, unchanged behaviour): one ticket over N syncs,
    -- closes itself when released, a new hold opens one again
    update workspace.source_items set flagged = false where flagged is true;
    delete from workspace.pipeline_tickets where kind = 'held_mail';
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash, flagged)
    values (v_boss, 'gmail', 'cs-held-1', 1, 'Held', 'x', array[]::text[], 'cs-hh1', true);
    for i in 1..5 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'held_mail') = 1, 'held: one ticket';
    update workspace.source_items set released_at = now() where source_id = 'cs-held-1';
    for i in 1..5 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select closed_by from workspace.pipeline_tickets where kind = 'held_mail') = 'the Engine', 'held: closed itself';
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash, flagged)
    values (v_boss, 'gmail', 'cs-held-2', 1, 'Held', 'x', array[]::text[], 'cs-hh2', true);
    for i in 1..5 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'held_mail' and status = 'open') = 1, 'held again: one new ticket';
    assert (select count(*) from workspace.pipeline_tickets where kind = 'held_mail') = 2, 'held: two in all';
    update workspace.source_items set flagged = false where source_id like 'cs-held-%';
    for i in 1..2 loop perform workspace.curator_tickets_sync(); end loop;

    -- ── the one-time cleanup, run again on purpose (it is idempotent) ─────
    delete from workspace.pipeline_tickets where kind = 'curator_failed';
    insert into workspace.curator_runs (status, started_at, finished_at, stats)
    values ('failed', now() + interval '1 minute', now() + interval '2 minutes', '{}')
    returning id into v_run1;
    insert into workspace.pipeline_tickets (step, kind, dedupe_key, title, what_happened, what_to_do,
                                            status, closed_at, closed_by)
    values ('author', 'curator_failed', 'curator_failed', 'old', 'x', 'y', 'closed', now() + interval '3 minutes', 'cs-boss@example.com');
    insert into workspace.pipeline_tickets (step, kind, dedupe_key, title, what_happened, what_to_do, opened_at)
    values ('author', 'curator_failed', 'curator_failed', 'dup', 'x', 'y', now() + interval '4 minutes')
    returning ref into v_ref;
    perform workspace._tickets_close_dupes_0084();
    assert (select status from workspace.pipeline_tickets where ref = v_ref) = 'closed', 'duplicate closed';
    assert (select closed_by from workspace.pipeline_tickets where ref = v_ref) = 'the Engine', 'closed by the Engine';
    perform workspace.curator_tickets_sync();
    assert not exists (select 1 from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open'),
        'after cleanup the same run stays closed';
    assert not has_function_privilege('kb_engine', 'workspace._tickets_close_dupes_0084()', 'execute'), 'internal';
end;
$$;

rollback;

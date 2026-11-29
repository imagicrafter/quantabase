do $$
declare
    v_r2  uuid := (select id from workspace.curator_runs where stats->>'tag' = 'r2');
    v_r3  uuid;
    i     integer;
begin
    -- the migration's cleanup
    assert (select status from workspace.pipeline_tickets where title = 'T2') = 'closed', 'T2 copy closed';
    assert (select closed_by from workspace.pipeline_tickets where title = 'T2') = 'the Engine', 'T2 closed by the Engine';
    assert exists (select 1 from workspace.pipeline_ticket_notes n join workspace.pipeline_tickets t on t.id = n.ticket_id
                   where t.title = 'T2' and n.body like 'Closed by itself: a copy of QB-%'), 'T2 note';
    assert (select dedupe_key from workspace.pipeline_tickets where title = 'T1') = 'curator_failed:' || v_r2, 'T1 per-run key';
    assert (select status from workspace.pipeline_tickets where title = 'T1') = 'closed', 'T1 still closed by the owner';
    assert (select closed_by from workspace.pipeline_tickets where title = 'T1') = 'up-boss@example.com', 'T1 closer kept';
    assert (select cleared_at from workspace.pipeline_tickets where title = 'T4') is not null, 'T4 superseded by T5: stops blocking';
    assert (select status from workspace.pipeline_tickets where title = 'T5') = 'open', 'T5 not touched';
    assert (select cleared_at from workspace.pipeline_tickets where title = 'T7') is not null, 'T7 untouched';

    -- N syncs: the same failed run never opens again; other kinds steady
    for i in 1..5 loop
        perform workspace.curator_tickets_sync();
        perform workspace.app_tickets_list('up-boss@example.com', 'open');
    end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open') = 0, 'no curator_failed reopened';
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed') = 2, 'no new curator_failed rows';
    assert (select count(*) from workspace.pipeline_tickets where kind = 'held_mail' and status = 'open') = 1, 'held: one open';
    assert (select count(*) from workspace.pipeline_tickets where kind = 'held_mail') = 1, 'held: no copy';
    assert (select cleared_at from workspace.pipeline_tickets where title = 'T5') is not null, 'T5: budget cause gone, looks fixed';
    assert (select status from workspace.pipeline_tickets where title = 'T5') = 'open', 'T5 still open for a person';
    assert (select cleared_at from workspace.pipeline_tickets where title = 'T3') is not null, 'T3: old closed stuck ticket stamped';

    -- an old closed ticket does not block a new occurrence
    insert into workspace.curator_runs (status, started_at, lease_until) values ('running', now() - interval '40 minutes', now() - interval '20 minutes');
    for i in 1..5 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'stuck_run' and status = 'open') = 1, 'stuck: one new ticket';
    delete from workspace.curator_runs where status = 'running';

    -- a new failed run: exactly one new ticket, on its own key
    insert into workspace.curator_runs (status, started_at, finished_at, stats)
    values ('failed', now() - interval '5 minutes', now() - interval '4 minutes', '{"tag": "r3"}') returning id into v_r3;
    for i in 1..5 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open') = 1, 'r3: one open';
    assert (select dedupe_key from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open') = 'curator_failed:' || v_r3, 'r3 key';
    -- it keeps failing: still exactly one open ticket, now on r4
    insert into workspace.curator_runs (status, started_at, finished_at, stats)
    values ('failed', now() - interval '3 minutes', now() - interval '2 minutes', '{"tag": "r4", "error": "still down"}');
    for i in 1..5 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open') = 1, 'r4: still one open';
    assert (select dedupe_key from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open')
           = 'curator_failed:' || (select id from workspace.curator_runs where stats->>'tag' = 'r4'), 'open ticket follows r4';
    assert (select what_happened from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open') like '%still down%', 'text refreshed';
    -- fixed: looks fixed
    insert into workspace.curator_runs (status, started_at, finished_at, stats)
    values ('ok', now() - interval '1 minute', now(), '{}');
    for i in 1..5 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select cleared_at from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open') is not null, 'r3 cleared';

    -- the partial unique index still holds
    assert exists (select 1 from pg_index i join pg_class c on c.oid = i.indexrelid
                   where c.relname = 'pipeline_tickets_open_key' and i.indisunique and i.indisvalid
                     and pg_get_expr(i.indpred, i.indrelid) like '%open%'), 'open-key index';
    assert not exists (select dedupe_key from workspace.pipeline_tickets where status = 'open'
                       group by dedupe_key having count(*) > 1), 'no duplicate open keys';
end;
$$;

do $$
declare
    v_r3 uuid;
    i    integer;
begin
    assert (select dedupe_key from workspace.pipeline_tickets where title = 'T1') = 'curator_failed', 'T1 keeps its key';
    for i in 1..5 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select status from workspace.pipeline_tickets where title = 'T1') = 'open', 'T1 open (not orphaned)';
    assert (select cleared_at from workspace.pipeline_tickets where title = 'T1') is not null, 'old-key T1 clears';
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed') = 2, 'nothing new';
    perform workspace.app_ticket_close('up-boss@example.com', (select ref from workspace.pipeline_tickets where title = 'T1'), null);
    -- a new failed run is not blocked by the old-key closed tickets
    insert into workspace.curator_runs (status, started_at, finished_at, stats)
    values ('failed', now() - interval '5 minutes', now() - interval '4 minutes', '{"tag": "r3"}') returning id into v_r3;
    for i in 1..5 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open') = 1, 'r3: exactly one';
    assert (select dedupe_key from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open') = 'curator_failed:' || v_r3, 'r3 key';
end;
$$;

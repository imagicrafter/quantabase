do $$
declare
    v_r2 uuid := (select id from workspace.curator_runs where stats->>'tag' = 'r2');
    i    integer;
begin
    assert (select dedupe_key from workspace.pipeline_tickets where title = 'T1') = 'curator_failed:' || v_r2, 'T1 moved to the run key';
    assert (select status from workspace.pipeline_tickets where title = 'T1') = 'open', 'T1 still open';
    for i in 1..5 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed') = 1, 'N syncs: no copy of T1';
    assert (select cleared_at from workspace.pipeline_tickets where title = 'T1') is null, 'T1 still needs you';
    perform workspace.app_ticket_close('up-boss@example.com', (select ref from workspace.pipeline_tickets where title = 'T1'), null);
    for i in 1..5 loop perform workspace.curator_tickets_sync(); end loop;
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed' and status = 'open') = 0, 'closed stays closed';
    assert (select count(*) from workspace.pipeline_tickets where kind = 'curator_failed') = 1, 'still one';
end;
$$;

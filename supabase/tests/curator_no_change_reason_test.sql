-- curator_no_change_reason_test.sql -- checks for migration 0085 (a no change
-- item keeps its reason). Run by apply_local.sh as a superuser. One
-- transaction, rolled back. Fiction only: example.com.

begin;

insert into workspace.principals
    (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('nc-boss', 'Boss', 'administrator', 'nc-boss@example.com', true, 'sub-nc-boss', 'tok-nc-boss'),
    ('nc-ann',  'Ann',  'reader',        'nc-ann@example.com',  true, 'sub-nc-ann',  'tok-nc-ann');

-- cron and pg_net are not in the test image: stand-ins for _curator_health().
create schema if not exists cron;
create table if not exists cron.job (jobid bigint, jobname text, schedule text, active boolean);
create table if not exists cron.job_run_details (jobid bigint, start_time timestamptz, status text, return_message text);
create schema if not exists net;
create table if not exists net._http_response (created timestamptz, timed_out boolean, error_msg text, status_code integer);

-- As the superuser: the checks read source_items directly. kb_engine's grant is
-- checked in the upgrade scenario (upgrade_0084/check_d_no_change_reason.sql).
do $$
declare
    v_judged uuid;
    v_failed uuid;
    v_applied uuid;
    v jsonb;
begin
    v_judged := (workspace.source_item_record('sub-nc-ann', jsonb_build_object(
        'source', 'drive', 'source_id', 'nc-1', 'title', 'Stock link', 'body', 'x'))->>'id')::uuid;
    v_failed := (workspace.source_item_record('sub-nc-ann', jsonb_build_object(
        'source', 'drive', 'source_id', 'nc-2', 'title', 'Broken', 'body', 'y'))->>'id')::uuid;
    v_applied := (workspace.source_item_record('sub-nc-ann', jsonb_build_object(
        'source', 'drive', 'source_id', 'nc-3', 'title', 'Fine', 'body', 'z'))->>'id')::uuid;

    -- no_change stores the reason (cut to 500 characters) and marks it curated.
    perform workspace.curator_item_done(v_judged, 'no_change', array[]::uuid[],
        'nothing kept: new section "Stock link (2026-11-22)": a date in its heading' || repeat('.', 600));
    assert (select curated_at is not null and curator_outcome = 'no_change'
                   and curator_error like 'nothing kept: new section%' and length(curator_error) = 500
              from workspace.source_items where id = v_judged), 'no_change keeps its reason';

    -- failed still stores the error and stays waiting for another try.
    perform workspace.curator_item_done(v_failed, 'failed', array[]::uuid[], 'model timed out');
    assert (select curated_at is null and curator_outcome = 'failed' and curator_error = 'model timed out'
              from workspace.source_items where id = v_failed), 'failed keeps its error';

    -- applied still clears it, as before.
    perform workspace.curator_item_done(v_applied, 'applied', array[]::uuid[], 'ignored');
    assert (select curator_error is null from workspace.source_items where id = v_applied), 'applied clears the reason';

    -- A no change reason is not a failure: only the failed item is listed and counted.
    v := workspace.app_indexing('nc-boss@example.com');
    assert jsonb_array_length(v->'failed_items') = 1, v::text;
    assert v->'failed_items'->0->>'title' = 'Broken', v::text;
    assert (v->>'items_failed')::int = 1, v::text;

    -- With the failed item gone, the no change reason raises no items_failed ticket.
    update workspace.source_items set deleted_at = now() where id = v_failed;
    perform workspace.curator_tickets_sync();
    assert (select count(*) from workspace.pipeline_tickets where kind = 'items_failed' and status = 'open') = 0,
        'a no change reason raises no items_failed ticket';
    v := workspace.app_indexing('nc-boss@example.com');
    assert (v->>'items_failed')::int = 0 and jsonb_array_length(v->'failed_items') = 0, v::text;
end $$;

rollback;

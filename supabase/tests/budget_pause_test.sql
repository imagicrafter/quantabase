-- budget_pause_test.sql -- checks for migration 0104.
-- Run by apply_local.sh as a superuser. One transaction, rolled back.
--
--   * budget_action accepts pause, for the Engine owner only; anything else is refused
--   * under the rule: not paused. At the rule with pause: paused, reason budget
--   * one 'budget rule' log line a month, however often the curator reads it
--   * warn and switch never pause
--   * a new month (spend back under the rule), or a higher budget or percent, ends it
--   * the 24-hour owner pause still works and says owner
--   * app_pipeline_get and app_ledger say whether the budget pause is on
--   * grants unchanged; the new helper is internal

begin;

update workspace.principals set active = false where role = 'administrator';
update workspace.engine_settings set config = null where id;

insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash, created_at) values
    ('bp-owner', 'Owner',       'administrator', 'bp-owner@example.com', true, 'sub-bp-owner', 'tok-bp-owner', now() - interval '2 days'),
    ('bp-admin', 'Other Admin', 'administrator', 'bp-admin@example.com', true, 'sub-bp-admin', 'tok-bp-admin', now() - interval '1 day');

create or replace function pg_temp.this_month(p_ago interval) returns timestamptz language sql as $$
    select now() - p_ago * least(1.0, extract(epoch from now() - workspace._month_start()) / 7200.0);
$$;

do $$
declare
    v        jsonb;
    v_denied boolean;
    v_n      integer;
begin
    assert has_function_privilege('kb_engine', 'workspace.curator_pipeline_get()', 'execute'), 'kb_engine curator get';
    assert has_function_privilege('kb_engine', 'workspace.app_ledger(text)', 'execute'), 'kb_engine ledger';
    assert has_function_privilege('kb_engine', 'workspace.app_pipeline_get(text)', 'execute'), 'kb_engine pipeline get';
    assert has_function_privilege('kb_engine', 'workspace.app_pipeline_set(text, text, text)', 'execute'), 'kb_engine pipeline set';
    assert not has_function_privilege('kb_engine', 'workspace._budget_paused()', 'execute'), 'helper internal';
    assert not has_function_privilege('anon', 'workspace._budget_paused()', 'execute'), 'helper not anon';
    assert not has_function_privilege('authenticated', 'workspace.curator_pipeline_get()', 'execute'), 'not authenticated';

    delete from workspace.curator_runs;
    delete from workspace.pipeline_settings_log;
    perform workspace.app_pipeline_set('bp-owner@example.com', 'budget_usd', '10');
    perform workspace.app_pipeline_set('bp-owner@example.com', 'budget_pct', '80');
    -- $6 of $10 at 80% (= $8): under the rule.
    insert into workspace.curator_runs (mode, status, started_at, finished_at, stats)
    values ('tick', 'ok', pg_temp.this_month(interval '1 hour'), pg_temp.this_month(interval '59 minutes'), jsonb_build_object('usd', 6));

    -- the choice: owner only, a fixed list
    v_denied := false;
    begin
        perform workspace.app_pipeline_set('bp-admin@example.com', 'budget_action', 'pause');
    exception when sqlstate '42501' then v_denied := true;
    end;
    assert v_denied, 'a non-owner cannot set it';
    v_denied := false;
    begin
        perform workspace.app_pipeline_set('bp-owner@example.com', 'budget_action', 'stop');
    exception when sqlstate '22023' then v_denied := true;
    end;
    assert v_denied, 'only warn, switch or pause';
    v := workspace.app_pipeline_set('bp-owner@example.com', 'budget_action', 'pause');
    assert (v->>'changed')::boolean, 'changed';
    assert exists (select 1 from workspace.pipeline_settings_log where setting = 'budget_action' and new_value = 'pause'
                   and changed_by = 'bp-owner@example.com'), 'choice logged';

    -- under the rule: not paused
    v := workspace.curator_pipeline_get();
    assert (v->>'paused')::boolean = false and v->'paused_reason' = 'null'::jsonb, 'under the rule: running';
    assert not (workspace.app_ledger('bp-owner@example.com')->>'budget_paused')::boolean, 'ledger: not paused';
    assert not (workspace.app_pipeline_get('bp-owner@example.com')->>'budget_paused')::boolean, 'pipeline: not paused';
    assert not exists (select 1 from workspace.pipeline_settings_log where changed_by = 'budget rule'), 'no line yet';

    -- at the rule: paused, reason budget, one log line however many reads
    insert into workspace.curator_runs (mode, status, started_at, finished_at, stats)
    values ('tick', 'ok', pg_temp.this_month(interval '30 minutes'), pg_temp.this_month(interval '29 minutes'), jsonb_build_object('usd', 2));
    v := workspace.curator_pipeline_get();
    assert (v->>'paused')::boolean and v->>'paused_reason' = 'budget', 'paused by the budget';
    perform workspace.curator_pipeline_get();
    perform workspace.curator_pipeline_get();
    select count(*) into v_n from workspace.pipeline_settings_log where changed_by = 'budget rule';
    assert v_n = 1, 'one line, not one per read: ' || v_n;
    assert exists (select 1 from workspace.pipeline_settings_log where changed_by = 'budget rule' and setting = 'pause' and new_value = 'pause'), 'line says pause';
    assert (workspace.app_ledger('bp-owner@example.com')->>'budget_paused')::boolean, 'ledger: paused';
    assert (workspace.app_pipeline_get('bp-owner@example.com')->>'budget_paused')::boolean, 'pipeline: paused';
    v := workspace.app_pipeline_get('bp-owner@example.com');
    assert (v->>'budget_spent_usd')::numeric = 8 and (v->>'budget_usd')::numeric = 10, 'pipeline: spend and budget';
    assert (workspace.app_ledger('bp-owner@example.com')->>'budget_action') = 'pause', 'ledger carries the choice';
    assert (workspace.app_pipeline_get('bp-owner@example.com')->'settings'->>'paused_until') is null, 'nothing stored for it';

    -- every old key is still there
    v := workspace.curator_pipeline_get();
    assert v ?& array['desk_editor', 'archivist_bar', 'publisher_ask', 'summary_length', 'paused'], 'old keys kept';

    -- the owner raises the budget: it ends by itself
    perform workspace.app_pipeline_set('bp-owner@example.com', 'budget_usd', '20');
    assert not (workspace.curator_pipeline_get()->>'paused')::boolean, 'a higher budget ends it';
    perform workspace.app_pipeline_set('bp-owner@example.com', 'budget_usd', '10');
    assert (workspace.curator_pipeline_get()->>'paused')::boolean, 'back at the rule: paused again';
    perform workspace.app_pipeline_set('bp-owner@example.com', 'budget_pct', '100');
    assert not (workspace.curator_pipeline_get()->>'paused')::boolean, 'a higher percent ends it ($8 of $10 at 100%)';
    perform workspace.app_pipeline_set('bp-owner@example.com', 'budget_pct', '80');

    -- warn and switch never pause
    perform workspace.app_pipeline_set('bp-owner@example.com', 'budget_action', 'warn');
    v := workspace.curator_pipeline_get();
    assert not (v->>'paused')::boolean and v->'paused_reason' = 'null'::jsonb, 'warn: not paused';
    assert not (workspace.app_ledger('bp-owner@example.com')->>'budget_paused')::boolean, 'warn: ledger not paused';
    perform workspace.app_pipeline_set('bp-owner@example.com', 'budget_action', 'switch');
    assert not (workspace.curator_pipeline_get()->>'paused')::boolean, 'switch: not paused';

    -- a new month: the same runs now belong to last month
    perform workspace.app_pipeline_set('bp-owner@example.com', 'budget_action', 'pause');
    assert (workspace.curator_pipeline_get()->>'paused')::boolean, 'paused again';
    update workspace.curator_runs set started_at = workspace._month_start() - interval '1 day',
                                      finished_at = workspace._month_start() - interval '1 day' + interval '1 minute';
    assert not (workspace.curator_pipeline_get()->>'paused')::boolean, 'a new month: not paused';
    -- the log line of a past month does not hide the next month's line
    update workspace.pipeline_settings_log set changed_at = workspace._month_start() - interval '1 day' where changed_by = 'budget rule';
    insert into workspace.curator_runs (mode, status, started_at, finished_at, stats)
    values ('tick', 'ok', pg_temp.this_month(interval '20 minutes'), pg_temp.this_month(interval '19 minutes'), jsonb_build_object('usd', 9));
    assert (workspace.curator_pipeline_get()->>'paused')::boolean, 'paused in the new month';
    perform workspace.curator_pipeline_get();
    select count(*) into v_n from workspace.pipeline_settings_log where changed_by = 'budget rule' and changed_at >= workspace._month_start();
    assert v_n = 1, 'one line this month';

    -- the 24-hour owner pause: still works, says owner
    delete from workspace.curator_runs;
    assert not (workspace.curator_pipeline_get()->>'paused')::boolean, 'no spend: running';
    perform workspace.app_pipeline_set('bp-owner@example.com', 'pause', 'pause');
    v := workspace.curator_pipeline_get();
    assert (v->>'paused')::boolean and v->>'paused_reason' = 'owner', 'owner pause says owner';
    perform workspace.app_pipeline_set('bp-owner@example.com', 'pause', 'resume');
    assert not (workspace.curator_pipeline_get()->>'paused')::boolean, 'resumed';
    -- both at once: the budget is the reason that lasts
    perform workspace.app_pipeline_set('bp-owner@example.com', 'pause', 'pause');
    insert into workspace.curator_runs (mode, status, started_at, finished_at, stats)
    values ('tick', 'ok', pg_temp.this_month(interval '10 minutes'), pg_temp.this_month(interval '9 minutes'), jsonb_build_object('usd', 9));
    assert workspace.curator_pipeline_get()->>'paused_reason' = 'budget', 'both: budget';
end;
$$;

rollback;

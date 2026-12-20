-- 0104_budget_pause.sql
--
-- The owner can choose that the curator stops spending when the month's budget
-- rule is reached, and starts again by itself.
--
--   * pipeline_settings.budget_action may be 'pause' (as well as 'warn' and
--     'switch'); app_pipeline_set accepts it, for the Engine owner only, as before.
--   * workspace._budget_paused(): true when budget_action is 'pause' and this
--     month's spend is at or past budget_usd * budget_pct / 100. Nothing is
--     stored for the pause itself: it ends by itself in a new month, or when the
--     owner raises the budget or the percent (or picks another choice).
--   * curator_pipeline_get() answers paused: true with paused_reason 'budget'
--     while that holds ('owner' for the 24-hour pause, null when not paused). It
--     writes ONE pipeline_settings_log line (changed_by 'budget rule', setting
--     'pause') the first time in a month, however often it is called. The check
--     is on the log itself, so a 'switch' earlier in the month cannot hide it.
--   * app_pipeline_get() and app_ledger() also return budget_paused;
--     app_pipeline_get() also returns budget_spent_usd and budget_usd, so the
--     Pipeline screen can say how much of the budget is used.
--
-- Mail, meetings and files that arrive during the pause keep waiting in
-- source_items (curated_at is null); nothing deletes them. Every other key in
-- each result is as in 0075. The four functions keep their signatures, so their
-- grants are unchanged; the new helper is internal.

alter table workspace.pipeline_settings drop constraint if exists pipeline_settings_action;
alter table workspace.pipeline_settings
    add constraint pipeline_settings_action check (budget_action in ('warn', 'switch', 'pause'));

create or replace function workspace._budget_paused()
returns boolean
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$
    select coalesce((select s.budget_action = 'pause'
                            and workspace._month_spend() >= s.budget_usd * s.budget_pct / 100.0
                     from workspace.pipeline_settings s where s.id), false);
$$;

revoke all on function workspace._budget_paused() from public;
revoke all on function workspace._budget_paused() from anon, authenticated;

create or replace function workspace.app_pipeline_get(p_email text)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype;
    v_s   workspace.pipeline_settings%rowtype;
    v_c   workspace.curator_settings%rowtype;
    v_since timestamptz := workspace._month_start();
    v_cost jsonb;
begin
    v_who := workspace._admin_require(p_email);
    v_cost := workspace._cataloguer_cost();
    select * into v_s from workspace.pipeline_settings where id;
    select * into v_c from workspace.curator_settings where id;
    return jsonb_build_object(
        'is_owner', lower(btrim(v_who.email)) is not distinct from workspace._engine_owner_email(),
        'settings', jsonb_build_object(
            'author', case when v_c.writer_model = 'anthropic-claude-5.5-haiku' then 'budget' else 'best' end,
            'desk_editor', v_s.desk_editor,
            'archivist_bar', v_s.archivist_bar,
            'publisher_ask', v_s.publisher_ask,
            'stale_days', v_s.stale_days,
            'summary_length', v_s.summary_length,
            'paused_until', case when v_s.paused_until > now() then v_s.paused_until end),
        'budget_paused', workspace._budget_paused(),
        'budget_spent_usd', round(workspace._month_spend(), 4),
        'budget_usd', v_s.budget_usd,
        'curator_on', v_c.enabled,
        'writer_model', v_c.writer_model,
        'triage_model', v_c.triage_model,
        'changes', workspace._pipeline_last_changes(),
        'last_run', (select jsonb_build_object('started_at', r.started_at, 'status', r.status)
                     from workspace.curator_runs r order by r.started_at desc limit 1),
        'items_waiting', (select count(*) from workspace.source_items s
                          where s.curated_at is null and s.deleted_at is null
                            and s.flagged is not true),
        'items_flagged', (select count(*) from workspace.source_items s
                          where s.flagged is true and s.released_at is null
                            and s.curated_at is null and s.deleted_at is null),
        'items_in_month', (select count(*) from workspace.source_items s
                           where s.received_at >= v_since),
        'skipped_month', (select coalesce(sum((r.stats->>'triage_no_change')::numeric), 0)
                          from workspace.curator_runs r
                          where r.started_at >= v_since and jsonb_typeof(r.stats->'triage_no_change') = 'number'),
        'reviews_pending', (select count(*) from workspace.curator_reviews r where r.status = 'pending'),
        'duplicates_open', (select count(*) from workspace.page_duplicates d where d.status = 'open'),
        'pages', (select count(*) from workspace.pages p where p.deleted_at is null),
        'pages_stale', (select count(*) from workspace.pages p
                        where p.deleted_at is null
                          and p.updated_at < now() - make_interval(days => v_s.stale_days)),
        -- the Cataloguer and the Index clerk (0075)
        'summaries_pending', (select count(*) from workspace.pages p
                              where p.deleted_at is null and p.summary_queued_at is not null),
        'pages_indexed', (select count(*) from workspace.pages p
                          where p.deleted_at is null and p.embedding is not null),
        'index_missing', (select count(*) from workspace.pages p
                          where p.deleted_at is null and p.embedding is null and p.summary_queued_at is null),
        'summary_run', coalesce(workspace._summary_run(), '{}'::jsonb),
        'summary_model', v_cost->>'model',
        'summary_usd_30d', (v_cost->>'usd_30d')::numeric);
end;
$$;

create or replace function workspace.app_pipeline_set(p_email text, p_setting text, p_value text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype;
    v_old text;
    v_new text := btrim(coalesce(p_value, ''));
    v_by  text;
begin
    v_who := workspace._admin_require(p_email);
    v_by := lower(btrim(v_who.email));
    if v_by is distinct from workspace._engine_owner_email() then
        raise exception 'only the Engine owner changes these' using errcode = '42501';
    end if;

    if p_setting = 'author' then
        if v_new not in ('best', 'budget') then raise exception 'not a choice' using errcode = '22023'; end if;
        select case when writer_model = 'anthropic-claude-5.5-haiku' then 'budget' else 'best' end
          into v_old from workspace.curator_settings where id;
        update workspace.curator_settings
           set writer_model = case v_new when 'budget' then 'anthropic-claude-5.5-haiku'
                                         else 'anthropic-claude-sonnet-5.5' end,
               updated_at = now()
         where id;
    elsif p_setting = 'desk_editor' then
        if v_new not in ('keep_more', 'normal', 'keep_less') then raise exception 'not a choice' using errcode = '22023'; end if;
        select desk_editor into v_old from workspace.pipeline_settings where id;
        update workspace.pipeline_settings set desk_editor = v_new, updated_at = now() where id;
    elsif p_setting = 'archivist_bar' then
        if v_new not in ('rarely_new', 'normal') then raise exception 'not a choice' using errcode = '22023'; end if;
        select archivist_bar into v_old from workspace.pipeline_settings where id;
        update workspace.pipeline_settings set archivist_bar = v_new, updated_at = now() where id;
    elsif p_setting = 'publisher_ask' then
        if v_new not in ('never', 'big_changes') then raise exception 'not a choice' using errcode = '22023'; end if;
        select publisher_ask into v_old from workspace.pipeline_settings where id;
        update workspace.pipeline_settings set publisher_ask = v_new, updated_at = now() where id;
    elsif p_setting = 'stale_days' then
        if v_new not in ('60', '90', '180') then raise exception 'not a choice' using errcode = '22023'; end if;
        select stale_days::text into v_old from workspace.pipeline_settings where id;
        update workspace.pipeline_settings set stale_days = v_new::integer, updated_at = now() where id;
    elsif p_setting = 'summary_length' then
        if v_new not in ('short', 'standard') then raise exception 'not a choice' using errcode = '22023'; end if;
        select summary_length into v_old from workspace.pipeline_settings where id;
        update workspace.pipeline_settings set summary_length = v_new, updated_at = now() where id;
    elsif p_setting = 'pause' then
        if v_new not in ('pause', 'resume') then raise exception 'not a choice' using errcode = '22023'; end if;
        select case when paused_until > now() then 'pause' else 'resume' end into v_old
          from workspace.pipeline_settings where id;
        update workspace.pipeline_settings
           set paused_until = case v_new when 'pause' then now() + interval '24 hours' end,
               updated_at = now()
         where id;
    elsif p_setting = 'budget_usd' then
        if v_new !~ '^[0-9]{1,5}(\.[0-9]{1,2})?$' or v_new::numeric < 1 or v_new::numeric > 10000 then
            raise exception 'a budget is 1 to 10000 dollars' using errcode = '22023';
        end if;
        select budget_usd::text into v_old from workspace.pipeline_settings where id;
        update workspace.pipeline_settings set budget_usd = v_new::numeric, updated_at = now() where id;
    elsif p_setting = 'budget_pct' then
        if v_new not in ('50', '75', '80', '90', '100') then raise exception 'not a choice' using errcode = '22023'; end if;
        select budget_pct::text into v_old from workspace.pipeline_settings where id;
        update workspace.pipeline_settings set budget_pct = v_new::integer, updated_at = now() where id;
    elsif p_setting = 'budget_action' then
        if v_new not in ('warn', 'switch', 'pause') then raise exception 'not a choice' using errcode = '22023'; end if;
        select budget_action into v_old from workspace.pipeline_settings where id;
        update workspace.pipeline_settings set budget_action = v_new, updated_at = now() where id;
    else
        raise exception 'no such setting' using errcode = '22023';
    end if;

    if v_old is distinct from v_new then
        insert into workspace.pipeline_settings_log (changed_by, setting, old_value, new_value)
        values (v_by, p_setting, v_old, v_new);
    end if;
    return jsonb_build_object('setting', p_setting, 'value', v_new, 'changed', v_old is distinct from v_new);
end;
$$;

create or replace function workspace.app_ledger(p_email text)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype;
    v_s   workspace.pipeline_settings%rowtype;
    v_since timestamptz := workspace._month_start();
begin
    v_who := workspace._admin_require(p_email);
    select * into v_s from workspace.pipeline_settings where id;
    return jsonb_build_object(
        'is_owner', lower(btrim(v_who.email)) is not distinct from workspace._engine_owner_email(),
        'since', v_since,
        'now', now(),
        'spent_usd', round(workspace._month_spend(), 4),
        'budget_usd', v_s.budget_usd,
        'budget_pct', v_s.budget_pct,
        'budget_action', v_s.budget_action,
        'budget_paused', workspace._budget_paused(),
        'switched_this_month', v_s.budget_switched_month = (v_since at time zone 'utc')::date,
        'writer_model', (select c.writer_model from workspace.curator_settings c where c.id),
        'items_in', (select count(*) from workspace.source_items s where s.received_at >= v_since),
        'items_done', (select coalesce(sum((r.stats->>'items')::numeric), 0) from workspace.curator_runs r
                       where r.started_at >= v_since and jsonb_typeof(r.stats->'items') = 'number'
                         and jsonb_typeof(r.stats->'usd') = 'number'),
        'items_skipped', (select coalesce(sum((r.stats->>'triage_no_change')::numeric), 0) from workspace.curator_runs r
                          where r.started_at >= v_since and jsonb_typeof(r.stats->'triage_no_change') = 'number'),
        'cataloguer_usd', (select round(coalesce(sum((r.stats->>'usd_summaries')::numeric), 0), 4) from workspace.curator_runs r
                           where r.started_at >= v_since and jsonb_typeof(r.stats->'usd_summaries') = 'number'
                             and jsonb_typeof(r.stats->'usd') = 'number'),
        'days', (select coalesce(jsonb_agg(jsonb_build_object('day', d.day,
                                                              'author_usd', round(greatest(d.author, 0), 4),
                                                              'cataloguer_usd', round(d.cataloguer, 4),
                                                              'other_usd', round(greatest(d.total - greatest(d.author, 0) - d.cataloguer, 0), 4))
                                           order by d.day), '[]'::jsonb)
                 from (select (r.started_at at time zone 'utc')::date as day,
                              sum((r.stats->>'usd')::numeric) as total,
                              sum(case when jsonb_typeof(r.stats->'usd_summaries') = 'number'
                                       then (r.stats->>'usd_summaries')::numeric else 0 end) as cataloguer,
                              sum((case when jsonb_typeof(r.stats->('usd:' || coalesce(r.stats->>'writer_model', ''))) = 'number'
                                        then (r.stats->>('usd:' || (r.stats->>'writer_model')))::numeric else 0 end)
                                  - (case when r.stats->>'summary_model' = r.stats->>'writer_model'
                                               and jsonb_typeof(r.stats->'usd_summaries') = 'number'
                                          then (r.stats->>'usd_summaries')::numeric else 0 end)) as author
                       from workspace.curator_runs r
                       where r.started_at >= v_since and jsonb_typeof(r.stats->'usd') = 'number'
                       group by 1) d),
        'changes', (select coalesce(jsonb_agg(jsonb_build_object('at', l.changed_at, 'by', l.changed_by, 'setting', l.setting,
                                                                 'old', l.old_value, 'new', l.new_value) order by l.changed_at), '[]'::jsonb)
                    from workspace.pipeline_settings_log l where l.changed_at >= v_since));
end;
$$;

create or replace function workspace.curator_pipeline_get()
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_s     workspace.pipeline_settings%rowtype;
    v_month date := (workspace._month_start() at time zone 'utc')::date;
    v_spend numeric;
    v_writer text;
    v_budget boolean;
begin
    select * into v_s from workspace.pipeline_settings where id for update;
    v_spend := workspace._month_spend();
    select writer_model into v_writer from workspace.curator_settings where id;
    if v_s.budget_action = 'switch'
       and v_s.budget_switched_month is distinct from v_month
       and v_spend >= v_s.budget_usd * v_s.budget_pct / 100.0
       and v_writer is distinct from 'anthropic-claude-5.5-haiku' then
        update workspace.curator_settings set writer_model = 'anthropic-claude-5.5-haiku', updated_at = now() where id;
        update workspace.pipeline_settings set budget_switched_month = v_month where id;
        insert into workspace.pipeline_settings_log (changed_by, setting, old_value, new_value)
        values ('budget rule', 'author', 'best', 'budget');
    end if;
    -- The budget pause (0104): nothing is stored for it. It holds while this
    -- month's spend is at the rule and ends by itself in a new month, or when
    -- the owner raises the budget or the percent. One log line a month.
    v_budget := v_s.budget_action = 'pause' and v_spend >= v_s.budget_usd * v_s.budget_pct / 100.0;
    if v_budget and not exists (select 1 from workspace.pipeline_settings_log l
                                where l.changed_by = 'budget rule' and l.setting = 'pause'
                                  and l.changed_at >= workspace._month_start()) then
        insert into workspace.pipeline_settings_log (changed_by, setting, old_value, new_value)
        values ('budget rule', 'pause', 'resume', 'pause');
    end if;
    return jsonb_build_object(
        'desk_editor', v_s.desk_editor,
        'archivist_bar', v_s.archivist_bar,
        'publisher_ask', v_s.publisher_ask,
        'summary_length', v_s.summary_length,
        'paused', v_budget or coalesce(v_s.paused_until > now(), false),
        'paused_reason', case when v_budget then 'budget'
                              when coalesce(v_s.paused_until > now(), false) then 'owner' end);
end;
$$;

-- Down: restore 0075's four functions, drop _budget_paused(), and put the old
-- check back (after moving any 'pause' rows to 'warn'):
-- update workspace.pipeline_settings set budget_action = 'warn' where budget_action = 'pause';
-- alter table workspace.pipeline_settings drop constraint pipeline_settings_action;
-- alter table workspace.pipeline_settings add constraint pipeline_settings_action check (budget_action in ('warn', 'switch'));
-- drop function workspace._budget_paused();

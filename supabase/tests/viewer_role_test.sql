-- viewer_role_test.sql -- checks for migration 0110 (Quantabase 1.1, slice S1).
--
-- A viewer is a person who can only read. Proven here:
--   1. the role and its constraints; reviewers stay allowed in old rows only
--   2. a viewer can own no new page, source item or source account
--      (a webhook item for a viewer's own account may wait: the one exception)
--   3. THE CATALOGUE WALK: every function granted to kb_engine is classed as
--      read, write (refuses a viewer), allowed_write (issue_report), owner_admin
--      (refuses a non-administrator) or service (no person caller); a function in
--      none of them fails. Every write function is then CALLED as a viewer and
--      refuses with "A viewer can read only."; every owner_admin one refuses too.
--   4. a viewer reads by exactly the rule a reader has (their grants), and
--      never gets an administrator's "every non-sensitive topic" reach
--   5. a Member who owns pages and sources becomes a Viewer: pages stay theirs
--      and stay shared, they can still READ them but not edit, pin, mark as
--      checked or share; back to Member and all of it works again
--   6. the role change: each refusal, the preview counts, two steps
--   7. the curator skips a viewer's items (no attempt, no ticket) and a webhook
--      delivery for a viewer's account is recorded and waits; back to Member and
--      the next claim picks it up
-- Run by apply_local.sh as a superuser. One transaction, rolled back.
-- Fiction only: .example domains, invented names.

begin;

create or replace function pg_temp.state_of(p_sql text)
returns text language plpgsql as $$
begin
    execute p_sql;
    return 'ok';
exception when others then
    return sqlstate;
end;
$$;
create or replace function pg_temp.msg_of(p_sql text)
returns text language plpgsql as $$
begin
    execute p_sql;
    return 'ok';
exception when others then
    return sqlerrm;
end;
$$;

insert into workspace.domains (domain, label, sensitive) values
    ('vw-team', 'Team', false), ('vw-open', 'Open', false), ('vw-vault', 'Vault', true)
on conflict (domain) do nothing;
insert into workspace.topic_catalogue (slug, name, description, created_by) values
    ('vw-team', 'Team', 'Shared with the team.', 'owner'),
    ('vw-open', 'Open', 'Open to administrators.', 'owner'),
    ('vw-vault', 'Vault', 'Sensitive.', 'owner')
on conflict (slug) do nothing;
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('vw-ann',  'Ann Quill',   'administrator', 'ann@vw.example',  true, 'sub-vw-ann',  'tok-vw-ann'),
    ('vw-boss', 'Boss Marrow', 'administrator', 'boss@vw.example', true, 'sub-vw-boss', 'tok-vw-boss'),
    ('vw-rita', 'Rita Fenn',   'reader',        'rita@vw.example', true, 'sub-vw-rita', 'tok-vw-rita'),
    ('vw-vic',  'Vic Sloane',  'viewer',        'vic@vw.example',  true, 'sub-vw-vic',  'tok-vw-vic'),
    ('vw-mem',  'Mem Ashby',   'reader',        'mem@vw.example',  true, 'sub-vw-mem',  'tok-vw-mem');
insert into workspace.access_grants (principal_id, domain)
select p.id, g.d from workspace.principals p
join (values ('vw-rita', 'vw-team'), ('vw-vic', 'vw-team'), ('vw-mem', 'vw-team')) g(h, d) on g.h = p.handle;
delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"ann@vw.example"}}}');
-- 0115: administrators read by grant. The state right after the migration (the Engine owner is configured) (its own backfill, run over the planted data).
select workspace._admins_keep_reads();

create or replace function pg_temp.who(h text) returns workspace.principals language sql as $$
    select * from workspace.principals where handle = h; $$;

-- 1. The role --------------------------------------------------------------------
do $$
begin
    assert pg_temp.state_of($q$insert into workspace.principals (handle, display_name, role, email, active)
        values ('vw-x1', 'X', 'viewer', 'x1@vw.example', true)$q$) = 'ok', 'a viewer is a valid role';
    assert pg_temp.state_of($q$insert into workspace.principals (handle, display_name, role, email, active)
        values ('vw-x2', 'X', 'reviewer', 'x2@vw.example', true)$q$) = 'ok', 'an old reviewer row is still allowed';
    assert pg_temp.state_of($q$insert into workspace.principals (handle, display_name, role, email, active)
        values ('vw-x3', 'X', 'wizard', 'x3@vw.example', true)$q$) = '23514', 'a made-up role is refused';
    assert pg_temp.state_of($q$insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, kind)
        values ('vw-x4', 'X', 'viewer', 'x4@agent.invalid', true, 'cfst:abcdefabcdefabcdefabcdefabcdefab.access', 'agent')$q$) = '23514',
        'an agent is never a viewer (it stays a reader)';
    delete from workspace.principals where handle in ('vw-x1', 'vw-x2');
end $$;

-- 2. A viewer owns nothing new ---------------------------------------------------
do $$
begin
    assert pg_temp.state_of($q$insert into workspace.pages (owner_principal_id, drawer, key, title, body)
        select p.id, 'projects', 'vw-own-page', 'T', 'b' from workspace.principals p where p.handle = 'vw-vic'$q$) = 'KB001',
        'a viewer owns no new page';
    assert pg_temp.state_of($q$insert into workspace.source_accounts (owner_principal_id, source, account)
        select p.id, 'gmail', 'vic@vw.example' from workspace.principals p where p.handle = 'vw-vic'$q$) = 'KB001',
        'a viewer owns no new source account';
    assert pg_temp.state_of($q$insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, content_hash)
        select p.id, 'gmail', 'vw-i-direct', 1, 't', 'b', 'h' from workspace.principals p where p.handle = 'vw-vic'$q$) = 'KB001',
        'a viewer owns no new source item by hand';
    assert pg_temp.msg_of($q$insert into workspace.pages (owner_principal_id, drawer, key, title, body)
        select p.id, 'projects', 'vw-own-page', 'T', 'b' from workspace.principals p where p.handle = 'vw-vic'$q$) = 'A viewer can read only.',
        'one plain message';
    assert pg_temp.state_of($q$update workspace.pages set owner_principal_id = (select id from workspace.principals where handle = 'vw-vic')
        where key = 'no-such-page'$q$) = 'ok', 'an update that touches no row is fine';
end $$;

-- 3. The catalogue walk ----------------------------------------------------------
create temp table vw_cls (name text primary key, class text not null);
insert into vw_cls values
    -- read
    ('engine_caller_role','read'), ('admin_is_administrator','read'), ('app_drawer_pages','read'), ('app_duplicate_get','read'), ('app_duplicates_list','read'), ('app_entity_rows','read'), ('app_fireflies_get','read'), ('app_fireflies_missed','read'), ('app_flagged_list','read'), ('app_knowledge_tree','read'), ('app_page_get','read'), ('app_page_history','read'), ('app_page_links','read'), ('app_page_share_preview','read'), ('app_page_share_state','read'), ('app_page_source_unlink_preview','read'), ('app_page_version','read'), ('app_page_view','read'), ('app_pages_list','read'), ('app_shared_link_check','read'), ('app_shared_page_view','read'), ('app_shared_pages','read'), ('app_shared_tree','read'), ('app_pages_recheck_list','read'), ('app_review_get','read'), ('app_review_list','read'), ('app_source_accounts_list','read'), ('app_source_contacts_get','read'), ('app_source_rules_get','read'), ('app_source_rules_history','read'), ('app_source_rules_preview','read'), ('app_source_summary','read'), ('app_source_tags_list','read'), ('app_whoami','read'), ('document_get','read'), ('documents_search_by_oauth_subject','read'), ('entity_find','read'), ('entity_list_rows','read'), ('entity_rows','read'), ('issues_summary','read'), ('page_related','read'), ('pages_search_by_oauth_subject','read'), ('source_cursor_get','read'), ('source_item_get','read'), ('source_webhook_connected','read'), ('wiki_page_get','read'),
    -- write
    ('app_duplicate_dismiss','write'), ('app_fireflies_connect','write'), ('app_fireflies_disconnect','write'), ('app_flagged_discard','write'), ('app_flagged_release','write'), ('app_page_mark_reviewed','write'), ('app_page_merge','write'), ('app_page_pin','write'), ('app_page_recheck_done','write'), ('app_page_restore','write'), ('app_page_save','write'), ('app_page_share_via_tag','write'), ('app_page_source_unlink','write'), ('app_review_decide','write'), ('app_source_account_add','write'), ('app_source_backfill','write'), ('app_source_recheck','write'), ('app_source_rules_save','write'), ('app_source_sample_request','write'), ('page_save','write'), ('source_candidates_report','write'), ('source_contacts_report','write'), ('source_ingest_plan','write'), ('source_item_record','write'),
    -- allowed_write
    ('issue_report','allowed_write'), ('app_shared_leave','allowed_write'),
    -- owner_admin
    ('engine_admins_read_by_grant','read'), ('app_sharing_matrix','owner_admin'), ('app_sharing_person','owner_admin'), ('app_sharing_see_as','owner_admin'), ('app_sharing_changes','owner_admin'), ('app_people_overview','owner_admin'), ('admin_role_change_apply','owner_admin'), ('admin_role_change_preview','owner_admin'), ('admin_agent_add_apply','owner_admin'), ('admin_agent_add_preview','owner_admin'), ('admin_grant_apply','owner_admin'), ('admin_grant_preview','owner_admin'), ('admin_item_left_out','owner_admin'), ('admin_item_recurate_apply','owner_admin'), ('admin_item_recurate_preview','owner_admin'), ('admin_layout_apply','owner_admin'), ('admin_layout_get','owner_admin'), ('admin_layout_restore','owner_admin'), ('admin_layout_version_get','owner_admin'), ('admin_meeting_refetch_apply','owner_admin'), ('admin_meeting_refetch_preview','owner_admin'), ('admin_page_delete_apply','owner_admin'), ('admin_page_delete_preview','owner_admin'), ('admin_page_restore_apply','owner_admin'), ('admin_page_restore_preview','owner_admin'), ('admin_page_rule_add_apply','owner_admin'), ('admin_page_rule_add_preview','owner_admin'), ('admin_page_rule_delete_apply','owner_admin'), ('admin_page_rule_delete_preview','owner_admin'), ('admin_page_rules','owner_admin'), ('admin_people_list','owner_admin'), ('admin_person_add_apply','owner_admin'), ('admin_person_add_preview','owner_admin'), ('admin_person_deactivate_apply','owner_admin'), ('admin_person_deactivate_preview','owner_admin'), ('admin_person_reactivate_apply','owner_admin'), ('admin_person_reactivate_preview','owner_admin'), ('admin_revoke_apply','owner_admin'), ('admin_revoke_preview','owner_admin'), ('admin_ticket_get','owner_admin'), ('admin_ticket_note','owner_admin'), ('admin_tickets_list','owner_admin'), ('app_agent_set_active','owner_admin'), ('app_agents_list','owner_admin'), ('app_my_topic_add','write'), ('app_my_topic_rename','write'), ('app_my_topic_remove_preview','write'), ('app_my_topic_remove_apply','write'), ('app_my_topic_share_preview','write'), ('app_my_topic_share_apply','write'), ('app_my_topic_share_search','write'), ('app_my_topic_stop','write'), ('app_my_topic_not_shared','write'), ('app_people_for_sharing','write'), ('app_my_topics','read'), ('app_shared_topics','read'), ('app_topic_names','read'), ('app_share_log','owner_admin'), ('app_backup_get','owner_admin'), ('app_backup_request','owner_admin'), ('app_backup_set','owner_admin'), ('app_curator_cost','owner_admin'), ('app_curator_health','owner_admin'), ('app_health','owner_admin'), ('app_index_search','owner_admin'), ('app_indexing','owner_admin'), ('app_layout_apply','owner_admin'), ('app_layout_check','owner_admin'), ('app_layout_get','owner_admin'), ('app_layout_restore','owner_admin'), ('app_layout_version_get','owner_admin'), ('app_ledger','owner_admin'), ('app_my_names','owner_admin'), ('app_my_names_set','owner_admin'), ('app_page_private_clear','owner_admin'), ('app_page_reindex','owner_admin'), ('app_people_rule_counts','owner_admin'), ('app_pipeline_get','owner_admin'), ('app_pipeline_set','owner_admin'), ('app_secret_set','owner_admin'), ('app_summaries_redo','owner_admin'), ('app_summaries_redo_preview','owner_admin'), ('app_summaries_rerun','owner_admin'), ('app_templates_set','owner_admin'), ('app_ticket_close','owner_admin'), ('app_ticket_get','owner_admin'), ('app_ticket_note','owner_admin'), ('app_tickets_list','owner_admin'), ('app_timer_get','owner_admin'), ('app_timer_result','owner_admin'), ('app_timer_set','owner_admin'), ('app_timer_test','owner_admin'), ('app_topic_add','owner_admin'), ('app_topic_backfill_request','owner_admin'), ('app_topic_catalogue','owner_admin'), ('app_topic_delete','owner_admin'), ('app_topic_item_retry','owner_admin'), ('app_topic_items_stuck','owner_admin'), ('app_topic_merge_apply','owner_admin'), ('app_topic_merge_preview','owner_admin'), ('app_topic_page_move','owner_admin'), ('app_topic_pages','owner_admin'), ('app_topic_personal_set','owner_admin'), ('app_topic_rename','owner_admin'), ('app_topics_list','owner_admin'),
    -- service
    ('agent_for_client_id','service'), ('app_my_topic_pages_preview','write'), ('app_my_topic_pages_apply','write'), ('app_page_topic_out','write'), ('app_my_topic_find_request','write'), ('app_my_topic_find_state','write'), ('app_my_topic_find_cancel','write'), ('curator_member_find_next','service'), ('curator_member_find_pages','service'), ('curator_member_find_finish','service'), ('curator_member_file_page','service'), ('curator_member_next','service'), ('curator_member_retry_later','service'), ('backup_claim','service'), ('backup_finish','service'), ('backup_log','service'), ('backup_pages','service'), ('backup_token','service'), ('claim_oauth_subject','service'), ('curator_account_people','service'), ('curator_backfill_finish','service'), ('curator_backfill_next','service'), ('curator_backfill_pages','service'), ('curator_candidates','service'), ('curator_claim','service'), ('curator_consensus_get','service'), ('curator_contact_touch','service'), ('curator_drive_pages','service'), ('curator_duplicates_scan','service'), ('curator_flag','service'), ('curator_item_done','service'), ('curator_item_file','service'), ('curator_item_file_due','service'), ('curator_item_file_later','service'), ('curator_last_run_at','service'), ('curator_left_out_record','service'), ('curator_model_key','service'), ('curator_name_match','service'), ('curator_page_file','service'), ('curator_page_index','service'), ('curator_page_retry_later','service'), ('curator_page_rules','service'), ('curator_page_save','service'), ('curator_pipeline_get','service'), ('curator_poke_failures','service'), ('curator_review_add','service'), ('curator_review_mark','service'), ('curator_review_retwin','service'), ('curator_reviews_approved','service'), ('curator_rule_hold_once','service'), ('curator_run_finish','service'), ('curator_run_heartbeat','service'), ('curator_run_reclaim','service'), ('curator_run_start','service'), ('curator_settings_get','service'), ('curator_shared_twin','service'), ('curator_summary_queue','service'), ('curator_summary_write','service'), ('curator_tick_secret_ok','service'), ('curator_tick_seen','service'), ('curator_tickets_sync','service'), ('curator_topic_catalogue','service'), ('curator_topic_corpus','service'), ('curator_topic_create','service'), ('curator_topic_gap_claim','service'), ('curator_topic_pages','service'), ('curator_topic_twin_merge','service'), ('curator_topic_twin_page','service'), ('curator_uncertain_record','service'), ('engine_embed_token','service'), ('engine_layout_get','service'), ('engine_layout_usage','service'), ('engine_migrations_applied','service'), ('engine_pooler_host','service'), ('engine_settings_public','service'), ('engine_setup_attempt_check','service'), ('engine_setup_attempt_fail','service'), ('engine_setup_claim_held','service'), ('engine_setup_code_valid','service'), ('engine_setup_complete','service'), ('engine_status','service'), ('engine_templates_get','service'), ('fireflies_delivery_begin','service'), ('fireflies_delivery_end','service'), ('fireflies_hook_api_key','service'), ('fireflies_hook_lookup','service'), ('fireflies_hook_record','service'), ('fireflies_hook_seen','service'), ('page_history_prune','service'), ('resolve_domains_for_email','service'), ('resolve_domains_for_oauth_subject','service'), ('resolved_domain_count_for_oauth_subject','service'), ('tagging_health','service');

do $$
declare
    v_missing text;
    v_stale   text;
begin
    select string_agg(distinct p.proname, ', ') into v_missing
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'workspace' and p.prokind = 'f'
      and has_function_privilege('kb_engine', p.oid, 'execute')
      and not exists (select 1 from vw_cls c where c.name = p.proname);
    assert v_missing is null, 'functions granted to kb_engine with no class: ' || coalesce(v_missing, '');
    select string_agg(c.name, ', ') into v_stale from vw_cls c
    where not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                      where n.nspname = 'workspace' and p.proname = c.name
                        and has_function_privilege('kb_engine', p.oid, 'execute'));
    assert v_stale is null, 'classed functions that are not granted to kb_engine: ' || coalesce(v_stale, '');
end $$;

-- A call for one function, as a viewer: every argument by its name or its type.
create or replace function pg_temp.viewer_call(p_oid oid) returns text language plpgsql as $$
declare
    v_name text; v_args text := ''; v_types oid[]; v_names text[]; i int; t text; a text;
begin
    select p.proname, case when p.pronargs = 0 then array[]::oid[] else string_to_array(p.proargtypes::text, ' ')::oid[] end, p.proargnames into v_name, v_types, v_names from pg_proc p where p.oid = p_oid;
    for i in 1 .. coalesce(array_length(v_types, 1), 0) loop
        t := format_type(v_types[i], null);
        a := case
            when v_names[i] = 'p_email' then quote_literal('vic@vw.example') || '::text'
            when v_names[i] = 'p_oauth_subject' then quote_literal('sub-vw-vic') || '::text'
            when v_names[i] = 'p_caller' then quote_literal('{"kind":"mcp","principal":"sub-vw-vic"}') || '::jsonb'
            when t = 'text' then quote_literal('x') || '::text'
            when t = 'uuid' then quote_literal(gen_random_uuid()::text) || '::uuid'
            when t = 'jsonb' then quote_literal('{}') || '::jsonb'
            when t = 'boolean' then 'false'
            when t in ('integer', 'bigint', 'smallint') then '1'
            when t = 'timestamp with time zone' then 'now()'
            when t = 'text[]' then 'array[]::text[]'
            when t = 'uuid[]' then 'array[]::uuid[]'
            else 'null::' || t end;
        v_args := v_args || case when i > 1 then ', ' else '' end || a;
    end loop;
    return format('select * from workspace.%I(%s)', v_name, v_args);
end $$;

do $$
declare
    r record; v_state text; v_msg text; v_n_write int := 0; v_n_admin int := 0;
begin
    for r in select p.oid, p.proname, c.class from pg_proc p join pg_namespace n on n.oid = p.pronamespace
             join vw_cls c on c.name = p.proname
             where n.nspname = 'workspace' and p.prokind = 'f' and c.class in ('write', 'owner_admin')
             order by p.proname loop
        v_state := pg_temp.state_of(pg_temp.viewer_call(r.oid));
        v_msg := pg_temp.msg_of(pg_temp.viewer_call(r.oid));
        assert v_state = '42501', format('%s (%s) must refuse a viewer, got %s: %s', r.proname, r.class, v_state, v_msg);
        if r.class = 'write' then
            assert v_msg = 'A viewer can read only.', format('%s must say the plain message, said: %s', r.proname, v_msg);
            v_n_write := v_n_write + 1;
        else
            v_n_admin := v_n_admin + 1;
        end if;
    end loop;
    assert v_n_write >= 24, 'the write list was walked: ' || v_n_write;
    assert v_n_admin >= 80, 'the owner/admin list was walked: ' || v_n_admin;
end $$;

-- A reader is NOT refused by the same write functions (the refusal is the viewer's alone).
do $$
begin
    assert pg_temp.msg_of($q$select * from workspace.page_save('sub-vw-rita',
        jsonb_build_object('drawer', 'projects', 'key', 'project:vw-rita', 'title', 'R', 'body', 'b'))$q$) = 'ok',
        'a Member still saves a page';
    assert pg_temp.msg_of($q$select workspace.source_item_record('sub-vw-rita',
        jsonb_build_object('source', 'drive', 'source_id', 'vw-d1', 'title', 'T', 'body', 'x'))$q$) = 'ok',
        'a Member still records a source item';
end $$;

-- issue_report stays open to a viewer and stores only the report.
do $$
declare
    v_pages int := (select count(*) from workspace.pages);
    v_items int := (select count(*) from workspace.source_items);
    v_accts int := (select count(*) from workspace.source_accounts);
    v_issues int := (select count(*) from workspace.issues);
    v uuid;
begin
    v := workspace.issue_report('vic@vw.example', 'friction_point', 'The list is hard to read');
    assert v is not null, 'a viewer can report an issue';
    assert (select count(*) from workspace.issues) = v_issues + 1, 'one issue row';
    assert (select reported_by from workspace.issues where id = v) = 'vw-vic', 'under their handle';
    assert (select count(*) from workspace.pages) = v_pages and (select count(*) from workspace.source_items) = v_items
       and (select count(*) from workspace.source_accounts) = v_accts, 'nothing but the report is stored';
end $$;

-- 4. Reads follow grants exactly -------------------------------------------------
create or replace function pg_temp.page(p_key text, p_title text, p_item uuid, p_topics jsonb default '[]') returns jsonb language sql as $$
    select jsonb_build_object('drawer', 'organisations', 'key', p_key, 'title', p_title, 'topics', p_topics,
        'body', '# ' || p_title || E'\n\nZanzibarquill detail.',
        'sources', jsonb_build_array(jsonb_build_object('item', p_item::text, 'source', 'gmail', 'source_id', 'x', 'version', 1)));
$$;
create or replace function pg_temp.reach(p_sub text, p_key text) returns text[] language plpgsql as $$
declare v text[] := array[]::text[];
begin
    if exists (select 1 from workspace.entity_find(p_sub, p_key)) then v := v || 'entity_find'::text; end if;
    if exists (select 1 from workspace.entity_rows(p_sub, 'organisations') r where r.key = p_key) then v := v || 'entity_rows'::text; end if;
    if exists (select 1 from workspace.pages_search_by_oauth_subject(p_sub, 'Zanzibarquill', null, 50) r where r.key = p_key) then v := v || 'search'::text; end if;
    if exists (select 1 from jsonb_array_elements(workspace.entity_list_rows(p_sub, 'organisations')->'rows') r where r->>'key' = p_key) then v := v || 'entity_list_rows'::text; end if;
    return v;
end $$;

do $$
declare
    v_ann uuid := (pg_temp.who('vw-ann')).id;
    v_i uuid;
    v_rita text[]; v_vic text[]; v_none text[];
begin
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, content_hash, metadata, topics)
    values (v_ann, 'gmail', 'vw-seed', 1, 'seed', 'x', 'h-seed', '{}', array['vw-team']) returning id into v_i;
    perform workspace.curator_page_save(v_i, pg_temp.page('vw-shared.example', 'Shared Northwind plan', v_i, '["vw-team"]'), null);
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, content_hash, metadata, topics)
    values (v_ann, 'gmail', 'vw-seed2', 1, 'seed', 'x', 'h-seed2', '{}', array['vw-open']) returning id into v_i;
    perform workspace.curator_page_save(v_i, pg_temp.page('vw-open.example', 'Open Acme plan', v_i, '["vw-open"]'), null);
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, content_hash, metadata)
    values (v_ann, 'gmail', 'vw-seed3', 1, 'seed', 'x', 'h-seed3', '{}') returning id into v_i;
    perform workspace.curator_page_save(v_i, pg_temp.page('vw-priv.example', 'Private Contoso plan', v_i), null);

    v_rita := pg_temp.reach('sub-vw-rita', 'vw-shared.example');
    v_vic  := pg_temp.reach('sub-vw-vic',  'vw-shared.example');
    assert cardinality(v_rita) >= 3, 'the Member reads the shared page: ' || v_rita::text;
    assert v_vic = v_rita, format('the viewer reads the shared page exactly as a Member: %s vs %s', v_vic, v_rita);

    assert pg_temp.reach('sub-vw-vic', 'vw-priv.example') = pg_temp.reach('sub-vw-rita', 'vw-priv.example')
       and cardinality(pg_temp.reach('sub-vw-vic', 'vw-priv.example')) = 0, 'a private page stays private from a viewer';
    assert cardinality(pg_temp.reach('sub-vw-vic', 'vw-open.example')) = 0, 'a viewer needs a grant: no topic, no page';
    -- An administrator reads a plain topic through the grant the migration kept for them; a viewer never does.
    assert cardinality(pg_temp.reach('sub-vw-boss', 'vw-open.example')) >= 3, 'an administrator reads it';
    assert 'vw-open' <> all (coalesce(workspace.resolve_domains_for_oauth_subject('sub-vw-vic'), array[]::text[])),
        'a viewer is not given an administrator''s reach';
    assert coalesce(workspace.resolve_domains_for_oauth_subject('sub-vw-vic'), array[]::text[])
         = coalesce(workspace.resolve_domains_for_oauth_subject('sub-vw-rita'), array[]::text[]), 'same topics as a Member with the same grant';
end $$;

-- 5. A Member who owns things becomes a Viewer ------------------------------------
do $$
declare
    v_mem text := 'mem@vw.example';
    v_acct uuid;
    v_page uuid;
    r record;
begin
    -- A page, a source account and a waiting item, all the Member's own.
    select * into r from workspace.app_page_save(v_mem, jsonb_build_object('drawer', 'projects', 'key', 'project:vw-mem',
        'title', 'Mem own plan', 'body', '# Mem own plan' || E'\n\nZanzibarquill own.', 'topics', jsonb_build_array('vw-team')), null);
    v_page := r.id;
    v_acct := (workspace.app_source_account_add(v_mem, 'gmail', 'mem@vw.example')->>'id')::uuid;
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, content_hash, metadata)
    select p.id, 'gmail', 'vw-mem-wait', 1, 'waiting', 'x', 'h-mem', '{}' from workspace.principals p where p.handle = 'vw-mem';
    perform set_config('vw.page', v_page::text, true);
    perform set_config('vw.acct', coalesce(v_acct::text, ''), true);
end $$;

do $$
declare
    v_before text[] := pg_temp.reach('sub-vw-rita', 'project:vw-mem');
    v jsonb; v_text text;
begin
    v := workspace.admin_role_change_preview('boss@vw.example', 'mem@vw.example', 'viewer');
    v_text := v->>'preview';
    assert v_text like '%Viewer%', 'names the new kind: ' || v_text;
    assert v_text like '%1 pages stay theirs%', 'counts the pages: ' || v_text;
    assert v_text like '%stay shared exactly as before%', 'says the pages stay shared';
    assert v_text like '%1 waiting items wait%', 'counts the waiting items: ' || v_text;
    assert v_text like '%Nothing is deleted%', 'says nothing is deleted';
    assert (select role from workspace.principals where handle = 'vw-mem') = 'reader', 'the preview changes nothing';
    assert pg_temp.state_of(format($q$select workspace.admin_role_change_apply('boss@vw.example', 'mem@vw.example', 'reader', false, %L)$q$,
        v->>'confirm_code')) = 'KB002', 'the code covers the new kind';
    perform workspace.admin_role_change_apply('boss@vw.example', 'mem@vw.example', 'viewer', false, v->>'confirm_code');
    assert (select role from workspace.principals where handle = 'vw-mem') = 'viewer', 'applied';
    assert (select count(*) from workspace.pages where owner_principal_id = (pg_temp.who('vw-mem')).id and deleted_at is null) = 1, 'the page stays';
    assert (select count(*) from workspace.source_accounts where owner_principal_id = (pg_temp.who('vw-mem')).id) = 1, 'the source account stays';
    assert pg_temp.reach('sub-vw-rita', 'project:vw-mem') = v_before, 'the page is shared exactly as before';
end $$;

do $$
declare
    v_page uuid := current_setting('vw.page')::uuid;
    v_m text := 'mem@vw.example';
begin
    -- They can still READ their own page...
    assert workspace.app_page_get(v_m, v_page) is not null, 'a viewer still reads a page they own';
    -- ...but not edit, pin, mark as checked, share or unlink it.
    assert pg_temp.msg_of(format($q$select * from workspace.app_page_save(%L, jsonb_build_object('id', %L, 'drawer', 'projects',
        'key', 'project:vw-mem', 'title', 'Edited', 'body', 'edited'), null)$q$, v_m, v_page)) = 'A viewer can read only.', 'cannot edit';
    assert pg_temp.msg_of(format($q$select workspace.app_page_pin(%L, %L, true)$q$, v_m, v_page)) = 'A viewer can read only.', 'cannot pin';
    assert pg_temp.msg_of(format($q$select workspace.app_page_mark_reviewed(%L, %L)$q$, v_m, v_page)) = 'A viewer can read only.', 'cannot mark as checked';
    assert pg_temp.msg_of(format($q$select workspace.app_page_share_via_tag(%L, %L, 'vw-team', array[]::uuid[])$q$, v_m, v_page)) = 'A viewer can read only.', 'cannot share';
    assert pg_temp.msg_of(format($q$select workspace.app_page_source_unlink(%L, %L, %L, array[]::text[])$q$, v_m, v_page, gen_random_uuid())) = 'A viewer can read only.', 'cannot unlink';
    assert (select title from workspace.pages where id = v_page) = 'Mem own plan', 'the page is unchanged';
end $$;

do $$
declare v jsonb;
begin
    v := workspace.admin_role_change_preview('boss@vw.example', 'mem@vw.example', 'reader');
    assert v->>'preview' like '%Member%' and v->>'preview' like '%picked up on the next run%', 'back to Member: ' || (v->>'preview');
    perform workspace.admin_role_change_apply('boss@vw.example', 'mem@vw.example', 'reader', false, v->>'confirm_code');
    assert pg_temp.msg_of($q$select * from workspace.app_page_save('mem@vw.example', jsonb_build_object('drawer', 'projects',
        'key', 'project:vw-mem2', 'title', 'Again', 'body', 'b'), null)$q$) = 'ok', 'a Member writes again, with no manual step';
end $$;

-- 6. The role change rules -------------------------------------------------------
do $$
declare v jsonb;
begin
    assert pg_temp.state_of($q$select workspace.admin_role_change_preview('boss@vw.example', 'boss@vw.example', 'viewer')$q$) = 'KB001', 'not yourself';
    assert pg_temp.state_of($q$select workspace.admin_role_change_preview('boss@vw.example', 'ann@vw.example', 'viewer')$q$) = 'KB001', 'not the Engine owner';
    insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, kind)
        values ('vw-agent', 'Agent', 'reader', 'vw-agent@agent.invalid', true, 'cfst:0123456789abcdef0123456789abcdef.access', 'agent');
    assert pg_temp.state_of($q$select workspace.admin_role_change_preview('boss@vw.example', 'vw-agent@agent.invalid', 'viewer')$q$) = 'KB001', 'not an agent';
    assert pg_temp.state_of($q$select workspace.admin_role_change_preview('rita@vw.example', 'mem@vw.example', 'viewer')$q$) = '42501', 'only an administrator';
    assert pg_temp.state_of($q$select workspace.admin_role_change_preview('vic@vw.example', 'mem@vw.example', 'viewer')$q$) = '42501', 'a viewer cannot';
    assert pg_temp.state_of($q$select workspace.admin_role_change_preview('boss@vw.example', 'mem@vw.example', 'reader')$q$) = '22023', 'no change';
    assert pg_temp.state_of($q$select workspace.admin_role_change_preview('boss@vw.example', 'mem@vw.example', 'reviewer')$q$) = '22023', 'reviewer is retired';
    assert pg_temp.state_of($q$select workspace.admin_role_change_preview('boss@vw.example', 'nobody@vw.example', 'viewer')$q$) = '22023', 'unknown person';
    assert pg_temp.state_of($q$select workspace.admin_role_change_preview('boss@vw.example', 'mem@vw.example', 'administrator')$q$) = 'KB001', 'administrator needs the acknowledgement';
    assert pg_temp.state_of($q$select workspace.admin_role_change_preview('boss@vw.example', 'vic@vw.example', 'administrator')$q$) = 'KB001', 'a viewer too';
    update workspace.principals set active = false where handle = 'vw-mem';
    assert pg_temp.state_of($q$select workspace.admin_role_change_preview('boss@vw.example', 'mem@vw.example', 'viewer')$q$) = '22023', 'not a deactivated person';
    update workspace.principals set active = true where handle = 'vw-mem';

    -- The last active administrator (reached only through the internal step,
    -- since a real caller is itself an administrator).
    update workspace.engine_settings set config = '{"engine":{"owner":{"email":"nobody@vw.example"}}}' where id;
    update workspace.principals set active = false where handle in ('vw-boss', 'vw-ann');
    update workspace.principals set active = true where handle = 'vw-ann';
    assert pg_temp.state_of($q$select workspace._admin_do_role_change((select p from workspace.principals p where handle = 'vw-rita'),
        '{"person_email":"ann@vw.example","role":"reader"}'::jsonb, false)$q$) = 'KB001', 'not the last active administrator';
    update workspace.principals set active = true where handle = 'vw-boss';
    update workspace.engine_settings set config = '{"engine":{"owner":{"email":"ann@vw.example"}}}' where id;

    -- An administrator can be made a Viewer; a Viewer an administrator only with the acknowledgement.
    v := workspace.admin_role_change_preview('ann@vw.example', 'boss@vw.example', 'viewer');
    perform workspace.admin_role_change_apply('ann@vw.example', 'boss@vw.example', 'viewer', false, v->>'confirm_code');
    assert (select role from workspace.principals where handle = 'vw-boss') = 'viewer', 'an administrator can become a Viewer';
    assert cardinality(pg_temp.reach('sub-vw-boss', 'vw-open.example')) >= 3, 'and then keeps what was shared with them (their grant rows are ordinary shares now; 0115)';
    assert pg_temp.state_of($q$select workspace.admin_agent_add_preview('{"kind":"mcp","principal":"sub-vw-boss"}'::jsonb, 'zed', 'Zed',
        '0123456789abcdef0123456789abcdef.access')$q$) = '42501', 'the Viewer holds no admin function';
    v := workspace.admin_role_change_preview('ann@vw.example', 'boss@vw.example', 'administrator', true);
    perform workspace.admin_role_change_apply('ann@vw.example', 'boss@vw.example', 'administrator', true, v->>'confirm_code');
    assert (select role from workspace.principals where handle = 'vw-boss') = 'administrator', 'back, with the acknowledgement';
end $$;

-- Add a person as a Viewer; the reviewer role is no longer offered.
do $$
declare v jsonb;
begin
    v := workspace.admin_person_add_preview('boss@vw.example', 'newbie@vw.example', 'Newbie', 'viewer');
    assert v->>'preview' like '%Viewer%read%', 'the add preview says Viewer: ' || (v->>'preview');
    perform workspace.admin_person_add_apply('boss@vw.example', 'newbie@vw.example', 'Newbie', 'viewer', false, v->>'confirm_code');
    assert (select role from workspace.principals where email = 'newbie@vw.example') = 'viewer', 'added as a viewer';
    assert pg_temp.state_of($q$select workspace.admin_person_add_preview('boss@vw.example', 'rev@vw.example', 'Rev', 'reviewer')$q$) = '22023', 'reviewer is not offered';
    assert workspace.engine_caller_role('newbie@vw.example') = 'viewer', 'engine_caller_role: viewer';
    assert workspace.engine_caller_role('boss@vw.example') = 'administrator', 'engine_caller_role: administrator';
    assert workspace.engine_caller_role('rita@vw.example') = 'reader', 'engine_caller_role: a Member';
    assert workspace.engine_caller_role('nobody@vw.example') is null, 'engine_caller_role: nobody';
end $$;

-- 7. The curator and the webhook, for a viewer's items -----------------------------
do $$
declare
    v_acct uuid; r jsonb;
begin
    -- Mem is a Member with a Fireflies account that keeps every meeting.
    v_acct := (workspace.source_ingest_plan('sub-vw-mem', 'fireflies', 'mem@meet.example')->>'account_id')::uuid;
    insert into workspace.fireflies_hooks (account_id, hook_id, fireflies_email, key_last4)
    values (v_acct, 'hookhookhookhookhookhookhookhook', 'mem@meet.example', 'WXYZ');
    perform workspace.app_source_rules_save('mem@vw.example', v_acct,
        '[{"kind":"include","name":"Acme","match":{"participants":["@acme.example"]},"private":true}]', 0);
    perform set_config('vw.ff', v_acct::text, true);
    -- Demote Mem. Everything below happens while they are a Viewer.
    update workspace.principals set role = 'viewer' where handle = 'vw-mem';
    delete from workspace.source_items where owner_principal_id = (pg_temp.who('vw-mem')).id;
    -- A webhook delivery arrives.
    r := workspace.fireflies_hook_record(v_acct, jsonb_build_object(
        'source_id', 'MEETVW1', 'title', 'Weekly sync', 'body', 'Participants: pat@acme.example. Transcript: hello',
        'source_created_at', '2026-11-20T10:00:00Z', 'cursor', '2026-11-20T10:00:00Z',
        'provider', jsonb_build_object('meeting_id', 'MEETVW1', 'participants', jsonb_build_array('pat@acme.example'),
                                       'organizer_email', 'mem@meet.example', 'date', '2026-11-20T10:00:00Z')));
    assert r->>'status' = 'new', 'the delivery is recorded as received, no error: ' || r::text;
    assert exists (select 1 from workspace.source_items s where s.source_id = 'MEETVW1' and s.curated_at is null
                   and s.owner_principal_id = (pg_temp.who('vw-mem')).id), 'it waits, owned by the account owner';
end $$;

do $$
declare
    v_tickets_before int := (select count(*) from workspace.pipeline_tickets);
    v_claimed int;
    v_attempts int;
begin
    select count(*) into v_claimed from workspace.curator_claim(50, 600) c where c.owner_principal_id = (pg_temp.who('vw-mem')).id;
    assert v_claimed = 0, 'the curator claims nothing of a viewer''s';
    select curator_attempts into v_attempts from workspace.source_items where source_id = 'MEETVW1';
    assert v_attempts = 0, 'no retry is burned';
    assert (select curator_claimed_until from workspace.source_items where source_id = 'MEETVW1') is null, 'no lease is taken';
    perform workspace._tickets_sync();
    perform workspace._tickets_sync();
    assert (select count(*) from workspace.pipeline_tickets) = v_tickets_before, 'no ticket is raised, run after run';
end $$;

do $$
declare v_claimed int;
begin
    update workspace.principals set role = 'reader' where handle = 'vw-mem';
    select count(*) into v_claimed from workspace.curator_claim(50, 600) c where c.owner_principal_id = (pg_temp.who('vw-mem')).id;
    assert v_claimed >= 1, 'back to Member: the next claim picks the waiting item up, with no manual step';
    assert (select curator_attempts from workspace.source_items where source_id = 'MEETVW1') = 1, 'first attempt only now';
end $$;

-- 8. Who may call -----------------------------------------------------------------
do $$
begin
    assert has_function_privilege('kb_engine', 'workspace.admin_role_change_preview(text, text, text, boolean)', 'execute');
    assert has_function_privilege('kb_engine', 'workspace.admin_role_change_apply(text, text, text, boolean, text)', 'execute');
    assert has_function_privilege('kb_engine', 'workspace.engine_caller_role(text)', 'execute');
    assert not has_function_privilege('anon', 'workspace.admin_role_change_preview(text, text, text, boolean)', 'execute');
    assert not has_function_privilege('authenticated', 'workspace.engine_caller_role(text)', 'execute');
    assert not has_function_privilege('kb_engine', 'workspace._writer_id(uuid)', 'execute'), 'internal helpers are closed';
    assert not has_function_privilege('kb_engine', 'workspace._app_writer(text)', 'execute');
    assert not has_function_privilege('kb_engine', 'workspace._writer_id_for_oauth_subject(text)', 'execute');
    -- Every function the migration redefined keeps its grants: kb_engine yes, the public roles no.
    assert not exists (select 1 from vw_cls c join pg_proc p on p.proname = c.name join pg_namespace n on n.oid = p.pronamespace
                       where n.nspname = 'workspace' and c.class = 'write'
                         and (has_function_privilege('anon', p.oid, 'execute') or has_function_privilege('authenticated', p.oid, 'execute')
                              or not has_function_privilege('kb_engine', p.oid, 'execute') or not p.prosecdef)),
        'a redefined write function lost its grants or its security definer';
end $$;

-- 9. The one class the walk does not call: read. ----------------------------------
-- Every read function must be stable or immutable, so it cannot write. The only
-- volatile one is named here with its reason.
--   app_source_rules_preview: plpgsql functions are volatile by default. It only
--   computes a preview of rules over the caller's own candidate rows and returns
--   it. Its body and every helper it calls hold no insert, update, delete or
--   set_config (checked below). A viewer owns no source account, so it refuses
--   before reading anything, and it can store nothing.
do $$
declare
    v_volatile text;
    v_def text;
begin
    select string_agg(p.proname, ', ') into v_volatile
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace join vw_cls c on c.name = p.proname
    where n.nspname = 'workspace' and c.class = 'read' and p.provolatile = 'v'
      and p.proname <> all (array['app_source_rules_preview']);
    assert v_volatile is null, 'a read function is volatile and not listed: ' || coalesce(v_volatile, '');
    assert exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                   where n.nspname = 'workspace' and p.proname = 'app_source_rules_preview' and p.provolatile = 'v'),
        'the listed exception is still volatile (remove it from the list if it is not)';
    select string_agg(pg_get_functiondef(p.oid), E'\n') into v_def
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'workspace'
      and p.proname in ('app_source_rules_preview', '_src_own_account', '_src_held', '_src_live_labels',
                        '_src_current', '_source_rules_normalize', '_source_rules_eval');
    assert v_def !~* '(insert into|update +[a-z_]+\.|delete from|set_config|perform +[a-z_]+\.)',
        'the preview and its helpers write nothing';
    assert pg_temp.state_of($q$select workspace.app_source_rules_preview('vic@vw.example', gen_random_uuid(), '[]'::jsonb)$q$) <> 'ok',
        'a viewer owns no account: the preview refuses';
end $$;

-- 10. Nobody can borrow the item exception. --------------------------------------
-- kbe.viewer_item_wait is set only inside fireflies_hook_record. A person-reachable
-- path refuses a viewer in the function, before the trigger is ever reached.
select set_config('vw.items', (select count(*) from workspace.source_items
    where owner_principal_id = (select id from workspace.principals where handle = 'vw-vic'))::text, true);
set local role kb_engine;
do $$
begin
    perform set_config('kbe.viewer_item_wait', 'on', true);
    assert pg_temp.state_of($q$select workspace.source_item_record('sub-vw-vic',
        jsonb_build_object('source', 'drive', 'source_id', 'vw-borrow', 'title', 'T', 'body', 'x'))$q$) = '42501',
        'with the setting on, source_item_record still refuses a viewer';
    assert pg_temp.state_of($q$select * from workspace.page_save('sub-vw-vic',
        jsonb_build_object('drawer', 'projects', 'key', 'project:vw-borrow', 'title', 'T', 'body', 'b'))$q$) = '42501',
        'with the setting on, page_save still refuses a viewer';
end $$;
reset role;
do $$
begin
    assert (select count(*) from workspace.source_items where owner_principal_id = (select id from workspace.principals where handle = 'vw-vic'))
           = current_setting('vw.items')::int, 'nothing was stored';
end $$;

-- No function granted to kb_engine takes a setting's name or value from its arguments:
-- set_config appears in function text only with a quoted literal name, and no
-- granted function runs dynamic SQL.
do $$
declare
    v_bad text;
begin
    select string_agg(p.proname, ', ') into v_bad
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'workspace' and p.prokind = 'f' and has_function_privilege('kb_engine', p.oid, 'execute')
      and ((select count(*) from regexp_matches(pg_get_functiondef(p.oid), 'set_config\(', 'gi'))
           <> (select count(*) from regexp_matches(pg_get_functiondef(p.oid), 'set_config\(\s*''[a-z_.]+''', 'gi'))
           or pg_get_functiondef(p.oid) ~* '(execute +format|execute +[a-z_]+;|execute +p_|execute +v_|current_setting\(\s*[a-z_]+)');
    assert v_bad is null, 'a granted function sets a setting from an argument, or runs dynamic SQL: ' || coalesce(v_bad, '');
    assert (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'workspace' and p.prokind = 'f' and pg_get_functiondef(p.oid) ~ 'kbe\.viewer_item_wait') = 2,
        'only the trigger and fireflies_hook_record mention the exception';
end $$;

-- The two settings of a member's own topics (0113): only one function sets each, and the
-- value is always a topic slug the function matched to the caller or made itself (or '').
do $$
begin
    assert (select string_agg(p.proname, ',' order by p.proname) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'workspace' and p.prokind = 'f' and pg_get_functiondef(p.oid) ~ 'set_config\(\s*''kbe\.own_topic_grant''') = 'app_my_topic_add,app_my_topic_share_apply',
        'only app_my_topic_add (the maker''s own grant) and app_my_topic_share_apply set kbe.own_topic_grant';
    assert (select string_agg(p.proname, ',' order by p.proname) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'workspace' and p.prokind = 'f' and pg_get_functiondef(p.oid) ~ 'set_config\(\s*''kbe\.own_topic_remove''') = 'app_my_topic_remove_apply',
        'only app_my_topic_remove_apply sets kbe.own_topic_remove';
    assert not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace,
                       lateral regexp_matches(pg_get_functiondef(p.oid), 'set_config\(\s*''kbe\.own_topic_(?:grant|remove)''\s*,\s*([^,]+),', 'g') m
                       where n.nspname = 'workspace' and p.prokind = 'f' and btrim(m[1]) not in ('v_t.slug', 'v_slug', '''''')),
        'a setting is only given the matched topic slug or an empty string';
end $$;

rollback;

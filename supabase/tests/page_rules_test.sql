-- page_rules_test.sql -- checks for migration 0099 (Phase 0, slice 6a).
--
-- The curator learns from rebuilds:
--   * a rebuild (item recurate, meeting refetch) needs a reason ("what was
--     wrong?") and a scope: one drawer, 'all' pages, or 'none' (the input
--     was bad, not the curator);
--   * with a drawer or 'all', the reason is saved as an owner page rule for
--     the item's owner; the confirm code covers the reason and scope;
--   * the owner lists, adds and deletes rules (two steps for changes);
--   * the curator reads an owner's rules, and holds the first change a new
--     rule touches for the owner's yes, once per rule.
-- Rolled back at the end. Fiction only: example.com.

begin;

create or replace function pg_temp.state_of(p_sql text)
returns text
language plpgsql
as $$
begin
    execute p_sql;
    return 'ok';
exception when others then
    return sqlstate;
end;
$$;

insert into workspace.principals
    (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('pr-boss', 'Boss', 'administrator', 'pr-boss@example.com', true, 'sub-pr-boss', 'tok-pr-boss'),
    ('pr-ann',  'Ann',  'reader',        'pr-ann@example.com',  true, 'sub-pr-ann',  'tok-pr-ann');

create temp table t (name text primary key, id uuid);

insert into t values ('item', (workspace.source_item_record('sub-pr-boss', jsonb_build_object(
    'source', 'drive', 'source_id', 'doc-1', 'title', 'Acme brief', 'body', 'x'))->>'id')::uuid);
update workspace.source_items s set curated_at = now(), curator_outcome = 'applied'
 where s.id = (select id from t where name = 'item');

-- A delivered meeting with no item (left out by rules): enough to rebuild.
with a as (
    insert into workspace.source_accounts (owner_principal_id, source, account)
    select p.id, 'fireflies', 'boss@example.com' from workspace.principals p where p.handle = 'pr-boss'
    returning id)
insert into t select 'acct', a.id from a;
insert into workspace.fireflies_hooks (account_id, hook_id, fireflies_email, key_last4) values
    ((select id from t where name = 'acct'), repeat('c', 32), 'boss@example.com', 'wxyz');
insert into workspace.fireflies_deliveries (account_id, meeting_id, status, events, attempts, parts, updated_at) values
    ((select id from t where name = 'acct'), 'mtg-5', 'done', array['Transcription completed'], 1, 1, now() - interval '1 day');

create or replace function pg_temp.boss() returns jsonb language sql as $$
    select '{"kind":"mcp","principal":"sub-pr-boss"}'::jsonb;
$$;

-- 1. A rebuild needs a reason and a scope. -----------------------------------
do $$
declare
    v_item uuid := (select id from t where name = 'item');
begin
    assert pg_temp.state_of(format($q$select workspace.admin_item_recurate_preview(
        pg_temp.boss(), %L, 'no', 'project')$q$, v_item)) = '22023', 'a reason of under 3 characters is refused';
    assert pg_temp.state_of(format($q$select workspace.admin_item_recurate_preview(
        pg_temp.boss(), %L, null, 'project')$q$, v_item)) = '22023', 'a missing reason is refused';
    assert pg_temp.state_of(format($q$select workspace.admin_item_recurate_preview(
        pg_temp.boss(), %L, repeat('x', 301), 'project')$q$, v_item)) = '22023', 'a reason over 300 characters is refused';
    assert pg_temp.state_of(format($q$select workspace.admin_item_recurate_preview(
        pg_temp.boss(), %L, 'bullets stacked', 'Not A Drawer')$q$, v_item)) = '22023', 'a malformed scope is refused';
    assert pg_temp.state_of(format($q$select workspace.admin_item_recurate_preview(
        pg_temp.boss(), %L, 'bullets stacked', null)$q$, v_item)) = '22023', 'a missing scope is refused';
end $$;

-- 2. The preview says what it will remember; the code covers it. -------------
do $$
declare
    v_item uuid := (select id from t where name = 'item');
    v      jsonb;
begin
    v := workspace.admin_item_recurate_preview(pg_temp.boss(), v_item,
        'Meeting bullets go under Timeline, not Notes', 'project');
    assert v->>'preview' like '%Re-run the curator%', 'the recurate preview is still there';
    assert v->>'preview' like '%Meeting bullets go under Timeline, not Notes%', 'preview quotes the rule';
    assert v->>'preview' like '%project pages%', 'preview names where the rule applies';
    assert v->>'preview' like '%waits for your yes%', 'preview says the first change under it waits';
    assert not exists (select 1 from workspace.owner_page_rules), 'a preview saves no rule';

    assert pg_temp.state_of(format($q$select workspace.admin_item_recurate_apply(
        pg_temp.boss(), %L, 'something else', 'project', %L)$q$, v_item, v->>'confirm_code')) = 'KB002',
        'the code is only good for the reason it was shown with';
    assert pg_temp.state_of(format($q$select workspace.admin_item_recurate_apply(
        pg_temp.boss(), %L, 'Meeting bullets go under Timeline, not Notes', 'all', %L)$q$, v_item, v->>'confirm_code')) = 'KB002',
        'the code is only good for the scope it was shown with';
end $$;

-- 3. Apply saves the rule for the item's owner. ------------------------------
do $$
declare
    v_item uuid := (select id from t where name = 'item');
    v      jsonb;
    r      workspace.owner_page_rules;
begin
    v := workspace.admin_item_recurate_preview(pg_temp.boss(), v_item, 'Meeting bullets go under Timeline, not Notes', 'project');
    v := workspace.admin_item_recurate_apply(pg_temp.boss(), v_item, 'Meeting bullets go under Timeline, not Notes',
                                             'project', v->>'confirm_code');
    assert (v->>'applied')::boolean, 'apply says applied';

    select * into r from workspace.owner_page_rules;
    assert r.rule = 'Meeting bullets go under Timeline, not Notes', 'the reason is the rule';
    assert r.drawer = 'project', 'for the drawer given';
    assert r.origin = 'rebuild' and r.item_id = v_item, 'it remembers the rebuild that taught it';
    assert r.owner_principal_id = (select id from workspace.principals where handle = 'pr-boss'), 'owned by the item''s owner';
    assert r.held_at is null, 'not yet used';
    assert (select curated_at is null from workspace.source_items where id = v_item), 'the item still goes back to the curator';
    assert exists (select 1 from workspace.events e where e.event = 'admin.item_recurate'
                   and e.attrs->>'rule_scope' = 'project' and e.attrs ? 'rule_id'), 'the log names the rule';
end $$;

-- 4. Scope 'none' remembers nothing. -----------------------------------------
do $$
declare
    v_item uuid := (select id from t where name = 'item');
    v      jsonb;
begin
    v := workspace.admin_item_recurate_preview(pg_temp.boss(), v_item, 'The transcript was half done', 'none');
    assert v->>'preview' like '%will not remember%', 'preview says no rule';
    perform workspace.admin_item_recurate_apply(pg_temp.boss(), v_item, 'The transcript was half done', 'none', v->>'confirm_code');
    assert (select count(*) from workspace.owner_page_rules) = 1, 'no second rule';
end $$;

-- 5. A meeting refetch teaches the same way; 'all' means every drawer. -------
do $$
declare
    v jsonb;
begin
    v := workspace.admin_meeting_refetch_preview(pg_temp.boss(), 'mtg-5', null, 'Keep action items as a list', 'all');
    assert v->>'preview' like '%Fireflies%', 'the refetch preview is still there';
    assert v->>'preview' like '%all pages%', 'preview names all pages';
    v := workspace.admin_meeting_refetch_apply(pg_temp.boss(), 'mtg-5', null, 'Keep action items as a list', 'all',
                                               v->>'confirm_code');
    assert v->>'meeting_id' = 'mtg-5' and v ? 'account_id', 'apply still says what to fetch';
    assert exists (select 1 from workspace.owner_page_rules r
                   where r.rule = 'Keep action items as a list' and r.drawer is null and r.item_id is null
                     and r.owner_principal_id = (select id from workspace.principals where handle = 'pr-boss')),
        'the rule is for all pages, owned by the account''s owner';
end $$;

-- 6. The owner lists, adds and deletes rules. --------------------------------
do $$
declare
    v      jsonb;
    v_list jsonb;
    v_id   uuid;
begin
    v_list := workspace.admin_page_rules(pg_temp.boss());
    assert jsonb_array_length(v_list) = 2, 'both rules are listed';
    assert v_list->0 ? 'id' and v_list->0 ? 'rule' and v_list->0 ? 'drawer' and v_list->0 ? 'origin'
           and v_list->0 ? 'owner_email', 'each with what it is and whose';

    v := workspace.admin_page_rule_add_preview(pg_temp.boss(), 'Never put prices on people pages', 'person');
    assert v->>'preview' like '%Never put prices on people pages%' and v->>'preview' like '%person pages%', 'add preview';
    assert pg_temp.state_of(format($q$select workspace.admin_page_rule_add_apply(
        pg_temp.boss(), 'Never put prices on people pages', 'all', %L)$q$, v->>'confirm_code')) = 'KB002',
        'the add code covers the scope';
    perform workspace.admin_page_rule_add_apply(pg_temp.boss(), 'Never put prices on people pages', 'person', v->>'confirm_code');
    select id into v_id from workspace.owner_page_rules where rule = 'Never put prices on people pages';
    assert (select origin from workspace.owner_page_rules where id = v_id) = 'owner', 'an added rule is the owner''s';
    assert pg_temp.state_of($q$select workspace.admin_page_rule_add_preview(
        pg_temp.boss(), 'Keep action items as a list', 'all')$q$) = 'KB001', 'the same rule twice is refused';
    assert pg_temp.state_of($q$select workspace.admin_page_rule_add_preview(
        pg_temp.boss(), 'Anything', 'none')$q$) = '22023', 'an added rule needs a drawer or all';

    v := workspace.admin_page_rule_delete_preview(pg_temp.boss(), v_id);
    assert v->>'preview' like '%Never put prices on people pages%', 'delete preview quotes the rule';
    perform workspace.admin_page_rule_delete_apply(pg_temp.boss(), v_id, v->>'confirm_code');
    assert not exists (select 1 from workspace.owner_page_rules where id = v_id), 'the rule is gone';
    assert pg_temp.state_of(format($q$select workspace.admin_page_rule_delete_preview(pg_temp.boss(), %L)$q$, v_id)) = '22023',
        'deleting it again is a bad argument';
    assert exists (select 1 from workspace.events e where e.event = 'admin.page_rule_delete'), 'the delete is logged';
end $$;

-- 7. At most 25 rules per owner. ---------------------------------------------
do $$
declare
    v_owner uuid := (select id from workspace.principals where handle = 'pr-boss');
begin
    insert into workspace.owner_page_rules (owner_principal_id, drawer, rule, origin)
    select v_owner, 'project', 'filler rule ' || g, 'owner' from generate_series(1, 23) g;
    assert (select count(*) from workspace.owner_page_rules) = 25, 'now 25';
    assert pg_temp.state_of($q$select workspace.admin_page_rule_add_preview(
        pg_temp.boss(), 'one too many', 'project')$q$) = 'KB001', 'a 26th rule is refused';
    assert pg_temp.state_of(format($q$select workspace.admin_item_recurate_preview(
        pg_temp.boss(), %L, 'one too many', 'project')$q$, (select id from t where name = 'item'))) = 'KB001',
        'a rebuild that would add a 26th rule is refused';
    assert pg_temp.state_of(format($q$select workspace.admin_item_recurate_preview(
        pg_temp.boss(), %L, 'input was bad', 'none')$q$, (select id from t where name = 'item'))) = 'ok',
        'a rebuild with no rule still works when the list is full';
    delete from workspace.owner_page_rules where rule like 'filler rule %';
end $$;

-- 8. The curator reads the rules of an item's owner and holds the first -----
--    change once (0100: by item, so one owner's item never reaches another's
--    rules).
do $$
declare
    v_item  uuid := (select id from t where name = 'item');
    v_rule  uuid := (select id from workspace.owner_page_rules where drawer = 'project');
    v_ann   uuid;
    v       jsonb;
begin
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, content_hash)
    select p.id, 'drive', 'ann-doc', 1, 'Ann doc', 'y', 'h-ann' from workspace.principals p where p.handle = 'pr-ann'
    returning id into v_ann;

    v := workspace.curator_page_rules(v_item);
    assert jsonb_array_length(v) = 2, 'the curator sees the item owner''s two rules';
    assert (select bool_and(x ? 'id' and x ? 'drawer' and x ? 'rule' and x ? 'held')
            from jsonb_array_elements(v) x), 'each with id, drawer, rule and whether it was used';
    assert jsonb_array_length(workspace.curator_page_rules(v_ann)) = 0, 'another owner''s item sees none';
    assert jsonb_array_length(workspace.curator_page_rules('00000000-0000-0000-0000-0000000000ff')) = 0,
        'an unknown item sees none';

    assert not workspace.curator_rule_hold_once(v_ann, v_rule), 'another owner''s item never uses up a rule';
    assert workspace.curator_rule_hold_once(v_item, v_rule), 'the first change under a new rule is held';
    assert not workspace.curator_rule_hold_once(v_item, v_rule), 'only once';
    assert (select x->>'held' from jsonb_array_elements(workspace.curator_page_rules(v_item)) x
            where (x->>'id')::uuid = v_rule) = 'true', 'the curator sees it was used';
    assert not workspace.curator_rule_hold_once(v_item, '00000000-0000-0000-0000-0000000000ff'),
        'an unknown rule holds nothing';
end $$;

-- 9. Guards. -----------------------------------------------------------------
do $$
begin
    assert pg_temp.state_of($q$select workspace.admin_page_rules('{"kind":"app","principal":"pr-ann@example.com"}')$q$) = '42501',
        'a reader may not list rules';
    assert pg_temp.state_of($q$select workspace.admin_page_rule_add_preview(
        '{"kind":"app","principal":"pr-ann@example.com"}', 'x rule', 'all')$q$) = '42501', 'nor add one';
end $$;

-- 10. Who may execute. -------------------------------------------------------
do $$
declare
    v_fn regprocedure;
    v_n  integer := 0;
begin
    for v_fn in
        select p.oid::regprocedure from pg_proc p
        where p.pronamespace = 'workspace'::regnamespace
          and p.proname in ('admin_page_rules', 'admin_page_rule_add_preview', 'admin_page_rule_add_apply',
                            'admin_page_rule_delete_preview', 'admin_page_rule_delete_apply',
                            'admin_item_recurate_preview', 'admin_item_recurate_apply',
                            'admin_meeting_refetch_preview', 'admin_meeting_refetch_apply',
                            'curator_page_rules', 'curator_rule_hold_once')
    loop
        v_n := v_n + 1;
        assert has_function_privilege('kb_engine', v_fn, 'execute'), v_fn::text || ': kb_engine may run it';
        assert not has_function_privilege('kb_ingest', v_fn, 'execute'), v_fn::text || ': kb_ingest may not';
        assert not has_function_privilege('anon', v_fn, 'execute'), v_fn::text || ': anon may not';
    end loop;
    assert v_n = 11, format('expected 11 functions (old rebuild signatures dropped), found %s', v_n);
end $$;

rollback;

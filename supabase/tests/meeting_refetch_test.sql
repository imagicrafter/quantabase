-- meeting_refetch_test.sql -- checks for migration 0098 (Phase 0, slice 4).
--
-- Re-fetching a delivered Fireflies meeting:
--   * the preview names the account and what the meeting's items wrote;
--   * apply undoes those writes (0097's undo, every part and version), hands
--     the latest version of each part back to the curator, and sets the
--     delivery to 'pending' so the Engine fetches the meeting again;
--   * apply returns the account and meeting the Engine must fetch.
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
    ('mf-boss', 'Boss', 'administrator', 'mf-boss@example.com', true, 'sub-mf-boss', 'tok-mf-boss'),
    ('mf-ann',  'Ann',  'reader',        'mf-ann@example.com',  true, 'sub-mf-ann',  'tok-mf-ann');

create temp table t (name text primary key, id uuid);

-- Two Fireflies accounts, both fed by webhook.
with a as (
    insert into workspace.source_accounts (owner_principal_id, source, account)
    select p.id, 'fireflies', 'boss@example.com' from workspace.principals p where p.handle = 'mf-boss'
    returning id)
insert into t select 'acct1', a.id from a;
with a as (
    insert into workspace.source_accounts (owner_principal_id, source, account)
    select p.id, 'fireflies', 'ann@example.com' from workspace.principals p where p.handle = 'mf-ann'
    returning id)
insert into t select 'acct2', a.id from a;
insert into workspace.fireflies_hooks (account_id, hook_id, fireflies_email, key_last4) values
    ((select id from t where name = 'acct1'), repeat('a', 32), 'boss@example.com', 'abcd'),
    ((select id from t where name = 'acct2'), repeat('b', 32), 'ann@example.com', 'efgh');

-- Delivered meetings: mtg-7 (two parts) on account 1; mtg-8 on both
-- accounts; mtg-9 delivered but left out by the owner's rules (no item).
insert into workspace.fireflies_deliveries (account_id, meeting_id, status, events, attempts, parts, updated_at) values
    ((select id from t where name = 'acct1'), 'mtg-7', 'done', array['Transcription completed'], 1, 2, now() - interval '1 day'),
    ((select id from t where name = 'acct1'), 'mtg-8', 'done', array['Transcription completed'], 1, 1, now() - interval '1 day'),
    ((select id from t where name = 'acct2'), 'mtg-8', 'done', array['Transcription completed'], 1, 1, now() - interval '1 day'),
    ((select id from t where name = 'acct1'), 'mtg-9', 'done', array['Transcription completed'], 1, 1, now() - interval '1 day');

create or replace function pg_temp.item(p_name text, p_source_id text, p_version int)
returns void language sql as $$
    with s as (
        insert into workspace.source_items (owner_principal_id, source, source_id, version, content_hash,
                                            title, body, account_id, curated_at, curator_outcome)
        select p.id, 'fireflies', p_source_id, p_version, md5(p_name), 'Acme review', 'text ' || p_name,
               (select id from t where name = 'acct1'), now(), 'applied'
        from workspace.principals p where p.handle = 'mf-boss'
        returning id)
    insert into t select p_name, s.id from s;
$$;
select pg_temp.item('p1v1', 'mtg-7', 1);
select pg_temp.item('p1v2', 'mtg-7', 2);
select pg_temp.item('p2v1', 'mtg-7#part2', 1);

-- A hand-made project page; part 1 adds a bullet, part 2 another.
insert into workspace.pages (id, owner_principal_id, drawer, key, title, body, content_hash, sources)
select '00000000-0000-0000-0000-0000000000d1', p.id, 'project', 'project:acme-review', 'Acme Review',
       E'# Acme Review\n\n## Timeline\n- 2026-11-01: started', 'h1', '[]'::jsonb
from workspace.principals p where p.handle = 'mf-boss';
update workspace.pages p
   set body = p.body || E'\n- 2026-12-02: review meeting held',
       sources = p.sources || jsonb_build_array(jsonb_build_object('item', (select id from t where name = 'p1v2')))
 where p.id = '00000000-0000-0000-0000-0000000000d1';
update workspace.pages p
   set body = p.body || E'\n- 2026-12-02: budget raised',
       sources = p.sources || jsonb_build_array(jsonb_build_object('item', (select id from t where name = 'p2v1')))
 where p.id = '00000000-0000-0000-0000-0000000000d1';

-- The meeting page, made by part 1 and untouched since.
insert into workspace.pages (id, owner_principal_id, drawer, key, title, body, content_hash, sources)
select '00000000-0000-0000-0000-0000000000d2', p.id, 'meeting', 'meeting:mtg-7', 'Acme review',
       E'# Acme review\n\n## Summary\n- Review held.', 'h2',
       jsonb_build_array(jsonb_build_object('item', (select id from t where name = 'p1v2')))
from workspace.principals p where p.handle = 'mf-boss';

-- 1. Preview changes nothing and says what will happen. ----------------------
do $$
declare
    v_admin constant jsonb := '{"kind":"app","principal":"mf-boss@example.com"}';
    v       jsonb;
begin
    v := workspace.admin_meeting_refetch_preview(v_admin, 'mtg-7', null, 'input was bad', 'none');
    assert v->>'preview' like '%mtg-7%', 'preview names the meeting';
    assert v->>'preview' like '%boss@example.com%', 'preview names the Fireflies account';
    assert v->>'preview' like '%Acme Review%', 'preview names the project page';
    assert v->>'preview' like '%meeting:mtg-7%', 'preview names the meeting page';
    assert v->>'preview' like '%Fireflies%', 'preview says it fetches from Fireflies';
    assert (select status from workspace.fireflies_deliveries
            where meeting_id = 'mtg-7') = 'done', 'preview does not touch the delivery';
    assert (select body from workspace.pages where id = '00000000-0000-0000-0000-0000000000d1')
           like '%review meeting held%', 'preview does not change the page';
end $$;

-- 2. Apply. ------------------------------------------------------------------
do $$
declare
    v_admin constant jsonb := '{"kind":"mcp","principal":"sub-mf-boss"}';
    v_code  text;
    v       jsonb;
    v_body  text;
begin
    v_code := workspace.admin_meeting_refetch_preview(v_admin, 'mtg-7', null, 'input was bad', 'none')->>'confirm_code';
    assert pg_temp.state_of($q$select workspace.admin_meeting_refetch_apply(
        '{"kind":"mcp","principal":"sub-mf-boss"}', 'mtg-7', null, 'input was bad', 'none', 'nope')$q$) = 'KB002', 'apply needs the code';
    v := workspace.admin_meeting_refetch_apply(v_admin, 'mtg-7', null, 'input was bad', 'none', v_code);

    assert (v->>'applied')::boolean, 'apply says applied';
    assert v->>'meeting_id' = 'mtg-7', 'apply returns the meeting to fetch';
    assert (v->>'account_id')::uuid = (select id from t where name = 'acct1'), 'apply returns the account to fetch';

    v_body := (select body from workspace.pages where id = '00000000-0000-0000-0000-0000000000d1');
    assert v_body not like '%review meeting held%', 'part 1''s bullet is gone';
    assert v_body not like '%budget raised%', 'part 2''s bullet is gone';
    assert v_body like '%2026-11-01: started%', 'the hand-written line stays';
    assert (select deleted_at is not null from workspace.pages where id = '00000000-0000-0000-0000-0000000000d2'),
        'the untouched meeting page is deleted (it can be restored)';

    assert (select curated_at is null and curator_attempts = 0 from workspace.source_items
            where id = (select id from t where name = 'p1v2')), 'part 1''s latest version goes back to the curator';
    assert (select curated_at is null from workspace.source_items
            where id = (select id from t where name = 'p2v1')), 'part 2 goes back to the curator';
    assert (select curated_at is not null from workspace.source_items
            where id = (select id from t where name = 'p1v1')), 'the older version stays done';

    assert (select status = 'pending' and attempts = 2 and reason is null
            from workspace.fireflies_deliveries
            where account_id = (select id from t where name = 'acct1') and meeting_id = 'mtg-7'),
        'the delivery is pending again, so the Engine fetches it';
    assert exists (select 1 from workspace.events e
                   where e.event = 'admin.meeting_refetch' and e.attrs->>'meeting_id' = 'mtg-7'
                     and e.attrs->>'caller_kind' = 'mcp'),
        'the change is logged';

    -- While that fetch runs, a second re-fetch is refused.
    assert pg_temp.state_of($q$select workspace.admin_meeting_refetch_preview(
        '{"kind":"app","principal":"mf-boss@example.com"}', 'mtg-7', null, 'input was bad', 'none')$q$) = 'KB001',
        'a meeting being fetched now cannot be re-fetched';
end $$;

-- 3. A meeting on two accounts needs the account. ----------------------------
do $$
declare
    v_admin constant jsonb := '{"kind":"app","principal":"mf-boss@example.com"}';
begin
    assert pg_temp.state_of($q$select workspace.admin_meeting_refetch_preview(
        '{"kind":"app","principal":"mf-boss@example.com"}', 'mtg-8', null, 'input was bad', 'none')$q$) = '22023',
        'a meeting on two accounts needs the account';
    assert workspace.admin_meeting_refetch_preview(v_admin, 'mtg-8', (select id from t where name = 'acct2'), 'input was bad', 'none')->>'preview'
           like '%ann@example.com%', 'with the account it is clear';
end $$;

-- 4. A meeting the rules left out has nothing to undo. -----------------------
do $$
declare
    v_admin constant jsonb := '{"kind":"app","principal":"mf-boss@example.com"}';
    v       jsonb;
begin
    v := workspace.admin_meeting_refetch_preview(v_admin, 'mtg-9', null, 'input was bad', 'none');
    assert v->>'preview' like '%no item%', 'preview says no item is stored for it';
    v := workspace.admin_meeting_refetch_apply(v_admin, 'mtg-9', null, 'input was bad', 'none', v->>'confirm_code');
    assert (select status from workspace.fireflies_deliveries where meeting_id = 'mtg-9') = 'pending',
        'it is still fetched again';
end $$;

-- 5. Guards. -----------------------------------------------------------------
do $$
begin
    assert pg_temp.state_of($q$select workspace.admin_meeting_refetch_preview(
        '{"kind":"app","principal":"mf-ann@example.com"}', 'mtg-8', null, 'input was bad', 'none')$q$) = '42501',
        'a reader may not re-fetch a meeting';
    assert pg_temp.state_of($q$select workspace.admin_meeting_refetch_preview(
        '{"kind":"app","principal":"mf-boss@example.com"}', 'mtg-404', null, 'input was bad', 'none')$q$) = '22023',
        'a meeting never delivered is a bad argument';
    assert pg_temp.state_of($q$select workspace.admin_meeting_refetch_preview(
        '{"kind":"app","principal":"mf-boss@example.com"}', 'bad id!', null, 'input was bad', 'none')$q$) = '22023',
        'a malformed meeting id is a bad argument';
end $$;

-- 6. Who may execute. --------------------------------------------------------
do $$
declare
    v_fn regprocedure;
    v_n  integer := 0;
begin
    for v_fn in
        select p.oid::regprocedure from pg_proc p
        where p.pronamespace = 'workspace'::regnamespace
          and p.proname in ('admin_meeting_refetch_preview', 'admin_meeting_refetch_apply')
    loop
        v_n := v_n + 1;
        assert has_function_privilege('kb_engine', v_fn, 'execute'), v_fn::text || ': kb_engine may run it';
        assert not has_function_privilege('kb_ingest', v_fn, 'execute'), v_fn::text || ': kb_ingest may not';
        assert not has_function_privilege('anon', v_fn, 'execute'), v_fn::text || ': anon may not';
    end loop;
    assert v_n = 2, format('expected 2 functions, found %s', v_n);
end $$;

rollback;

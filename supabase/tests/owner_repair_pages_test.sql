-- owner_repair_pages_test.sql -- checks for migration 0095 (Phase 0, slice 1).
--
-- One caller shape, {kind, principal}, for the new repair functions:
--   app  principal = the Access email
--   mcp  principal = the OAuth subject
--   cli  principal = the person's own bearer token (hashed here, never stored)
-- Only an active administrator gets through. Page delete and restore use the
-- admin preview/apply pattern (0033): preview changes nothing and returns a
-- one-time code; apply needs that code. Rolled back at the end.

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
    ('ada', 'Ada Admin', 'administrator', 'ada@example.com', true, 'sub-ada',
     encode(sha256(convert_to('tok-ada-plain', 'UTF8')), 'hex')),
    ('rex', 'Rex Reader', 'reader', 'rex@example.com', true, 'sub-rex',
     encode(sha256(convert_to('tok-rex-plain', 'UTF8')), 'hex')),
    ('old', 'Old Admin', 'administrator', 'old@example.com', false, 'sub-old',
     encode(sha256(convert_to('tok-old-plain', 'UTF8')), 'hex'));

insert into workspace.pages (id, owner_principal_id, drawer, key, title, body, content_hash)
select '00000000-0000-0000-0000-0000000000b1', p.id, 'meeting', 'meeting:acme-kickoff',
       'Acme kickoff', 'Short page.', 'h1'
from workspace.principals p where p.handle = 'ada';

create temp table t_code (step text primary key, code text);

-- 1. Who may call. -----------------------------------------------------------
do $$
declare
    v_page constant uuid := '00000000-0000-0000-0000-0000000000b1';
begin
    assert pg_temp.state_of(format($q$select workspace.admin_page_delete_preview(
        '{"kind":"app","principal":"ada@example.com"}', %L)$q$, v_page)) = 'ok',
        'app caller (Access email) is let in';
    assert pg_temp.state_of(format($q$select workspace.admin_page_delete_preview(
        '{"kind":"mcp","principal":"sub-ada"}', %L)$q$, v_page)) = 'ok',
        'mcp caller (OAuth subject) is let in';
    assert pg_temp.state_of(format($q$select workspace.admin_page_delete_preview(
        '{"kind":"cli","principal":"tok-ada-plain"}', %L)$q$, v_page)) = 'ok',
        'cli caller (own bearer token) is let in';

    assert pg_temp.state_of(format($q$select workspace.admin_page_delete_preview(
        '{"kind":"app","principal":"rex@example.com"}', %L)$q$, v_page)) = '42501',
        'a reader is refused';
    assert pg_temp.state_of(format($q$select workspace.admin_page_delete_preview(
        '{"kind":"app","principal":"old@example.com"}', %L)$q$, v_page)) = '42501',
        'an inactive administrator is refused';
    assert pg_temp.state_of(format($q$select workspace.admin_page_delete_preview(
        '{"kind":"cli","principal":"not-a-token"}', %L)$q$, v_page)) = '42501',
        'a wrong token is refused';
    assert pg_temp.state_of(format($q$select workspace.admin_page_delete_preview(
        '{"kind":"cli","principal":"tok-ada-plain-x"}', %L)$q$, v_page)) = '42501',
        'a near-miss token is refused';
    assert pg_temp.state_of(format($q$select workspace.admin_page_delete_preview(
        '{"kind":"webhook","principal":"ada@example.com"}', %L)$q$, v_page)) = '22023',
        'an unknown caller kind is refused as a bad argument';
    assert pg_temp.state_of(format($q$select workspace.admin_page_delete_preview(
        '{"kind":"app"}', %L)$q$, v_page)) = '42501',
        'a caller with no principal is refused';
    assert pg_temp.state_of(format($q$select workspace.admin_page_delete_preview(
        null, %L)$q$, v_page)) = '22023',
        'no caller at all is refused';
end $$;

-- 2. Delete: preview changes nothing; apply needs the code, once. ------------
do $$
declare
    v_page   constant uuid := '00000000-0000-0000-0000-0000000000b1';
    v_caller constant jsonb := '{"kind":"app","principal":"ada@example.com"}';
    v_prev   jsonb;
    v_done   jsonb;
begin
    v_prev := workspace.admin_page_delete_preview(v_caller, v_page);
    assert v_prev->>'preview' like '%Acme kickoff%', 'preview names the page';
    assert v_prev->>'confirm_code' is not null, 'preview returns a code';
    assert (select deleted_at is null from workspace.pages where id = v_page),
        'preview does not delete';

    assert pg_temp.state_of(format($q$select workspace.admin_page_delete_apply(%L, %L, 'wrong')$q$,
        v_caller, v_page)) = 'KB002', 'a wrong code is refused';

    v_done := workspace.admin_page_delete_apply(v_caller, v_page, v_prev->>'confirm_code');
    assert (v_done->>'applied')::boolean, 'apply reports applied';
    assert (select deleted_at is not null from workspace.pages where id = v_page),
        'apply soft-deletes the page';

    assert pg_temp.state_of(format($q$select workspace.admin_page_delete_apply(%L, %L, %L)$q$,
        v_caller, v_page, v_prev->>'confirm_code')) = 'KB002', 'a code works once';
    assert pg_temp.state_of(format($q$select workspace.admin_page_delete_preview(%L, %L)$q$,
        v_caller, v_page)) = 'KB001', 'deleting a deleted page is refused';

    assert exists (select 1 from workspace.events e
                   where e.event = 'admin.page_delete' and e.attrs->>'actor' = 'ada'
                     and e.attrs->>'caller_kind' = 'app'),
        'the change is logged with who did it and how they called';
end $$;

-- 3. Restore. ----------------------------------------------------------------
do $$
declare
    v_page   constant uuid := '00000000-0000-0000-0000-0000000000b1';
    v_caller constant jsonb := '{"kind":"mcp","principal":"sub-ada"}';
    v_prev   jsonb;
begin
    v_prev := workspace.admin_page_restore_preview(v_caller, v_page);
    assert (select deleted_at is not null from workspace.pages where id = v_page),
        'restore preview does not restore';
    perform workspace.admin_page_restore_apply(v_caller, v_page, v_prev->>'confirm_code');
    assert (select deleted_at is null from workspace.pages where id = v_page),
        'restore brings the page back';
    assert pg_temp.state_of(format($q$select workspace.admin_page_restore_preview(%L, %L)$q$,
        v_caller, v_page)) = 'KB001', 'restoring a live page is refused';
end $$;

-- 4. Restore is refused when a live page already holds the key. -------------
do $$
declare
    v_page   constant uuid := '00000000-0000-0000-0000-0000000000b1';
    v_caller constant jsonb := '{"kind":"cli","principal":"tok-ada-plain"}';
    v_prev   jsonb;
begin
    v_prev := workspace.admin_page_delete_preview(v_caller, v_page);
    perform workspace.admin_page_delete_apply(v_caller, v_page, v_prev->>'confirm_code');
    insert into workspace.pages (owner_principal_id, drawer, key, title, body, content_hash)
    select p.id, 'meeting', 'meeting:acme-kickoff', 'Acme kickoff (new)', 'New page.', 'h2'
    from workspace.principals p where p.handle = 'ada';
    assert pg_temp.state_of(format($q$select workspace.admin_page_restore_preview(%L, %L)$q$,
        v_caller, v_page)) = 'KB001', 'restore refused while another live page has the key';
end $$;

-- 5. An unknown page id is a bad argument, the same for everyone. ------------
do $$
begin
    assert pg_temp.state_of($q$select workspace.admin_page_delete_preview(
        '{"kind":"app","principal":"ada@example.com"}', '00000000-0000-0000-0000-0000000000ff')$q$) = '22023',
        'unknown page id';
end $$;

-- 6. Who may execute. --------------------------------------------------------
do $$
declare
    v_fn  regprocedure;
    v_n   integer := 0;
begin
    for v_fn in
        select p.oid::regprocedure from pg_proc p
        where p.pronamespace = 'workspace'::regnamespace
          and p.proname in ('admin_page_delete_preview', 'admin_page_delete_apply',
                            'admin_page_restore_preview', 'admin_page_restore_apply')
    loop
        v_n := v_n + 1;
        assert has_function_privilege('kb_engine', v_fn, 'execute'), v_fn::text || ': kb_engine may run it';
        assert not has_function_privilege('kb_ingest', v_fn, 'execute'), v_fn::text || ': kb_ingest (shared puller role) may not';
        assert not has_function_privilege('anon', v_fn, 'execute'), v_fn::text || ': anon may not';
        assert not has_function_privilege('authenticated', v_fn, 'execute'), v_fn::text || ': authenticated may not';
    end loop;
    assert v_n = 4, format('expected 4 page repair functions, found %s', v_n);
    for v_fn in
        select p.oid::regprocedure from pg_proc p
        where p.pronamespace = 'workspace'::regnamespace and p.proname = '_caller_admin'
    loop
        assert not has_function_privilege('kb_engine', v_fn, 'execute'), 'the caller helper is internal';
    end loop;
end $$;

rollback;

-- curator_left_out_test.sql -- checks for migration 0096 (Phase 0, slice 2).
--
-- The curator's "left out" and "repaired" lines are kept per item, the
-- latest run only, and an administrator reads them (with the item's outcome,
-- its kept reason and any uncertain decisions) through admin_item_left_out.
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
    ('lo-boss', 'Boss', 'administrator', 'lo-boss@example.com', true, 'sub-lo-boss', 'tok-lo-boss'),
    ('lo-ann',  'Ann',  'reader',        'lo-ann@example.com',  true, 'sub-lo-ann',  'tok-lo-ann');

create temp table t_item (id uuid);
insert into t_item
select (workspace.source_item_record('sub-lo-boss', jsonb_build_object(
    'source', 'drive', 'source_id', 'lo-1', 'title', 'Northwind newsletter', 'body', 'x'))->>'id')::uuid;

do $$
declare
    v_item   uuid := (select id from t_item);
    v_admin  constant jsonb := '{"kind":"app","principal":"lo-boss@example.com"}';
    v        jsonb;
begin
    -- 1. First run: two left out, one repaired.
    perform workspace.curator_left_out_record(v_item,
        array['new page "org:northwind": left out: bulk or marketing mail makes no new page',
              'update "project:acme": patches and links left out: fields-only item'],
        array['append-bullet in "Timeline": the sending clause was dropped']);
    v := workspace.admin_item_left_out(v_admin, v_item);
    assert v->'item'->>'title' = 'Northwind newsletter', 'the item is named';
    assert jsonb_array_length(v->'left_out') = 2, 'both left-out lines are kept';
    assert jsonb_array_length(v->'repaired') = 1, 'the repaired line is kept';
    assert v->'left_out'->>0 like 'new page "org:northwind"%', 'lines keep their order';

    -- 2. A re-run replaces the earlier lines; it never stacks them.
    perform workspace.curator_left_out_record(v_item,
        array['new page "org:northwind": left out: still bulk mail'], array[]::text[]);
    v := workspace.admin_item_left_out(v_admin, v_item);
    assert jsonb_array_length(v->'left_out') = 1, 'a re-run replaces the left-out lines';
    assert jsonb_array_length(v->'repaired') = 0, 'a re-run replaces the repaired lines';

    -- 3. Empty lists clear the item.
    perform workspace.curator_left_out_record(v_item, array[]::text[], array[]::text[]);
    v := workspace.admin_item_left_out(v_admin, v_item);
    assert jsonb_array_length(v->'left_out') = 0 and jsonb_array_length(v->'repaired') = 0,
        'empty lists clear the item';

    -- 4. Long lines are cut, and at most 100 lines are kept per kind.
    perform workspace.curator_left_out_record(v_item,
        array(select repeat('x', 5000) from generate_series(1, 150)), null);
    v := workspace.admin_item_left_out(v_admin, v_item);
    assert jsonb_array_length(v->'left_out') = 100, 'at most 100 lines per kind';
    assert length(v->'left_out'->>0) = 1000, 'a line is cut to 1000 characters';

    -- 5. Uncertain decisions for the item are shown too.
    perform workspace.curator_uncertain_record(v_item, 'field:deal:acme:stage', array['lead', 'won', 'proposal']);
    v := workspace.admin_item_left_out(v_admin, v_item);
    assert v->'uncertain'->0->>'decision' = 'field:deal:acme:stage', 'uncertain decisions are shown';
end $$;

-- 6. Guards.
do $$
declare
    v_item uuid := (select id from t_item);
begin
    assert pg_temp.state_of(format($q$select workspace.admin_item_left_out(
        '{"kind":"app","principal":"lo-ann@example.com"}', %L)$q$, v_item)) = '42501',
        'a reader may not read the reasons';
    assert pg_temp.state_of($q$select workspace.admin_item_left_out(
        '{"kind":"app","principal":"lo-boss@example.com"}', '00000000-0000-0000-0000-0000000000ff')$q$) = '22023',
        'an unknown item is a bad argument';
    assert pg_temp.state_of($q$select workspace.curator_left_out_record(
        '00000000-0000-0000-0000-0000000000ff', array['x'], null)$q$) = '22023',
        'recording for an unknown item is refused';
end $$;

-- 7. Who may execute, and nobody reads the table directly.
do $$
declare
    v_fn regprocedure;
    v_n  integer := 0;
begin
    for v_fn in
        select p.oid::regprocedure from pg_proc p
        where p.pronamespace = 'workspace'::regnamespace
          and p.proname in ('curator_left_out_record', 'admin_item_left_out')
    loop
        v_n := v_n + 1;
        assert has_function_privilege('kb_engine', v_fn, 'execute'), v_fn::text || ': kb_engine may run it';
        assert not has_function_privilege('kb_ingest', v_fn, 'execute'), v_fn::text || ': kb_ingest may not';
        assert not has_function_privilege('anon', v_fn, 'execute'), v_fn::text || ': anon may not';
        assert not has_function_privilege('authenticated', v_fn, 'execute'), v_fn::text || ': authenticated may not';
    end loop;
    assert v_n = 2, format('expected 2 functions, found %s', v_n);
    assert not has_table_privilege('kb_engine', 'workspace.curator_left_out', 'select'), 'no table read for kb_engine';
    assert not has_table_privilege('kb_ingest', 'workspace.curator_left_out', 'select'), 'no table read for kb_ingest';
    assert not has_table_privilege('anon', 'workspace.curator_left_out', 'select'), 'no table read for anon';
end $$;

rollback;

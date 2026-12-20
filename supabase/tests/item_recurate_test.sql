-- item_recurate_test.sql -- checks for migration 0097 (Phase 0, slice 3).
--
-- Re-running the curator on one item REPLACES what it wrote; it never stacks.
--   * A trigger records the lines each item added to each page (the item is
--     the new entry in the page's sources list).
--   * admin_item_recurate_preview/apply undoes them for the item and all its
--     versions: lines still there word for word come off, a line someone has
--     since edited stays and is named, a page the item made and nothing else
--     wrote to is deleted, the item's source marks come off, and the latest
--     version is handed back to the curator.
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
    ('rc-boss', 'Boss', 'administrator', 'rc-boss@example.com', true, 'sub-rc-boss', 'tok-rc-boss'),
    ('rc-ann',  'Ann',  'reader',        'rc-ann@example.com',  true, 'sub-rc-ann',  'tok-rc-ann');

create temp table t (name text primary key, id uuid);

-- Two versions of one meeting (a re-fetch), and an unrelated item.
insert into t values ('v1', (workspace.source_item_record('sub-rc-boss', jsonb_build_object(
    'source', 'drive', 'source_id', 'mtg-1', 'title', 'Acme kickoff', 'body', 'first'))->>'id')::uuid);
insert into t values ('v2', (workspace.source_item_record('sub-rc-boss', jsonb_build_object(
    'source', 'drive', 'source_id', 'mtg-1', 'title', 'Acme kickoff', 'body', 'second'))->>'id')::uuid);
insert into t values ('other', (workspace.source_item_record('sub-rc-boss', jsonb_build_object(
    'source', 'calendar', 'source_id', 'evt-9', 'title', 'Northwind note', 'body', 'x'))->>'id')::uuid);

-- Both versions were curated.
update workspace.source_items s set curated_at = now(), curator_outcome = 'applied'
where s.id in (select id from t);

create or replace function pg_temp.ref(p_name text) returns jsonb language sql as $$
    select jsonb_build_object('item', (select id from t where name = p_name), 'source', 'drive',
                              'source_id', 'mtg-1', 'version', 1);
$$;

-- A page someone made by hand, before any item.
insert into workspace.pages (id, owner_principal_id, drawer, key, title, body, content_hash, sources)
select '00000000-0000-0000-0000-0000000000c1', p.id, 'project', 'project:acme-phase-3', 'Acme Phase 3',
       E'# Acme Phase 3\n\n## Timeline\n- 2026-11-01: scope agreed', 'h1', '[]'::jsonb
from workspace.principals p where p.handle = 'rc-boss';

-- v1 makes the meeting page and adds a bullet to the project page.
insert into workspace.pages (id, owner_principal_id, drawer, key, title, body, content_hash, sources)
select '00000000-0000-0000-0000-0000000000c2', p.id, 'meeting', 'meeting:mtg-1', 'Acme kickoff',
       E'# Acme kickoff\n\n## Summary\n- Kickoff held.', 'h2', jsonb_build_array(pg_temp.ref('v1'))
from workspace.principals p where p.handle = 'rc-boss';
update workspace.pages p
   set body = p.body || E'\n- 2026-12-01: kickoff held',
       sources = p.sources || jsonb_build_array(pg_temp.ref('v1'))
 where p.id = '00000000-0000-0000-0000-0000000000c1';

-- The unrelated item adds a line too; it must survive.
update workspace.pages p
   set body = p.body || E'\n- 2026-12-02: Northwind asked about invoices',
       sources = p.sources || jsonb_build_array(jsonb_build_object('item', (select id from t where name = 'other')))
 where p.id = '00000000-0000-0000-0000-0000000000c1';

-- v2 (the re-fetch) stacks an overlapping bullet: the bug this fixes.
update workspace.pages p
   set body = p.body || E'\n- 2026-12-01: kickoff held, scope reviewed',
       sources = p.sources || jsonb_build_array(pg_temp.ref('v2'))
 where p.id = '00000000-0000-0000-0000-0000000000c1';

-- Someone edits the meeting page's line by hand afterwards.
update workspace.pages p set body = replace(p.body, '- Kickoff held.', '- Kickoff held (edited).')
 where p.id = '00000000-0000-0000-0000-0000000000c2';

-- 1. Capture. ----------------------------------------------------------------
do $$
begin
    assert (select count(*) from workspace.curator_page_lines l
            where l.item_id = (select id from t where name = 'v1')
              and l.page_id = '00000000-0000-0000-0000-0000000000c1') = 1,
        'v1''s one added line on the project page is recorded';
    assert (select bool_and(l.created) from workspace.curator_page_lines l
            where l.item_id = (select id from t where name = 'v1')
              and l.page_id = '00000000-0000-0000-0000-0000000000c2'),
        'v1 made the meeting page';
    assert (select count(*) from workspace.curator_page_lines l
            where l.item_id = (select id from t where name = 'v2')) = 1,
        'v2''s stacked bullet is recorded';
    assert not exists (select 1 from workspace.curator_page_lines l
                       where l.line = '- 2026-11-01: scope agreed'),
        'a hand-written line is never recorded';
end $$;

-- 2. Preview changes nothing and says what will happen. ----------------------
do $$
declare
    v_admin constant jsonb := '{"kind":"app","principal":"rc-boss@example.com"}';
    v       jsonb;
begin
    v := workspace.admin_item_recurate_preview(v_admin, (select id from t where name = 'v1'), 'input was bad', 'none');
    assert v->>'preview' like '%Acme Phase 3%', 'preview names the project page';
    assert v->>'preview' like '%2 lines%', 'preview counts the lines to take off';
    assert v->>'preview' like '%Kickoff held.%', 'preview names the edited line it will leave';
    assert v->>'preview' like '%2 versions%', 'preview says it covers every version';
    assert (select body from workspace.pages where id = '00000000-0000-0000-0000-0000000000c1')
           like '%kickoff held, scope reviewed%', 'preview does not change the page';
end $$;

-- 3. Apply. ------------------------------------------------------------------
do $$
declare
    v_admin constant jsonb := '{"kind":"mcp","principal":"sub-rc-boss"}';
    v_item  uuid := (select id from t where name = 'v1');
    v_code  text;
    v_body  text;
begin
    v_code := workspace.admin_item_recurate_preview(v_admin, v_item, 'input was bad', 'none')->>'confirm_code';
    assert pg_temp.state_of(format($q$select workspace.admin_item_recurate_apply(%L, %L, 'input was bad', 'none', 'nope')$q$,
        v_admin, v_item)) = 'KB002', 'apply needs the code';
    perform workspace.admin_item_recurate_apply(v_admin, v_item, 'input was bad', 'none', v_code);

    v_body := (select body from workspace.pages where id = '00000000-0000-0000-0000-0000000000c1');
    assert v_body not like '%kickoff held%', 'both versions'' bullets are gone';
    assert v_body like '%scope agreed%', 'the hand-written line stays';
    assert v_body like '%Northwind asked about invoices%', 'another item''s line stays';
    assert not exists (select 1 from workspace.pages p, jsonb_array_elements(p.sources) s
                       where p.id = '00000000-0000-0000-0000-0000000000c1'
                         and s->>'item' in (select id::text from t where name in ('v1', 'v2'))),
        'the item''s source marks are gone, so the curator writes to the page again';
    assert exists (select 1 from workspace.pages p, jsonb_array_elements(p.sources) s
                   where p.id = '00000000-0000-0000-0000-0000000000c1'
                     and s->>'item' = (select id::text from t where name = 'other')),
        'the other item''s source mark stays';
    assert (select content_hash = workspace._page_content_hash(p) from workspace.pages p
            where p.id = '00000000-0000-0000-0000-0000000000c1'),
        'the stored hash matches the new content';
    assert exists (select 1 from workspace.page_history h
                   where h.page_id = '00000000-0000-0000-0000-0000000000c1'),
        'the change is in the page history';

    assert (select deleted_at is null from workspace.pages where id = '00000000-0000-0000-0000-0000000000c2'),
        'a page the item made is kept when someone has edited it since';
    assert (select body from workspace.pages where id = '00000000-0000-0000-0000-0000000000c2')
           like '%Kickoff held (edited).%', 'the edited line stays';

    assert (select curated_at is null and curator_outcome is null and curator_attempts = 0
            from workspace.source_items where id = (select id from t where name = 'v2')),
        'the latest version goes back to the curator';
    assert (select curated_at is not null from workspace.source_items where id = v_item),
        'the older version stays done';
    assert not exists (select 1 from workspace.curator_page_lines l
                       where l.item_id in (select id from t where name in ('v1', 'v2'))),
        'the undone lines are no longer recorded';
    assert exists (select 1 from workspace.events e
                   where e.event = 'admin.item_recurate' and e.attrs->>'caller_kind' = 'mcp'),
        'the change is logged';
end $$;

-- 4. A page the item made, untouched since, is deleted. ----------------------
do $$
declare
    v_admin constant jsonb := '{"kind":"app","principal":"rc-boss@example.com"}';
    v_item  uuid;
    v_code  text;
begin
    insert into t values ('solo', (workspace.source_item_record('sub-rc-boss', jsonb_build_object(
        'source', 'drive', 'source_id', 'doc-7', 'title', 'Acme brief', 'body', 'x'))->>'id')::uuid);
    v_item := (select id from t where name = 'solo');
    insert into workspace.pages (id, owner_principal_id, drawer, key, title, body, content_hash, sources)
    select '00000000-0000-0000-0000-0000000000c3', p.id, 'concept', 'concept:acme-brief', 'Acme brief',
           E'# Acme brief\n\n## Summary\n- A brief.', 'h3', jsonb_build_array(jsonb_build_object('item', v_item))
    from workspace.principals p where p.handle = 'rc-boss';
    v_code := workspace.admin_item_recurate_preview(v_admin, v_item, 'input was bad', 'none')->>'confirm_code';
    perform workspace.admin_item_recurate_apply(v_admin, v_item, 'input was bad', 'none', v_code);
    assert (select deleted_at is not null from workspace.pages where id = '00000000-0000-0000-0000-0000000000c3'),
        'an untouched page the item made is deleted (it can be restored)';
end $$;

-- 5. An item curated before 0097 has no record: marks come off, lines stay. --
do $$
declare
    v_admin constant jsonb := '{"kind":"app","principal":"rc-boss@example.com"}';
    v_item  uuid := (select id from t where name = 'other');
    v       jsonb;
begin
    delete from workspace.curator_page_lines l where l.item_id = v_item;
    v := workspace.admin_item_recurate_preview(v_admin, v_item, 'input was bad', 'none');
    assert v->>'preview' like '%no record%', 'preview says nothing was recorded';
    perform workspace.admin_item_recurate_apply(v_admin, v_item, 'input was bad', 'none', v->>'confirm_code');
    assert (select body from workspace.pages where id = '00000000-0000-0000-0000-0000000000c1')
           like '%Northwind asked about invoices%', 'unrecorded lines are left alone';
    assert not exists (select 1 from workspace.pages p, jsonb_array_elements(p.sources) s
                       where p.id = '00000000-0000-0000-0000-0000000000c1' and s->>'item' = v_item::text),
        'its source mark comes off';
end $$;

-- 6. Guards. -----------------------------------------------------------------
do $$
begin
    assert pg_temp.state_of(format($q$select workspace.admin_item_recurate_preview(
        '{"kind":"app","principal":"rc-ann@example.com"}', %L, 'input was bad', 'none')$q$, (select id from t where name = 'v1'))) = '42501',
        'a reader may not re-run an item';
    assert pg_temp.state_of($q$select workspace.admin_item_recurate_preview(
        '{"kind":"app","principal":"rc-boss@example.com"}', '00000000-0000-0000-0000-0000000000ff', 'input was bad', 'none')$q$) = '22023',
        'an unknown item is a bad argument';
end $$;

rollback;

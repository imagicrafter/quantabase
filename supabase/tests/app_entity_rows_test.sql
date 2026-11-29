-- app_entity_rows_test.sql -- checks for migration 0087 (app list views).
-- Run by apply_local.sh as a superuser. One transaction, rolled back.
--
--   * the function is kb_engine only
--   * own pages only, in the drawers asked for, with their header fields
--   * p_has_field: only pages holding the field, oldest value first, so a
--     cap keeps the most overdue; truncated says the cap was hit
--   * an inactive account is refused; a bad drawer list is refused
--   * entity_list_rows (list_entities): exactly entity_rows' pages (others'
--     pages on a shared topic included), plus p_has_field and truncated

begin;

create or replace function pg_temp.raises(p_sql text, p_state text default null)
returns boolean
language plpgsql
as $$
begin
    execute p_sql;
    return false;
exception when others then
    if p_state is not null and sqlstate <> p_state then
        raise exception 'expected SQLSTATE % but got % (%) for: %', p_state, sqlstate, sqlerrm, p_sql;
    end if;
    return true;
end;
$$;

insert into workspace.domains (domain, label, sensitive) values ('er-clients', 'Clients', false)
on conflict (domain) do nothing;

insert into workspace.principals
    (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('er-ann', 'Ann', 'reader', 'er-ann@example.com', true, 'sub-er-ann', 'tok-er-ann'),
    ('er-eve', 'Eve', 'reader', 'er-eve@example.com', true, 'sub-er-eve', 'tok-er-eve'),
    ('er-old', 'Old', 'reader', 'er-old@example.com', false, 'sub-er-old', 'tok-er-old');

insert into workspace.access_grants (principal_id, domain)
select p.id, 'er-clients' from workspace.principals p where p.handle in ('er-ann', 'er-eve');

do $$
begin
    assert has_function_privilege('kb_engine', 'workspace.app_entity_rows(text, text[], text, integer)', 'execute'), 'kb_engine app_entity_rows';
    assert not has_function_privilege('anon', 'workspace.app_entity_rows(text, text[], text, integer)', 'execute'), 'anon app_entity_rows';
    assert not has_function_privilege('authenticated', 'workspace.app_entity_rows(text, text[], text, integer)', 'execute'), 'authenticated app_entity_rows';
    assert not has_function_privilege('kb_ingest', 'workspace.app_entity_rows(text, text[], text, integer)', 'execute'), 'kb_ingest app_entity_rows';
    assert has_function_privilege('kb_engine', 'workspace.entity_list_rows(text, text, text, boolean, integer)', 'execute'), 'kb_engine entity_list_rows';
    assert not has_function_privilege('anon', 'workspace.entity_list_rows(text, text, text, boolean, integer)', 'execute'), 'anon entity_list_rows';
    assert not has_function_privilege('authenticated', 'workspace.entity_list_rows(text, text, text, boolean, integer)', 'execute'), 'authenticated entity_list_rows';
    assert not has_function_privilege('kb_ingest', 'workspace.entity_list_rows(text, text, text, boolean, integer)', 'execute'), 'kb_ingest entity_list_rows';
end;
$$;

do $$
declare
    v jsonb;
begin
    perform * from workspace.app_page_save('er-ann@example.com', jsonb_build_object(
        'drawer', 'people', 'key', 'wren@er-example.com', 'title', 'Wren Ashby',
        'topics', jsonb_build_array('er-clients'),
        'fields', jsonb_build_object('next_date', '2027-01-10'), 'body', 'x'), null);
    perform * from workspace.app_page_save('er-ann@example.com', jsonb_build_object(
        'drawer', 'organisations', 'key', 'er-example.com', 'title', 'Example ER',
        'topics', jsonb_build_array('er-clients'), 'body', 'x'), null);
    perform * from workspace.app_page_save('er-ann@example.com', jsonb_build_object(
        'drawer', 'projects', 'key', 'project:er-site', 'title', 'Site',
        'topics', jsonb_build_array('er-clients'), 'body', 'x'), null);
    perform * from workspace.app_page_save('er-eve@example.com', jsonb_build_object(
        'drawer', 'people', 'key', 'tamsin@er-example.com', 'title', 'Tamsin Vale',
        'topics', jsonb_build_array('er-clients'), 'body', 'x'), null);

    v := workspace.app_entity_rows('er-ann@example.com', array['people', 'organisations']);
    assert (v->>'truncated')::boolean is false, 'not cut';
    v := v->'rows';
    assert jsonb_array_length(v) = 2, 'two of Ann''s pages in the two drawers';
    assert not v::text like '%Tamsin%', 'never another person''s page, even on a shared topic';
    assert not v::text like '%project:er-site%', 'only the drawers asked for';
    assert (select r->'fields'->>'next_date' from jsonb_array_elements(v) r where r->>'key' = 'wren@er-example.com') = '2027-01-10', 'fields returned';
    assert not v::text like '%"body"%', 'no body';

    v := workspace.app_entity_rows('er-eve@example.com', array['people'])->'rows';
    assert jsonb_array_length(v) = 1, 'eve sees her own page';
    assert jsonb_array_length(workspace.app_entity_rows('er-ann@example.com', array['deals'])->'rows') = 0, 'empty is an empty array';

    -- p_has_field: three more dated people for Ann, saved newest-updated last.
    perform * from workspace.app_page_save('er-ann@example.com', jsonb_build_object(
        'drawer', 'people', 'key', 'old@er-example.com', 'title', 'Oldest due',
        'topics', jsonb_build_array('er-clients'),
        'fields', jsonb_build_object('next_date', '2026-01-02'), 'body', 'x'), null);
    perform * from workspace.app_page_save('er-ann@example.com', jsonb_build_object(
        'drawer', 'people', 'key', 'blank@er-example.com', 'title', 'Blank date',
        'topics', jsonb_build_array('er-clients'),
        'fields', jsonb_build_object('next_date', ' '), 'body', 'x'), null);
    perform * from workspace.app_page_save('er-ann@example.com', jsonb_build_object(
        'drawer', 'people', 'key', 'none@er-example.com', 'title', 'No date',
        'topics', jsonb_build_array('er-clients'), 'body', 'x'), null);

    v := workspace.app_entity_rows('er-ann@example.com', array['people'], 'next_date');
    assert jsonb_array_length(v->'rows') = 2, 'only pages holding next_date';
    assert v->'rows'->0->>'key' = 'old@er-example.com', 'oldest next_date first';
    assert (v->>'truncated')::boolean is false, 'two of two';

    v := workspace.app_entity_rows('er-ann@example.com', array['people'], 'next_date', 1);
    assert jsonb_array_length(v->'rows') = 1, 'capped at one';
    assert v->'rows'->0->>'key' = 'old@er-example.com', 'the cap keeps the most overdue';
    assert (v->>'truncated')::boolean is true, 'cut is reported';

    v := workspace.app_entity_rows('er-ann@example.com', array['people'], null, 2);
    assert jsonb_array_length(v->'rows') = 2 and (v->>'truncated')::boolean, 'cap without a field';

    assert pg_temp.raises($q$select workspace.app_entity_rows('er-ann@example.com', array['people'], 'Bad Field')$q$, '22023');
    -- entity_list_rows: the same pages as entity_rows, for every caller.
    assert (select array_agg(x->>'id' order by x->>'id')
            from jsonb_array_elements(workspace.entity_list_rows('sub-er-ann', 'people')->'rows') x)
         = (select array_agg(e.id::text order by e.id::text) from workspace.entity_rows('sub-er-ann', 'people') e),
        'list rows = entity_rows for ann';
    assert (select array_agg(x->>'id' order by x->>'id')
            from jsonb_array_elements(workspace.entity_list_rows('sub-er-eve', 'people')->'rows') x)
         = (select array_agg(e.id::text order by e.id::text) from workspace.entity_rows('sub-er-eve', 'people') e),
        'list rows = entity_rows for eve';
    v := workspace.entity_list_rows('sub-er-ann', 'people');
    assert v::text like '%Tamsin%', 'another person''s page on a shared topic is listed, as in entity_rows';
    assert (select (x->>'is_own')::boolean from jsonb_array_elements(v->'rows') x where x->>'key' = 'tamsin@er-example.com') is false, 'marked not own';
    assert (v->>'truncated')::boolean is false, 'not cut';
    v := workspace.entity_list_rows('sub-er-ann', 'people', 'next_date', true, 1);
    assert v->'rows'->0->>'key' = 'wren@er-example.com', 'p_desc keeps the newest date';
    v := workspace.entity_list_rows('sub-er-ann', 'people', 'next_date', false, 1);
    assert jsonb_array_length(v->'rows') = 1 and v->'rows'->0->>'key' = 'old@er-example.com', 'has_field keeps the oldest';
    assert (v->>'truncated')::boolean is true, 'cut reported';
    assert jsonb_array_length(workspace.entity_list_rows('sub-er-old', 'people')->'rows') = 0, 'inactive sees nothing';
    assert jsonb_array_length(workspace.entity_list_rows('sub-nobody', 'people')->'rows') = 0, 'unknown sees nothing';
    assert pg_temp.raises($q$select workspace.entity_list_rows('sub-er-ann', 'people', 'Bad Field')$q$, '22023');

    assert pg_temp.raises($q$select workspace.app_entity_rows('er-old@example.com', array['people'])$q$, '42501');
    assert pg_temp.raises($q$select workspace.app_entity_rows('nobody@example.com', array['people'])$q$, '42501');
    assert pg_temp.raises($q$select workspace.app_entity_rows('er-ann@example.com', array['Bad Drawer'])$q$, '22023');
    assert pg_temp.raises($q$select workspace.app_entity_rows('er-ann@example.com', array[]::text[])$q$, '22023');
end;
$$;

rollback;

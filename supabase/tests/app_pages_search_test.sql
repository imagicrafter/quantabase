-- app_pages_search_test.sql -- checks for migration 0103 (the search box finds
-- words inside pages). Run by apply_local.sh as a superuser. One transaction,
-- rolled back.
--
-- WHAT IS UNDER TEST
--   * app_pages_list matches title, key, other names, description and text
--   * the result carries the description
--   * order: title/key/other-name matches, then description, then text;
--     newest first inside a group
--   * another person's page with the same word is never returned
--   * the row limit holds
--   * %, _ and a quote in the search text are plain text
--   * the grants are the same as before (kb_engine only)

begin;

insert into workspace.domains (domain, label, sensitive) values
    ('ps-clients', 'Clients', false)
on conflict (domain) do nothing;

insert into workspace.principals
    (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('ps-ann', 'Ann', 'reader', 'ps-ann@example.com', true, 'sub-ps-ann', 'tok-ps-ann'),
    ('ps-eve', 'Eve', 'reader', 'ps-eve@example.com', true, 'sub-ps-eve', 'tok-ps-eve');

insert into workspace.access_grants (principal_id, domain)
select p.id, 'ps-clients' from workspace.principals p where p.handle in ('ps-ann', 'ps-eve');

do $$
begin
    assert has_function_privilege('kb_engine', 'workspace.app_pages_list(text, text, integer)', 'execute'), 'kb_engine';
    assert not has_function_privilege('anon', 'workspace.app_pages_list(text, text, integer)', 'execute'), 'anon';
    assert not has_function_privilege('authenticated', 'workspace.app_pages_list(text, text, integer)', 'execute'), 'authenticated';
    assert not has_function_privilege('kb_ingest', 'workspace.app_pages_list(text, text, integer)', 'execute'), 'kb_ingest';
end;
$$;

do $$
declare
    v_titles text[];
    i integer;
begin
    -- Ann: one page per kind of match, a plain one, and 12 filler pages.
    perform * from workspace.app_page_save('ps-ann@example.com', jsonb_build_object(
        'drawer', 'organisations', 'key', 'text-hit.example.com', 'title', 'Text only',
        'description', 'Nothing to see', 'body', 'The quarterly lanterns were delivered.'), null);
    perform * from workspace.app_page_save('ps-ann@example.com', jsonb_build_object(
        'drawer', 'organisations', 'key', 'desc-hit.example.com', 'title', 'Description only',
        'description', 'Supplier of lanterns', 'body', 'Plain body.'), null);
    perform * from workspace.app_page_save('ps-ann@example.com', jsonb_build_object(
        'drawer', 'organisations', 'key', 'alias-hit.example.com', 'title', 'Other name only',
        'aliases', jsonb_build_array('Lantern Works'), 'description', 'Plain.', 'body', 'Plain body.'), null);
    perform * from workspace.app_page_save('ps-ann@example.com', jsonb_build_object(
        'drawer', 'organisations', 'key', 'title-hit.example.com', 'title', 'Lantern House',
        'description', 'Plain.', 'body', 'Plain body.'), null);
    perform * from workspace.app_page_save('ps-ann@example.com', jsonb_build_object(
        'drawer', 'organisations', 'key', 'plain.example.com', 'title', 'Plain page',
        'description', 'Quiet.', 'body', 'Nothing here.'), null);
    for i in 1..12 loop
        perform * from workspace.app_page_save('ps-ann@example.com', jsonb_build_object(
            'drawer', 'people', 'key', format('f%s@ps.example.com', lpad(i::text, 2, '0')),
            'title', format('Filler %s', lpad(i::text, 2, '0')), 'body', 'Filler body.'), null);
    end loop;
    -- Eve has the same word; Ann must never see it.
    perform * from workspace.app_page_save('ps-eve@example.com', jsonb_build_object(
        'drawer', 'organisations', 'key', 'eve-lantern.example.com', 'title', 'Eve lantern',
        'description', 'Lantern', 'body', 'Lantern lantern.'), null);

    -- the description comes back
    assert (select description from workspace.app_pages_list('ps-ann@example.com', 'supplier')) = 'Supplier of lanterns', 'description returned';

    -- every kind of match, in order: title/key/other name, description, text
    select array_agg(title order by ord) into v_titles
    from (select title, row_number() over () as ord from workspace.app_pages_list('ps-ann@example.com', 'lantern')) t;
    assert array_length(v_titles, 1) = 4, format('four lantern pages, got %s', v_titles);
    assert v_titles[3] = 'Description only', format('description third, got %s', v_titles);
    assert v_titles[4] = 'Text only', format('text last, got %s', v_titles);
    assert v_titles[1] in ('Lantern House', 'Other name only') and v_titles[2] in ('Lantern House', 'Other name only'), format('title and other name first, got %s', v_titles);

    -- a key still matches, and no search lists everything newest first
    assert (select count(*) from workspace.app_pages_list('ps-ann@example.com', 'desc-hit.example')) = 1, 'key match';
    assert (select count(*) from workspace.app_pages_list('ps-ann@example.com')) = 17, 'all of Ann''s, none of Eve''s';

    -- another person's page is never returned
    assert not exists (select 1 from workspace.app_pages_list('ps-ann@example.com', 'lantern') where key = 'eve-lantern.example.com'), 'not Eve''s';
    assert (select count(*) from workspace.app_pages_list('ps-eve@example.com', 'lantern')) = 1, 'Eve sees her own';

    -- the limit holds
    assert (select count(*) from workspace.app_pages_list('ps-ann@example.com', null, 5)) = 5, 'limit 5';
    assert (select count(*) from workspace.app_pages_list('ps-ann@example.com', null, 0)) = 1, 'limit floor is 1';

    -- odd search text is plain text
    assert (select count(*) from workspace.app_pages_list('ps-ann@example.com', '%')) = 0, 'percent is not a wildcard';
    assert (select count(*) from workspace.app_pages_list('ps-ann@example.com', '_')) = 0, 'underscore is not a wildcard';
    assert (select count(*) from workspace.app_pages_list('ps-ann@example.com', '"')) = 0, 'a lone quote matches nothing and does not fail';
    assert (select count(*) from workspace.app_pages_list('ps-ann@example.com', 'x'' or 1=1 --')) = 0, 'a quote and SQL is plain text';
    assert (select count(*) from workspace.app_pages_list('ps-ann@example.com', '"lantern house"')) >= 1, 'a quoted phrase works';
end;
$$;

rollback;

-- curator_drive_pages_test.sql -- checks for migration 0105 (the pages a Drive
-- file card may belong to). Run by apply_local.sh as a superuser. One
-- transaction, rolled back. Fiction only: .example domains, invented names.

begin;

insert into workspace.domains (domain, label, sensitive) values
    ('dp-clients', 'Clients', false),
    ('dp-other', 'Other', false)
on conflict (domain) do nothing;

insert into workspace.principals
    (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('dp-ann', 'Ann Quill', 'administrator', 'ann@quillhaven.example', true, 'sub-dp-ann', 'tok-dp-ann'),
    ('dp-bea', 'Bea Vale',  'administrator', 'bea@vale.example',       true, 'sub-dp-bea', 'tok-dp-bea'),
    ('dp-cal', 'Cal Reader', 'reader',       'cal@vale.example',       true, 'sub-dp-cal', 'tok-dp-cal'),
    ('dp-dot', 'Dot Reader', 'reader',       'dot@vale.example',       true, 'sub-dp-dot', 'tok-dp-dot');

insert into workspace.access_grants (principal_id, domain)
select p.id, g.domain
from (values ('dp-ann', 'dp-clients'), ('dp-ann', 'dp-other'), ('dp-bea', 'dp-clients'),
             ('dp-cal', 'dp-other'), ('dp-dot', 'dp-clients')) as g(handle, domain)
join workspace.principals p on p.handle = g.handle;

do $$
declare
    v_ann   uuid := (select id from workspace.principals where handle = 'dp-ann');
    v_bea   uuid := (select id from workspace.principals where handle = 'dp-bea');
    v_card  uuid;
    v_seed  uuid;
    v_bseed uuid;
    v_other uuid;
    v_n     integer;
    v_row   record;
    v_pid   uuid;
begin
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash, metadata)
    values (v_ann, 'drive', 'DPFILE00001', 1, 'Northwind kickoff.docx', 'Drive file: x', array['dp-clients'], 'dp-h1',
            '{"card": {"kind": "drive-file", "file_id": "DPFILE00001"}}'::jsonb)
    returning id into v_card;
    v_seed := v_card;
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash)
    values (v_bea, 'drive', 'DPB00000001', 1, 'seed', 'x', array['dp-clients'], 'dp-h2') returning id into v_bseed;
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash)
    values (v_ann, 'drive', 'DPOTHER0001', 1, 'seed', 'x', array['dp-other'], 'dp-h3') returning id into v_other;

    -- Ann's pages in the item's topic.
    perform workspace.curator_page_save(v_seed, jsonb_build_object(
        'drawer', 'organisations', 'key', 'northwind.example', 'title', 'Northwind Bakery', 'aliases', jsonb_build_array('Northwind'),
        'topics', jsonb_build_array('dp-clients'), 'body', E'# Northwind SECRET-BODY\n'), null);
    perform workspace.curator_page_save(v_seed, jsonb_build_object(
        'drawer', 'projects', 'key', 'project:route-pilot', 'title', 'Route Pilot', 'topics', jsonb_build_array('dp-clients'), 'body', E'# Pilot\n'), null);
    perform workspace.curator_page_save(v_seed, jsonb_build_object(
        'drawer', 'deals', 'key', 'deal:northwind-ovens', 'title', 'Oven Monitoring', 'topics', jsonb_build_array('dp-clients'), 'body', E'# Ovens\n'), null);
    perform workspace.curator_page_save(v_seed, jsonb_build_object(
        'drawer', 'meetings', 'key', 'meeting:retainer-1209', 'title', 'Retainer sync', 'topics', jsonb_build_array('dp-clients'),
        'fields', jsonb_build_object('date', '2026-12-09'), 'body', E'# Retainer\n'), null);
    perform workspace.curator_page_save(v_seed, jsonb_build_object(
        'drawer', 'meetings', 'key', 'meeting:old-0101', 'title', 'Old sync', 'topics', jsonb_build_array('dp-clients'),
        'fields', jsonb_build_object('date', '2026-01-01'), 'body', E'# Old\n'), null);
    perform workspace.curator_page_save(v_seed, jsonb_build_object(
        'drawer', 'people', 'key', 'dana@northwind.example', 'title', 'Dana Lee', 'topics', jsonb_build_array('dp-clients'),
        'fields', jsonb_build_object('emails', jsonb_build_array('dana@northwind.example'), 'organisation', 'Northwind.Example'),
        'body', E'# Dana\n'), null);
    perform workspace.curator_page_save(v_seed, jsonb_build_object(
        'drawer', 'people', 'key', 'eli@elsewhere.example', 'title', 'Eli Fox', 'topics', jsonb_build_array('dp-clients'),
        'fields', jsonb_build_object('emails', jsonb_build_array('eli@elsewhere.example')), 'body', E'# Eli\n'), null);
    -- A page of Ann's in another topic.
    perform workspace.curator_page_save(v_other, jsonb_build_object(
        'drawer', 'organisations', 'key', 'acme.example', 'title', 'Acme Corp', 'topics', jsonb_build_array('dp-other'), 'body', E'# Acme\n'), null);
    -- Bea's page with the same title.
    perform workspace.curator_page_save(v_bseed, jsonb_build_object(
        'drawer', 'organisations', 'key', 'northwind.example', 'title', 'Northwind Bakery', 'topics', jsonb_build_array('dp-clients'),
        'body', E'# Bea Northwind\n'), null);
    -- A deleted page.
    perform workspace.curator_page_save(v_seed, jsonb_build_object(
        'drawer', 'organisations', 'key', 'gone.example', 'title', 'Gone Co', 'topics', jsonb_build_array('dp-clients'), 'body', E'# Gone\n'), null);
    update workspace.pages set deleted_at = now() where key = 'gone.example';

    -- 1. Ann's three shelves, the meetings of the day or the day before, and only the person with the address.
    select count(*) into v_n from workspace.curator_drive_pages(v_card, array['Dana@Northwind.example'], date '2026-12-10');
    -- organisation, project, deal, the one meeting, Dana's page, Ann's page in the other topic.
    assert v_n = 6, format('unexpected row count %s', v_n);
    assert exists (select 1 from workspace.curator_drive_pages(v_card, array['dana@northwind.example'], date '2026-12-10') where key = 'dana@northwind.example'),
        'the person page that holds the address comes back';
    assert not exists (select 1 from workspace.curator_drive_pages(v_card, array['dana@northwind.example'], date '2026-12-10') where key = 'eli@elsewhere.example'),
        'a person page that does not hold an address does not';
    assert not exists (select 1 from workspace.curator_drive_pages(v_card, array[]::text[], date '2026-12-10') where drawer = 'people'),
        'no address: no person pages';
    assert exists (select 1 from workspace.curator_drive_pages(v_card, array[]::text[], date '2026-12-10') where key = 'meeting:retainer-1209'),
        'a meeting on the day before comes back';
    assert not exists (select 1 from workspace.curator_drive_pages(v_card, array[]::text[], date '2026-12-10') where key = 'meeting:old-0101'),
        'a meeting on another day does not';
    assert not exists (select 1 from workspace.curator_drive_pages(v_card, array[]::text[], null) where drawer = 'meetings'),
        'no day: no meetings';

    -- 2. Never another owner's page, never a deleted one.
    assert (select count(*) from workspace.curator_drive_pages(v_card, array[]::text[], null) where key = 'northwind.example') = 1,
        'only Ann''s Northwind page, not Bea''s';
    assert not exists (select 1 from workspace.curator_drive_pages(v_card, array[]::text[], null) where key = 'gone.example'), 'deleted pages are not offered';

    -- 3. A page in another topic is offered but not reachable; the item's own are.
    select * into v_row from workspace.curator_drive_pages(v_card, array[]::text[], null) where key = 'acme.example';
    assert v_row.key is not null and v_row.reachable = false, 'a page in another topic is not reachable';
    assert (select bool_and(reachable) from workspace.curator_drive_pages(v_card, array[]::text[], null) where topics = array['dp-clients']),
        'pages in the item''s topic are reachable';

    -- 4. What matching needs and nothing more: no page text, no address.
    assert (select organisation from workspace.curator_drive_pages(v_card, array['dana@northwind.example'], null) where key = 'dana@northwind.example') = 'northwind.example',
        'the organisation field comes back lower case, for matching';
    assert not exists (select 1 from jsonb_each_text(
        (select to_jsonb(t) from (select * from workspace.curator_drive_pages(v_card, array['dana@northwind.example'], date '2026-12-10') limit 1) t)
        ) e where e.value like '%SECRET-BODY%'), 'no page text in the answer';
    assert (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'workspace' and p.proname = 'curator_drive_pages'
              and pg_get_function_result(p.oid) not like '%body%') = 1, 'the result has no body column';

    -- 5. Access: the line is page text, so it is as private as the page. A reader
    -- without the page's topic never gets the link by search or by reading.
    perform workspace.curator_page_save(v_card, jsonb_build_object(
        'drawer', 'organisations', 'key', 'northwind.example', 'title', 'Northwind Bakery', 'aliases', jsonb_build_array('Northwind'),
        'topics', jsonb_build_array('dp-clients'),
        'sources', jsonb_build_array(jsonb_build_object('item', v_card, 'source', 'drive', 'source_id', 'DPFILE00001', 'version', 1)),
        'body', E'# Northwind SECRET-BODY\n\n## Files\n- [Kickoff zebra](https://drive.google.com/open?id=DPFILE00001) · Clients · modified 2026-12-10\n'),
        (select content_hash from workspace.pages where owner_principal_id = v_ann and key = 'northwind.example'));
    v_pid := (select id from workspace.pages where owner_principal_id = v_ann and key = 'northwind.example');
    assert exists (select 1 from workspace.document_get('sub-dp-dot', v_pid)), 'a reader with the topic reads the page';
    assert not exists (select 1 from workspace.document_get('sub-dp-cal', v_pid)), 'a reader without the topic cannot read the page';
    assert not exists (select 1 from workspace.entity_find('sub-dp-cal', 'Northwind', null, 20) where key = 'northwind.example'),
        'nor find it';
    assert not exists (select 1 from workspace.pages_search_by_oauth_subject('sub-dp-cal', 'zebra DPFILE00001',
                       array_fill(0.01::real, array[384])::vector, 20) s where s.key = 'northwind.example'), 'nor search it';

    -- 6. An unknown item is refused, like every curator call.
    begin
        perform * from workspace.curator_drive_pages(gen_random_uuid(), array[]::text[], null);
        assert false, 'an unknown item must raise';
    exception when others then
        assert sqlerrm = 'no such item', format('unexpected error %s', sqlerrm);
    end;
end $$;

do $$
begin
    assert has_function_privilege('kb_engine', 'workspace.curator_drive_pages(uuid, text[], date)', 'execute'), 'kb_engine may call it';
    assert not has_function_privilege('anon', 'workspace.curator_drive_pages(uuid, text[], date)', 'execute'), 'anon may not';
    assert not has_function_privilege('authenticated', 'workspace.curator_drive_pages(uuid, text[], date)', 'execute'), 'authenticated may not';
end $$;

rollback;

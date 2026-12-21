-- auto_topics_test.sql -- checks for migration 0089 (automatic topics).
-- Run by apply_local.sh as a superuser. One transaction, rolled back.
-- Fiction only: .example domains, invented names.

begin;

insert into workspace.domains (domain, label, sensitive) values
    ('at-biz', 'Biz Deals', false),
    ('at-shared', 'Shared Work', false)
on conflict (domain) do nothing;
insert into workspace.topic_catalogue (slug, name, description, created_by) values
    ('at-biz', 'Biz Deals', 'Deals and clients.', 'owner'),
    ('at-shared', 'Shared Work', 'Work shared with the team.', 'owner')
on conflict (slug) do nothing;

insert into workspace.principals
    (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('at-ann',  'Ann Quill',  'administrator', 'ann@quillhaven.example',  true, 'sub-at-ann',  'tok-at-ann'),
    ('at-bob',  'Bob Marrow', 'administrator', 'bob@quillhaven.example',  true, 'sub-at-bob',  'tok-at-bob'),
    ('at-rita', 'Rita Fenn',  'reader',        'rita@tallowmere.example', true, 'sub-at-rita', 'tok-at-rita');
insert into workspace.access_grants (principal_id, domain)
select id, 'at-shared' from workspace.principals where handle = 'at-rita';

delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"ann@quillhaven.example"}}}');
-- 0115: administrators read by grant. The state a database is in the moment after the migration: the administrators
-- hold a grant for each plain topic they read before (the migration's own backfill, run here over the planted data).
select workspace._admins_keep_reads();

create or replace function pg_temp.who(p_handle text) returns workspace.principals language sql as $$
    select * from workspace.principals where handle = p_handle;
$$;
create or replace function pg_temp.item(p_id text, p_topics text[] default array[]::text[], p_owner text default 'at-ann')
returns uuid language plpgsql as $$
declare v uuid;
begin
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash, metadata)
    values ((pg_temp.who(p_owner)).id, 'gmail', p_id, 1, p_id, 'x', p_topics, 'h-' || p_id, '{}'::jsonb)
    returning id into v;
    return v;
end $$;
create or replace function pg_temp.page(p_key text, p_title text, p_topics text[]) returns jsonb language sql as $$
    select jsonb_build_object('drawer', 'organisations', 'key', p_key, 'title', p_title,
                              'topics', to_jsonb(p_topics), 'body', '# ' || p_title || E'\n\nBody text.');
$$;
create or replace function pg_temp.topics(p_file jsonb) returns text[] language sql as $$
    select array(select jsonb_array_elements_text(p_file->'topics'));
$$;

do $$
declare
    v_ann    workspace.principals := pg_temp.who('at-ann');
    v_bob    workspace.principals := pg_temp.who('at-bob');
    v_rita   workspace.principals := pg_temp.who('at-rita');
    v_r      jsonb;
    v_seed   uuid;
    v_it     uuid;
    v_slug   text;
    v_ok     boolean;
    v_n      integer;
    v_old    uuid;
    v_new    uuid;
    v_row    workspace.pages%rowtype;
    v_before workspace.pages%rowtype;
    v_hist   integer;
    v_text   text;
    i        integer;
begin
    -- ── personal: whole and uncertain file under Personal only ──────────────
    v_r := workspace.curator_item_file(pg_temp.item('at-p1'), array['at-biz'], 'whole');
    assert pg_temp.topics(v_r) = array['personal'], format('whole -> personal only, got %s', v_r);
    -- 0090: an unclear answer is not guessed: the item stays unfiled (owner-only).
    v_r := workspace.curator_item_file(pg_temp.item('at-p2'), array['at-biz'], 'not sure');
    assert v_r->>'filed' = 'false' and pg_temp.topics(v_r) = array[]::text[], format('uncertain -> unfiled, got %s', v_r);
    v_r := workspace.curator_item_file(pg_temp.item('at-p3'), array['personal', 'at-biz'], 'mixed');
    assert pg_temp.topics(v_r) = array['at-biz'], format('mixed -> business only, got %s', v_r);
    v_r := workspace.curator_item_file(pg_temp.item('at-p4'), array['personal'], 'none');
    assert pg_temp.topics(v_r) = array[]::text[], format('a personal topic never goes on a business item, got %s', v_r);
    -- Rule topics win; another person's item is never filed.
    v_r := workspace.curator_item_file(pg_temp.item('at-p5', array['at-shared']), array['at-biz'], 'none');
    assert v_r->>'filed' = 'false', 'an item with rule topics is not filed';
    v_r := workspace.curator_item_file(pg_temp.item('at-p6', array[]::text[], 'at-rita'), array['at-biz'], 'none');
    assert v_r->>'filed' = 'false', 'only the Engine owner''s items are filed';
    -- Filing happens once.
    v_it := pg_temp.item('at-p7');
    perform workspace.curator_item_file(v_it, array['at-biz'], 'none');
    v_r := workspace.curator_item_file(v_it, array['at-shared'], 'none');
    assert pg_temp.topics(v_r) = array['at-biz'] and v_r->>'repeat' = 'true', 'a repeat returns what was filed';

    -- ── a new topic is made on the 3rd ask, never shared ────────────────────
    v_r := workspace.curator_item_file(pg_temp.item('at-n1'), array[]::text[], 'none', '{"name":"Garden Suppliers","description":"Seed and soil vendors."}');
    assert pg_temp.topics(v_r) = array[]::text[], '1st ask: no topic yet';
    v_r := workspace.curator_item_file(pg_temp.item('at-n2'), array[]::text[], 'none', '{"name":"garden supplier"}');
    assert pg_temp.topics(v_r) = array[]::text[], '2nd ask (same name, loosely): no topic yet';
    assert not exists (select 1 from workspace.topic_catalogue where name ilike 'garden%'), 'not made before the 3rd';
    v_r := workspace.curator_item_file(pg_temp.item('at-n3'), array[]::text[], 'none', '{"name":"Garden-Suppliers"}');
    v_slug := (pg_temp.topics(v_r))[1];
    assert v_slug = 'garden-suppliers', format('3rd ask makes the topic, got %s', v_r);
    assert (select created_by = 'curator' and not personal from workspace.topic_catalogue where slug = v_slug), 'made by the curator';
    assert (select sensitive from workspace.domains where domain = v_slug), 'a new topic is sensitive';
    assert not exists (select 1 from workspace.access_grants where domain = v_slug), 'a new topic is granted to nobody';
    -- Near duplicates file under it at once.
    v_r := workspace.curator_item_file(pg_temp.item('at-n5'), array[]::text[], 'none', '{"name":"GARDEN SUPPLIER"}');
    assert pg_temp.topics(v_r) = array[v_slug], format('near duplicate files under the existing topic, got %s', v_r);
    assert workspace._topic_norm('Sales & Marketing') = workspace._topic_norm('sales and marketing'), '"&" is "and"';
    assert workspace._topic_norm('Client Deals') = workspace._topic_norm('client-deal'), 'plural and dash';

    -- ── the owner holds every catalogue topic; nobody else gains it ─────────
    assert v_slug = any (workspace._resolve_domains_for_principal(v_ann)), 'the owner holds the new topic';
    assert 'personal' = any (workspace._resolve_domains_for_principal(v_ann)), 'the owner holds Personal';
    assert not v_slug = any (workspace._resolve_domains_for_principal(v_bob)), 'another administrator does not';
    assert not v_slug = any (workspace._resolve_domains_for_principal(v_rita)), 'a reader does not';
    assert not 'personal' = any (workspace._resolve_domains_for_principal(v_bob)), 'Personal is not implicit for administrators';
    assert workspace._resolve_domains_for_principal(v_rita) = array['at-shared'], 'the reader keeps exactly her grant';

    -- ── curator writes from a filed item ────────────────────────────────────
    v_seed := pg_temp.item('at-seed');   -- not filed: the owner-only world
    perform workspace.curator_page_save(v_seed, pg_temp.page('old.example', 'Old Corp', array[]::text[]), null);
    v_old := (select id from workspace.pages where key = 'old.example' and owner_principal_id = v_ann.id);
    perform workspace.curator_page_save(pg_temp.item('at-sh', array['at-shared']),
        pg_temp.page('team.example', 'Team Corp', array['at-shared']), null);
    -- The page in the new topic: visible to the owner only.
    v_it := pg_temp.item('at-w1');
    perform workspace.curator_item_file(v_it, array[v_slug], 'none');
    perform workspace.curator_page_save(v_it, pg_temp.page('seed.example', 'Seed Co', array[v_slug]), null);
    select * into v_row from workspace.pages where key = 'seed.example';
    assert v_row.topics = array[v_slug], 'a new page has the item''s topics';
    assert workspace._page_visible(v_row.owner_principal_id, v_row.topics, workspace._resolve_domains_for_principal(v_ann), v_ann.id), 'owner sees it';
    assert not workspace._page_visible(v_row.owner_principal_id, v_row.topics, workspace._resolve_domains_for_principal(v_bob), v_bob.id), 'other admin does not';
    assert not workspace._page_visible(v_row.owner_principal_id, v_row.topics, workspace._resolve_domains_for_principal(v_rita), v_rita.id), 'reader does not';
    select * into v_row from workspace.pages where key = 'team.example';
    assert workspace._page_visible(v_row.owner_principal_id, v_row.topics, workspace._resolve_domains_for_principal(v_rita), v_rita.id), 'reader sees her granted topic';
    -- Reach: the owner-only page is a candidate, the shared page is not.
    assert exists (select 1 from workspace.curator_candidates(v_it, array['old.example'], '', 8) c where c.key = 'old.example'), 'owner-only page in reach';
    assert not exists (select 1 from workspace.curator_candidates(v_it, array['team.example'], '', 8) c where c.key = 'team.example'), 'another topic is out of reach';
    -- An update of the owner-only page keeps its topics; a NEW page outside the item's topics is refused.
    select * into v_row from workspace.pages where id = v_old;
    perform workspace.curator_page_save(v_it, pg_temp.page('old.example', 'Old Corp', array[]::text[]) || '{"body":"# Old Corp\n\nNew fact."}', v_row.content_hash);
    assert (select topics = array[]::text[] and body like '%New fact%' from workspace.pages where id = v_old), 'update keeps the page''s topics';
    v_ok := false;
    begin
        perform workspace.curator_page_save(v_it, pg_temp.page('brand-new.example', 'Brand New', array[]::text[]), null);
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'a new page must have exactly the item''s topics';
    v_ok := false;
    begin
        perform workspace.curator_page_save(v_it, pg_temp.page('team.example', 'Team Corp', array['at-shared']),
            (select content_hash from workspace.pages where key = 'team.example'));
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'a filed item never writes into another topic';

    -- ── personal and business reach ─────────────────────────────────────────
    perform workspace.curator_page_save(v_seed, pg_temp.page('biz.example', 'Biz Corp', array[]::text[]), null);
    perform workspace.curator_page_save(pg_temp.item('at-bz', array['at-biz']), pg_temp.page('biz.example', 'Biz Corp', array['at-biz']), null);
    v_new := pg_temp.item('at-pers');
    perform workspace.curator_item_file(v_new, array[]::text[], 'whole');
    perform workspace.curator_page_save(v_new, pg_temp.page('hobby.example', 'Pottery Class', array['personal']), null);
    -- A personal item cannot update an untopiced page.
    assert not exists (select 1 from workspace.curator_candidates(v_new, array['old.example'], '', 8)), 'personal: untopiced page out of reach';
    v_ok := false;
    begin
        perform workspace.curator_page_save(v_new, pg_temp.page('old.example', 'Old Corp', array[]::text[]),
            (select content_hash from workspace.pages where id = v_old));
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'a personal item never writes into an untopiced page';
    -- A personal item cannot update a business-topic page.
    v_ok := false;
    begin
        perform workspace.curator_page_save(v_new, pg_temp.page('biz.example', 'Biz Corp', array['at-biz']),
            (select content_hash from workspace.pages where key = 'biz.example' and topics = array['at-biz']));
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'a personal item never writes into a business page';
    -- A personal item may update a page that already carries its personal topic.
    perform workspace.curator_page_save(v_new, pg_temp.page('hobby.example', 'Pottery Class', array['personal']) || '{"body":"# Pottery Class\n\nTuesdays."}',
        (select content_hash from workspace.pages where key = 'hobby.example'));
    assert (select body like '%Tuesdays%' from workspace.pages where key = 'hobby.example'), 'personal page updated';
    -- A business item cannot update a personal page.
    v_n := (select count(*) from workspace.curator_candidates(v_it, array['hobby.example'], '', 8));
    assert v_n = 0, 'business: personal page out of reach';
    v_ok := false;
    begin
        perform workspace.curator_page_save(v_it, pg_temp.page('hobby.example', 'Pottery Class', array['personal']),
            (select content_hash from workspace.pages where key = 'hobby.example'));
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'a business item never writes into a personal page';
    -- The untopiced page a business item updated earlier stays as it is.
    assert (select topics from workspace.pages where id = v_old) = array[]::text[], 'an update never adds topics';

    -- ── a grant preview lists the topic's pages and needs the code ──────────
    v_r := workspace.admin_grant_preview('ann@quillhaven.example', 'rita@tallowmere.example', v_slug, true);
    v_text := v_r->>'preview';
    -- 0093: Seed Co was filed there by the curator (no source tag, no owner's act): a grant opens nothing.
    assert v_text like '%holds 0 pages%' and v_text like '%1 more pages are filed under it%' and v_text not like '%Seed Co%',
        format('preview counts by the share list: %s', v_text);
    v_ok := false;
    begin
        perform workspace.admin_grant_apply('ann@quillhaven.example', 'rita@tallowmere.example', v_slug, true, 'not-a-code');
    exception when sqlstate 'KB002' then v_ok := true;
    end;
    assert v_ok, 'granting needs the confirmation';
    assert not exists (select 1 from workspace.access_grants where domain = v_slug), 'still granted to nobody';

    -- ── owner corrections reach the curator; deleted topics never return ────
    perform workspace.app_topic_page_move('ann@quillhaven.example', (select id from workspace.pages where key = 'seed.example'), v_slug, 'at-biz');
    v_r := workspace.curator_topic_catalogue();
    assert v_r->'corrections'->0->>'kind' = 'move' and v_r->'corrections'->0->>'page_title' = 'Seed Co'
       and v_r->'corrections'->0->>'to' = 'Biz Deals', format('the move is a correction: %s', v_r->'corrections');
    assert exists (select 1 from jsonb_array_elements(v_r->'topics') t
                   where t->>'slug' = 'at-biz' and t->'examples' ? 'Seed Co' and (t->>'pages')::int = 2), 'examples come from current pages';
    perform workspace.app_topic_rename('ann@quillhaven.example', v_slug, 'Garden Vendors', 'Seed and soil.');
    v_r := workspace.curator_item_file(pg_temp.item('at-r1'), array[]::text[], 'none', '{"name":"garden suppliers"}');
    assert pg_temp.topics(v_r) = array[v_slug], 'an old name still files under the renamed topic';
    perform workspace.app_topic_delete('ann@quillhaven.example', v_slug);
    assert not exists (select 1 from workspace.topic_catalogue where slug = v_slug), 'deleted';
    assert not exists (select 1 from workspace.domains where domain = v_slug), 'unused topic removed';
    for i in 1..4 loop
        v_r := workspace.curator_item_file(pg_temp.item('at-d' || i), array[]::text[], 'none', '{"name":"Garden Vendors"}');
        assert pg_temp.topics(v_r) = array[]::text[], 'a deleted topic is never proposed again';
    end loop;
    assert not exists (select 1 from workspace.topic_catalogue where name ilike 'garden%'), 'not remade';
    assert (select count(*) from workspace.topic_corrections where kind in ('rename', 'delete')) = 2, 'rename and delete recorded';
    v_ok := false;
    begin
        perform workspace.app_topic_delete('ann@quillhaven.example', 'at-shared');
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'a shared topic cannot be deleted';
    v_ok := false;
    begin
        perform workspace.app_topic_catalogue('bob@quillhaven.example');
    exception when sqlstate '42501' then v_ok := true;
    end;
    assert v_ok, 'the Topics screen is the owner''s';

    -- ── the cap: at most 15 curator-made topics ─────────────────────────────
    for i in 1..15 loop
        insert into workspace.domains (domain, label, sensitive) values ('at-cap-' || i, 'Cap ' || i, true);
        insert into workspace.topic_catalogue (slug, name, created_by) values ('at-cap-' || i, 'Cap topic ' || chr(96 + i), 'curator');
    end loop;
    for i in 1..3 loop
        v_r := workspace.curator_item_file(pg_temp.item('at-c' || i), array[]::text[], 'none', '{"name":"Boat Repairs"}');
    end loop;
    assert pg_temp.topics(v_r) = array[]::text[], 'no 16th curator topic';
    assert not exists (select 1 from workspace.topic_catalogue where name = 'Boat Repairs'), 'cap holds';

    -- ── one-time filing: only topics change, once ───────────────────────────
    perform workspace.curator_page_save(v_seed, pg_temp.page('fern.example', 'Fern Ltd', array[]::text[]), null);
    select * into v_before from workspace.pages where key = 'fern.example';
    update workspace.pages set summary_queued_at = null where id = v_before.id;
    select * into v_before from workspace.pages where key = 'fern.example';
    assert exists (select 1 from jsonb_array_elements(workspace.curator_backfill_pages(50)) p where p->>'title' = 'Fern Ltd'), 'unfiled page offered';
    v_hist := (select count(*) from workspace.page_history where page_id = v_before.id);
    assert workspace.curator_page_file(v_before.id, array['at-biz'], 'none'), 'filed';
    select * into v_row from workspace.pages where id = v_before.id;
    assert v_row.topics = array['at-biz'], 'topics set';
    assert v_row.body = v_before.body and v_row.title = v_before.title and v_row.fields = v_before.fields, 'only topics change';
    assert v_row.summary_queued_at is null, 'no summary re-queue';
    assert v_row.updated_at = v_before.updated_at, 'updated_at kept';
    assert v_row.content_hash = workspace._page_content_hash(v_row), 'hash follows';
    assert (select count(*) from workspace.page_history where page_id = v_before.id) = v_hist + 1, 'one history row';
    assert not workspace.curator_page_file(v_before.id, array['at-shared'], 'none'), 'a second run changes nothing';
    assert (select topics from workspace.pages where id = v_before.id) = array['at-biz'], 'idempotent';
    assert not exists (select 1 from jsonb_array_elements(workspace.curator_backfill_pages(50)) p where p->>'title' = 'Fern Ltd'), 'not offered again';
    -- A personal page: Personal only.
    perform workspace.curator_page_save(v_seed, pg_temp.page('kin.example', 'Family Reunion', array[]::text[]), null);
    perform workspace.curator_page_file((select id from workspace.pages where key = 'kin.example'), array['at-biz'], 'whole');
    assert (select topics from workspace.pages where key = 'kin.example') = array['personal'], 'personal page filed Personal only';
    assert (select count(*) from jsonb_array_elements(workspace.app_topic_pages('ann@quillhaven.example', '*personal'))) = 2, 'listed as personal (with the pottery page)';
    -- 0121: a Personal topic is never shared, so another administrator cannot even preview sharing it.
    begin
        perform workspace.admin_grant_preview('bob@quillhaven.example', 'rita@tallowmere.example', 'personal', true);
        assert false, 'a Personal topic must not be shareable';
    exception when sqlstate '22023' then
        assert sqlerrm like '%Personal topic is yours alone%', format('refused in plain words: %s', sqlerrm);
    end;

    -- ── backfill requests ───────────────────────────────────────────────────
    perform workspace.app_topic_backfill_request('ann@quillhaven.example', 25);
    v_r := workspace.curator_backfill_next();
    assert (v_r->>'limit')::int = 25, 'request served';
    assert workspace.curator_backfill_next() is null, 'served once while running';
    -- The owner's limit counts pages READ, not only pages changed.
    perform workspace.curator_backfill_finish((v_r->>'id')::uuid, 3, 10, false);
    v_r := workspace.curator_backfill_next();
    assert (v_r->>'limit')::int = 15, format('resume reads only what is left of the yes: %s', v_r);
    perform workspace.curator_backfill_finish((v_r->>'id')::uuid, 0, 15, false);
    assert (select filed = 3 and pages_read = 25 and finished_at is not null
            from workspace.topic_backfill_requests where id = (v_r->>'id')::uuid), 'finished at the limit';
    assert workspace.curator_backfill_next() is null, 'nothing past the yes';

    -- ── a config never removes a catalogue topic ────────────────────────────
    perform workspace.domains_apply('[{"id":"at-biz","label":"Biz Deals"},{"id":"at-shared","label":"Shared Work"}]'::jsonb);
    assert exists (select 1 from workspace.domains where domain = 'at-cap-1'), 'curator topic kept by the config';
    assert exists (select 1 from workspace.domains where domain = 'personal'), 'Personal kept by the config';
end $$;

rollback;

-- topics_redesign_test.sql -- checks for migration 0090 (topics that work):
-- a page that fits no topic is not marked filed and is retried with a
-- backoff; a new topic is made only for enough unfiled pages that share a
-- theme; a new page from an auto-filed business item may wait untopiced
-- (owner-only) for its own filing; the catalogue weighs topics the owner
-- kept; the one-time re-file can be dry run. Every privacy rule of 0089
-- still holds. Run by apply_local.sh as a superuser. One transaction,
-- rolled back. Fiction only: .example domains, invented names.

begin;

insert into workspace.domains (domain, label, sensitive) values
    ('tr-crm', 'Client CRM', false),
    ('tr-infra', 'Infrastructure', true)
on conflict (domain) do nothing;
insert into workspace.topic_catalogue (slug, name, description, created_by) values
    ('tr-crm', 'Client CRM', 'Clients, deals and contacts.', 'owner'),
    ('tr-infra', 'Infrastructure', 'Servers and job runners.', 'curator')
on conflict (slug) do nothing;

insert into workspace.principals
    (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('tr-pat',  'Pat Example', 'administrator', 'pat@acme-plumbing.example', true, 'sub-tr-pat',  'tok-tr-pat'),
    ('tr-bob',  'Bob Sample',  'administrator', 'bob@acme-plumbing.example', true, 'sub-tr-bob',  'tok-tr-bob'),
    ('tr-rita', 'Rita Fenn',   'reader',        'rita@tallowmere.example',   true, 'sub-tr-rita', 'tok-tr-rita');
insert into workspace.access_grants (principal_id, domain)
select id, 'tr-crm' from workspace.principals where handle = 'tr-rita';

delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"pat@acme-plumbing.example"}}}');
-- 0115: administrators read by grant. The state right after the migration (the Engine owner is configured): each administrator holds a grant for every plain
-- topic they read before (the migration's own backfill, run here over the planted data).
select workspace._admins_keep_reads();

create or replace function pg_temp.who(p_handle text) returns workspace.principals language sql as $$
    select * from workspace.principals where handle = p_handle;
$$;
create or replace function pg_temp.item(p_id text, p_private boolean default false) returns uuid language plpgsql as $$
declare v uuid;
begin
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash, metadata)
    values ((pg_temp.who('tr-pat')).id, 'gmail', p_id, 1, p_id, 'x', array[]::text[], 'h-' || p_id,
            case when p_private then '{"private": true}'::jsonb else '{}'::jsonb end)
    returning id into v;
    return v;
end $$;
-- An untopiced page of the owner's, written from an unfiled item.
create or replace function pg_temp.page(p_key text, p_title text, p_private boolean default false) returns uuid language plpgsql as $$
declare v_it uuid := pg_temp.item('src-' || p_key, p_private);
begin
    perform workspace.curator_page_save(v_it,
        jsonb_build_object('drawer', 'concepts', 'key', p_key, 'title', p_title,
                           'topics', '[]'::jsonb, 'body', '# ' || p_title || E'\n\nBody text.',
                           'sources', jsonb_build_array(jsonb_build_object('item', v_it))), null);
    return (select id from workspace.pages where key = p_key and deleted_at is null);
end $$;
create or replace function pg_temp.seen_by(p_id uuid, p_handle text) returns boolean language sql as $$
    select workspace._page_visible(pg.owner_principal_id, case when pg.private then array[]::text[] else pg.topics end,
                                   workspace._resolve_domains_for_principal(pg_temp.who(p_handle)), (pg_temp.who(p_handle)).id)
    from workspace.pages pg where pg.id = p_id;
$$;
create or replace function pg_temp.topics(p_file jsonb) returns text[] language sql as $$
    select array(select jsonb_array_elements_text(p_file->'topics'));
$$;
create or replace function pg_temp.listed(p_mode text, p_id uuid) returns boolean language sql as $$
    select exists (select 1 from jsonb_array_elements(workspace.curator_topic_pages(200, p_mode, null)) x
                   where x->>'id' = p_id::text);
$$;

do $$
declare
    v_pat    workspace.principals := pg_temp.who('tr-pat');
    v_a      uuid;
    v_b      uuid;
    v_c      uuid;
    v_d      uuid;
    v_priv   uuid;
    v_pers   uuid;
    v_it     uuid;
    v_r      jsonb;
    v_ok     boolean;
    v_row    workspace.pages%rowtype;
    v_slug   text;
    i        integer;
begin
    -- ── a page that fits no topic: not filed, retried later ─────────────────
    -- A page from before 0090 (never tried): only the owner's filing request reads it.
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash)
    values (v_pat.id, 'concepts', 'old.example', 'Old page', '{}', '# Old', 'h-old') returning id into v_d;
    assert pg_temp.listed('all', v_d), 'an unfiled page from before is offered to a filing request';
    assert not pg_temp.listed('due', v_d), 'a page from before is not filed automatically (the owner asks)';
    -- A new page from an item: due for the automatic pass at once.
    v_a := pg_temp.page('kiln-a.example', 'Kiln firing schedule');
    assert pg_temp.listed('due', v_a) and pg_temp.listed('all', v_a), 'a new untopiced page is due at once';
    assert not workspace.curator_page_file(v_a, array[]::text[], 'none'), 'no topic: nothing filed';
    select * into v_row from workspace.pages where id = v_a;
    assert v_row.topics_filed_at is null, 'no topic decided: NOT marked filed';
    assert v_row.topics_tries = 1, format('one try counted, got %s', v_row.topics_tries);
    assert v_row.topics_retry_at between now() + interval '23 hours' and now() + interval '25 hours',
        format('retried in a day, got %s', v_row.topics_retry_at);
    assert not pg_temp.listed('all', v_a) and not pg_temp.listed('due', v_a), 'not read again while it waits';
    -- An unknown slug is no topic either.
    assert not workspace.curator_page_file(v_a, array['no-such-topic'], 'none'), 'unknown topic: nothing filed';
    -- Backoff doubles, then stops until the catalogue changes.
    for i in 3..8 loop
        update workspace.pages set topics_retry_at = now() - interval '1 minute' where id = v_a;
        assert pg_temp.listed('due', v_a), format('due again after its wait (try %s)', i);
        perform workspace.curator_page_file(v_a, array[]::text[], 'none');
    end loop;
    select * into v_row from workspace.pages where id = v_a;
    assert v_row.topics_tries = 8 and v_row.topics_retry_at = 'infinity', format('gives up after 8 tries: %s %s', v_row.topics_tries, v_row.topics_retry_at);
    assert workspace._topic_retry_after(3) between now() + interval '95 hours' and now() + interval '97 hours', '3rd try waits 4 days';
    assert workspace._topic_retry_after(7) between now() + interval '29 days' and now() + interval '31 days', 'never more than 30 days';
    assert v_row.topics = array[]::text[] and not pg_temp.seen_by(v_a, 'tr-bob') and not pg_temp.seen_by(v_a, 'tr-rita'),
        'an unfit page stays owner-only';
    -- A page that fits is filed and marked, as before.
    v_b := pg_temp.page('acme-deal.example', 'Acme Plumbing renewal');
    assert workspace.curator_page_file(v_b, array['tr-crm'], 'none'), 'filed';
    assert (select topics = array['tr-crm'] and topics_filed_at is not null and topics_retry_at is null
            from workspace.pages where id = v_b), 'filed pages are marked';

    -- ── a new topic: only for enough unfiled pages sharing a theme ──────────
    v_b := pg_temp.page('kiln-b.example', 'Kiln temperature log');
    v_c := pg_temp.page('kiln-c.example', 'Glaze recipes for the kiln');
    v_priv := pg_temp.page('kiln-p.example', 'Private kiln quote', true);
    perform workspace.curator_page_file(v_b, array[]::text[], 'none');
    v_r := workspace.curator_topic_create('Kiln Work', 'Firing, glazes and kiln care.', array[v_a, v_b]);
    assert v_r->>'status' = 'too_few', format('2 pages are too few, got %s', v_r);
    assert not exists (select 1 from workspace.topic_catalogue where name = 'Kiln Work'), 'no topic made';
    -- A private page never counts towards a new topic and is never filed by it.
    v_r := workspace.curator_topic_create('Kiln Work', 'Firing, glazes and kiln care.', array[v_a, v_b, v_priv]);
    assert v_r->>'status' = 'too_few', format('a private page does not count, got %s', v_r);
    update workspace.curator_settings set topic_min_pages = 2 where id;
    v_r := workspace.curator_topic_create('Kiln Work', 'Firing, glazes and kiln care.', array[v_a, v_b, v_c, v_priv]);
    v_slug := v_r->>'slug';
    assert v_r->>'status' = 'created' and v_slug = 'kiln-work' and (v_r->>'filed')::int = 3, format('made and filed: %s', v_r);
    update workspace.curator_settings set topic_min_pages = 3 where id;
    assert (select created_by = 'curator' and not personal and description = 'Firing, glazes and kiln care.'
            from workspace.topic_catalogue where slug = v_slug), 'a curator topic';
    assert (select sensitive from workspace.domains where domain = v_slug), 'sensitive';
    assert not exists (select 1 from workspace.access_grants where domain = v_slug), 'granted to nobody';
    assert (select topics = array[v_slug] and topics_filed_at is not null and topics_tries = 0 and topics_retry_at is null
            from workspace.pages where id = v_a), 'the unfit page is filed under it, its retry cleared';
    assert (select topics = array[]::text[] from workspace.pages where id = v_priv), 'the private page is not filed by it';
    assert pg_temp.seen_by(v_a, 'tr-pat') and not pg_temp.seen_by(v_a, 'tr-bob') and not pg_temp.seen_by(v_a, 'tr-rita'),
        'only the owner sees the new topic''s pages';
    assert v_slug = any (workspace._resolve_domains_for_principal(v_pat)), 'the owner holds it';
    assert not v_slug = any (workspace._resolve_domains_for_principal(pg_temp.who('tr-bob'))), 'another administrator does not';

    -- A near-duplicate name files under the existing topic.
    v_a := pg_temp.page('kiln-d.example', 'Kiln shelf repair');
    v_b := pg_temp.page('kiln-e.example', 'Kiln vent fan');
    v_c := pg_temp.page('kiln-f.example', 'Kiln wiring');
    v_r := workspace.curator_topic_create('kiln-works', '', array[v_a, v_b, v_c]);
    assert v_r->>'status' = 'existing' and v_r->>'slug' = v_slug and (v_r->>'filed')::int = 3, format('near duplicate: %s', v_r);
    assert (select count(*) from workspace.topic_catalogue where slug like 'kiln%') = 1, 'no second kiln topic';
    -- A new topic never takes a personal page, a filed page or another person's page.
    v_pers := pg_temp.item('tr-family');
    perform workspace.curator_item_file(v_pers, array[]::text[], 'whole');
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    values (v_pat.id, 'people', 'tr-kid', 'School pickup', '{}', 'family', 'h-kid',
            jsonb_build_array(jsonb_build_object('item', v_pers::text)))
    returning id into v_d;
    v_a := pg_temp.page('boat-a.example', 'Boat hull');
    v_b := pg_temp.page('boat-b.example', 'Boat sails');
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash)
    values ((pg_temp.who('tr-bob')).id, 'concepts', 'boat-bob', 'Bob boat', '{}', 'x', 'h-bb') returning id into v_c;
    v_r := workspace.curator_topic_create('Boat Care', '', array[v_a, v_b, v_c, v_d]);
    assert v_r->>'status' = 'too_few', format('personal and others'' pages do not count: %s', v_r);
    -- A deleted topic's name is never made again.
    v_c := pg_temp.page('boat-c.example', 'Boat engine');
    insert into workspace.topic_names (norm, slug, deleted_at) values (workspace._topic_norm('Boat Care'), null, now());
    v_r := workspace.curator_topic_create('Boat Care', '', array[v_a, v_b, v_c]);
    assert v_r->>'status' = 'deleted', format('tombstoned: %s', v_r);
    -- Never a personal topic: a personal topic's name is refused.
    perform workspace.curator_page_file(v_d, array[]::text[], 'whole');
    v_r := workspace.curator_topic_create('Personal', '', array[v_a, v_b, v_c]);
    assert v_r->>'status' = 'refused', format('never into a personal topic: %s', v_r);

    -- ── a new topic (or a rename) gives the unfit pages another try ─────────
    v_a := pg_temp.page('tea-a.example', 'Tea blends');
    perform workspace.curator_page_file(v_a, array[]::text[], 'none');
    assert (select topics_retry_at > now() from workspace.pages where id = v_a), 'waiting';
    insert into workspace.domains (domain, label, sensitive) values ('tr-tea', 'Tea', true);
    insert into workspace.topic_catalogue (slug, name, created_by) values ('tr-tea', 'Tea', 'owner');
    assert (select topics_retry_at <= now() from workspace.pages where id = v_a), 'due again after a topic is made';
    assert pg_temp.listed('due', v_a), 'the automatic pass reads it';
    perform workspace.curator_page_file(v_a, array[]::text[], 'none');
    update workspace.topic_catalogue set name = 'Tea and Coffee' where slug = 'tr-tea';
    assert (select topics_retry_at <= now() from workspace.pages where id = v_a), 'due again after a rename';

    -- ── a new page from an auto-filed business item may wait untopiced ──────
    -- (the wrong-filing fix: a page is filed by its own theme, not its item's)
    v_it := pg_temp.item('tr-mixed-meeting');
    perform workspace.curator_item_file(v_it, array['tr-crm'], 'none');
    perform workspace.curator_page_save(v_it, jsonb_build_object('drawer', 'concepts', 'key', 'job-runner.example',
        'title', 'Job runner retry settings', 'topics', '[]'::jsonb, 'topics_pending', true,
        'body', E'# Job runner retry settings\n\nRetries back off.'), null);
    select * into v_row from workspace.pages where key = 'job-runner.example';
    assert v_row.topics = array[]::text[], 'made untopiced, not in the item''s CRM topic';
    assert not pg_temp.seen_by(v_row.id, 'tr-rita'), 'the CRM reader does not see it';
    assert v_row.topics_filed_at is null and v_row.topics_retry_at <= now(), 'due for its own filing';
    assert pg_temp.listed('due', v_row.id), 'the automatic pass reads it';
    assert workspace.curator_page_file(v_row.id, array['tr-infra'], 'none'), 'filed by its own theme';
    assert (select topics from workspace.pages where id = v_row.id) = array['tr-infra'], 'under Infrastructure';
    assert not pg_temp.seen_by(v_row.id, 'tr-rita'), 'still not in the CRM reader''s view';
    -- Without the flag, a new page must still have exactly the item's topics (0089).
    v_ok := false;
    begin
        perform workspace.curator_page_save(v_it, jsonb_build_object('drawer', 'concepts', 'key', 'other.example',
            'title', 'Other', 'topics', '[]'::jsonb, 'body', '# Other'), null);
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'without topics_pending a new page has exactly the item''s topics';
    -- Never for a personal item: its pages keep their personal topic.
    v_ok := false;
    begin
        perform workspace.curator_page_save(v_pers, jsonb_build_object('drawer', 'people', 'key', 'kin2.example',
            'title', 'Kin', 'topics', '[]'::jsonb, 'topics_pending', true, 'body', '# Kin'), null);
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'a personal item''s page never waits untopiced';
    -- Never for an item with rule topics.
    v_ok := false;
    begin
        insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash, metadata)
        values (v_pat.id, 'gmail', 'tr-rule', 1, 'r', 'x', array['tr-crm'], 'h-tr-rule', '{}') returning id into v_it;
        perform workspace.curator_page_save(v_it, jsonb_build_object('drawer', 'concepts', 'key', 'rule.example',
            'title', 'Rule', 'topics', '[]'::jsonb, 'topics_pending', true, 'body', '# Rule'), null);
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'an item with rule topics writes exactly its topics';

    -- ── an unclear personal answer files nothing ────────────────────────────
    v_it := pg_temp.item('tr-unclear-1');
    v_r := workspace.curator_item_file(v_it, array['tr-crm'], 'business');
    assert v_r->>'filed' = 'false' and (v_r->>'unclear')::boolean, format('"business" is not an answer: %s', v_r);
    assert (select auto_filed_at is null and auto_topics = '{}' from workspace.source_items where id = v_it), 'nothing written';
    v_r := workspace.curator_item_file(pg_temp.item('tr-unclear-2'), array['tr-crm'], '');
    assert v_r->>'filed' = 'false', 'a missing answer files nothing';
    v_r := workspace.curator_item_file(pg_temp.item('tr-unclear-3'), array['tr-crm'], ' None ');
    assert v_r->>'filed' = 'true' and v_r->>'personal' = 'none' and pg_temp.topics(v_r) = array['tr-crm'],
        format('" None " is none, trimmed and in any case: %s', v_r);
    v_r := workspace.curator_item_file(pg_temp.item('tr-unclear-4'), array['tr-crm'], 'WHOLE');
    assert v_r->>'personal' = 'whole' and pg_temp.topics(v_r) = array['personal'], format('"WHOLE" is whole: %s', v_r);
    v_c := pg_temp.page('unclear.example', 'Unclear page');
    assert not workspace.curator_page_file(v_c, array['tr-crm'], 'maybe'), 'an unclear page answer files nothing';
    assert (select topics = '{}' and topics_filed_at is null and topics_tries = 1 from workspace.pages where id = v_c),
        'the page waits for its retry';

    -- ── the gap pass: due once a day, enough unfit pages, never private ─────
    update workspace.curator_settings set topic_gap_at = null where id;
    perform workspace.curator_page_file(pg_temp.page('gap-1.example', 'Garden bed one'), array[]::text[], 'none');
    perform workspace.curator_page_file(pg_temp.page('gap-2.example', 'Garden bed two'), array[]::text[], 'none');
    update workspace.pages set topics_tries = 1 where id = v_priv;
    v_r := workspace.curator_topic_gap_claim(100);
    assert v_r is not null and (v_r->>'min')::int = 3, format('due: %s', v_r);
    assert not exists (select 1 from jsonb_array_elements(v_r->'pages') x where x->>'id' = v_priv::text), 'never a private page';
    assert not exists (select 1 from jsonb_array_elements(v_r->'pages') x where x->>'id' = v_d::text), 'never a personal page';
    assert exists (select 1 from jsonb_array_elements(v_r->'pages') x where x->>'id' = v_a::text and x->>'title' = 'Tea blends'), 'unfit pages listed';
    assert workspace.curator_topic_gap_claim(100) is null, 'once a day';

    -- ── the catalogue weighs what the owner kept ─────────────────────────────
    v_r := workspace.curator_topic_catalogue();
    assert (v_r->>'min_pages')::int = 3, 'the min is given to the curator';
    assert exists (select 1 from jsonb_array_elements(v_r->'topics') t where t->>'slug' = 'tr-crm' and (t->>'kept')::boolean),
        'an owner topic shared with a reader is kept';
    assert exists (select 1 from jsonb_array_elements(v_r->'topics') t where t->>'slug' = v_slug and not (t->>'kept')::boolean),
        'a fresh curator topic is not';
    perform workspace.app_topic_rename('pat@acme-plumbing.example', v_slug, 'Kiln Care', 'Firing and kiln care.');
    v_r := workspace.curator_topic_catalogue();
    assert exists (select 1 from jsonb_array_elements(v_r->'topics') t where t->>'slug' = v_slug and (t->>'kept')::boolean
                   and (t->>'weight')::numeric > 2), format('renamed by the owner: kept, weighted: %s', v_r->'topics');
    assert (select (t->>'weight')::numeric from jsonb_array_elements(v_r->'topics') t where t->>'slug' = 'tr-infra')
         < (select (t->>'weight')::numeric from jsonb_array_elements(v_r->'topics') t where t->>'slug' = v_slug),
        'more pages and the owner''s touch weigh more';

    -- ── the one-time re-file, dry run first ─────────────────────────────────
    perform workspace.app_topic_backfill_request('pat@acme-plumbing.example', 200, true);
    v_r := workspace.curator_backfill_next();
    assert (v_r->>'dry_run')::boolean and (v_r->>'limit')::int = 200, format('a dry run is served: %s', v_r);
    perform workspace.curator_backfill_finish((v_r->>'id')::uuid, 0, 12, true, null,
        '{"themes":[{"name":"Kiln Care","pages":4}],"unfit":2}'::jsonb);
    v_r := workspace.app_topic_catalogue('pat@acme-plumbing.example');
    assert (v_r->'backfill'->>'dry_run')::boolean and v_r->'backfill'->'plan'->>'unfit' = '2', format('the plan is shown: %s', v_r->'backfill');
    assert (v_r->>'unfit')::int >= 1, format('unfit pages counted: %s', v_r);
    assert (select count(*) from workspace.topic_backfill_requests where finished_at is null) = 0, 'the dry run is finished';
    -- The live run after it.
    perform workspace.app_topic_backfill_request('pat@acme-plumbing.example', 100);
    v_r := workspace.curator_backfill_next();
    assert not (v_r->>'dry_run')::boolean, 'a live run';
    v_r := workspace.topic_refile_preview();
    assert (v_r->>'unfit')::int >= 1 and v_r ? 'unfiled' and v_r ? 'topics', format('preview counts: %s', v_r);

    -- ── the corpus for the taxonomy: no private or personal pages ───────────
    v_r := workspace.curator_topic_corpus(500);
    assert not exists (select 1 from jsonb_array_elements(v_r) x where x->>'title' in ('Private kiln quote', 'School pickup', 'Bob boat')),
        format('no private, personal or other people''s pages: %s', v_r);
    assert exists (select 1 from jsonb_array_elements(v_r) x where x->>'title' = 'Job runner retry settings'), 'business pages are read';
end $$;

rollback;

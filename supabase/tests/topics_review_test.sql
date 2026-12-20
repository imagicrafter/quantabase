-- topics_review_test.sql -- the review fixes for 0090 (PR #88):
--   B1  an item with an unclear personal answer is recorded 'unclear': its
--       pages only ever go under Personal, never a shared topic;
--   S2  pages a failed model call read wait for a retry;
--   S4  a theme whose words sit inside a topic's name (or a deleted one's)
--       is the same topic;
--   N2  only a new or renamed topic re-queues the waiting pages;
--   N5  an unknown page mode is refused;
--   N6  the owner's keep mark follows the topic through a rename;
--   S1  a live request after a dry run starts from the dry run's plan.
-- Run by apply_local.sh as a superuser. One transaction, rolled back.
-- Fiction only: .example domains, invented names.

begin;

insert into workspace.domains (domain, label, sensitive) values
    ('rv-crm', 'Client CRM', false),
    ('rv-plumb', 'Acme Plumbing', true)
on conflict (domain) do nothing;
insert into workspace.topic_catalogue (slug, name, description, created_by) values
    ('rv-crm', 'Client CRM', 'Clients, deals and contacts.', 'owner'),
    ('rv-plumb', 'Acme Plumbing', 'The Acme Plumbing account.', 'curator')
on conflict (slug) do nothing;

insert into workspace.principals
    (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('rv-pat',  'Pat Example', 'administrator', 'pat@acme-plumbing.example', true, 'sub-rv-pat',  'tok-rv-pat'),
    ('rv-rita', 'Rita Fenn',   'reader',        'rita@tallowmere.example',   true, 'sub-rv-rita', 'tok-rv-rita');
insert into workspace.access_grants (principal_id, domain)
select id, 'rv-crm' from workspace.principals where handle = 'rv-rita';

delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"pat@acme-plumbing.example"}}}');
-- 0115: administrators read by grant. The state right after the migration (the Engine owner is configured): each administrator holds a grant for every plain
-- topic they read before (the migration's own backfill, run here over the planted data).
select workspace._admins_keep_reads();

create or replace function pg_temp.who(p_handle text) returns workspace.principals language sql as $$
    select * from workspace.principals where handle = p_handle;
$$;
create or replace function pg_temp.item(p_id text) returns uuid language plpgsql as $$
declare v uuid;
begin
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash, metadata)
    values ((pg_temp.who('rv-pat')).id, 'gmail', p_id, 1, p_id, 'x', array[]::text[], 'h-' || p_id, '{}'::jsonb)
    returning id into v;
    return v;
end $$;
create or replace function pg_temp.save(p_item uuid, p_key text, p_title text) returns uuid language plpgsql as $$
begin
    perform workspace.curator_page_save(p_item,
        jsonb_build_object('drawer', 'concepts', 'key', p_key, 'title', p_title, 'topics', '[]'::jsonb,
                           'body', '# ' || p_title, 'sources', jsonb_build_array(jsonb_build_object('item', p_item))), null);
    return (select id from workspace.pages where key = p_key and deleted_at is null);
end $$;
create or replace function pg_temp.page(p_key text, p_title text) returns uuid language sql as $$
    select pg_temp.save(pg_temp.item('src-' || p_key), p_key, p_title);
$$;
create or replace function pg_temp.seen_by(p_id uuid, p_handle text) returns boolean language sql as $$
    select workspace._page_visible(pg.owner_principal_id, case when pg.private then array[]::text[] else pg.topics end,
                                   workspace._resolve_domains_for_principal(pg_temp.who(p_handle)), (pg_temp.who(p_handle)).id)
    from workspace.pages pg where pg.id = p_id;
$$;

do $$
declare
    v_it   uuid;
    v_p    uuid;
    v_a    uuid;
    v_b    uuid;
    v_c    uuid;
    v_r    jsonb;
    v_ok   boolean;
    v_id   uuid;
    v_n    integer;
begin
    -- ── B1: an unclear item's page never reaches a shared topic ─────────────
    v_it := pg_temp.item('rv-unclear');
    v_r := workspace.curator_item_file(v_it, array['rv-crm'], 'Whole.');
    assert v_r->>'filed' = 'false' and (v_r->>'unclear')::boolean, format('unclear: %s', v_r);
    assert (select auto_personal = 'unclear' and auto_filed_at is null from workspace.source_items where id = v_it),
        'recorded as unclear, not filed';
    v_p := pg_temp.save(v_it, 'rv-unclear.example', 'Weekend plans');
    assert (select topics = '{}' and topics_retry_at <= now() from workspace.pages where id = v_p), 'saved untopiced, due';
    perform workspace.curator_page_file(v_p, array['rv-crm'], 'none');
    assert (select topics from workspace.pages where id = v_p) = array['personal'],
        format('an unclear item''s page goes under Personal only, got %s', (select topics from workspace.pages where id = v_p));
    assert not pg_temp.seen_by(v_p, 'rv-rita'), 'the CRM reader never reads it';
    -- Its pages never count toward a new topic, nor feed the taxonomy.
    v_p := pg_temp.save(v_it, 'rv-unclear2.example', 'Unclear two');
    assert not exists (select 1 from workspace.pages p where p.id = v_p and workspace._topic_gap_page(p)), 'not a gap page';
    assert not exists (select 1 from jsonb_array_elements(workspace.curator_topic_corpus(500)) x where x->>'title' like 'Unclear%'),
        'not in the corpus';
    -- A clear answer later replaces 'unclear'.
    v_r := workspace.curator_item_file(v_it, array['rv-crm'], 'none');
    assert v_r->>'filed' = 'true' and (select auto_personal from workspace.source_items where id = v_it) = 'none', 'filed later';

    -- ── S2: a failed call's pages wait for a retry ──────────────────────────
    v_a := pg_temp.page('rv-s2a.example', 'Retry one');
    v_b := pg_temp.page('rv-s2b.example', 'Retry two');
    assert workspace.curator_page_retry_later(array[v_a, v_b]) = 2, 'two pages put back';
    assert (select bool_and(topics_tries = 1 and topics_retry_at > now() + interval '23 hours')
            from workspace.pages where id in (v_a, v_b)), 'one try counted, retried in a day';
    perform workspace.curator_page_file(v_a, array['rv-crm'], 'none');
    assert workspace.curator_page_retry_later(array[v_a]) = 0, 'a filed page is left alone';

    -- ── S4: word-subset names are the same topic ────────────────────────────
    update workspace.curator_settings set topic_min_pages = 2 where id;
    v_a := pg_temp.page('rv-s4a.example', 'Acme invoice');
    v_b := pg_temp.page('rv-s4b.example', 'Acme quote');
    v_r := workspace.curator_topic_create('Acme', 'Acme work.', array[v_a, v_b]);
    assert v_r->>'status' = 'similar' and (v_r->>'filed')::int = 0, format('"Acme" is too like Acme Plumbing: refused, %s', v_r);
    assert (select topics = '{}' from workspace.pages where id = v_a), 'nothing filed on a similar name';
    -- R1: never into a SHARED topic on a word match.
    v_c := pg_temp.page('rv-r1c.example', 'Lead list');
    v_r := workspace.curator_topic_create('CRM', '', array[v_a, v_b, v_c]);
    assert v_r->>'status' = 'similar' and (v_r->>'filed')::int = 0, format('"CRM" never files into Client CRM: %s', v_r);
    assert not pg_temp.seen_by(v_a, 'rv-rita') and not pg_temp.seen_by(v_c, 'rv-rita'), 'the CRM reader sees nothing new';
    -- An exact (loose) name still files under the topic.
    v_r := workspace.curator_topic_create('acme plumbing', '', array[v_a, v_b]);
    assert v_r->>'status' = 'existing' and v_r->>'slug' = 'rv-plumb', format('the same name files under it: %s', v_r);
    v_a := pg_temp.page('rv-s4c.example', 'Fern one');
    v_b := pg_temp.page('rv-s4d.example', 'Fern two');
    insert into workspace.topic_names (norm, slug, deleted_at) values (workspace._topic_norm('Fern Supplies'), null, now());
    v_r := workspace.curator_topic_create('Fern', '', array[v_a, v_b]);
    assert v_r->>'status' = 'deleted', format('a deleted name does not return as a shorter one: %s', v_r);
    v_r := workspace.curator_topic_create('fern supply', '', array[v_a, v_b]);
    assert v_r->>'status' = 'deleted', format('nor as itself: %s', v_r);
    -- R2: a longer name that contains a deleted one is a new theme.
    insert into workspace.topic_names (norm, slug, deleted_at) values (workspace._topic_norm('Clients'), null, now());
    v_r := workspace.curator_topic_create('Client Acme Renewal', '', array[v_a, v_b]);
    assert v_r->>'status' = 'created', format('a superset of a deleted name is not blocked: %s', v_r);
    v_a := pg_temp.page('rv-s4e.example', 'Fern three');
    v_b := pg_temp.page('rv-s4f.example', 'Fern four');
    -- Stop words never make two names the same.
    v_r := workspace.curator_topic_create('The Garden', '', array[v_a, v_b]);
    assert v_r->>'status' = 'created', format('"The Garden" is new: %s', v_r);
    update workspace.curator_settings set topic_min_pages = 3 where id;

    -- ── N-b: "personal" in a business name never matches Personal ─────────
    perform workspace._topic_personal_default();
    v_a := pg_temp.page('rv-nb1.example', 'Trainer sales one');
    v_b := pg_temp.page('rv-nb2.example', 'Trainer sales two');
    update workspace.curator_settings set topic_min_pages = 2 where id;
    v_r := workspace.curator_topic_create('Personal Training Sales', '', array[v_a, v_b]);
    assert v_r->>'status' = 'created', format('a business theme with "personal" in it is new: %s', v_r);
    update workspace.curator_settings set topic_min_pages = 3 where id;

    -- ── N-c: an item whose filing failed: its pages wait for its answer ────
    v_it := pg_temp.item('rv-failed');
    v_ok := workspace.curator_item_file_later(v_it);
    assert v_ok, 'put back for a retry';
    assert (select auto_file_tries = 1 and auto_file_retry_at > now() + interval '23 hours' and auto_filed_at is null
            from workspace.source_items where id = v_it), 'the item waits for a retry, not filed';
    v_p := pg_temp.save(v_it, 'rv-failed.example', 'Failed item page');
    update workspace.pages set topics_retry_at = now() - interval '1 minute' where id = v_p;
    assert not exists (select 1 from jsonb_array_elements(workspace.curator_topic_pages(100, 'due', null)) x where x->>'id' = v_p::text)
       and not exists (select 1 from jsonb_array_elements(workspace.curator_topic_pages(100, 'all', null)) x where x->>'id' = v_p::text),
        'its page is not filed while the item waits';
    assert not workspace.curator_page_file(v_p, array['rv-crm'], 'none'), 'nor by a direct call';
    assert (select topics = '{}' and topics_tries = 0 from workspace.pages where id = v_p), 'untouched, owner-only';
    assert not exists (select 1 from workspace.pages p where p.id = v_p and workspace._topic_gap_page(p)), 'not a gap page';
    assert not exists (select 1 from jsonb_array_elements(workspace.curator_item_file_due(10)) x where x->>'id' = v_it::text),
        'not due before its retry time';
    update workspace.source_items set auto_file_retry_at = now() - interval '1 minute' where id = v_it;
    assert exists (select 1 from jsonb_array_elements(workspace.curator_item_file_due(10)) x where x->>'id' = v_it::text
                   and x ? 'body' and x ? 'title'), 'due for its retry';
    v_r := workspace.curator_item_file(v_it, array['rv-crm'], 'none');
    assert (select auto_file_retry_at is null and auto_personal = 'none' from workspace.source_items where id = v_it), 'answered: no retry';
    assert exists (select 1 from jsonb_array_elements(workspace.curator_topic_pages(100, 'due', null)) x where x->>'id' = v_p::text),
        'its page is filed now';
    -- Backoff, never every tick; a page refiled on its own topic hash.
    v_it := pg_temp.item('rv-failed2');
    perform workspace.curator_item_file_later(v_it);
    update workspace.source_items set auto_file_retry_at = now() - interval '1 minute' where id = v_it;
    perform workspace.curator_item_file_later(v_it);
    assert (select auto_file_tries = 2 and auto_file_retry_at > now() + interval '47 hours' from workspace.source_items where id = v_it),
        'the second wait is two days';
    assert exists (select 1 from jsonb_array_elements(workspace.curator_topic_pages(5, 'all', null)) x where x ? 'hash'),
        'pages carry their content hash (R3)';

    -- ── N-a: the owner's topic edits take the topic lock first ─────────────
    assert (select position('pg_advisory_xact_lock' in p.prosrc) between 1 and position('for update' in p.prosrc)
            from pg_proc p where p.proname = 'app_topic_rename' and p.pronamespace = 'workspace'::regnamespace),
        'app_topic_rename: topic lock before the row lock';
    assert (select position('pg_advisory_xact_lock' in p.prosrc) between 1 and position('update workspace.topic_catalogue' in p.prosrc)
            from pg_proc p where p.proname = 'app_topic_personal_set' and p.pronamespace = 'workspace'::regnamespace),
        'app_topic_personal_set: topic lock before the row lock';

    -- ── stuck items are visible, and can be tried again ────────────────────
    v_it := pg_temp.item('rv-stuck');
    update workspace.source_items set auto_file_tries = 7 where id = v_it;
    perform workspace.curator_item_file_later(v_it);
    assert (select auto_file_tries = 8 and auto_file_retry_at = 'infinity' from workspace.source_items where id = v_it), 'stuck after 8 tries';
    v_r := workspace.app_topic_catalogue('pat@acme-plumbing.example');
    assert (v_r->>'items_stuck')::int = 1, format('one stuck item counted: %s', v_r->>'items_stuck');
    assert (v_r->>'items_waiting')::int >= 1, format('waiting items counted apart: %s', v_r->>'items_waiting');
    v_r := workspace.app_topic_items_stuck('pat@acme-plumbing.example');
    assert jsonb_array_length(v_r) = 1 and v_r->0->>'id' = v_it::text and (v_r->0->>'tries')::int = 8
       and v_r->0->>'title' = 'rv-stuck', format('the stuck item is listed: %s', v_r);
    v_ok := false;
    begin
        perform workspace.app_topic_item_retry('rita@tallowmere.example', v_it);
    exception when sqlstate '42501' then v_ok := true;
    end;
    assert v_ok, 'only the owner may try again';
    assert (workspace.app_topic_item_retry('pat@acme-plumbing.example', v_it))::int = 1, 'one item tried again';
    assert (select auto_file_tries = 0 and auto_file_retry_at <= now() from workspace.source_items where id = v_it), 'tries reset, due now';
    assert jsonb_array_length(workspace.app_topic_items_stuck('pat@acme-plumbing.example')) = 0, 'no longer stuck';
    assert exists (select 1 from jsonb_array_elements(workspace.curator_item_file_due(20)) x where x->>'id' = v_it::text), 'due for the curator';
    -- All at once.
    update workspace.source_items set auto_file_tries = 8, auto_file_retry_at = 'infinity' where id = v_it;
    assert (workspace.app_topic_item_retry('pat@acme-plumbing.example', null))::int = 1, 'try all again';
    assert (workspace.app_topic_item_retry('pat@acme-plumbing.example', null))::int = 0, 'nothing left stuck';

    -- ── N1: a waiting item that gets rule topics no longer holds its pages ──
    v_it := pg_temp.item('rv-ruled');
    perform workspace.curator_item_file_later(v_it);
    v_p := pg_temp.save(v_it, 'rv-ruled.example', 'Ruled page');
    update workspace.pages set topics_retry_at = now() - interval '1 minute' where id = v_p;
    v_id := v_p;
    v_n := (workspace.app_topic_catalogue('pat@acme-plumbing.example')->>'items_waiting')::int;
    update workspace.source_items set topics = array['rv-crm'] where id = v_it;
    assert (select auto_file_retry_at is null and auto_file_tries = 0 from workspace.source_items where id = v_it),
        'rule topics end the wait';
    assert (workspace.app_topic_catalogue('pat@acme-plumbing.example')->>'items_waiting')::int = v_n - 1, 'no longer counted waiting';
    assert exists (select 1 from jsonb_array_elements(workspace.curator_topic_pages(100, 'due', null)) x where x->>'id' = v_id::text),
        'its page is no longer held back';
    -- Even a row that still carries a retry time does not hold pages once it has rule topics.
    update workspace.source_items set auto_file_retry_at = now() + interval '1 day' where id = v_it;
    assert not workspace._page_awaits_item((select sources from workspace.pages where id = v_id)), 'rule topics: not awaited';

    -- Rule topics removed again from an item never filed: it waits for its
    -- filing again, so its pages are held until it has an answer.
    update workspace.source_items set topics = '{}', auto_file_retry_at = null where id = v_it;
    assert (select auto_file_retry_at <= now() and auto_file_tries = 0 from workspace.source_items where id = v_it),
        'the wait is back, due at once';
    assert workspace._page_awaits_item((select sources from workspace.pages where id = v_id)), 'its page is held again';
    assert exists (select 1 from jsonb_array_elements(workspace.curator_item_file_due(20)) x where x->>'id' = v_it::text),
        'the item pass files it';
    -- An item already filed (or with a recorded answer) does not wait again.
    v_it := pg_temp.item('rv-ruled-filed');
    perform workspace.curator_item_file(v_it, array['rv-crm'], 'none');
    update workspace.source_items set topics = array['rv-crm'] where id = v_it;
    update workspace.source_items set topics = '{}' where id = v_it;
    assert (select auto_file_retry_at is null from workspace.source_items where id = v_it), 'a filed item does not wait again';
    v_it := pg_temp.item('rv-ruled-unclear');
    perform workspace.curator_item_file(v_it, array[]::text[], 'maybe');
    update workspace.source_items set topics = array['rv-crm'] where id = v_it;
    update workspace.source_items set topics = '{}' where id = v_it;
    assert (select auto_file_retry_at is null from workspace.source_items where id = v_it), 'a recorded unclear answer does not wait again';

    -- ── N2: topic deletes and merges take the topic lock first ─────────────
    assert (select bool_and(position('pg_advisory_xact_lock' in p.prosrc) between 1 and
                            coalesce(nullif(least(nullif(position('for update' in p.prosrc), 0), nullif(position('_topic_remove' in p.prosrc), 0),
                                                  nullif(position('insert into workspace.topic_corrections' in p.prosrc), 0)), 0), 100000))
            from pg_proc p where p.pronamespace = 'workspace'::regnamespace
              and p.proname in ('app_topic_delete', '_topic_remove', '_admin_do_topic_merge'))
       and (select count(*) from pg_proc p where p.pronamespace = 'workspace'::regnamespace
              and p.proname in ('app_topic_delete', '_topic_remove', '_admin_do_topic_merge')
              and p.prosrc like '%pg_advisory_xact_lock%') = 3,
        'delete, merge and remove take the topic lock before any row lock';

    -- ── N-e: the corpus count ───────────────────────────────────────────────
    assert (workspace.app_topic_catalogue('pat@acme-plumbing.example')->>'corpus_pages')::int
         = jsonb_array_length(workspace.curator_topic_corpus(1000)), 'corpus_pages counts the corpus';

    -- ── N2: a description edit re-queues nothing ────────────────────────────
    v_c := pg_temp.page('rv-n2.example', 'Waiting page');
    perform workspace.curator_page_file(v_c, array[]::text[], 'none');
    update workspace.topic_catalogue set description = 'Clients and deals.' where slug = 'rv-crm';
    assert (select topics_retry_at > now() from workspace.pages where id = v_c), 'a description edit leaves it waiting';
    update workspace.topic_catalogue set name = 'Client Deals' where slug = 'rv-crm';
    assert (select topics_retry_at <= now() from workspace.pages where id = v_c), 'a rename makes it due';

    -- ── N5: an unknown mode is refused ──────────────────────────────────────
    v_ok := false;
    begin
        perform workspace.curator_topic_pages(10, 'everything', null);
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'an unknown mode is refused';

    -- ── N6: the keep mark follows the topic, not its name ───────────────────
    perform workspace.app_topic_page_move('pat@acme-plumbing.example', v_c, null, 'rv-plumb');
    assert exists (select 1 from jsonb_array_elements(workspace.curator_topic_catalogue()->'topics') t
                   where t->>'slug' = 'rv-plumb' and (t->>'kept')::boolean), 'moved into: kept';
    update workspace.topic_catalogue set name = 'Acme Plumbing Account' where slug = 'rv-plumb';
    assert exists (select 1 from jsonb_array_elements(workspace.curator_topic_catalogue()->'topics') t
                   where t->>'slug' = 'rv-plumb' and (t->>'kept')::boolean), 'still kept after a rename';

    -- ── S1: a live request after a dry run starts from its plan ─────────────
    delete from workspace.topic_backfill_requests;
    perform workspace.app_topic_backfill_request('pat@acme-plumbing.example', 50, true);
    v_r := workspace.curator_backfill_next();
    perform workspace.curator_backfill_finish((v_r->>'id')::uuid, 0, 3, true, null,
        jsonb_build_object('dry_run', true, 'themes', '[{"name":"Kilns","description":"Kiln care."}]'::jsonb,
                           'decisions', jsonb_build_object(v_c::text, '{"personal":"none","topics":["rv-plumb"],"themes":[]}'::jsonb)));
    v_id := workspace.app_topic_backfill_request('pat@acme-plumbing.example', 50, false);
    v_r := workspace.curator_backfill_next();
    assert v_r->'plan'->>'from_dry_run' = (select id::text from workspace.topic_backfill_requests where dry_run),
        format('the live run carries the dry run''s plan: %s', v_r->'plan');
    assert v_r->'plan'->'themes'->0->>'name' = 'Kilns' and v_r->'plan'->'decisions' ? v_c::text, 'themes and decisions';
    -- Only the request right after the dry run reuses it.
    perform workspace.curator_backfill_finish(v_id, 0, 0, true);
    -- (one transaction: give the earlier requests earlier times)
    update workspace.topic_backfill_requests set requested_at = now() - interval '2 minutes' where dry_run;
    update workspace.topic_backfill_requests set requested_at = now() - interval '1 minute' where id = v_id;
    v_id := workspace.app_topic_backfill_request('pat@acme-plumbing.example', 50, false);
    assert (select plan is null from workspace.topic_backfill_requests where id = v_id), 'only the request right after a dry run';
end $$;

rollback;

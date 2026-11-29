-- curator_contact_touch_test.sql -- checks for migration 0086 (deterministic
-- contact tracking, and saves that a contact never refuses). Run by
-- apply_local.sh as a superuser. One transaction, rolled back. Fiction only:
-- .example domains, invented names.

begin;

insert into workspace.domains (domain, label, sensitive) values
    ('ct-clients', 'Clients', false),
    ('ct-other', 'Other', false)
on conflict (domain) do nothing;

insert into workspace.principals
    (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('ct-ann', 'Ann Quill', 'administrator', 'ann@quillhaven.example', true, 'sub-ct-ann', 'tok-ct-ann'),
    ('ct-pia', 'Pia Partner', 'reader',      'pia@tallowmere.example', true, 'sub-ct-pia', 'tok-ct-pia');

insert into workspace.access_grants (principal_id, domain)
select p.id, g.domain
from (values ('ct-ann', 'ct-clients'), ('ct-ann', 'ct-other')) as g(handle, domain)
join workspace.principals p on p.handle = g.handle;

-- Helpers: one page of Ann's by key in ct-clients; a mail item; a closed item.
create or replace function pg_temp.pg(p_key text) returns workspace.pages language sql as $$
    select * from workspace.pages
    where key = p_key and topics = array['ct-clients'] and deleted_at is null;
$$;
create or replace function pg_temp.mail(p_id text, p_meta jsonb, p_at timestamptz, p_outcome text default 'no_change')
returns uuid language plpgsql as $$
declare v uuid;
begin
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics,
                                        content_hash, metadata, source_created_at)
    values ((select id from workspace.principals where handle = 'ct-ann'), 'gmail', p_id, 1, p_id, 'x',
            array['ct-clients'], 'h-' || p_id, p_meta, p_at)
    returning id into v;
    if p_outcome is not null then
        perform workspace.curator_item_done(v, p_outcome, array[]::uuid[], 'reason');
    end if;
    return v;
end $$;
create or replace function pg_temp.from_(p_addr text) returns jsonb language sql as $$
    select jsonb_build_object('account', 'ann@quillhaven.example',
        'provider', jsonb_build_object('from', jsonb_build_array(p_addr), 'to', jsonb_build_array('ann@quillhaven.example')));
$$;
create or replace function pg_temp.as_page(p workspace.pages) returns jsonb language sql as $$
    select jsonb_build_object(
        'drawer', p.drawer, 'key', p.key, 'title', p.title, 'topics', to_jsonb(p.topics),
        'fields', p.fields, 'aliases', to_jsonb(p.aliases), 'description', p.description,
        'status', p.status, 'tags', to_jsonb(p.tags), 'related', to_jsonb(p.related),
        'sources', p.sources, 'generated', p.generated, 'verified', p.verified, 'body', p.body);
$$;

do $$
declare
    v_ann   uuid := (select id from workspace.principals where handle = 'ct-ann');
    v_seed  uuid;
    v_old   uuid;
    v_mail  uuid;
    v_meet  uuid;
    v_row   workspace.pages%rowtype;
    v_hash  text;
    v_hist  integer;
    v_upd   timestamptz;
    v_n     integer;
    v_hid   uuid;
    v_dup   uuid;
    v_a     workspace.pages%rowtype;
    v_b     workspace.pages%rowtype;
begin
    v_seed := pg_temp.mail('ct-seed', '{}'::jsonb, '2026-09-01T00:00:00Z', null);
    perform workspace.curator_page_save(v_seed, jsonb_build_object(
        'drawer', 'people', 'key', 'orla@tallowmere.example', 'title', 'Orla Venn',
        'topics', jsonb_build_array('ct-clients'),
        'fields', jsonb_build_object('emails', jsonb_build_array('orla@tallowmere.example', 'o.venn@tallowmere.example'),
                                     'role', 'Operations lead', 'last_contact', '2026-10-01'),
        'body', E'# Orla Venn\n\n## Summary\nRuns operations at Tallowmere.\n'), null);
    perform workspace.curator_page_save(v_seed, jsonb_build_object(
        'drawer', 'organisations', 'key', 'tallowmere.example', 'title', 'Tallowmere',
        'topics', jsonb_build_array('ct-clients'),
        'fields', jsonb_build_object('domains', jsonb_build_array('tallowmere.example'), 'role', 'client'),
        'body', E'# Tallowmere\n\n## Summary\nA client.\n'), null);
    -- The owner's own organisation: never a contact of itself.
    perform workspace.curator_page_save(v_seed, jsonb_build_object(
        'drawer', 'organisations', 'key', 'quillhaven.example', 'title', 'Quillhaven',
        'topics', jsonb_build_array('ct-clients'),
        'fields', jsonb_build_object('domains', jsonb_build_array('quillhaven.example')), 'body', E'# Quillhaven\n'), null);
    -- An organisation page that (wrongly) lists a free-mail domain.
    perform workspace.curator_page_save(v_seed, jsonb_build_object(
        'drawer', 'organisations', 'key', 'org:corner-bakery', 'title', 'Corner Bakery',
        'topics', jsonb_build_array('ct-clients'),
        'fields', jsonb_build_object('domains', jsonb_build_array('gmail.com')), 'body', E'# Corner Bakery\n'), null);
    -- A partner with a reader account: tracked like any contact.
    perform workspace.curator_page_save(v_seed, jsonb_build_object(
        'drawer', 'people', 'key', 'pia@tallowmere.example', 'title', 'Pia Partner',
        'topics', jsonb_build_array('ct-clients'), 'body', E'# Pia Partner\n'), null);
    -- The same person in another topic: out of this item's reach.
    v_old := (select id from workspace.source_items where source_id = 'ct-seed');
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash)
    values (v_ann, 'drive', 'ct-seed-2', 1, 'Seed 2', 'x', array['ct-other'], 'ct-h00') returning id into v_old;
    perform workspace.curator_page_save(v_old, jsonb_build_object(
        'drawer', 'people', 'key', 'orla@tallowmere.example', 'title', 'Orla Venn',
        'topics', jsonb_build_array('ct-other'), 'body', E'# Orla Venn\n'), null);
    -- A project page that lists the domain: not a contact drawer.
    perform workspace.curator_page_save(v_seed, jsonb_build_object(
        'drawer', 'projects', 'key', 'project:tallowmere-routes', 'title', 'Tallowmere routes',
        'topics', jsonb_build_array('ct-clients'),
        'fields', jsonb_build_object('domains', jsonb_build_array('tallowmere.example')), 'body', E'# Tallowmere routes\n'), null);

    v_row := pg_temp.pg('orla@tallowmere.example');
    v_hash := v_row.content_hash;
    v_upd := v_row.updated_at;
    assert workspace._page_content_hash(v_row) = v_hash, 'hash helper matches a save';
    v_hist := (select count(*) from workspace.page_history h join workspace.pages p on p.id = h.page_id
               where p.owner_principal_id = v_ann);

    -- 1. A "no change" mail from Orla's second address, Pia and a free-mail sender.
    v_mail := pg_temp.mail('ct-mail-1', jsonb_build_object('account', 'ann@quillhaven.example',
        'provider', jsonb_build_object(
            'from', jsonb_build_array('O. Venn <o.venn@tallowmere.example>'),
            'to', jsonb_build_array('ann@quillhaven.example', 'pia@tallowmere.example'),
            'cc', jsonb_build_array('rafe.d@gmail.com'))), '2026-11-20T15:00:00Z', null);
    assert workspace.curator_contact_touch(v_mail, array['people', 'organisations']) = 0, 'not done yet';
    perform workspace.curator_item_done(v_mail, 'no_change', array[]::uuid[], 'nothing durable: a thank-you');
    v_n := workspace.curator_contact_touch(v_mail, array['people', 'organisations']);
    assert v_n = 3, format('Orla, Pia and Tallowmere touched, got %s', v_n);

    v_row := pg_temp.pg('orla@tallowmere.example');
    assert v_row.fields->>'last_contact' = '2026-11-20', v_row.fields::text;
    assert v_row.fields->>'role' = 'Operations lead', 'other fields kept';
    assert v_row.body = E'# Orla Venn\n\n## Summary\nRuns operations at Tallowmere.\n', 'body unchanged';
    assert v_row.updated_at = v_upd, 'updated_at unchanged';
    assert v_row.content_hash = v_hash, 'content hash unchanged: nobody is told the page changed';
    assert (pg_temp.pg('pia@tallowmere.example')).fields->>'last_contact' = '2026-11-20', 'a partner with an account counts';
    assert (pg_temp.pg('tallowmere.example')).fields->>'last_contact' = '2026-11-20', 'org touched';
    assert (pg_temp.pg('quillhaven.example')).fields->>'last_contact' is null, 'own org untouched';
    assert (pg_temp.pg('org:corner-bakery')).fields->>'last_contact' is null, 'a free-mail domain is never an organisation';
    assert (select fields->>'last_contact' from workspace.pages where key = 'orla@tallowmere.example' and topics = array['ct-other']) is null,
        'a page in another topic is untouched';
    assert (pg_temp.pg('project:tallowmere-routes')).fields->>'last_contact' is null, 'a drawer not named is untouched';
    assert (select count(*) from workspace.page_history h join workspace.pages p on p.id = h.page_id
             where p.owner_principal_id = v_ann) = v_hist, 'no history rows for a touch';
    assert workspace.curator_contact_touch(v_mail, array['people', 'organisations']) = 0, 'idempotent';

    -- 2. Never backwards; a newer meeting moves it forward (Fireflies participants).
    v_meet := pg_temp.mail('ct-meet-1', jsonb_build_object('provider', jsonb_build_object('participants',
        jsonb_build_array('orla@tallowmere.example', 'ann@quillhaven.example'))), '2026-11-02T09:00:00Z', 'applied');
    assert workspace.curator_contact_touch(v_meet, array['people', 'organisations']) = 0, 'older item: no change';
    assert (pg_temp.pg('orla@tallowmere.example')).fields->>'last_contact' = '2026-11-20', 'never moves backwards';

    -- 3. Failed, future-dated and owner-only items touch nothing.
    assert workspace.curator_contact_touch(pg_temp.mail('ct-f', pg_temp.from_('orla@tallowmere.example'), '2026-11-27T09:00:00Z', 'failed'),
        array['people', 'organisations']) = 0, 'failed: nothing';
    assert workspace.curator_contact_touch(pg_temp.mail('ct-w', pg_temp.from_('orla@tallowmere.example'), now() + interval '30 days'),
        array['people', 'organisations']) = 0, 'future date ignored';
    assert workspace.curator_contact_touch(pg_temp.mail('ct-o', pg_temp.from_('ann@quillhaven.example'), '2026-11-27T09:00:00Z'),
        array['people', 'organisations']) = 0, 'owner address ignored';

    -- 4. Saves holding the hash read before the touch all go through.
    -- 4a. The app editor (app_page_save) with the hash read before the touch.
    v_row := pg_temp.pg('orla@tallowmere.example');
    perform workspace.app_page_save('ann@quillhaven.example',
        pg_temp.as_page(v_row) || jsonb_build_object('body', v_row.body || E'\nEdited by hand.\n'),
        v_hash);
    v_row := pg_temp.pg('orla@tallowmere.example');
    assert v_row.body like '%Edited by hand.%', 'editor save went through';
    assert v_row.fields->>'last_contact' = '2026-11-20', 'editor save keeps the date';
    v_hash := v_row.content_hash;

    -- 4b. An MCP save (page_save) with expected_hash, after another touch.
    perform workspace.curator_contact_touch(pg_temp.mail('ct-m2', pg_temp.from_('orla@tallowmere.example'), '2026-11-22T09:00:00Z'),
        array['people', 'organisations']);
    assert (pg_temp.pg('orla@tallowmere.example')).content_hash = v_hash, 'touch keeps the hash';
    perform workspace.page_save('sub-ct-ann', pg_temp.as_page(v_row) || jsonb_build_object('body', v_row.body || E'\nFrom Claude.\n'), v_hash);
    v_row := pg_temp.pg('orla@tallowmere.example');
    -- A person's save wins as sent (here the date it read, before the touch).
    assert v_row.body like '%From Claude.%' and v_row.fields->>'last_contact' = '2026-11-20', 'MCP save went through as sent';

    -- 4c. A queued review applied with its base hash (curator_page_save), after a touch.
    v_hash := v_row.content_hash;
    perform workspace.curator_contact_touch(pg_temp.mail('ct-m3', pg_temp.from_('orla@tallowmere.example'), '2026-11-23T09:00:00Z'),
        array['people', 'organisations']);
    perform workspace.curator_page_save(v_seed, pg_temp.as_page(v_row) || jsonb_build_object('body', v_row.body || E'\nApproved.\n'), v_hash);
    v_row := pg_temp.pg('orla@tallowmere.example');
    assert v_row.body like '%Approved.%' and v_row.fields->>'last_contact' = '2026-11-23', 'review applied, date kept';

    -- 4d. A history restore of an old version keeps the newer last_contact.
    -- (one transaction: every version has the same saved_at, so pick it by its text)
    v_hid := (select h.id from workspace.page_history h where h.page_id = v_row.id
              and h.snapshot->>'body' not like '%Edited by hand.%' limit 1);
    perform workspace.app_page_restore('ann@quillhaven.example', v_hid, v_row.content_hash);
    v_row := pg_temp.pg('orla@tallowmere.example');
    assert v_row.body not like '%Approved.%', 'restored the old text';
    assert v_row.fields->>'last_contact' = '2026-11-23', 'a restore never rolls last_contact back';

    -- 4e. A duplicates merge with hashes read before a touch.
    v_a := pg_temp.pg('orla@tallowmere.example');
    v_b := pg_temp.pg('pia@tallowmere.example');
    insert into workspace.page_duplicates (owner_principal_id, page_a, page_b, drawer, reason, score)
    values (v_ann, least(v_a.id, v_b.id), greatest(v_a.id, v_b.id), 'people', 'similar', 0.95) returning id into v_dup;
    perform workspace.curator_contact_touch(pg_temp.mail('ct-m4', pg_temp.from_('pia@tallowmere.example'), '2026-11-24T09:00:00Z'),
        array['people', 'organisations']);
    perform workspace.app_page_merge('ann@quillhaven.example', v_dup, v_a.id, v_a.body, v_a.content_hash, v_b.content_hash);
    assert (select status from workspace.page_duplicates where id = v_dup) = 'merged', 'merge went through after a touch';
    assert (pg_temp.pg('orla@tallowmere.example')).fields->>'last_contact' = '2026-11-23', 'merge keeps the kept page''s later date';

    -- 6. A person's own edit wins; the curator never moves the date back.
    v_row := pg_temp.pg('tallowmere.example');
    assert (select changed from workspace.app_page_save('ann@quillhaven.example',
        pg_temp.as_page(v_row) || jsonb_build_object('fields', v_row.fields || '{"last_contact": "2026-11-01"}'::jsonb),
        v_row.content_hash)), 'an earlier date set in the app is a change';
    assert (pg_temp.pg('tallowmere.example')).fields->>'last_contact' = '2026-11-01', 'the app correction wins';
    v_row := pg_temp.pg('tallowmere.example');
    perform workspace.app_page_save('ann@quillhaven.example',
        pg_temp.as_page(v_row) || jsonb_build_object('fields', v_row.fields - 'last_contact'), v_row.content_hash);
    assert not (pg_temp.pg('tallowmere.example')).fields ? 'last_contact', 'clearing it in the app sticks';
    update workspace.pages set fields = fields || '{"last_contact": "2026-11-25"}'::jsonb where id = v_row.id;
    v_row := pg_temp.pg('tallowmere.example');
    perform workspace.page_save('sub-ct-ann',
        pg_temp.as_page(v_row) || jsonb_build_object('fields', v_row.fields || '{"last_contact": "2026-11-05"}'::jsonb), v_row.content_hash);
    assert (pg_temp.pg('tallowmere.example')).fields->>'last_contact' = '2026-11-05', 'an MCP correction wins';
    v_row := pg_temp.pg('tallowmere.example');
    perform workspace.curator_page_save(v_seed,
        pg_temp.as_page(v_row) || jsonb_build_object('fields', v_row.fields || '{"last_contact": "2026-10-02"}'::jsonb), v_row.content_hash);
    assert (pg_temp.pg('tallowmere.example')).fields->>'last_contact' = '2026-11-05', 'a curator save never moves it back';
    -- A stored date more than a day ahead (a typo) is never kept, by the curator or a restore.
    update workspace.pages set fields = fields || '{"last_contact": "2099-01-01"}'::jsonb where id = v_row.id;
    v_row := pg_temp.pg('tallowmere.example');
    perform workspace.curator_page_save(v_seed,
        pg_temp.as_page(v_row) || jsonb_build_object('fields', v_row.fields || '{"last_contact": "2026-11-06"}'::jsonb), v_row.content_hash);
    assert (pg_temp.pg('tallowmere.example')).fields->>'last_contact' = '2026-11-06', 'a future typo does not stick';
    update workspace.pages set fields = fields || '{"last_contact": "2099-01-01"}'::jsonb where id = v_row.id;
    v_row := pg_temp.pg('tallowmere.example');
    v_hid := (select h.id from workspace.page_history h where h.page_id = v_row.id
              and h.snapshot->'fields'->>'last_contact' = '2026-11-06' limit 1);
    perform workspace.app_page_restore('ann@quillhaven.example', v_hid, v_row.content_hash);
    assert (pg_temp.pg('tallowmere.example')).fields->>'last_contact' = '2026-11-06', 'a restore does not keep a future typo';
    perform workspace.curator_page_save(v_seed, pg_temp.as_page(pg_temp.pg('tallowmere.example'))
        || jsonb_build_object('fields', (pg_temp.pg('tallowmere.example')).fields || '{"last_contact": "2026-11-20"}'::jsonb),
        (pg_temp.pg('tallowmere.example')).content_hash);

    -- 5. A save that changes only last_contact (forward) is a real change.
    v_row := pg_temp.pg('tallowmere.example');
    assert (select changed from workspace.app_page_save('ann@quillhaven.example',
        pg_temp.as_page(v_row) || jsonb_build_object('fields', v_row.fields || '{"last_contact": "2026-11-26"}'::jsonb),
        v_row.content_hash)), 'a last_contact-only edit forward is saved';
    assert (pg_temp.pg('tallowmere.example')).fields->>'last_contact' = '2026-11-26', 'and kept';
end $$;

-- Grants: kb_engine only.
do $$
begin
    assert has_function_privilege('kb_engine', 'workspace.curator_contact_touch(uuid, text[])', 'execute'), 'kb_engine may call it';
    assert not has_function_privilege('anon', 'workspace.curator_contact_touch(uuid, text[])', 'execute'), 'anon may not';
    assert not has_function_privilege('authenticated', 'workspace.curator_contact_touch(uuid, text[])', 'execute'), 'authenticated may not';
    assert not has_function_privilege('kb_engine', 'workspace._page_content_hash(workspace.pages)', 'execute'), 'helper has no grant';
    assert not has_function_privilege('kb_engine', 'workspace._page_hash(jsonb)', 'execute'), 'helper has no grant';
end $$;

rollback;

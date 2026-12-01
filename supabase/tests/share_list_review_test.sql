-- share_list_review_test.sql -- 0093 review findings, one block each:
--   1 a person's save without sources never drops them (no share widening)
--   2 hand pages share only hand_topics, which no curator act writes
--   3 another owner's items never count toward a page's share list
--   4 a reader sees only the topics shared with them, and no sources
--   5 Share via tag refuses when what it shares changed since the preview
--   6 the Share via tag audit survives a hard delete of the item
--   7 an owner's edit never turns filed topics into hand topics (save,
--     web edit, restore, merge, import); a topic they ADD is theirs
--   8 deleting a topic drops it from hand topics (a reused slug shares nothing)
--   9 "Remove source": owner-only, audited, and confirmed when it widens
--  10 backup round trip: export, delete, import as kbe does; shared stays
--     shared, filed-only stays unshared
-- Run by apply_local.sh as a superuser. One transaction, rolled back.
-- Fiction only: .example domains, invented names.

begin;

insert into workspace.domains (domain, label, sensitive) values
    ('sr-team', 'Team', true),
    ('sr-secret', 'Secret', true)
on conflict (domain) do nothing;
insert into workspace.topic_catalogue (slug, name, description, created_by) values
    ('sr-team', 'Team', 'Shared with the team.', 'owner'),
    ('sr-secret', 'Secret', 'Owner only.', 'owner')
on conflict (slug) do nothing;
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('sr-pat',  'Pat Example', 'administrator', 'pat@sr.example',  true, 'sub-sr-pat',  'tok-sr-pat'),
    ('sr-bob',  'Bob Sample',  'administrator', 'bob@sr.example',  true, 'sub-sr-bob',  'tok-sr-bob'),
    ('sr-rita', 'Rita Fenn',   'reader',        'rita@sr.example', true, 'sub-sr-rita', 'tok-sr-rita');
insert into workspace.domains (domain, label, sensitive) values ('sr-tmp', 'Temp', true) on conflict (domain) do nothing;
insert into workspace.topic_catalogue (slug, name, description, created_by) values ('sr-tmp', 'Temp', 'Short lived.', 'owner')
on conflict (slug) do nothing;
insert into workspace.access_grants (principal_id, domain)
select p.id, g.d from workspace.principals p
join (values ('sr-pat', 'sr-tmp'), ('sr-pat', 'sr-team'), ('sr-pat', 'sr-secret'), ('sr-bob', 'sr-team'), ('sr-rita', 'sr-team')) g(h, d) on g.h = p.handle;
delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"pat@sr.example"}}}');

create or replace function pg_temp.who(h text) returns uuid language sql as $$
    select id from workspace.principals where handle = h; $$;
create or replace function pg_temp.item(p_id text, p_rule text[] default '{}', p_owner text default 'sr-pat') returns uuid language plpgsql as $$
declare v uuid;
begin
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash,
                                        auto_topics, auto_personal, auto_filed_at)
    values (pg_temp.who(p_owner), 'gmail', p_id, 1, p_id, 'x', p_rule, 'h-' || p_id,
            case when cardinality(p_rule) = 0 then array['sr-team'] else '{}' end,
            case when cardinality(p_rule) = 0 then 'none' end, case when cardinality(p_rule) = 0 then now() end)
    returning id into v;
    return v;
end $$;
create or replace function pg_temp.id(p_key text, p_owner text default 'sr-pat') returns uuid language sql as $$
    select id from workspace.pages where key = p_key and owner_principal_id = pg_temp.who(p_owner) and deleted_at is null; $$;
create or replace function pg_temp.rita_reads(p_key text) returns boolean language sql as $$
    select exists (select 1 from workspace.entity_find('sub-sr-rita', p_key)); $$;
-- A page of p_owner's written directly, as a pre-0093 or imported row would be.
create or replace function pg_temp.raw_page(p_key text, p_topics text[], p_items uuid[], p_owner text default 'sr-pat') returns uuid language sql as $$
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    values (pg_temp.who(p_owner), 'organisations', p_key, p_key, p_topics, '# ' || p_key, 'h-' || p_key,
            coalesce((select jsonb_agg(jsonb_build_object('item', i::text)) from unnest(p_items) i), '[]'::jsonb))
    returning id; $$;
-- The owner's Share via tag with the list the preview showed.
create or replace function pg_temp.share(p_email text, p_page uuid, p_topic text) returns jsonb language sql as $$
    select workspace.app_page_share_via_tag(p_email, p_page, p_topic,
        array(select (x->>'id')::uuid from jsonb_array_elements(workspace.app_page_share_preview(p_email, p_page, p_topic)->'pages') x)); $$;

-- ── 1: a person's save without sources keeps them ─────────────────────────
do $$
declare
    v_it uuid := pg_temp.item('sr-auto');
    v_id uuid;
begin
    v_id := pg_temp.raw_page('auto.example', array['sr-team'], array[v_it]);
    assert not pg_temp.rita_reads('auto.example'), 'untagged: not shared';
    -- The owner's MCP save names no sources.
    perform workspace.page_save('sub-sr-pat', jsonb_build_object('drawer', 'organisations', 'key', 'auto.example',
        'title', 'Auto', 'topics', '["sr-team"]'::jsonb, 'body', '# Auto edited'),
        (select content_hash from workspace.pages where id = v_id));
    assert (select sources @> jsonb_build_array(jsonb_build_object('item', v_it::text)) from workspace.pages where id = v_id),
        'page_save without sources keeps them';
    assert not pg_temp.rita_reads('auto.example'), 'page_save without sources: still not shared';
    -- And the app's save.
    perform workspace.app_page_save('pat@sr.example', jsonb_build_object('drawer', 'organisations', 'key', 'auto.example',
        'title', 'Auto', 'topics', '["sr-team"]'::jsonb, 'body', '# Auto edited twice'),
        (select content_hash from workspace.pages where id = v_id));
    assert (select jsonb_array_length(sources) = 1 and share_topics = array[]::text[] from workspace.pages where id = v_id),
        'app_page_save without sources: sources kept, nothing shared';
    assert not pg_temp.rita_reads('auto.example'), 'app_page_save without sources: still not shared';
    -- Even an explicit empty list drops nothing.
    perform workspace.page_save('sub-sr-pat', jsonb_build_object('drawer', 'organisations', 'key', 'auto.example',
        'title', 'Auto', 'topics', '["sr-team"]'::jsonb, 'body', '# Auto', 'sources', '[]'::jsonb),
        (select content_hash from workspace.pages where id = v_id));
    assert not pg_temp.rita_reads('auto.example'), 'an explicit [] never empties the sources';
end $$;

-- ── 2: hand pages: only the owner's own topic acts share them ─────────────
do $$
declare
    v_id  uuid;
    v_ids uuid[];
    v_r   jsonb;
    v_slug text;
begin
    -- The reviewer's repro: a hand note with no topic, then the filer files it.
    perform workspace.page_save('sub-sr-pat', jsonb_build_object('drawer', 'organisations', 'key', 'note.example',
        'title', 'Hand note', 'topics', '[]'::jsonb, 'body', '# Hand note'), null);
    v_id := pg_temp.id('note.example');
    update workspace.pages set topics_retry_at = now() where id = v_id;
    assert workspace.curator_page_file(v_id, array['sr-team'], 'none'), 'the filer files it under Team';
    assert (select topics = array['sr-team'] and hand_topics = array[]::text[] from workspace.pages where id = v_id),
        'filed: topics yes, hand topics no';
    assert not pg_temp.rita_reads('note.example'), 'auto-filing never shares a hand page';
    -- The owner's own act shares it: moving it into Team by hand.
    perform workspace.app_topic_page_move('pat@sr.example', v_id, 'sr-team', null);
    perform workspace.app_topic_page_move('pat@sr.example', v_id, null, 'sr-team');
    assert pg_temp.rita_reads('note.example'), 'the owner''s move shares it';
    -- A hand page the owner saves with topics is shared by them.
    perform workspace.page_save('sub-sr-pat', jsonb_build_object('drawer', 'organisations', 'key', 'hand.example',
        'title', 'Hand', 'topics', '["sr-team"]'::jsonb, 'body', '# Hand'), null);
    assert pg_temp.rita_reads('hand.example'), 'owner-set topics share a hand page';
    -- hand_topics cannot be written by anything else.
    update workspace.pages set hand_topics = array['sr-team'] where id = pg_temp.id('hand.example') or id = v_id;
    update workspace.pages set hand_topics = array['sr-secret', 'sr-team'] where id = pg_temp.id('hand.example');
    assert (select hand_topics = array['sr-team'] from workspace.pages where id = pg_temp.id('hand.example')), 'a direct write is undone';

    -- curator_topic_create files hand pages under a new topic; a later grant opens nothing.
    update workspace.curator_settings set topic_min_pages = 2 where id;
    for i in 1..2 loop
        perform workspace.page_save('sub-sr-pat', jsonb_build_object('drawer', 'organisations', 'key', format('kiln-%s.example', i),
            'title', format('Kiln %s', i), 'topics', '[]'::jsonb, 'body', '# Kiln'), null);
    end loop;
    v_ids := array[pg_temp.id('kiln-1.example'), pg_temp.id('kiln-2.example')];
    v_r := workspace.curator_topic_create('Kiln Work', 'Firing and glazes.', v_ids);
    v_slug := v_r->>'slug';
    assert v_slug is not null and (select bool_and(v_slug = any (topics)) from workspace.pages where id = any (v_ids)),
        format('filed under the new topic: %s', v_r);
    insert into workspace.access_grants (principal_id, domain) values (pg_temp.who('sr-rita'), v_slug);
    assert not pg_temp.rita_reads('kiln-1.example') and not pg_temp.rita_reads('kiln-2.example'),
        'a grant on a curator-made topic opens no hand page it filed';
end $$;

-- ── 3: another owner's items never count ──────────────────────────────────
do $$
declare
    v_tagged uuid := pg_temp.item('sr-pat-tagged', array['sr-team']);
    v_plain  uuid := pg_temp.item('sr-pat-plain');
    v_r      jsonb;
begin
    -- Bob's page names Pat's tagged item.
    perform pg_temp.raw_page('bob.example', array['sr-team'], array[v_tagged], 'sr-bob');
    assert (select share_topics = array[]::text[] from workspace.pages where id = pg_temp.id('bob.example', 'sr-bob')),
        'someone else''s item counts as missing';
    assert not pg_temp.rita_reads('bob.example'), 'Rita cannot read Bob''s page through Pat''s tag';
    -- Pat shares her page via tag; Bob's page from the same item is untouched.
    perform pg_temp.raw_page('pat.example', array['sr-team'], array[v_plain]);
    perform pg_temp.raw_page('bob2.example', array['sr-team'], array[v_plain], 'sr-bob');
    v_r := workspace.app_page_share_preview('pat@sr.example', pg_temp.id('pat.example'), 'sr-team');
    assert v_r->'pages' = '[]'::jsonb, format('the preview never lists Bob''s page: %s', v_r);
    perform pg_temp.share('pat@sr.example', pg_temp.id('pat.example'), 'sr-team');
    assert pg_temp.rita_reads('pat.example'), 'Pat''s page is shared';
    assert not pg_temp.rita_reads('bob2.example'), 'Bob''s page is not';
end $$;

-- ── 4: a reader sees only shared or granted topics, and no sources ────────
do $$
declare
    v_it uuid := pg_temp.item('sr-both', array['sr-team']);
    v_r  record;
begin
    perform pg_temp.raw_page('secret.example', array['sr-team', 'sr-secret'], array[v_it]);
    select * into v_r from workspace.entity_find('sub-sr-rita', 'secret.example');
    assert v_r.topics = array['sr-team'], format('Rita sees only Team, not the secret topic: %s', v_r.topics);
    assert v_r.sources = '[]'::jsonb, format('and no source item ids: %s', v_r.sources);
    select * into v_r from workspace.entity_find('sub-sr-pat', 'secret.example');
    assert v_r.topics @> array['sr-secret', 'sr-team'] and jsonb_array_length(v_r.sources) = 1, 'the owner sees all';
end $$;

-- ── 5: Share via tag refuses a changed list ───────────────────────────────
do $$
declare
    v_it uuid := pg_temp.item('sr-gap');
    v_r  jsonb;
begin
    perform pg_temp.raw_page('gap.example', array['sr-team'], array[v_it]);
    -- The owner saw "no other page", then another page from the same item appeared.
    v_r := workspace.app_page_share_preview('pat@sr.example', pg_temp.id('gap.example'), 'sr-team');
    assert v_r->'pages' = '[]'::jsonb, 'nothing else at first';
    perform pg_temp.raw_page('gap-2.example', array['sr-team'], array[v_it]);
    v_r := workspace.app_page_share_via_tag('pat@sr.example', pg_temp.id('gap.example'), 'sr-team', array[]::uuid[]);
    assert (v_r->>'changed')::boolean and v_r->'pages'->0->>'id' = pg_temp.id('gap-2.example')::text,
        format('refused with the new list: %s', v_r);
    assert (select topics = array[]::text[] from workspace.source_items where id = v_it), 'nothing tagged';
    assert not pg_temp.rita_reads('gap.example') and not pg_temp.rita_reads('gap-2.example'), 'nothing shared';
    v_r := pg_temp.share('pat@sr.example', pg_temp.id('gap.example'), 'sr-team');
    assert not coalesce((v_r->>'changed')::boolean, false) and pg_temp.rita_reads('gap-2.example'), 'with the right list it shares';
end $$;

-- ── 6: the audit survives a hard delete of the item ───────────────────────
do $$
declare
    v_it uuid := pg_temp.item('sr-audit');
    v_id uuid;
begin
    v_id := pg_temp.raw_page('audit.example', array['sr-team'], array[v_it]);
    perform pg_temp.share('pat@sr.example', v_id, 'sr-team');
    delete from workspace.source_items where id = v_it;
    assert exists (select 1 from workspace.source_item_tag_audit a
                   where a.item_id is null and a.page_id = v_id and a.item_source = 'gmail' and a.item_source_id = 'sr-audit'
                     and a.topic = 'sr-team' and a.actor = pg_temp.who('sr-pat')),
        'the audit row stays, naming the item by source and id';
    assert not pg_temp.rita_reads('audit.example'), 'the item is gone: no longer shared';
end $$;

-- A hand note the filer filed under p_topic (no owner act on its topics).
create or replace function pg_temp.filed_note(p_key text, p_topic text) returns uuid language plpgsql as $$
declare v uuid;
begin
    perform workspace.page_save('sub-sr-pat', jsonb_build_object('drawer', 'organisations', 'key', p_key,
        'title', p_key, 'topics', '[]'::jsonb, 'body', '# ' || p_key), null);
    v := pg_temp.id(p_key);
    perform workspace.curator_page_file(v, array[p_topic], 'none');
    assert (select topics = array[p_topic] and hand_topics = array[]::text[] from workspace.pages where id = v), 'filed, not hand-set';
    return v;
end $$;
create or replace function pg_temp.body_edit(p_id uuid, p_body text) returns jsonb language sql as $$
    select jsonb_build_object('drawer', p.drawer, 'key', p.key, 'title', p.title, 'topics', to_jsonb(p.topics), 'body', p_body)
    from workspace.pages p where p.id = p_id; $$;

-- ── 7: an owner's edit never makes filed topics hand-set ──────────────────
do $$
declare
    v_id   uuid;
    v_keep uuid;
    v_drop uuid;
    v_hist uuid;
    v_r    jsonb;
begin
    -- MCP save with the current topics, then the web edit.
    v_id := pg_temp.filed_note('edit.example', 'sr-team');
    perform workspace.page_save('sub-sr-pat', pg_temp.body_edit(v_id, '# edit, by hand'),
        (select content_hash from workspace.pages where id = v_id));
    assert not pg_temp.rita_reads('edit.example'), 'page_save with the current topics shares nothing';
    perform workspace.app_page_save('pat@sr.example', pg_temp.body_edit(v_id, '# edit, on the web'),
        (select content_hash from workspace.pages where id = v_id));
    assert not pg_temp.rita_reads('edit.example'), 'the web edit shares nothing';
    -- Restore a version with a topic the page no longer has.
    v_hist := (select h.id from workspace.page_history h where h.page_id = v_id and h.snapshot->'topics' = '["sr-team"]'::jsonb
               order by h.saved_at desc limit 1);
    perform workspace._topic_page_set(v_id, array[]::text[], pg_temp.who('sr-pat'), true);
    perform workspace.app_page_restore('pat@sr.example', v_hist, (select content_hash from workspace.pages where id = v_id));
    assert (select topics = array['sr-team'] from workspace.pages where id = v_id), 'restored with its old topic';
    assert not pg_temp.rita_reads('edit.example'), 'a restore never makes an old version''s topics hand-set';
    -- Merge two filed notes.
    v_keep := pg_temp.filed_note('keep.example', 'sr-team');
    v_drop := pg_temp.filed_note('drop.example', 'sr-team');
    insert into workspace.page_duplicates (owner_principal_id, page_a, page_b, drawer, reason, score)
    values (pg_temp.who('sr-pat'), least(v_keep, v_drop), greatest(v_keep, v_drop), 'organisations', 'same name', 1)
    returning id into v_hist;
    perform workspace.app_page_merge('pat@sr.example', v_hist, v_keep, '# merged',
        (select content_hash from workspace.pages where id = v_keep), (select content_hash from workspace.pages where id = v_drop));
    assert not pg_temp.rita_reads('keep.example'), 'a merge shares nothing';
    -- Import: a backup row without hand_topics shares nothing; with them, they count.
    v_r := workspace.page_import('pat@sr.example', jsonb_build_object('drawer', 'organisations', 'key', 'imp.example',
        'title', 'Imp', 'topics', '["sr-team"]'::jsonb, 'body', '# imp'));
    assert v_r->>'status' = 'created' and not pg_temp.rita_reads('imp.example'), format('import without hand topics: %s', v_r);
    perform workspace.page_import('pat@sr.example', jsonb_build_object('drawer', 'organisations', 'key', 'imp2.example',
        'title', 'Imp2', 'topics', '["sr-team"]'::jsonb, 'hand_topics', '["sr-team"]'::jsonb, 'body', '# imp2'));
    assert pg_temp.rita_reads('imp2.example'), 'import with hand topics shares them';
    assert exists (select 1 from jsonb_array_elements(workspace.backup_pages(null, 500)) b
                   where b->>'key' = 'imp2.example' and b->'hand_topics' = '["sr-team"]'::jsonb), 'the backup exports hand topics';
    -- A person who ADDS a topic shares it.
    v_id := pg_temp.filed_note('add.example', 'sr-secret');
    perform workspace.page_save('sub-sr-pat', pg_temp.body_edit(v_id, '# add') || '{"topics": ["sr-secret", "sr-team"]}'::jsonb,
        (select content_hash from workspace.pages where id = v_id));
    assert (select hand_topics = array['sr-team'] from workspace.pages where id = v_id), 'only the added topic is hand-set';
    assert pg_temp.rita_reads('add.example'), 'the added topic shares it';
end $$;

-- ── 8: a deleted topic leaves hand topics ─────────────────────────────────
do $$
begin
    perform workspace.page_save('sub-sr-pat', jsonb_build_object('drawer', 'organisations', 'key', 'tmp.example',
        'title', 'Tmp', 'topics', '["sr-tmp"]'::jsonb, 'body', '# tmp'), null);
    assert (select hand_topics = array['sr-tmp'] from workspace.pages where id = pg_temp.id('tmp.example')), 'hand-set';
    perform workspace.app_topic_delete('pat@sr.example', 'sr-tmp');
    assert (select hand_topics = array[]::text[] from workspace.pages where id = pg_temp.id('tmp.example')), 'gone from hand topics';
    -- The slug comes back and is granted: the old page is not shared again.
    insert into workspace.domains (domain, label, sensitive) values ('sr-tmp', 'Temp again', true) on conflict (domain) do nothing;
    insert into workspace.access_grants (principal_id, domain) values (pg_temp.who('sr-rita'), 'sr-tmp') on conflict do nothing;
    assert not pg_temp.rita_reads('tmp.example'), 'a reused slug shares no old page';
end $$;

-- ── 9: Remove source ──────────────────────────────────────────────────────
do $$
declare
    v_tag   uuid := pg_temp.item('sr-src-tagged', array['sr-team']);
    v_plain uuid := pg_temp.item('sr-src-plain');
    v_id    uuid;
    v_r     jsonb;
    v_ok    boolean := false;
begin
    v_id := pg_temp.raw_page('src.example', array['sr-team'], array[v_tag, v_plain]);
    assert not pg_temp.rita_reads('src.example'), 'one untagged source: not shared';
    -- Removing the untagged source would widen: the preview names topics and readers.
    v_r := workspace.app_page_source_unlink_preview('pat@sr.example', v_id, v_plain);
    assert v_r->'gains' = '["sr-team"]'::jsonb and exists (select 1 from jsonb_array_elements(v_r->'readers') x
                                                            where x->>'email' = 'rita@sr.example'),
        format('who would gain: %s', v_r);
    assert workspace.app_page_source_unlink_preview('rita@sr.example', v_id, v_plain) is null, 'owner only';
    begin
        perform workspace.app_page_source_unlink('rita@sr.example', v_id, v_plain, array['sr-team']);
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'only the owner removes a source';
    -- A stale confirm (the owner saw no gain) is refused with the real list.
    v_r := workspace.app_page_source_unlink('pat@sr.example', v_id, v_plain, array[]::text[]);
    assert (v_r->>'changed')::boolean and v_r->'gains' = '["sr-team"]'::jsonb, format('refused: %s', v_r);
    assert (select jsonb_array_length(sources) = 2 from workspace.pages where id = v_id), 'nothing removed';
    -- Confirmed.
    v_r := workspace.app_page_source_unlink('pat@sr.example', v_id, v_plain, array['sr-team']);
    assert (v_r->>'unlinked')::int = 1, format('removed: %s', v_r);
    assert (select not (sources @> jsonb_build_array(jsonb_build_object('item', v_plain::text))) from workspace.pages where id = v_id),
        'the source is gone from the page';
    assert pg_temp.rita_reads('src.example'), 'the share list recomputed';
    assert exists (select 1 from workspace.source_item_tag_audit a
                   where a.action = 'unlink' and a.item_id = v_plain and a.page_id = v_id and a.actor = pg_temp.who('sr-pat')
                     and a.item_source = 'gmail' and a.item_source_id = 'sr-src-plain'), 'audited';
    -- A source that narrows (or changes nothing) needs no list.
    v_r := workspace.app_page_source_unlink_preview('pat@sr.example', v_id, v_tag);
    assert v_r->'gains' = '[]'::jsonb, format('removing the last tagged source widens nothing: %s', v_r);
end $$;

-- ── 10: backup round trip ─────────────────────────────────────────────────
do $$
declare
    v_row jsonb;
begin
    -- A hand page shared through a topic its owner set, and one only the filer filed.
    perform workspace.page_save('sub-sr-pat', jsonb_build_object('drawer', 'organisations', 'key', 'rt-hand.example',
        'title', 'RT hand', 'topics', '["sr-team"]'::jsonb, 'body', '# RT hand'), null);
    perform pg_temp.filed_note('rt-filed.example', 'sr-team');
    assert pg_temp.rita_reads('rt-hand.example') and not pg_temp.rita_reads('rt-filed.example'), 'before';
    -- Export, lose the pages, import each row the way kbe pages import --from-backup sends it.
    for v_row in select b from jsonb_array_elements(workspace.backup_pages(null, 500)) b
                 where b->>'key' in ('rt-hand.example', 'rt-filed.example') loop
        update workspace.pages set deleted_at = now() where id = (v_row->>'id')::uuid;
        perform workspace.page_import('pat@sr.example', jsonb_build_object(
            'drawer', v_row->'drawer', 'key', v_row->'key', 'title', v_row->'title', 'topics', v_row->'topics',
            'body', v_row->'body', 'sources', v_row->'sources', 'restore', true)
            || case when jsonb_array_length(coalesce(v_row->'hand_topics', '[]'::jsonb)) > 0
                    then jsonb_build_object('hand_topics', v_row->'hand_topics') else '{}'::jsonb end);
    end loop;
    assert pg_temp.rita_reads('rt-hand.example'), 'the hand page is shared again after the round trip';
    assert not pg_temp.rita_reads('rt-filed.example'), 'the filed-only page stays unshared';
end $$;

rollback;

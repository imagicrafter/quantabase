-- share_list_test.sql -- checks for migration 0093: topics say what a page
-- is about; the share list (pages.share_topics, from the page's sources'
-- rule topics) says who else may read it. Every page read path is checked
-- for a grantee (pg_temp.reach). Run by apply_local.sh as a superuser. One
-- transaction, rolled back. Fiction only: .example domains, invented names.

begin;

insert into workspace.domains (domain, label, sensitive) values
    ('sl-team', 'Team', true),
    ('sl-ops', 'Ops', true)
on conflict (domain) do nothing;
insert into workspace.topic_catalogue (slug, name, description, created_by) values
    ('sl-team', 'Team', 'Shared with the team.', 'owner'),
    ('sl-ops', 'Ops', 'Operations.', 'owner')
on conflict (slug) do nothing;
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('sl-ann',  'Ann Quill',  'administrator', 'ann@sl.example',  true, 'sub-sl-ann',  'tok-sl-ann'),
    ('sl-bob',  'Bob Marrow', 'administrator', 'bob@sl.example',  true, 'sub-sl-bob',  'tok-sl-bob'),
    ('sl-rita', 'Rita Fenn',  'reader',        'rita@sl.example', true, 'sub-sl-rita', 'tok-sl-rita');
insert into workspace.access_grants (principal_id, domain)
select p.id, g.d from workspace.principals p
join (values ('sl-ann', 'sl-team'), ('sl-ann', 'sl-ops'), ('sl-rita', 'sl-team')) g(h, d) on g.h = p.handle;
delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"ann@sl.example"}}}');

create or replace function pg_temp.who(h text) returns workspace.principals language sql as $$
    select * from workspace.principals where handle = h; $$;
-- An item of Ann's: p_rule are its rule topics (a source rule set them);
-- p_auto/p_mode make it filed automatically instead.
create or replace function pg_temp.item(p_id text, p_rule text[] default '{}', p_auto text[] default '{}',
                                        p_mode text default null, p_meta jsonb default '{}') returns uuid language plpgsql as $$
declare v uuid;
begin
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash,
                                        metadata, auto_topics, auto_personal, auto_filed_at)
    values ((pg_temp.who('sl-ann')).id, 'gmail', p_id, 1, p_id, 'x', p_rule, 'h-' || p_id, p_meta, p_auto, p_mode,
            case when p_mode is null then null else now() end)
    returning id into v;
    return v;
end $$;
create or replace function pg_temp.page(p_key text, p_topics text[], p_items uuid[], p_pending boolean default false) returns jsonb language sql as $$
    select jsonb_build_object('drawer', 'organisations', 'key', p_key, 'title', initcap(split_part(p_key, '.', 1)),
        'topics', to_jsonb(p_topics), 'body', '# ' || p_key || E'\n\nQuillbrook detail. [[sl-back.example]]',
        'related', '["sl-back.example"]'::jsonb,
        'sources', (select jsonb_agg(jsonb_build_object('item', i::text, 'source', 'gmail', 'source_id', 'x', 'version', 1))
                    from unnest(p_items) i))
        || case when p_pending then '{"topics_pending": true}'::jsonb else '{}'::jsonb end;
$$;
-- Every page read path, for one principal: which of them reach this key?
create or replace function pg_temp.reach(p_sub text, p_key text) returns text[] language plpgsql as $$
declare v text[] := array[]::text[];
begin
    if exists (select 1 from workspace.entity_find(p_sub, p_key)) then v := v || 'entity_find'::text; end if;
    if exists (select 1 from workspace.entity_rows(p_sub, 'organisations') r where r.key = p_key) then v := v || 'entity_rows'::text; end if;
    if exists (select 1 from jsonb_array_elements(workspace.entity_list_rows(p_sub, 'organisations')->'rows') r where r->>'key' = p_key) then
        v := v || 'entity_list_rows'::text; end if;
    if exists (select 1 from workspace.page_related(p_sub, array['sl-hub.example'], 50) r where r.key = p_key and r.direction = 'out') then
        v := v || 'related'::text; end if;
    if exists (select 1 from workspace.page_related(p_sub, array['sl-back.example'], 50) r where r.key = p_key and r.direction = 'in') then
        v := v || 'backlinks'::text; end if;
    if exists (select 1 from workspace.pages_search_by_oauth_subject(p_sub, 'Quillbrook', null, 50) r where r.key = p_key) then
        v := v || 'search'::text; end if;
    return v;
end $$;
create or replace function pg_temp.id(p_key text) returns uuid language sql as $$
    select id from workspace.pages where key = p_key and deleted_at is null; $$;

-- 0093: the owner's Share via tag with the list the preview showed.
create or replace function pg_temp.share(p_email text, p_page uuid, p_topic text) returns jsonb language sql as $$
    select workspace.app_page_share_via_tag(p_email, p_page, p_topic,
        array(select (x->>'id')::uuid from jsonb_array_elements(coalesce(workspace.app_page_share_preview(p_email, p_page, p_topic)->'pages', '[]'::jsonb)) x)); $$;

do $$
declare
    v_ann   workspace.principals := pg_temp.who('sl-ann');
    v_all   text[] := array['entity_find', 'entity_rows', 'entity_list_rows', 'related', 'backlinks', 'search'];
    v_none  text[] := array[]::text[];
    v_it    uuid;
    v_it2   uuid;
    v_id    uuid;
    v_r     jsonb;
    v_ok    boolean;
    v_pers  text := workspace._topic_personal_default();
begin
    -- A hub that links to every test page (page_related, out); every test page links to sl-back.example (in).
    v_it := pg_temp.item('sl-hub', array['sl-team']);
    perform workspace.curator_page_save(v_it, jsonb_build_object('drawer', 'organisations', 'key', 'sl-hub.example',
        'title', 'Hub', 'topics', '["sl-team"]'::jsonb, 'body', '# Hub',
        'related', '["sl-auto.example", "sl-tagged.example", "sl-mixed.example", "sl-priv.example", "sl-pers.example", "sl-hand.example", "sl-hand0.example"]'::jsonb,
        'sources', jsonb_build_array(jsonb_build_object('item', v_it::text))), null);

    -- ── an auto-filed untagged page in a topic the grantee holds: not shared ──
    v_it := pg_temp.item('sl-auto', '{}', array['sl-team'], 'none');
    perform workspace.curator_page_save(v_it, pg_temp.page('sl-auto.example', array[]::text[], array[v_it], true), null);
    assert workspace.curator_page_file(pg_temp.id('sl-auto.example'), array['sl-team'], 'none'), 'auto-filed under Team';
    assert pg_temp.reach('sub-sl-rita', 'sl-auto.example') = v_none,
        format('a grantee of Team reads an untagged page nowhere: %s', pg_temp.reach('sub-sl-rita', 'sl-auto.example'));
    assert (select topics = array['sl-team'] and share_topics = array[]::text[] from workspace.pages where id = pg_temp.id('sl-auto.example')),
        'filed under Team, shared with nobody';
    assert pg_temp.reach('sub-sl-ann', 'sl-auto.example') = v_all, 'the owner reads it everywhere';
    assert workspace.app_page_view('rita@sl.example', pg_temp.id('sl-auto.example')) is null, 'the app shows a page only to its owner';
    assert workspace.app_page_share_state('rita@sl.example', pg_temp.id('sl-auto.example')) is null, 'nor its share state';
    v_r := workspace.app_page_share_state('ann@sl.example', pg_temp.id('sl-auto.example'));
    assert v_r->'only_you' = '["sl-team"]'::jsonb and v_r->'can_share' = '["sl-team"]'::jsonb, format('only you, can share: %s', v_r);

    -- ── every source tagged Team: shared with Team ───────────────────────────
    v_it := pg_temp.item('sl-tag-1', array['sl-team']);
    v_it2 := pg_temp.item('sl-tag-2', array['sl-team', 'sl-ops']);
    perform workspace.curator_page_save(v_it, pg_temp.page('sl-tagged.example', array['sl-team'], array[v_it, v_it2]), null);
    assert (select share_topics = array['sl-team'] from workspace.pages where id = pg_temp.id('sl-tagged.example')),
        'the topics every source has by rule';
    assert pg_temp.reach('sub-sl-rita', 'sl-tagged.example') = v_all,
        format('a grantee reads a page whose sources are all tagged Team: %s', pg_temp.reach('sub-sl-rita', 'sl-tagged.example'));
    assert pg_temp.reach('sub-sl-bob', 'sl-tagged.example') = v_none, 'someone without the grant does not';
    assert (workspace.app_page_share_state('ann@sl.example', pg_temp.id('sl-tagged.example'))->'only_you') = '[]'::jsonb, 'no badge';
    -- Removing the rule topic from one item takes the access away.
    update workspace.source_items set topics = array['sl-ops'] where id = v_it2;
    assert pg_temp.reach('sub-sl-rita', 'sl-tagged.example') = v_none, 'a rule topic removed: no access';
    update workspace.source_items set topics = array['sl-team', 'sl-ops'] where id = v_it2;
    assert pg_temp.reach('sub-sl-rita', 'sl-tagged.example') = v_all, 'and back';
    -- A deleted source counts as untagged: the page is its owner's alone.
    update workspace.source_items set deleted_at = now() where id = v_it2;
    assert (select share_topics = array[]::text[] from workspace.pages where id = pg_temp.id('sl-tagged.example')), 'a deleted source: empty';
    assert pg_temp.reach('sub-sl-rita', 'sl-tagged.example') = v_none, 'and unreadable';
    update workspace.source_items set deleted_at = null where id = v_it2;
    assert pg_temp.reach('sub-sl-rita', 'sl-tagged.example') = v_all, 'restored: readable again';

    -- ── a mixed page (tagged and untagged sources): not readable ─────────────
    v_it := pg_temp.item('sl-mix-1', array['sl-team']);
    v_it2 := pg_temp.item('sl-mix-2');
    perform workspace.curator_page_save(v_it, pg_temp.page('sl-mixed.example', array['sl-team'], array[v_it, v_it2]), null);
    assert pg_temp.reach('sub-sl-rita', 'sl-mixed.example') = v_none, 'one untagged source: shared with nobody';

    -- ── Share via tag: first every other page it shares, then the tags ───────
    v_id := pg_temp.id('sl-mixed.example');
    -- sl-side is built only from the untagged item: tagging it shares sl-side too.
    perform workspace.curator_page_save(v_it, pg_temp.page('sl-side.example', array['sl-team'], array[v_it2]), null);
    -- sl-also has another untagged item: it stays unshared, so it is not listed.
    perform workspace.curator_page_save(v_it, pg_temp.page('sl-also.example', array['sl-team'], array[v_it2, pg_temp.item('sl-also-2')]), null);
    v_r := workspace.app_page_share_preview('ann@sl.example', v_id, 'sl-team');
    assert (v_r->>'items')::int = 1, format('one item to tag: %s', v_r);
    assert v_r->'pages' = jsonb_build_array(jsonb_build_object('id', pg_temp.id('sl-side.example'), 'title', 'Sl-Side', 'drawer', 'organisations')),
        format('lists every other page it shares, with title and drawer: %s', v_r->'pages');
    assert workspace.app_page_share_preview('rita@sl.example', v_id, 'sl-team') is null, 'the preview is the owner''s only';
    v_it := (select id from workspace.source_items where source_id = 'sl-mix-1');
    v_ok := false;
    begin
        perform pg_temp.share('rita@sl.example', v_id, 'sl-team');
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'only the owner shares her page';
    v_ok := false;
    begin
        perform pg_temp.share('ann@sl.example', v_id, 'sl-ops');
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'only a topic the page is filed under';
    v_r := pg_temp.share('ann@sl.example', v_id, 'sl-team');
    assert (v_r->>'tagged')::int = 1 and v_r->'share_topics' = '["sl-team"]'::jsonb, format('one item tagged: %s', v_r);
    assert (select topics = array['sl-team'] from workspace.source_items where id = v_it2), 'the item has the rule topic now';
    assert exists (select 1 from workspace.source_item_tag_audit a
                   where a.item_id = v_it2 and a.page_id = v_id and a.topic = 'sl-team' and a.actor = v_ann.id
                     and a.action = 'share_via_tag' and a.topics_before = array[]::text[] and a.topics_after = array['sl-team']),
        'audited: who, which page, before and after';
    assert not exists (select 1 from workspace.source_item_tag_audit a where a.item_id = v_it), 'an item already tagged is left alone';
    assert pg_temp.reach('sub-sl-rita', 'sl-mixed.example') = v_all, 'shared via tag: readable';
    assert 'entity_find' = any (pg_temp.reach('sub-sl-rita', 'sl-side.example'))
           and (select share_topics = array['sl-team'] from workspace.pages where id = pg_temp.id('sl-side.example')),
        'the page the preview listed is shared too';
    assert pg_temp.reach('sub-sl-rita', 'sl-also.example') = v_none, 'the one it did not list is not';
    v_r := workspace.app_page_share_state('ann@sl.example', v_id);
    assert v_r->'via_tag'->0->>'topic' = 'sl-team' and (v_r->'via_tag'->0->>'by_owner')::boolean
           and (v_r->'via_tag'->0->>'at') is not null, format('the page says it was shared via tag, by her, when: %s', v_r);
    assert (workspace.app_page_share_state('ann@sl.example', pg_temp.id('sl-side.example'))->'via_tag'->0->>'topic') = 'sl-team',
        'and so does the other page';
    -- The auto-filed page too.
    perform pg_temp.share('ann@sl.example', pg_temp.id('sl-auto.example'), 'sl-team');
    assert pg_temp.reach('sub-sl-rita', 'sl-auto.example') = v_all, 'auto-filed page shared via tag';

    -- ── private and Personal: never readable ─────────────────────────────────
    v_it := pg_temp.item('sl-priv', array['sl-team'], '{}', null, '{"private": true}');
    perform workspace.curator_page_save(v_it, pg_temp.page('sl-priv.example', array['sl-team'], array[v_it]), null);
    assert (select private and share_topics = array[]::text[] from workspace.pages where id = pg_temp.id('sl-priv.example')), 'private';
    assert pg_temp.reach('sub-sl-rita', 'sl-priv.example') = v_none, 'a private page is never readable';
    v_ok := false;
    begin
        perform pg_temp.share('ann@sl.example', pg_temp.id('sl-priv.example'), 'sl-team');
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'a private page is never shared via tag';
    insert into workspace.access_grants (principal_id, domain) values ((pg_temp.who('sl-rita')).id, v_pers);
    v_it := pg_temp.item('sl-pers', array[v_pers]);
    perform workspace.curator_page_save(v_it, pg_temp.page('sl-pers.example', array[v_pers], array[v_it]), null);
    assert (select share_topics = array[]::text[] from workspace.pages where id = pg_temp.id('sl-pers.example')), 'Personal never in the list';
    assert pg_temp.reach('sub-sl-rita', 'sl-pers.example') = v_none, 'a Personal page is never readable, even with a grant';
    v_ok := false;
    begin
        perform pg_temp.share('ann@sl.example', pg_temp.id('sl-pers.example'), v_pers);
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'a Personal topic is never shared via tag';

    -- ── sources naming items that are gone (a backup restored without them):
    -- its owner's alone, never its own (maybe auto-filed) topics.
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    values (v_ann.id, 'organisations', 'sl-gone.example', 'Gone', array['sl-team'], '# Gone Quillbrook', 'h-gone',
            jsonb_build_array(jsonb_build_object('item', '00000000-0000-4000-8000-00000000dead')));
    assert (select share_topics = array[]::text[] from workspace.pages where id = pg_temp.id('sl-gone.example')), 'missing item: empty';
    assert pg_temp.reach('sub-sl-rita', 'sl-gone.example') = v_none, 'missing item: not readable';
    assert (workspace.app_page_share_state('ann@sl.example', pg_temp.id('sl-gone.example'))->'can_share') = '[]'::jsonb, 'no Share via tag';
    v_ok := false;
    begin
        perform pg_temp.share('ann@sl.example', pg_temp.id('sl-gone.example'), 'sl-team');
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'a tag cannot share a page whose source item is gone';
    -- A source entry that names no item at all counts as untagged too.
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    values (v_ann.id, 'organisations', 'sl-noitem.example', 'NoItem', array['sl-team'], '# x', 'h-noitem',
            '[{"source": "gmail", "source_id": "x"}]'::jsonb);
    assert (select share_topics = array[]::text[] from workspace.pages where id = pg_temp.id('sl-noitem.example')), 'no item named: empty';

    -- ── hand pages (an EMPTY sources list) follow their owner's topics ────────
    -- Written as the owner's own act (an import, a save with topics): hand topics.
    perform set_config('kbe.hand_topics', 'on', true);
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash)
    values (v_ann.id, 'organisations', 'sl-hand.example', 'Hand', array['sl-team'], '# Hand Quillbrook', 'h-hand'),
           (v_ann.id, 'organisations', 'sl-hand0.example', 'Hand0', '{}', '# Hand0 Quillbrook', 'h-hand0');
    perform set_config('kbe.hand_topics', '', true);
    assert (select share_topics = array['sl-team'] from workspace.pages where id = pg_temp.id('sl-hand.example')), 'own topics';
    assert 'entity_find' = any (pg_temp.reach('sub-sl-rita', 'sl-hand.example'))
           and 'search' = any (pg_temp.reach('sub-sl-rita', 'sl-hand.example')), 'a hand page in Team is read by Team';
    assert pg_temp.reach('sub-sl-rita', 'sl-hand0.example') = v_none, 'a hand page with no topic is not';
    perform set_config('kbe.hand_topics', 'on', true);
    update workspace.pages set topics = '{}' where id = pg_temp.id('sl-hand.example');
    perform set_config('kbe.hand_topics', '', true);
    assert pg_temp.reach('sub-sl-rita', 'sl-hand.example') = v_none, 'its owner took the topic off: gone';
    -- share_topics is never set directly.
    update workspace.pages set share_topics = array['sl-team'] where id = pg_temp.id('sl-hand0.example');
    assert (select share_topics = array[]::text[] from workspace.pages where id = pg_temp.id('sl-hand0.example')), 'recomputed';

    -- ── the grant preview counts what a grant opens ──────────────────────────
    v_r := workspace._admin_do_grant(v_ann, jsonb_build_object('topic', 'sl-team', 'person_email', 'bob@sl.example',
                                                              'sensitive_ack', true), false);
    assert v_r->>'text' like format('%%The topic holds %s pages they will see.%%',
        (select count(*) from workspace.pages where deleted_at is null and 'sl-team' = any (share_topics))),
        format('counted by share list: %s', v_r->>'text');
    assert v_r->>'text' like '%stay visible only to their owner%', format('the rest named: %s', v_r->>'text');
end $$;

rollback;

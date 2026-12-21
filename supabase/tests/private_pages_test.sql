-- private_pages_test.sql -- checks for migration 0089: pages built from
-- private items stay their owner's alone on every read path; the owner holds
-- only curator-made and personal topics; merge and personal need care.
-- Run by apply_local.sh as a superuser. One transaction, rolled back.
-- Fiction only: .example domains, invented names.

begin;

insert into workspace.domains (domain, label, sensitive) values
    ('pp-biz', 'Biz Deals', false),
    ('pp-team', 'Team', true),
    ('pp-money', 'Money', true)
on conflict (domain) do nothing;
insert into workspace.topic_catalogue (slug, name, description, created_by) values
    ('pp-biz', 'Biz Deals', 'Deals.', 'owner'),
    ('pp-team', 'Team', 'Shared with the team.', 'owner'),
    ('pp-money', 'Money', 'Owner finances.', 'owner')
on conflict (slug) do nothing;
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('pp-ann',  'Ann Quill',  'administrator', 'ann@pp.example',  true, 'sub-pp-ann',  'tok-pp-ann'),
    ('pp-bob',  'Bob Marrow', 'administrator', 'bob@pp.example',  true, 'sub-pp-bob',  'tok-pp-bob'),
    ('pp-rita', 'Rita Fenn',  'reader',        'rita@pp.example', true, 'sub-pp-rita', 'tok-pp-rita');
insert into workspace.access_grants (principal_id, domain)
select p.id, g.d from workspace.principals p
join (values ('pp-ann', 'pp-team'), ('pp-rita', 'pp-team'), ('pp-bob', 'pp-money')) g(h, d) on g.h = p.handle;
delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"ann@pp.example"}}}');
-- 0115: administrators read by grant. The state right after the migration (the Engine owner is configured): each administrator holds a grant for every plain
-- topic they read before (the migration's own backfill, run here over the planted data).
select workspace._admins_keep_reads();

create or replace function pg_temp.who(h text) returns workspace.principals language sql as $$
    select * from workspace.principals where handle = h; $$;
create or replace function pg_temp.item(p_id text, p_meta jsonb, p_topics text[] default '{}') returns uuid language plpgsql as $$
declare v uuid;
begin
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash, metadata)
    values ((pg_temp.who('pp-ann')).id, 'gmail', p_id, 1, p_id, 'x', p_topics, 'h-' || p_id, p_meta)
    returning id into v;
    return v;
end $$;
create or replace function pg_temp.page(p_key text, p_title text, p_topics jsonb, p_item uuid) returns jsonb language sql as $$
    select jsonb_build_object('drawer', 'organisations', 'key', p_key, 'title', p_title, 'topics', p_topics,
        'body', '# ' || p_title || E'\n\nZanzibarquill detail.',
        'sources', jsonb_build_array(jsonb_build_object('item', p_item::text, 'source', 'gmail', 'source_id', 'x', 'version', 1)));
$$;
-- Every page read path, for one principal: which of these keys can they reach?
create or replace function pg_temp.reach(p_sub text, p_key text) returns text[] language plpgsql as $$
declare v text[] := array[]::text[];
begin
    if exists (select 1 from workspace.entity_find(p_sub, p_key)) then v := v || 'entity_find'::text; end if;
    if exists (select 1 from workspace.entity_rows(p_sub, 'organisations') r where r.key = p_key) then v := v || 'entity_rows'::text; end if;
    if exists (select 1 from workspace.page_related(p_sub, array['pp-hub.example']) r where r.key = p_key) then v := v || 'page_related'::text; end if;
    if exists (select 1 from workspace.pages_search_by_oauth_subject(p_sub, 'Zanzibarquill', null, 50) r where r.key = p_key) then v := v || 'search'::text; end if;
    if exists (select 1 from jsonb_array_elements(workspace.entity_list_rows(p_sub, 'organisations')->'rows') r where r->>'key' = p_key) then v := v || 'entity_list_rows'::text; end if;
    return v;
end $$;

-- 0093: the owner's Share via tag with the list the preview showed.
create or replace function pg_temp.share(p_email text, p_page uuid, p_topic text) returns jsonb language sql as $$
    select workspace.app_page_share_via_tag(p_email, p_page, p_topic,
        array(select (x->>'id')::uuid from jsonb_array_elements(coalesce(workspace.app_page_share_preview(p_email, p_page, p_topic)->'pages', '[]'::jsonb)) x)); $$;

do $$
declare
    v_ann  workspace.principals := pg_temp.who('pp-ann');
    v_bob  workspace.principals := pg_temp.who('pp-bob');
    v_priv uuid;
    v_pub  uuid;
    v_pers uuid;
    v_r    jsonb;
    v_id   uuid;
    v_ok   boolean;
    v_text text;
    v_code text;
    v_all  text[] := array['entity_find', 'entity_rows', 'page_related', 'search', 'entity_list_rows'];
begin
    -- ── fix 3: the owner holds no sensitive config topic without a grant ────
    assert not 'pp-money' = any (workspace._resolve_domains_for_principal(v_ann)), 'owner needs a grant for a sensitive config topic';
    assert 'pp-team' = any (workspace._resolve_domains_for_principal(v_ann)), 'owner keeps her explicit grant';
    assert not exists (select 1 from jsonb_array_elements(workspace.curator_topic_catalogue()->'topics') t where t->>'slug' = 'pp-money'),
        'the filing model is never offered a topic the owner does not hold';
    v_r := workspace.curator_item_file(pg_temp.item('pp-m', '{}'), array['pp-money'], 'none');
    assert v_r->'topics' = '[]'::jsonb, 'a topic the owner does not hold is never filed';

    -- A hub page links to every test page, for page_related.
    v_id := pg_temp.item('pp-hub', '{}');
    perform workspace.curator_page_save(v_id, jsonb_build_object('drawer', 'organisations', 'key', 'pp-hub.example',
        'title', 'Hub', 'topics', '[]'::jsonb, 'body', '# Hub',
        'related', '["pp-priv.example", "pp-pub.example"]'::jsonb), null);
    -- (The owner's own act, as an import or a save with topics: 0093 hand topics.)
    perform set_config('kbe.hand_topics', 'on', true);
    update workspace.pages set topics = array['pp-team', 'pp-biz'] where key = 'pp-hub.example';
    perform set_config('kbe.hand_topics', '', true);

    -- ── fix 1: a private item is filed, but its page stays the owner's ───────
    v_priv := pg_temp.item('pp-private', '{"private": true}');
    v_r := workspace.curator_item_file(v_priv, array['pp-team', 'pp-biz'], 'none');
    assert v_r->'topics' = '["pp-biz", "pp-team"]'::jsonb, format('a private item is still organised: %s', v_r);
    assert v_r->>'kept_off_shared' = 'true', 'filed under shared topics: kept off their shared pages';
    perform workspace.curator_page_save(v_priv, pg_temp.page('pp-priv.example', 'Private Corp', '["pp-biz", "pp-team"]', v_priv), null);
    assert (select private from workspace.pages where key = 'pp-priv.example'), 'a page from a private item is private';
    perform workspace.curator_page_save(v_priv, jsonb_build_object('drawer', 'organisations', 'key', 'pp-bare.example',
        'title', 'Bare', 'topics', '["pp-biz", "pp-team"]'::jsonb, 'body', 'no sources'), null);
    assert (select private from workspace.pages where key = 'pp-bare.example'), 'private even when the save names no sources';
    assert pg_temp.reach('sub-pp-bob', 'pp-bare.example') = array[]::text[], 'and nobody else reads it';
    v_pub := pg_temp.item('pp-public', '{}');
    perform workspace.curator_item_file(v_pub, array['pp-team', 'pp-biz'], 'none');
    perform workspace.curator_page_save(v_pub, pg_temp.page('pp-pub.example', 'Public Corp', '["pp-biz", "pp-team"]', v_pub), null);
    assert not (select private from workspace.pages where key = 'pp-pub.example'), 'a page from an ordinary item is not';
    -- 0093: an auto-filed page is shared by source tags only; Ann shares this one via tag.
    perform pg_temp.share('ann@pp.example', (select id from workspace.pages where key = 'pp-pub.example'), 'pp-team');
    perform pg_temp.share('ann@pp.example', (select id from workspace.pages where key = 'pp-pub.example'), 'pp-biz');

    assert pg_temp.reach('sub-pp-ann', 'pp-priv.example') = v_all, format('owner reads her private page everywhere: %s', pg_temp.reach('sub-pp-ann', 'pp-priv.example'));
    assert pg_temp.reach('sub-pp-bob', 'pp-priv.example') = array[]::text[], format('another admin reads it nowhere: %s', pg_temp.reach('sub-pp-bob', 'pp-priv.example'));
    assert pg_temp.reach('sub-pp-rita', 'pp-priv.example') = array[]::text[], format('a grantee reads it nowhere: %s', pg_temp.reach('sub-pp-rita', 'pp-priv.example'));
    assert pg_temp.reach('sub-pp-rita', 'pp-pub.example') = v_all, format('the grantee still reads a public page: %s', pg_temp.reach('sub-pp-rita', 'pp-pub.example'));
    assert pg_temp.reach('sub-pp-bob', 'pp-pub.example') = v_all, 'another admin reads a public page in a non-sensitive topic';

    -- P1b: a private item never reaches a page others can read: not a
    -- candidate, and its save is refused; the shared page is left as it was.
    v_id := (select id from workspace.pages where key = 'pp-pub.example');
    assert not exists (select 1 from workspace.curator_candidates(v_priv, array['pp-pub.example'], '', 8) c where c.id = v_id),
        'a shared page is never a candidate for a private item';
    assert not exists (select 1 from workspace.curator_page_index(v_priv, array['pp-pub.example'], 'Public', null, 60) c where c.id = v_id),
        'nor in its page index';
    v_ok := false;
    begin
        perform workspace.curator_page_save(v_priv, pg_temp.page('pp-pub.example', 'Public Corp', '["pp-biz", "pp-team"]', v_priv),
            (select content_hash from workspace.pages where id = v_id));
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'a private item cannot update a shared page';
    assert (select not private and body not like '%' || v_priv::text || '%' from workspace.pages where id = v_id),
        'the shared page stays shared and unchanged';
    assert pg_temp.reach('sub-pp-rita', 'pp-pub.example') = v_all, 'the team still reads it';
    assert (workspace.curator_item_file(v_priv, array[]::text[], 'none')->>'repeat') = 'true', 'filed once';
    assert (select (workspace.app_topic_catalogue('ann@pp.example')->>'private_kept_off')::int) >= 1,
        'the Topics screen counts private items kept off shared pages';
    -- It may still update a page only the owner reads (its own private page).
    perform workspace.curator_page_save(v_priv, pg_temp.page('pp-priv.example', 'Private Corp', '["pp-biz", "pp-team"]', v_priv)
            || '{"body": "# Private Corp\n\nMore Zanzibarquill."}',
        (select content_hash from workspace.pages where key = 'pp-priv.example'));
    assert (select body like '%More Zanzibarquill%' from workspace.pages where key = 'pp-priv.example'), 'private page updated';

    -- A direct change that adds a private item to a page's sources makes it private; never the other way.
    update workspace.pages set sources = sources || jsonb_build_array(jsonb_build_object('item', v_priv::text))
     where id = v_id;
    assert (select private from workspace.pages where id = v_id), 'a private item in the sources makes the page private';
    update workspace.pages set private = false where id = v_id;
    assert (select private from workspace.pages where id = v_id), 'nothing but the owner''s action clears it';

    -- The owner clears it: logged, and it sticks until a NEW private item comes.
    v_id := (select id from workspace.pages where key = 'pp-pub.example');
    assert workspace.app_page_private_clear('ann@pp.example', v_id), 'cleared';
    assert not (select private from workspace.pages where id = v_id), 'public again';
    assert exists (select 1 from workspace.events where event = 'page.private_cleared' and attrs->>'page' = v_id::text), 'logged';
    update workspace.pages set body = body || ' more' where id = v_id;
    assert not (select private from workspace.pages where id = v_id), 'an edit keeps the owner''s choice';
    v_ok := false;
    begin
        perform workspace.app_page_private_clear('bob@pp.example', v_id);
    exception when sqlstate '42501' then v_ok := true;
    end;
    assert v_ok, 'only the owner clears it';

    -- The grant preview leaves private pages out (0093: it counts by the share list).
    v_text := workspace.admin_grant_preview('ann@pp.example', 'bob@pp.example', 'pp-team', true)->>'preview';
    -- (Public Corp now also has the untagged private item among its sources: no longer shared.)
    assert v_text like '%holds 1 pages they will see. 3 more pages are filed under it but stay visible only to their owner%'
       and v_text not like '%Private Corp%', format('preview: %s', v_text);

    -- ── fix 2: backfill: private and personal sources ───────────────────────
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    values (v_ann.id, 'people', 'pp-old', 'Old private page', '{}', 'secret body', 'h0',
            jsonb_build_array(jsonb_build_object('item', v_priv::text)))
    returning id into v_id;
    assert (select private from workspace.pages where id = v_id), 'a page from a private item is private on insert';
    perform workspace.curator_page_file(v_id, array['pp-biz'], 'none');
    assert (select private and topics = array['pp-biz'] from workspace.pages where id = v_id), 'filed, still private';
    assert pg_temp.reach('sub-pp-bob', 'pp-old') = array[]::text[], 'nobody else reads the filed private page';
    v_pers := pg_temp.item('pp-family', '{}');
    perform workspace.curator_item_file(v_pers, array[]::text[], 'whole');
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
    values (v_ann.id, 'people', 'pp-kid', 'School note', '{}', 'family', 'h1',
            jsonb_build_array(jsonb_build_object('item', v_pers::text)))
    returning id into v_id;
    perform workspace.curator_page_file(v_id, array['pp-biz'], 'none');
    assert (select topics from workspace.pages where id = v_id) = array['personal'],
        'a page built from a personal item never gets a business topic';

    -- ── fix 4: merge and personal ───────────────────────────────────────────
    v_ok := false;
    begin
        perform workspace.app_topic_merge_preview('ann@pp.example', 'personal', 'pp-biz');
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'a personal topic never merges into a business topic';
    insert into workspace.domains (domain, label, sensitive) values ('pp-new', 'New', true);
    insert into workspace.topic_catalogue (slug, name, created_by) values ('pp-new', 'New', 'curator');
    update workspace.pages set topics = array['pp-new'] where key = 'pp-old';
    perform workspace.curator_page_save(pg_temp.item('pp-n', '{}', array['pp-team']), jsonb_build_object('drawer', 'organisations', 'key', 'pp-x', 'title', 'Xylo Ltd', 'topics', '["pp-team"]'::jsonb, 'body', 'x'), null);
    update workspace.pages set topics = array['pp-new'] where key = 'pp-x';
    v_r := workspace.app_topic_merge_preview('ann@pp.example', 'pp-new', 'pp-biz');
    v_text := v_r->>'preview';
    assert v_text like '%2 pages move; 1 of them are private%' and v_text like '%is seen by: Bob Marrow%'
       and v_text like '%Xylo Ltd%' and v_text not like '%Old private page%', format('merge preview: %s', v_text);
    assert (select topics from workspace.pages where key = 'pp-x') = array['pp-new'], 'nothing moved by the preview';
    v_ok := false;
    begin
        perform workspace.app_topic_merge_apply('ann@pp.example', 'pp-new', 'pp-biz', 'f' || repeat('0', 31));
    exception when sqlstate 'KB002' then v_ok := true;
    end;
    assert v_ok, 'a merge needs the code';
    perform workspace.app_topic_merge_apply('ann@pp.example', 'pp-new', 'pp-biz', v_r->>'confirm_code');
    assert (select topics from workspace.pages where key = 'pp-x') = array['pp-biz'], 'merged';
    assert (select private from workspace.pages where key = 'pp-old'), 'a private page stays private when merged';
    assert pg_temp.reach('sub-pp-bob', 'pp-old') = array[]::text[], 'and nobody else reads it';
    v_ok := false;
    begin
        perform workspace.app_topic_personal_set('ann@pp.example', 'pp-biz', true);
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'a non-sensitive topic (every admin sees it) cannot be personal';
    v_ok := false;
    begin
        perform workspace.app_topic_personal_set('ann@pp.example', 'pp-team', true);
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'a granted topic cannot be personal';
    insert into workspace.domains (domain, label, sensitive) values ('pp-club', 'Chess Club', true);
    insert into workspace.topic_catalogue (slug, name, created_by) values ('pp-club', 'Chess Club', 'curator');
    perform workspace.app_topic_personal_set('ann@pp.example', 'pp-club', true);
    assert (select personal from workspace.topic_catalogue where slug = 'pp-club'), 'a topic only the owner sees can be personal';
    v_r := workspace.curator_item_file(pg_temp.item('pp-chess', '{}'), array['pp-club', 'pp-biz'], 'whole');
    assert v_r->'topics' = '["pp-club"]'::jsonb, format('personal item under the private personal topic: %s', v_r);
    assert v_r->>'kept_off_shared' = 'false', 'a personal topic nobody else reads keeps nothing off';
    -- P3b/P7: a sensitive CONFIG topic can never become personal, so the owner never gains it.
    insert into workspace.domains (domain, label, sensitive) values ('pp-diary', 'Diary', true);
    insert into workspace.topic_catalogue (slug, name, created_by) values ('pp-diary', 'Diary', 'owner');
    v_ok := false;
    begin
        perform workspace.app_topic_personal_set('ann@pp.example', 'pp-diary', true);
    exception when sqlstate '22023' then v_ok := true;
    end;
    assert v_ok, 'a config topic cannot be made personal';
    assert not 'pp-diary' = any (workspace.resolve_domains_for_oauth_subject('sub-pp-ann')), 'the owner does not hold it';
    update workspace.topic_catalogue set personal = true where slug = 'pp-diary';   -- even if marked by hand
    assert not 'pp-diary' = any (workspace.resolve_domains_for_oauth_subject('sub-pp-ann')),
        'only curator-made topics and the Personal default are held without a grant';
    -- D: granting a personal topic says so in the preview.
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash)
    values (v_ann.id, 'notes', 'pp-move', 'Opening gambit', array['pp-club'], 'e4', 'hc');
    -- 0121: a Personal topic is never shared, so there is no grant preview to warn about.
    v_ok := false;
    begin
        perform workspace.admin_grant_preview('ann@pp.example', 'bob@pp.example', 'pp-club', true);
    exception when sqlstate '22023' then v_ok := sqlerrm like '%Personal topic is yours alone%';
    end;
    assert v_ok, 'a personal topic cannot be granted';

    -- ── backup and restore keep the flag ────────────────────────────────────
    assert exists (select 1 from jsonb_array_elements(workspace.backup_pages(null, 500)) b
                   where b->>'key' = 'pp-priv.example' and (b->>'private')::boolean), 'the backup carries private';
    perform workspace.page_import('ann@pp.example', jsonb_build_object('drawer', 'organisations', 'key', 'pp-restored.example',
        'title', 'Restored', 'topics', jsonb_build_array('pp-club'), 'body', 'r', 'private', true, 'restore', true));
    assert (select private and topics = array['pp-club'] from workspace.pages where key = 'pp-restored.example'),
        'a restored private page stays private, in a topic the owner holds without a grant row';
end $$;

rollback;

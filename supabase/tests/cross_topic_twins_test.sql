-- cross_topic_twins_test.sql -- checks for migration 0092: a new page on a
-- key the owner has in another topic.
--   merge     both owner-only and no rule or Personal topic comes off the
--             page: KBT01 naming the page; the curator reads it
--             (curator_topic_twin_page) and saves its update
--             (curator_topic_twin_merge). Old text stays.
--   separate  both sides' topics were decided (source rule or Personal):
--             the per-topic page is made, and no text crosses topics
--   review    anything else: KBT02, no twin; the owner's yes (reason code
--             'topic_twin') makes the page. An approval from before 0092
--             is put back to pending with the code (curator_review_retwin).
--   the same content sent again changes nothing; another owner's page on
--   the same key is never touched
-- Run by apply_local.sh as a superuser. One transaction, rolled back.
-- Fiction only: .example domains, invented names.

begin;

insert into workspace.domains (domain, label, sensitive) values
    ('ct-work', 'Work notes', true),
    ('ct-shared', 'Shared CRM', true),
    ('ct-board', 'Board', true),
    ('ct-bobs', 'Bob notes', true)
on conflict (domain) do nothing;
insert into workspace.topic_catalogue (slug, name, description, created_by) values
    ('ct-work', 'Work notes', 'Tools and sessions.', 'curator'),
    ('ct-shared', 'Shared CRM', 'Clients the team reads.', 'owner'),
    ('ct-board', 'Board', 'Board papers.', 'owner')
on conflict (slug) do nothing;

insert into workspace.principals
    (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('ct-pat',  'Pat Example', 'administrator', 'pat@ct-plumbing.example',  true, 'sub-ct-pat',  'tok-ct-pat'),
    ('ct-bob',  'Bob Sample',  'administrator', 'bob@ct-plumbing.example',  true, 'sub-ct-bob',  'tok-ct-bob'),
    ('ct-rita', 'Rita Fenn',   'reader',        'rita@ct-tallowmere.example', true, 'sub-ct-rita', 'tok-ct-rita');
insert into workspace.access_grants (principal_id, domain)
select id, 'ct-shared' from workspace.principals where handle in ('ct-rita', 'ct-pat')
union all
select id, 'ct-board' from workspace.principals where handle = 'ct-pat'
union all
select id, 'ct-bobs' from workspace.principals where handle = 'ct-bob';

delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"pat@ct-plumbing.example"}}}');

create or replace function pg_temp.who(p_handle text) returns uuid language sql as $$
    select id from workspace.principals where handle = p_handle;
$$;
-- An item with rule topics (p_rule) or filed automatically (p_auto, p_mode).
create or replace function pg_temp.item(
    p_owner text, p_sid text, p_version int, p_rule text[], p_auto text[] default '{}', p_mode text default null
) returns uuid language plpgsql as $$
declare v uuid;
begin
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics,
                                        content_hash, metadata, auto_topics, auto_personal, auto_filed_at)
    values (pg_temp.who(p_owner), 'claude-code', p_sid, p_version, p_sid, 'x', p_rule,
            'h-' || p_sid || '-' || p_version, '{}'::jsonb, p_auto, p_mode,
            case when p_mode is null then null else now() end)
    returning id into v;
    return v;
end $$;
create or replace function pg_temp.page(p_key text, p_topics text[], p_body text, p_item uuid, p_pending boolean default false)
returns jsonb language sql as $$
    select jsonb_build_object('drawer', 'decisions', 'key', p_key, 'title', 'Buy the kiln',
        'topics', to_jsonb(p_topics), 'body', p_body,
        'sources', jsonb_build_array(jsonb_build_object('item', p_item)))
        || case when p_pending then '{"topics_pending": true}'::jsonb else '{}'::jsonb end;
$$;
create or replace function pg_temp.live(p_owner text, p_key text) returns integer language sql as $$
    select count(*)::int from workspace.pages
    where owner_principal_id = pg_temp.who(p_owner) and key = p_key and deleted_at is null;
$$;
-- A create's outcome: null when saved, else {"state", "hint"}.
create or replace function pg_temp.try_new(p_item uuid, p_page jsonb) returns jsonb language plpgsql as $$
declare v_state text; v_hint text;
begin
    perform workspace.curator_page_save(p_item, p_page, null);
    return null;
exception when others then
    get stacked diagnostics v_state = returned_sqlstate, v_hint = pg_exception_hint;
    return jsonb_build_object('state', v_state, 'hint', v_hint);
end $$;
-- What curate.ts does after KBT01: read the page, add the new section, save it.
create or replace function pg_temp.merge(p_item uuid, p_page_id uuid, p_add text) returns record language plpgsql as $$
declare v_p record; v_r record;
begin
    select * into v_p from workspace.curator_topic_twin_page(p_item, p_page_id);
    select * into v_r from workspace.curator_topic_twin_merge(p_item, p_page_id,
        jsonb_build_object('drawer', v_p.drawer, 'key', v_p.key, 'title', v_p.title, 'topics', to_jsonb(v_p.topics),
                           'body', v_p.body || coalesce(p_add, ''),
                           'sources', v_p.sources || case when p_add is null then '[]'::jsonb
                                                          else jsonb_build_array(jsonb_build_object('item', p_item)) end),
        v_p.content_hash);
    return v_r;
end $$;
create or replace function pg_temp.review(p_item uuid, p_key text, p_code text) returns void language sql as $$
    select workspace.curator_review_add(p_item, null, p_key, 'new_page',
        case when p_code is null then array['an earlier reason'] else array['the same page exists in another topic: it needs your yes'] end,
        jsonb_build_object('page', '{}'::jsonb) || case when p_code is null then '{}'::jsonb
                                                       else jsonb_build_object('reason_code', p_code) end, null);
    select null::void;
$$;

-- An owner-only page filed automatically: an auto-filed business item's
-- page, saved waiting, then filed by its own subject (0090).
create or replace function pg_temp.auto_page(p_key text, p_topic text, p_body text) returns uuid language plpgsql as $$
declare v_it uuid := pg_temp.item('ct-pat', 'auto-' || p_key, 1, '{}', array[p_topic], 'none');
        v_id uuid;
begin
    perform workspace.curator_page_save(v_it, pg_temp.page(p_key, array[]::text[], p_body, v_it, true), null);
    v_id := (select id from workspace.pages where key = p_key and deleted_at is null and cardinality(topics) = 0);
    assert workspace.curator_page_file(v_id, array[p_topic], 'none'), 'auto-filed';
    return v_id;
end $$;
create or replace function pg_temp.seen_by(p_id uuid, p_handle text) returns boolean language sql as $$
    select workspace._page_visible(pg.owner_principal_id, case when pg.private then array[]::text[] else pg.topics end,
                                   workspace._resolve_domains_for_principal(pr), pr.id)
    from workspace.pages pg, workspace.principals pr where pg.id = p_id and pr.handle = p_handle;
$$;
create or replace function pg_temp.body_in(p_key text, p_topic text) returns text language sql as $$
    select body from workspace.pages where key = p_key and deleted_at is null and p_topic = any (topics);
$$;

do $$
declare
    v_personal text := workspace._topic_personal_default();
    v_i1   uuid;
    v_i2   uuid;
    v_id   uuid;
    v_id2  uuid;
    v_rev  uuid;
    v_row  workspace.pages%rowtype;
    v_hist integer;
    v_r    jsonb;
    v_save record;
begin
    -- ── (a) the live case: auto-filed owner-only page, then personal ───────
    v_id := pg_temp.auto_page('decision:buy-kiln', 'ct-work', E'# Buy the kiln\n\n## Facts\n- Kiln costs 900.\n');
    v_i2 := pg_temp.item('ct-pat', 'other-note', 1, '{}', array[v_personal], 'whole');
    v_r := pg_temp.try_new(v_i2, pg_temp.page('decision:buy-kiln', array[v_personal], E'# Buy the kiln\n\n- Delivery in May.\n', v_i2));
    assert v_r->>'state' = 'KBT01' and v_r->>'hint' = v_id::text, format('update that page: %s', v_r);
    assert pg_temp.live('ct-pat', 'decision:buy-kiln') = 1, 'no twin made';
    select * into v_save from pg_temp.merge(v_i2, v_id, E'\n## Delivery\nDelivery in May.\n')
        as (id uuid, key text, content_hash text, created boolean, changed boolean, updated_at timestamptz);
    select * into v_row from workspace.pages where key = 'decision:buy-kiln' and deleted_at is null;
    assert pg_temp.live('ct-pat', 'decision:buy-kiln') = 1 and v_row.id = v_id and v_save.id = v_id and not v_save.created,
        'the existing page was updated in place';
    assert v_row.topics = array[v_personal], format('personal wins: %s', v_row.topics);
    assert v_row.body like '%Kiln costs 900.%' and v_row.body like '%Delivery in May.%', format('old facts kept, new added: %s', v_row.body);
    assert jsonb_array_length(v_row.sources) = 2, format('both items are sources: %s', v_row.sources);

    -- Personal stays: a later auto-filed business item merges in, the page stays Personal.
    v_i1 := pg_temp.item('ct-pat', 'sess-a', 3, '{}', array['ct-work'], 'none');
    v_r := pg_temp.try_new(v_i1, pg_temp.page('decision:buy-kiln', array[]::text[], '# v3', v_i1, true));
    assert v_r->>'state' = 'KBT01', format('owner-only: update it: %s', v_r);
    perform pg_temp.merge(v_i1, v_id, E'\n## Price\nNow 850.\n');
    select * into v_row from workspace.pages where id = v_id;
    assert v_row.topics = array[v_personal] and v_row.body like '%Now 850.%' and v_row.body like '%Kiln costs 900.%',
        format('kept personal, content added: %s %s', v_row.topics, v_row.body);

    -- Personal page + a rule-tagged business item: a separate page, nothing crosses.
    v_i1 := pg_temp.item('ct-pat', 'sess-a', 4, array['ct-work']);
    assert pg_temp.try_new(v_i1, pg_temp.page('decision:buy-kiln', array['ct-work'], '# rule text', v_i1)) is null, 'per-topic page made';
    assert pg_temp.live('ct-pat', 'decision:buy-kiln') = 2, 'two pages';
    assert pg_temp.body_in('decision:buy-kiln', 'ct-work') = '# rule text', 'the rule page has only its own text';
    assert pg_temp.body_in('decision:buy-kiln', v_personal) like '%Kiln costs 900.%'
           and pg_temp.body_in('decision:buy-kiln', v_personal) not like '%rule text%', 'the personal page is untouched';

    -- A stale read is refused.
    v_id := pg_temp.auto_page('decision:stale', 'ct-work', '# s');
    v_i2 := pg_temp.item('ct-pat', 'sess-stale', 1, '{}', array[v_personal], 'whole');
    begin
        perform workspace.curator_topic_twin_merge(v_i2, v_id, pg_temp.page('decision:stale', array[v_personal], '# x', v_i2), 'not-the-hash');
        assert false, 'a stale hash must be refused';
    exception when sqlstate '22023' then null;
    end;

    -- ── rule A, then rule B: two pages, no text crosses, a grant shows only its own ──
    v_i1 := pg_temp.item('ct-pat', 'sess-r', 1, array['ct-work']);
    perform workspace.curator_page_save(v_i1, pg_temp.page('acme.example', array['ct-work'], '# work-only text', v_i1), null);
    v_id := (select id from workspace.pages where key = 'acme.example' and deleted_at is null);
    v_i2 := pg_temp.item('ct-pat', 'sess-r', 2, array['ct-board']);
    assert pg_temp.try_new(v_i2, pg_temp.page('acme.example', array['ct-board'], '# board-only text', v_i2)) is null, 'per-topic page made';
    assert pg_temp.live('ct-pat', 'acme.example') = 2, 'two pages';
    assert (select topics = array['ct-work'] and body = '# work-only text' from workspace.pages where id = v_id), 'rule A page untouched';
    v_id2 := (select id from workspace.pages where key = 'acme.example' and topics = array['ct-board']);
    assert (select body = '# board-only text' from workspace.pages where id = v_id2), 'rule B page has only its own text';
    insert into workspace.access_grants (principal_id, domain) values (pg_temp.who('ct-rita'), 'ct-board');
    assert pg_temp.seen_by(v_id2, 'ct-rita') and not pg_temp.seen_by(v_id, 'ct-rita'), 'a grant on B shows only B';
    delete from workspace.access_grants where principal_id = pg_temp.who('ct-rita') and domain = 'ct-board';
    insert into workspace.access_grants (principal_id, domain) values (pg_temp.who('ct-rita'), 'ct-work');
    assert pg_temp.seen_by(v_id, 'ct-rita') and not pg_temp.seen_by(v_id2, 'ct-rita'), 'a grant on A shows only A';
    delete from workspace.access_grants where principal_id = pg_temp.who('ct-rita') and domain = 'ct-work';

    -- Rule page + personal item: a separate page.
    v_i1 := pg_temp.item('ct-pat', 'sess-rp', 2, '{}', array[v_personal], 'whole');
    assert pg_temp.try_new(v_i1, pg_temp.page('acme.example', array[v_personal], '# personal text', v_i1)) is null, 'per-topic page made';
    assert pg_temp.live('ct-pat', 'acme.example') = 3 and pg_temp.body_in('acme.example', v_personal) = '# personal text',
        'the personal page holds only personal text';
    -- A private page in a rule topic + a personal item: separate too, nothing merged.
    v_i1 := pg_temp.item('ct-pat', 'sess-f', 1, array['ct-shared']);
    perform workspace.curator_page_save(v_i1, pg_temp.page('decision:paint-shop', array['ct-shared'], '# p1', v_i1), null);
    update workspace.pages set private = true where key = 'decision:paint-shop';
    v_i2 := pg_temp.item('ct-pat', 'sess-f', 2, '{}', array[v_personal], 'whole');
    assert pg_temp.try_new(v_i2, pg_temp.page('decision:paint-shop', array[v_personal], '# p2', v_i2)) is null, 'separate';
    assert pg_temp.body_in('decision:paint-shop', 'ct-shared') = '# p1', 'the private page keeps only its text';

    -- ── (b) 0093: an auto-filed page in a topic others hold is read by nobody
    -- else (its share list is empty), so personal content merges into it.
    v_id := pg_temp.auto_page('decision:hire-crew', 'ct-shared', '# shared');
    assert (select share_topics = array[]::text[] from workspace.pages where id = v_id), 'untagged: shared with nobody';
    v_i2 := pg_temp.item('ct-pat', 'sess-b', 2, '{}', array[v_personal], 'whole');
    v_r := pg_temp.try_new(v_i2, pg_temp.page('decision:hire-crew', array[v_personal], '# private', v_i2));
    assert v_r->>'state' = 'KBT01' and v_r->>'hint' = v_id::text, format('merge: nobody else reads it: %s', v_r);
    -- A page someone else reads by its share list is never handed out to merge.
    v_i1 := pg_temp.item('ct-pat', 'sess-b', 1, array['ct-shared']);
    perform workspace.curator_page_save(v_i1, pg_temp.page('decision:team-only', array['ct-shared'], '# team', v_i1), null);
    assert not exists (select 1 from workspace.curator_topic_twin_page(v_i2, (select id from workspace.pages where key = 'decision:team-only'))),
        'a shared page is never handed out to merge';
    -- With a rule-tagged page on the key too, the owner decides.
    v_i1 := pg_temp.item('ct-pat', 'sess-b', 3, array['ct-work']);
    assert pg_temp.try_new(v_i1, pg_temp.page('decision:hire-crew', array['ct-work'], '# work', v_i1)) is null, 'separate tagged page';
    select * into v_row from workspace.pages where id = v_id;
    v_hist := (select count(*) from workspace.page_history where page_id = v_id);
    v_r := pg_temp.try_new(v_i2, pg_temp.page('decision:hire-crew', array[v_personal], '# private', v_i2));
    assert v_r->>'state' = 'KBT02' and coalesce(v_r->>'hint', '') = '', format('several pages: the owner decides, no page id given: %s', v_r);
    assert pg_temp.live('ct-pat', 'decision:hire-crew') = 2, 'no twin made';
    assert (select body = '# shared' and topics = array['ct-shared'] and content_hash = v_row.content_hash
            from workspace.pages where id = v_id), 'the page is unchanged';
    assert (select count(*) from workspace.page_history where page_id = v_id) = v_hist, 'no history written';
    -- A review approved before 0092 (no reason code) is not this yes...
    perform pg_temp.review(v_i2, 'decision:hire-crew', null);
    v_rev := (select id from workspace.curator_reviews where item_id = v_i2 and page_key = 'decision:hire-crew');
    assert workspace.app_review_decide('pat@ct-plumbing.example', v_rev, true), 'approved';
    assert (pg_temp.try_new(v_i2, pg_temp.page('decision:hire-crew', array[v_personal], '# private', v_i2)))->>'state' = 'KBT02',
        'an approval is matched by its reason code, not its text';
    -- ...so it goes back to pending with the code, in place (run.ts), and stays visible.
    assert workspace.curator_review_retwin(v_rev, 'the same page exists in another topic: it needs your yes'), 'retwinned';
    assert (select status = 'pending' and proposal->>'reason_code' = 'topic_twin' and decided_at is null
                   and 'the same page exists in another topic: it needs your yes' = any (reasons)
            from workspace.curator_reviews where id = v_rev), 'pending again, with the code';
    assert (select count(*) from workspace.curator_reviews where item_id = v_i2 and page_key = 'decision:hire-crew') = 1, 'one row';
    assert pg_temp.try_new(v_i2, pg_temp.page('decision:hire-crew', array[v_personal], '# private', v_i2)) is not null,
        'pending is not a yes';
    assert workspace.app_review_decide('pat@ct-plumbing.example', v_rev, true), 'the owner says yes';
    assert pg_temp.try_new(v_i2, pg_temp.page('decision:hire-crew', array[v_personal], '# private', v_i2)) is null,
        'the page is made';
    assert pg_temp.live('ct-pat', 'decision:hire-crew') = 3, 'made as the owner approved';

    -- Never two asks: a code-less pending ask for the same item and key is
    -- turned into the twin ask in place (pending and approved alike).
    v_i2 := pg_temp.item('ct-pat', 'sess-ask', 1, '{}', array[v_personal], 'whole');
    perform pg_temp.review(v_i2, 'decision:ask-once', null);
    v_rev := (select id from workspace.curator_reviews where item_id = v_i2 and page_key = 'decision:ask-once');
    perform pg_temp.review(v_i2, 'decision:ask-once', 'topic_twin');
    assert (select count(*) from workspace.curator_reviews where item_id = v_i2 and page_key = 'decision:ask-once') = 1, 'one ask';
    assert (select status = 'pending' and proposal->>'reason_code' = 'topic_twin' from workspace.curator_reviews where id = v_rev),
        'the old ask carries the code now';
    assert (select reasons = array['an earlier reason', 'the same page exists in another topic: it needs your yes']
            from workspace.curator_reviews where id = v_rev), 'the reasons are added to, never replaced';
    -- Approved without the code: back to pending with it.
    v_i2 := pg_temp.item('ct-pat', 'sess-ask', 2, '{}', array[v_personal], 'whole');
    perform pg_temp.review(v_i2, 'decision:ask-once', null);
    v_rev := (select id from workspace.curator_reviews where item_id = v_i2 and page_key = 'decision:ask-once');
    assert workspace.app_review_decide('pat@ct-plumbing.example', v_rev, true), 'approved';
    perform pg_temp.review(v_i2, 'decision:ask-once', 'topic_twin');
    assert (select count(*) from workspace.curator_reviews where item_id = v_i2 and page_key = 'decision:ask-once') = 1, 'still one ask';
    assert (select status = 'pending' and decided_at is null and proposal->>'reason_code' = 'topic_twin'
            from workspace.curator_reviews where id = v_rev), 'asked again, once';
    -- Already a twin ask: nothing new, as before.
    assert workspace.curator_review_add(v_i2, null, 'decision:ask-once', 'new_page', array['x'],
        '{"page":{},"reason_code":"topic_twin"}'::jsonb, null) is null, 'a repeat of the twin ask is ignored';
    -- A code-less repeat is ignored too (0053 behaviour).
    assert workspace.curator_review_add(v_i2, null, 'decision:ask-once', 'new_page', array['x'], '{"page":{}}'::jsonb, null) is null,
        'a plain repeat is ignored';

    -- ── the tag boundary: never merged across, either way ──────────────────
    -- Untagged page (waiting, untopiced) + a rule-tagged item in a topic others read: separate.
    v_i1 := pg_temp.item('ct-pat', 'sess-e', 1, '{}', array['ct-work'], 'none');
    perform workspace.curator_page_save(v_i1, pg_temp.page('decision:sell-van', array[]::text[], '# mine', v_i1, true), null);
    v_id := (select id from workspace.pages where key = 'decision:sell-van' and deleted_at is null);
    v_i2 := pg_temp.item('ct-pat', 'sess-e', 2, array['ct-shared']);
    assert pg_temp.try_new(v_i2, pg_temp.page('decision:sell-van', array['ct-shared'], '# team', v_i2)) is null, 'separate page';
    begin
        perform pg_temp.merge(v_i2, v_id, E'\nteam\n');
        assert false, 'a merge across the tag boundary must be refused';
    exception when sqlstate '22023' then null;
    end;
    assert pg_temp.live('ct-pat', 'decision:sell-van') = 2
           and (select cardinality(topics) = 0 and body = '# mine' from workspace.pages where id = v_id)
           and pg_temp.body_in('decision:sell-van', 'ct-shared') = '# team', 'untagged text stays out of the tagged topic';
    -- Untagged auto-filed owner-only page + a rule-tagged owner-only item: separate, not merged.
    v_id := pg_temp.auto_page('decision:new-kiln', 'ct-work', '# auto text');
    v_i2 := pg_temp.item('ct-pat', 'sess-g', 1, array['ct-board']);
    assert pg_temp.try_new(v_i2, pg_temp.page('decision:new-kiln', array['ct-board'], '# board text', v_i2)) is null, 'separate page';
    assert pg_temp.live('ct-pat', 'decision:new-kiln') = 2
           and (select topics = array['ct-work'] and body = '# auto text' from workspace.pages where id = v_id)
           and pg_temp.body_in('decision:new-kiln', 'ct-board') = '# board text', 'no text crosses into the tagged topic';
    -- Rule-tagged page + an untagged waiting item: separate (an untopiced page of its own).
    v_i1 := pg_temp.item('ct-pat', 'sess-h', 1, array['ct-work']);
    perform workspace.curator_page_save(v_i1, pg_temp.page('decision:hire-vet', array['ct-work'], '# tagged text', v_i1), null);
    v_id := (select id from workspace.pages where key = 'decision:hire-vet' and deleted_at is null);
    v_i2 := pg_temp.item('ct-pat', 'sess-h', 2, '{}', array['ct-work'], 'none');
    assert pg_temp.try_new(v_i2, pg_temp.page('decision:hire-vet', array[]::text[], '# untagged text', v_i2, true)) is null, 'separate page';
    assert pg_temp.live('ct-pat', 'decision:hire-vet') = 2
           and (select topics = array['ct-work'] and body = '# tagged text' from workspace.pages where id = v_id)
           and (select body = '# untagged text' from workspace.pages where key = 'decision:hire-vet' and cardinality(topics) = 0),
        'untagged text stays out of the tagged page';
    -- Now two pages on the key, one of them mergeable: the owner decides.
    v_i2 := pg_temp.item('ct-pat', 'sess-h', 3, '{}', array[v_personal], 'whole');
    assert (pg_temp.try_new(v_i2, pg_temp.page('decision:hire-vet', array[v_personal], '# personal text', v_i2)))->>'state' = 'KBT02',
        'several pages, not all separate: review';
    -- A hand-written page with no topics + a rule-tagged item (the reviewer's repro): separate, never merged.
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash)
    values (pg_temp.who('ct-pat'), 'decisions', 'decision:hand', 'Hand', '{}', '# hand text', 'h-hand') returning id into v_id;
    v_i2 := pg_temp.item('ct-pat', 'sess-i', 1, array['ct-work']);
    assert pg_temp.try_new(v_i2, pg_temp.page('decision:hand', array['ct-work'], '# work text', v_i2)) is null, 'separate page';
    assert (select cardinality(topics) = 0 and body = '# hand text' from workspace.pages where id = v_id)
           and pg_temp.body_in('decision:hand', 'ct-work') = '# work text', 'the hand page is untouched';
    -- ...and + an untagged Personal item: separate too.
    v_i2 := pg_temp.item('ct-pat', 'sess-i', 2, '{}', array[v_personal], 'whole');
    assert pg_temp.try_new(v_i2, pg_temp.page('decision:hand', array[v_personal], '# p', v_i2)) is null, 'separate page';
    assert pg_temp.live('ct-pat', 'decision:hand') = 3 and (select body = '# hand text' from workspace.pages where id = v_id),
        'never merged into a hand page';
    begin
        perform pg_temp.merge(v_i2, v_id, E'\np\n');
        assert false, 'a merge into a hand page must be refused';
    exception when sqlstate '22023' then null;
    end;

    -- ── (c) the same content again: no change ──────────────────────────────
    v_id := pg_temp.auto_page('decision:fix-roof', 'ct-work', '# same');
    select * into v_row from workspace.pages where id = v_id;
    v_hist := (select count(*) from workspace.page_history where page_id = v_id);
    v_i2 := pg_temp.item('ct-pat', 'sess-c', 2, '{}', array['ct-work'], 'none');
    assert (pg_temp.try_new(v_i2, pg_temp.page('decision:fix-roof', array[]::text[], '# same', v_i2, true)))->>'state' = 'KBT01';
    select * into v_save from pg_temp.merge(v_i2, v_id, null)
        as (id uuid, key text, content_hash text, created boolean, changed boolean, updated_at timestamptz);
    assert v_save.id = v_id and not v_save.created and not v_save.changed, format('nothing changed: %s', v_save);
    assert pg_temp.live('ct-pat', 'decision:fix-roof') = 1, 'no twin';
    assert (select content_hash = v_row.content_hash and topics = array['ct-work'] from workspace.pages where id = v_id),
        'same hash, same topics';
    assert (select count(*) from workspace.page_history where page_id = v_id) = v_hist, 'no history written';

    -- ── (d) another owner's page on the same key is never touched ──────────
    v_i1 := pg_temp.item('ct-bob', 'sess-d', 1, array['ct-bobs']);
    perform workspace.curator_page_save(v_i1, pg_temp.page('decision:buy-truck', array['ct-bobs'], '# bob', v_i1), null);
    v_id := (select id from workspace.pages where key = 'decision:buy-truck');
    v_i2 := pg_temp.item('ct-pat', 'sess-d', 1, '{}', array[v_personal], 'whole');
    assert pg_temp.try_new(v_i2, pg_temp.page('decision:buy-truck', array[v_personal], '# pat', v_i2)) is null, 'pat''s own page made';
    assert pg_temp.live('ct-bob', 'decision:buy-truck') = 1 and pg_temp.live('ct-pat', 'decision:buy-truck') = 1,
        'one page each';
    assert (select topics = array['ct-bobs'] and body = '# bob' from workspace.pages where id = v_id), 'bob''s page untouched';
    assert not exists (select 1 from workspace.curator_topic_twin_page(v_i2, v_id)), 'another owner''s page is never handed out';
end $$;

rollback;

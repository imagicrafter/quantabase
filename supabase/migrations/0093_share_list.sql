-- 0093: the share list. Topics say what a page is ABOUT; source tags say
-- WHO may read it.
--
-- Until now a page's topics did both, so automatic filing (0089, 0090)
-- could put content no source tag shared into a topic someone else holds,
-- and the curator carried rules whose only job was to keep that from
-- happening. Now:
--
--   pages.topics        what the page is about, for browsing and filing.
--                       The curator files freely, shared topics included.
--                       Rule topics still set it too.
--   pages.share_topics  who else may read it, derived ONLY from its sources
--                       (_page_share_topics), kept by triggers so it cannot
--                       drift:
--                         * the topics every source item of the page has
--                           by source rule (source_items.topics): one
--                           untagged source (no rule topics), or one that
--                           is deleted, missing or names no item, makes it
--                           empty
--                         * a private page: empty
--                         * Personal is never in it
--                         * an item that belongs to someone else than the
--                           page's owner counts as missing
--                         * only a page with an EMPTY sources list
--                           (written by hand or imported without sources)
--                           shares its hand_topics: the topics its owner
--                           set by their own act (a save with topics, a
--                           move on the Topics screen, an import). No
--                           curator act writes hand_topics, so automatic
--                           filing never shares a hand page. A page whose
--                           sources name items that are gone (a backup
--                           restored without them) is its owner's alone
--   pages.hand_topics   the topics the owner set by hand (above): only the
--                       topics a person's save or move ADDED (kbe.hand_topics
--                       'on': the person-save wrapper of _page_save_as and
--                       app_topic_page_move), or an import's own row
--                       ('given'; backup_pages exports them). Anything else
--                       (the curator, restore, merge, a topic delete) only
--                       narrows them to the page's topics; a trigger
--                       enforces it. Existing pages: the topics of a page
--                       the filer never touched (topics_filed_at null),
--                       else none.
--   sources             a save never drops a source the page has
--                       (_page_save_as on update keeps them all), so an
--                       owner's save that names none cannot turn a sourced
--                       page into a hand page.
--                       Automatic topics (source_items.auto_topics, the
--                       filer's choice) never go into it.
--
-- THE READ RULE (_page_readable, which every page read path calls): the
-- owner always reads their own pages; anyone else only a page that is not
-- private and whose share list holds a topic they are granted. A reader
-- (find_entity) sees only the page's topics that are shared or granted to
-- them, and never its source item ids. Every
-- curator rule that asked "may anyone else read this page?"
-- (_page_owner_only) now asks it of the share list too, and the grant
-- preview counts what a grant really opens.
--
-- SHARE VIA TAG (app_page_share_via_tag): the owner may share a page in a
-- topic it is filed under by tagging its source items with that topic, the
-- same rule topics a source rule sets, recorded in source_item_tag_audit.
-- Never a flag on the page; its share list then follows. Tagging an item
-- also shares the other pages built only from tagged items, so the owner
-- first sees every one of them (app_page_share_preview) and confirms. The
-- page shows "shared with <topic> via tag by you on <date>" from the audit,
-- which keeps the item's source and id even if the item is deleted. The
-- write is refused (and the new list returned) when what it shares changed
-- since the preview. Source rules still win: a rule change that takes the
-- topic off an item takes the access away again.
--
-- REMOVE SOURCE (app_page_source_unlink): the owner unlinks a wrong source
-- from a page, audited ('unlink'); the share list recomputes. When that
-- would widen it, the owner first sees the topics and the people who would
-- gain access, and the same list is checked again under the lock.
--
-- Safe to run twice.

-- ── the share list ──────────────────────────────────────────────────────────

alter table workspace.pages
    add column if not exists share_topics text[] not null default '{}',
    add column if not exists hand_topics  text[] not null default '{}';

comment on column workspace.pages.share_topics is
    'Who else may read the page (0093): the rule topics all its source items (live, its owner''s) share; none when one is untagged, gone or someone else''s, or the page is private; never Personal. A page with an empty sources list shares its hand_topics. Kept by triggers; never set directly.';
comment on column workspace.pages.hand_topics is
    'The topics the page''s owner set by their own act (0093): a save with topics, a Topics-screen move, an import. Never written by the curator; a trigger undoes any other write. Shared only for a page with an empty sources list.';

-- Existing pages, once (before the guard below exists): the topics of a page
-- the filer never touched. A second run is undone by the guard (no change).
update workspace.pages p set hand_topics = case when p.topics_filed_at is null then p.topics else array[]::text[] end
where p.hand_topics = array[]::text[] and cardinality(p.topics) > 0;

-- hand_topics changes only by what a person's act changed (kbe.hand_topics
-- for the transaction):
--   'on'     a person's save or move: the topics they ADDED become hand-set,
--            hand-set topics they kept stay, any they removed go. A save
--            that sends the topics back unchanged sets nothing
--   'given'  an import: the hand topics the backup row carries (within its
--            topics)
--   other    (the curator, restore, merge, a topic delete or merge): only
--            narrowed to the page's topics, never widened
-- A new page gets its topics under 'on', and none otherwise. Fires before
-- pages_share_topics.
create or replace function workspace._pages_hand_topics_guard()
returns trigger
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_mode text := coalesce(current_setting('kbe.hand_topics', true), '');
    v_old  text[] := case when tg_op = 'UPDATE' then old.hand_topics else array[]::text[] end;
    v_was  text[] := case when tg_op = 'UPDATE' then old.topics else array[]::text[] end;
begin
    new.hand_topics := array(select distinct t from unnest(
        case
            when v_mode = 'on' then
                array(select t from unnest(v_old) t where t = any (new.topics))
                || array(select t from unnest(new.topics) t where not (t = any (v_was)))
            when v_mode = 'given' then
                array(select t from unnest(new.hand_topics) t where t = any (new.topics))
            else array(select t from unnest(v_old) t where t = any (new.topics))
        end) t order by 1);
    return new;
end;
$$;

drop trigger if exists pages_hand_topics on workspace.pages;
create trigger pages_hand_topics
    before insert or update on workspace.pages
    for each row execute function workspace._pages_hand_topics_guard();

-- Pages by their source items (the item trigger below).
create index if not exists pages_sources_items on workspace.pages using gin (sources jsonb_path_ops);

-- The item ids a page's sources name.
create or replace function workspace._page_source_ids(p_sources jsonb)
returns uuid[]
language sql
immutable
set search_path = workspace, pg_temp
as $$
    select coalesce(array_agg(distinct (s->>'item')::uuid), array[]::uuid[])
    from jsonb_array_elements(case when jsonb_typeof(p_sources) = 'array' then p_sources else '[]'::jsonb end) s
    where s->>'item' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
$$;

-- The share list of a page of p_owner's with these sources, private flag
-- and hand topics, as if the items in p_plus also had the topic p_topic
-- (Share via tag's preview; null for the real list).
create or replace function workspace._page_share_topics_if(
    p_owner uuid, p_sources jsonb, p_private boolean, p_hand text[], p_plus uuid[], p_topic text
)
returns text[]
language sql
stable
set search_path = workspace, pg_temp
as $$
    with entries as (
        select s
        from jsonb_array_elements(case when jsonb_typeof(p_sources) = 'array' then p_sources else '[]'::jsonb end) s
    ), refs as (
        select distinct (s->>'item')::uuid as id from entries
        where s->>'item' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    ), live as (
        -- Only live items of the page's own owner; any other counts as missing.
        select i.id,
               case when p_topic is not null and i.id = any (coalesce(p_plus, array[]::uuid[]))
                    then array(select distinct t from unnest(i.topics || p_topic) t) else i.topics end as topics
        from workspace.source_items i join refs r on r.id = i.id
        where i.deleted_at is null and i.owner_principal_id = p_owner
    ), shared as (
        select case
            when coalesce(p_private, false) then array[]::text[]
            when not exists (select 1 from entries) then coalesce(p_hand, array[]::text[])
            -- Every entry must name a live item of the owner's, and every item must be tagged.
            when exists (select 1 from entries
                         where not (coalesce(s->>'item', '') ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'))
              or (select count(*) from live) < (select count(*) from refs)
              or exists (select 1 from live where cardinality(topics) = 0)
                then array[]::text[]
            else array(select t from live l, unnest(l.topics) t
                       group by t having count(distinct l.id) = (select count(*) from live))
            end as topics
    )
    select array(select distinct t from shared, unnest(shared.topics) t
                 where not exists (select 1 from workspace.topic_catalogue c where c.slug = t and c.personal)
                 order by 1)
    from shared;
$$;

-- The share list of a page row.
create or replace function workspace._page_share_topics(p workspace.pages)
returns text[]
language sql
stable
set search_path = workspace, pg_temp
as $$
    select workspace._page_share_topics_if(p.owner_principal_id, p.sources, p.private, p.hand_topics, null, null);
$$;

create or replace function workspace._pages_share_topics_set()
returns trigger
language plpgsql
set search_path = workspace, pg_temp
as $$
begin
    new.share_topics := workspace._page_share_topics_if(new.owner_principal_id, new.sources, new.private, new.hand_topics, null, null);
    return new;
end;
$$;

-- On every write, after pages_hand_topics and pages_private_mark (names
-- fire in order): a page made private, or whose hand topics the guard just
-- set, in the same write gets the right list. Any write of share_topics is
-- recomputed too.
drop trigger if exists pages_share_topics on workspace.pages;
create trigger pages_share_topics
    before insert or update on workspace.pages
    for each row execute function workspace._pages_share_topics_set();

-- An item's rule topics changed, or it was deleted, restored or removed:
-- the pages built from it recompute (writing share_topics fires the trigger).
create or replace function workspace._source_items_share_topics()
returns trigger
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_id uuid := case when tg_op = 'DELETE' then old.id else new.id end;
begin
    if tg_op = 'UPDATE' and new.topics is not distinct from old.topics
       and (new.deleted_at is null) = (old.deleted_at is null) then
        return null;
    end if;
    update workspace.pages p set share_topics = p.share_topics
    where p.sources @> jsonb_build_array(jsonb_build_object('item', v_id::text));
    return null;
end;
$$;

drop trigger if exists source_items_share_topics on workspace.source_items;
create trigger source_items_share_topics
    after insert or update of topics, deleted_at or delete on workspace.source_items
    for each row execute function workspace._source_items_share_topics();

-- Every page now.
update workspace.pages p set share_topics = p.share_topics;

-- Say how many pages other people stop reading: filed under a topic someone
-- else is granted, but no source tag shares them there.
do $$
declare
    v_n integer;
begin
    select count(*) into v_n from workspace.pages p
    where p.deleted_at is null and not p.private
      and exists (select 1 from unnest(p.topics) t
                  where not (t = any (p.share_topics))
                    and exists (select 1 from workspace.access_grants g
                                where g.domain = t and g.principal_id <> p.owner_principal_id));
    raise notice '0093: % pages are filed under a topic someone else holds but no source tag shares them there; only their owners read them now ("Share via tag" opens them again).', v_n;
end $$;

-- ── the read rule ───────────────────────────────────────────────────────────

-- As in 0089, but another person reads by the share list, not the topics.
-- The owner always reads their own pages (_page_visible).
create or replace function workspace._page_readable(p workspace.pages, p_granted text[], p_principal uuid)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select workspace._page_visible(p.owner_principal_id,
               case when p.private then array[]::text[] else p.share_topics end, p_granted, p_principal);
$$;

-- ── share via tag ───────────────────────────────────────────────────────────

create table if not exists workspace.source_item_tag_audit (
    id             bigserial   primary key,
    -- Null once the item is deleted for good; its source and id stay below.
    item_id        uuid        references workspace.source_items(id) on delete set null,
    item_source    text        not null,
    item_source_id text        not null,
    page_id        uuid        references workspace.pages(id) on delete set null,
    topic          text,
    actor          uuid        not null references workspace.principals(id) on delete restrict,
    action         text        not null,
    topics_before  text[]      not null,
    topics_after   text[]      not null,
    at             timestamptz not null default now(),
    constraint source_item_tag_audit_action check (action in ('share_via_tag', 'unlink')),
    constraint source_item_tag_audit_topic check (action <> 'share_via_tag' or topic is not null)
);

comment on table workspace.source_item_tag_audit is
    'An owner''s hand changes to what shares a page (0093): rule topics put on a source item ("Share via tag": who, when, which page asked, before and after) and a source removed from a page ("unlink").';

create index if not exists source_item_tag_audit_item on workspace.source_item_tag_audit (item_id, at desc);
create index if not exists source_item_tag_audit_page on workspace.source_item_tag_audit (page_id, at desc);
alter table workspace.source_item_tag_audit enable row level security;
revoke all on workspace.source_item_tag_audit from public, anon, authenticated;
revoke all on sequence workspace.source_item_tag_audit_id_seq from public, anon, authenticated;

-- What the owner's page screen shows: the share list, the page's topics
-- only its owner reads ("only you"), and which of them "Share via tag" can
-- open (none for a private page, a Personal topic, or a page with no
-- source item, which already shares its own topics). Null when the caller
-- has no such page.
create or replace function workspace.app_page_share_state(p_email text, p_page_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who  workspace.principals%rowtype := workspace._app_person(p_email);
    v_page workspace.pages%rowtype;
    v_ids  uuid[];
    v_live integer;
begin
    select * into v_page from workspace.pages p
    where p.id = p_page_id and p.owner_principal_id = v_who.id and p.deleted_at is null;
    if not found then
        return null;
    end if;
    v_ids := workspace._page_source_ids(v_page.sources);
    select count(*) into v_live from workspace.source_items i where i.id = any (v_ids) and i.deleted_at is null;
    return jsonb_build_object(
        'share_topics', to_jsonb(v_page.share_topics),
        'private', v_page.private,
        'items', v_live,
        'via_tag', coalesce((
            select jsonb_agg(jsonb_build_object('topic', x.topic, 'at', x.at, 'by_owner', x.by_owner) order by x.topic)
            from (select a.topic, max(a.at) as at, bool_and(a.actor = v_page.owner_principal_id) as by_owner
                  from workspace.source_item_tag_audit a
                  where a.item_id = any (v_ids) and a.topic = any (v_page.share_topics)
                  group by a.topic) x), '[]'::jsonb),
        -- The page's sources, for "Remove source": live, gone, or someone else's.
        'sources', coalesce((
            select jsonb_agg(jsonb_build_object('item', e->>'item', 'source', coalesce(i.source, e->>'source'),
                       'source_id', coalesce(i.source_id, e->>'source_id'), 'topics', to_jsonb(coalesce(i.topics, array[]::text[])),
                       'state', case when i.id is null then 'gone' when i.owner_principal_id <> v_page.owner_principal_id then 'not yours'
                                     when i.deleted_at is not null then 'deleted' else 'live' end) order by n)
            from jsonb_array_elements(case when jsonb_typeof(v_page.sources) = 'array' then v_page.sources else '[]'::jsonb end)
                 with ordinality x(e, n)
            left join workspace.source_items i
              on i.id = case when e->>'item' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then (e->>'item')::uuid end
            where e ? 'item'), '[]'::jsonb),
        'only_you', to_jsonb(array(select t from unnest(v_page.topics) t
                                    where v_page.private or not (t = any (v_page.share_topics)) order by 1)),
        -- Only a topic tagging the page's items would really share: never
        -- for a page whose sources name an item that is gone.
        'can_share', to_jsonb(array(select t from unnest(v_page.topics) t
                                     where not v_page.private and v_live > 0
                                       and not (t = any (v_page.share_topics))
                                       and t = any (workspace._page_share_topics_if(v_page.owner_principal_id, v_page.sources, false,
                                                                                     v_page.hand_topics, v_ids, t))
                                     order by 1)));
end;
$$;

-- The owner's untagged live items of this page: what Share via tag tags.
create or replace function workspace._page_share_items(p_page workspace.pages, p_topic text)
returns uuid[]
language sql
stable
set search_path = workspace, pg_temp
as $$
    select array(select i.id from workspace.source_items i
                 where i.id = any (workspace._page_source_ids(p_page.sources))
                   and i.deleted_at is null and i.owner_principal_id = p_page.owner_principal_id
                   and not (p_topic = any (i.topics))
                 order by i.id);
$$;

-- EVERY other page of the owner's that tagging these items would share
-- with the topic too, by title.
create or replace function workspace._page_share_others(p_page workspace.pages, p_topic text, p_items uuid[])
returns jsonb
language sql
stable
set search_path = workspace, pg_temp
as $$
    select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'title', p.title, 'drawer', p.drawer) order by p.title, p.id), '[]'::jsonb)
    from workspace.pages p
    where p.owner_principal_id = p_page.owner_principal_id and p.deleted_at is null and p.id <> p_page.id
      and workspace._page_source_ids(p.sources) && p_items
      and not (p_topic = any (p.share_topics))
      and p_topic = any (workspace._page_share_topics_if(p.owner_principal_id, p.sources, p.private, p.hand_topics, p_items, p_topic));
$$;

-- What "Share via tag" would do, for the owner to confirm first: how many
-- source items it tags, and EVERY other page of theirs it would share too.
-- Null when the caller has no such page.
create or replace function workspace.app_page_share_preview(p_email text, p_page_id uuid, p_topic text)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who   workspace.principals%rowtype := workspace._app_person(p_email);
    v_topic text := lower(btrim(coalesce(p_topic, '')));
    v_page  workspace.pages%rowtype;
    v_items uuid[];
begin
    select * into v_page from workspace.pages p
    where p.id = p_page_id and p.owner_principal_id = v_who.id and p.deleted_at is null;
    if not found then
        return null;
    end if;
    v_items := workspace._page_share_items(v_page, v_topic);
    return jsonb_build_object('topic', v_topic, 'items', cardinality(v_items),
                              'pages', workspace._page_share_others(v_page, v_topic, v_items));
end;
$$;

drop function if exists workspace.app_page_share_via_tag(text, uuid, text);

-- "Share via tag": the owner tags every live source item of their page with
-- a topic the page is filed under (rule topics, as a source rule sets them),
-- audited per item. p_expected is the list of other pages the owner saw in
-- the preview: when the list is different now (checked under the lock),
-- nothing is tagged and {changed: true, items, pages} comes back for the
-- owner to look again. Otherwise {tagged, share_topics}.
create or replace function workspace.app_page_share_via_tag(p_email text, p_page_id uuid, p_topic text, p_expected uuid[])
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who    workspace.principals%rowtype := workspace._app_person(p_email);
    v_topic  text := lower(btrim(coalesce(p_topic, '')));
    v_page   workspace.pages%rowtype;
    v_item   record;
    v_after  text[];
    v_items  uuid[];
    v_others jsonb;
    v_n      integer := 0;
begin
    -- The topic lock first, then rows: the order every topic writer uses.
    perform pg_advisory_xact_lock(hashtext('kbe_topic_create'));
    select * into v_page from workspace.pages p
    where p.id = p_page_id and p.owner_principal_id = v_who.id and p.deleted_at is null
    for update;
    if not found then
        raise exception 'you have no such page' using errcode = '22023';
    end if;
    if v_page.private then
        raise exception 'a private page stays yours alone; clear private first' using errcode = '22023';
    end if;
    if not (v_topic = any (v_page.topics)) then
        raise exception 'the page is not filed under that topic' using errcode = '22023';
    end if;
    if exists (select 1 from workspace.topic_catalogue c where c.slug = v_topic and c.personal) then
        raise exception 'a personal topic is never shared' using errcode = '22023';
    end if;
    if not (v_topic = any (workspace._resolve_domains_for_principal(v_who))) then
        raise exception 'you do not hold that topic' using errcode = '42501';
    end if;
    if jsonb_typeof(v_page.sources) <> 'array' or jsonb_array_length(v_page.sources) = 0 then
        raise exception 'a page with no source item is shared by its own topics' using errcode = '22023';
    end if;
    -- Tagging must really share the page: not when a source item is gone or someone else's.
    if not (v_topic = any (workspace._page_share_topics_if(v_page.owner_principal_id, v_page.sources, false, v_page.hand_topics,
                                                          workspace._page_source_ids(v_page.sources), v_topic))) then
        raise exception 'a source item of this page is gone, so a tag cannot share it; it stays yours alone' using errcode = '22023';
    end if;
    v_items := workspace._page_share_items(v_page, v_topic);
    v_others := workspace._page_share_others(v_page, v_topic, v_items);
    if array(select (x->>'id')::uuid from jsonb_array_elements(v_others) x order by 1)
       is distinct from array(select e from unnest(coalesce(p_expected, array[]::uuid[])) e order by 1) then
        return jsonb_build_object('changed', true, 'items', cardinality(v_items), 'pages', v_others);
    end if;
    for v_item in
        select i.id, i.topics, i.source, i.source_id from workspace.source_items i
        where i.id = any (v_items)
        order by i.id
        for update
    loop
        v_after := array(select distinct t from unnest(v_item.topics || v_topic) t order by 1);
        update workspace.source_items s set topics = v_after where s.id = v_item.id;
        insert into workspace.source_item_tag_audit
            (item_id, item_source, item_source_id, page_id, topic, actor, action, topics_before, topics_after)
        values (v_item.id, v_item.source, v_item.source_id, v_page.id, v_topic, v_who.id, 'share_via_tag', v_item.topics, v_after);
        v_n := v_n + 1;
    end loop;
    return jsonb_build_object('tagged', v_n,
        'share_topics', to_jsonb((select p.share_topics from workspace.pages p where p.id = v_page.id)));
end;
$$;

-- ── a person's acts: sources kept, hand topics set ──────────────────────────

-- _page_save_as (0086_curator_contact_touch.sql), plus: on an update every source the page has is kept.
create or replace function workspace._page_save_as(
    p_principal     uuid,
    p_allowed       text[],
    p_page          jsonb,
    p_expected_hash text,
    p_per_topic     boolean
)
returns table (
    id            uuid,
    key           text,
    content_hash  text,
    created       boolean,
    changed       boolean,
    updated_at    timestamptz
)
language plpgsql
volatile
set search_path = workspace, public, pg_temp
as $$
#variable_conflict use_column
declare
    v_key       text;
    v_drawer    text;
    v_title     text;
    v_status    text;
    v_topics    text[];
    v_content   jsonb;
    v_hash      text;
    v_existing  workspace.pages%rowtype;
    v_id        uuid;
    v_now       timestamptz := now();
    v_lc        text;
begin
    if p_principal is null then
        raise exception 'Your account is not active on this Engine' using errcode = '42501';
    end if;
    if p_page is null or jsonb_typeof(p_page) <> 'object' then
        raise exception 'page must be an object' using errcode = '22023';
    end if;

    v_key := lower(btrim(coalesce(p_page->>'key', '')));
    if length(v_key) not between 1 and 200 or v_key ~ '[[:space:]]' then
        raise exception 'key must be 1 to 200 characters with no spaces' using errcode = '22023';
    end if;
    v_drawer := btrim(coalesce(p_page->>'drawer', ''));
    if v_drawer !~ '^[a-z][a-z0-9-]*$' then
        raise exception 'drawer must be a drawer name such as people' using errcode = '22023';
    end if;
    v_title := btrim(coalesce(p_page->>'title', ''));
    if length(v_title) not between 1 and 300 then
        raise exception 'title must be 1 to 300 characters' using errcode = '22023';
    end if;
    v_status := coalesce(p_page->>'status', 'unreviewed');
    if v_status not in ('draft', 'unreviewed', 'current') then
        raise exception 'status must be draft, unreviewed or current' using errcode = '22023';
    end if;
    if coalesce(jsonb_typeof(p_page->'fields'), 'object') not in ('object', 'null')
       or coalesce(jsonb_typeof(p_page->'sources'), 'array') not in ('array', 'null')
       or coalesce(jsonb_typeof(p_page->'verified'), 'array') not in ('array', 'null') then
        raise exception 'fields must be an object; sources and verified lists' using errcode = '22023';
    end if;
    if length(coalesce(p_page->>'body', '')) > 200000
       or length(coalesce(p_page->>'description', '')) > 500 then
        raise exception 'body (200000) or description (500) is too long' using errcode = '22023';
    end if;

    v_topics := array(select distinct lower(t)
                      from unnest(workspace._jsonb_text_array(p_page->'topics', 'topics')) t
                      order by 1);
    if not (v_topics <@ coalesce(p_allowed, array[]::text[])) then
        raise exception 'a page can only be filed under topics you hold' using errcode = '22023';
    end if;

    v_content := jsonb_build_object(
        'drawer',      v_drawer,
        'template',    nullif(btrim(coalesce(p_page->>'template', '')), ''),
        'title',       v_title,
        'aliases',     to_jsonb(workspace._jsonb_text_array(p_page->'aliases', 'aliases')),
        'description', nullif(btrim(coalesce(p_page->>'description', '')), ''),
        'fields',      coalesce(nullif(p_page->'fields', 'null'::jsonb), '{}'::jsonb),
        'topics',      to_jsonb(v_topics),
        'status',      v_status,
        'tags',        to_jsonb(workspace._jsonb_text_array(p_page->'tags', 'tags')),
        'related',     to_jsonb(workspace._jsonb_text_array(p_page->'related', 'related')),
        'sources',     coalesce(nullif(p_page->'sources', 'null'::jsonb), '[]'::jsonb),
        'generated',   nullif(p_page->'generated', 'null'::jsonb),
        'verified',    coalesce(nullif(p_page->'verified', 'null'::jsonb), '[]'::jsonb),
        'body',        coalesce(p_page->>'body', ''));

    select * into v_existing
    from workspace.pages p
    where p.owner_principal_id = p_principal and p.key = v_key and p.deleted_at is null
      and p.topics = v_topics
    for update;

    if not found and not coalesce(p_per_topic, false) then
        -- A person's save: the page they read on this key, in any topics.
        select * into v_existing
        from workspace.pages p
        where p.owner_principal_id = p_principal and p.key = v_key and p.deleted_at is null
        order by (p.content_hash = p_expected_hash) desc nulls last, p.updated_at desc
        limit 1
        for update;
    end if;

    if found then
        if p_expected_hash is null then
            raise exception 'you already have a page with this key; read it with find_entity and pass its content_hash as expected_hash'
                using errcode = '22023';
        end if;
        if p_expected_hash <> v_existing.content_hash then
            raise exception 'the page has changed since it was read; read it again'
                using errcode = '22023';
        end if;
        -- 0093: a save never drops a source the page has. A save that names
        -- none (an owner's edit) keeps them all; new ones are added.
        v_content := jsonb_set(v_content, '{sources}',
            coalesce(v_existing.sources, '[]'::jsonb)
            || coalesce((select jsonb_agg(e) from jsonb_array_elements(v_content->'sources') e
                         where not (coalesce(v_existing.sources, '[]'::jsonb) @> jsonb_build_array(e))), '[]'::jsonb));
        -- 0086: a curator save never moves last_contact back; a person's
        -- own edit (app, MCP) wins, an earlier date or clearing it included.
        v_lc := case when coalesce(p_per_topic, false)
                     then workspace._later_contact(v_existing.fields->>'last_contact', v_content->'fields'->>'last_contact') end;
        if v_lc is not null then
            v_content := jsonb_set(v_content, '{fields,last_contact}', to_jsonb(v_lc));
        end if;
        v_hash := workspace._page_hash(v_content);
        if v_hash = v_existing.content_hash
           and (v_existing.fields->'last_contact') is not distinct from (v_content->'fields'->'last_contact') then
            return query select v_existing.id, v_key, v_hash, false, false, v_existing.updated_at;
            return;
        end if;
        update workspace.pages p set
            drawer = v_drawer, template = v_content->>'template', title = v_title,
            aliases = workspace._jsonb_text_array(v_content->'aliases', 'aliases'),
            description = v_content->>'description', fields = v_content->'fields',
            topics = v_topics, status = v_status,
            tags = workspace._jsonb_text_array(v_content->'tags', 'tags'),
            related = workspace._jsonb_text_array(v_content->'related', 'related'),
            sources = v_content->'sources', generated = v_content->'generated',
            verified = v_content->'verified', body = v_content->>'body',
            content_hash = v_hash, summary_queued_at = v_now, updated_at = v_now
        where p.id = v_existing.id;
        v_id := v_existing.id;
    else
        if p_expected_hash is not null then
            raise exception 'you have no page with this key to update' using errcode = '22023';
        end if;
        v_hash := workspace._page_hash(v_content);
        insert into workspace.pages as p (
            owner_principal_id, drawer, key, template, title, aliases, description,
            fields, topics, status, tags, related, sources, generated, verified,
            body, content_hash, summary_queued_at, created_at, updated_at)
        values (
            p_principal, v_drawer, v_key, v_content->>'template', v_title,
            workspace._jsonb_text_array(v_content->'aliases', 'aliases'),
            v_content->>'description', v_content->'fields', v_topics, v_status,
            workspace._jsonb_text_array(v_content->'tags', 'tags'),
            workspace._jsonb_text_array(v_content->'related', 'related'),
            v_content->'sources', v_content->'generated', v_content->'verified',
            v_content->>'body', v_hash, v_now, v_now, v_now)
        returning p.id into v_id;
    end if;

    insert into workspace.page_history (page_id, content_hash, snapshot, saved_by, saved_at)
    values (v_id, v_hash, v_content || jsonb_build_object('key', v_key), p_principal, v_now);

    perform workspace._page_links_rewrite(v_id);

    return query select v_id, v_key, v_hash, v_existing.id is null, true, v_now;
end;
$$;

-- The 0053 signature, for every caller but the curator: a person's save
-- (MCP page_save, the app's save, restore, merge, import). 0093: the page's
-- hand topics follow the topics it writes, for this write only.
create or replace function workspace._page_save_as(
    p_principal     uuid,
    p_allowed       text[],
    p_page          jsonb,
    p_expected_hash text
)
returns table (
    id            uuid,
    key           text,
    content_hash  text,
    created       boolean,
    changed       boolean,
    updated_at    timestamptz
)
language plpgsql
volatile
set search_path = workspace, public, pg_temp
as $$
begin
    perform set_config('kbe.hand_topics', 'on', true);
    return query select * from workspace._page_save_as(p_principal, p_allowed, p_page, p_expected_hash, false);
    perform set_config('kbe.hand_topics', '', true);
end;
$$;


-- app_page_restore (0086_curator_contact_touch.sql), plus: a restore is not an act on topics, so an
-- old version's topics never become hand-set (no kbe.hand_topics).
create or replace function workspace.app_page_restore(p_email text, p_history_id uuid, p_expected_hash text)
returns table (
    id            uuid,
    key           text,
    content_hash  text,
    created       boolean,
    changed       boolean,
    updated_at    timestamptz
)
language plpgsql
volatile
security definer
set search_path = workspace, public, pg_temp
as $$
declare
    v_who  workspace.principals%rowtype := workspace._app_person(p_email);
    v_snap jsonb;
    v_now  text;
    v_lc   text;
begin
    select h.snapshot || jsonb_build_object('key', p.key), p.fields->>'last_contact' into v_snap, v_now
    from workspace.page_history h
    join workspace.pages p on p.id = h.page_id
    where h.id = p_history_id and p.owner_principal_id = v_who.id and p.deleted_at is null;
    if v_snap is null then
        raise exception 'no such version of one of your pages' using errcode = '22023';
    end if;
    if p_expected_hash is null then
        raise exception 'the page''s current content hash is needed' using errcode = '22023';
    end if;
    v_lc := workspace._later_contact(v_now, v_snap->'fields'->>'last_contact');
    if v_lc is not null then
        v_snap := jsonb_set(v_snap, '{fields}', coalesce(v_snap->'fields', '{}'::jsonb) || jsonb_build_object('last_contact', v_lc));
    end if;
    return query
    select * from workspace._page_save_as(
        v_who.id,
        coalesce(workspace._resolve_domains_for_principal(v_who), array[]::text[]),
        v_snap,
        p_expected_hash, false);
end;
$$;

-- app_page_merge (0067_curator_quality.sql), plus: the same for a merge.
create or replace function workspace.app_page_merge(
    p_email     text,
    p_id        uuid,
    p_keep      uuid,
    p_body      text,
    p_keep_hash text,
    p_drop_hash text
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, public, pg_temp
as $$
declare
    v_who    workspace.principals%rowtype := workspace._app_person(p_email);
    v_dup    workspace.page_duplicates%rowtype;
    v_keep   workspace.pages%rowtype;
    v_drop   workspace.pages%rowtype;
    v_fields jsonb;
    v_emails text[];
    v_doms   text[];
    v_page   jsonb;
    v_saved  record;
begin
    select * into v_dup from workspace.page_duplicates d
    where d.id = p_id and d.owner_principal_id = v_who.id and d.status = 'open'
    for update;
    if not found then
        raise exception 'there is no such open pair' using errcode = '22023';
    end if;
    if p_keep not in (v_dup.page_a, v_dup.page_b) then
        raise exception 'the page to keep must be one of the pair' using errcode = '22023';
    end if;
    select * into v_keep from workspace.pages p where p.id = p_keep and p.deleted_at is null for update;
    select * into v_drop from workspace.pages p
    where p.id = case when p_keep = v_dup.page_a then v_dup.page_b else v_dup.page_a end
      and p.deleted_at is null for update;
    if v_keep.id is null or v_drop.id is null then
        raise exception 'one of the pages is gone' using errcode = '22023';
    end if;
    if v_keep.owner_principal_id <> v_who.id or v_drop.owner_principal_id <> v_who.id then
        raise exception 'not your pages' using errcode = '42501';
    end if;
    if v_keep.content_hash <> p_keep_hash or v_drop.content_hash <> p_drop_hash then
        raise exception 'a page has changed since it was read; read them again' using errcode = '22023';
    end if;
    if v_keep.topics <> v_drop.topics or v_keep.drawer <> v_drop.drawer then
        raise exception 'only pages in the same drawer and topics can be merged' using errcode = '22023';
    end if;
    if p_body is null or length(btrim(p_body)) = 0 then
        raise exception 'the merged text is empty' using errcode = '22023';
    end if;

    v_emails := array(select distinct x from unnest(
        workspace._jsonb_lower_list(v_keep.fields->'emails') || workspace._jsonb_lower_list(v_drop.fields->'emails')
        || case when v_drop.key ~ '^[^@:[:space:]]+@[^@[:space:]]+$' then array[v_drop.key] else array[]::text[] end) x
        where x <> v_keep.key order by 1);
    v_doms := array(select distinct x from unnest(
        workspace._jsonb_lower_list(v_keep.fields->'domains') || workspace._jsonb_lower_list(v_drop.fields->'domains')
        || case when v_drop.key ~ '^[a-z0-9-]+(\.[a-z0-9-]+)+$' then array[v_drop.key] else array[]::text[] end) x
        where x <> v_keep.key order by 1);
    v_fields := v_drop.fields || v_keep.fields;
    v_fields := case when cardinality(v_emails) > 0 then v_fields || jsonb_build_object('emails', to_jsonb(v_emails))
                     else v_fields - 'emails' end;
    v_fields := case when cardinality(v_doms) > 0 then v_fields || jsonb_build_object('domains', to_jsonb(v_doms))
                     else v_fields - 'domains' end;

    v_page := jsonb_build_object(
        'drawer', v_keep.drawer, 'key', v_keep.key, 'template', v_keep.template, 'title', v_keep.title,
        'aliases', to_jsonb(array(select distinct a from unnest(v_keep.aliases || v_drop.aliases || v_drop.title) a
                                  where workspace._name_norm(a) <> workspace._name_norm(v_keep.title) order by 1)),
        'description', coalesce(v_keep.description, v_drop.description),
        'fields', v_fields,
        'topics', to_jsonb(v_keep.topics),
        'status', v_keep.status,
        'tags', to_jsonb(array(select distinct t from unnest(v_keep.tags || v_drop.tags) t order by 1)),
        'related', to_jsonb(array(select distinct r from unnest(v_keep.related || v_drop.related) r
                                  where r not in (v_keep.key, v_drop.key) order by 1)),
        'sources', v_keep.sources || coalesce((select jsonb_agg(s) from jsonb_array_elements(v_drop.sources) s
                                               where not v_keep.sources @> jsonb_build_array(s)), '[]'::jsonb),
        'generated', v_keep.generated,
        'verified', v_keep.verified,
        'body', p_body);
    select * into v_saved from workspace._page_save_as(v_who.id, v_keep.topics, v_page, v_keep.content_hash, false);

    update workspace.pages p set deleted_at = now() where p.id = v_drop.id;

    -- Links to the old key now lead to the kept page.
    delete from workspace.page_links l
    where l.target_key = v_drop.key
      and exists (select 1 from workspace.page_links k
                  where k.page_id = l.page_id and k.target_key = v_keep.key and k.reason = l.reason);
    update workspace.page_links l set target_key = v_keep.key
    where l.target_key = v_drop.key
      and l.page_id in (select p.id from workspace.pages p where p.owner_principal_id = v_who.id);
    update workspace.pages p
    set related = array(select distinct r from unnest(array_replace(p.related, v_drop.key, v_keep.key)) r
                        where r <> p.key)
    where p.owner_principal_id = v_who.id and p.deleted_at is null and v_drop.key = any(p.related);
    insert into workspace.page_key_redirects (owner_principal_id, old_key, new_key)
    values (v_who.id, v_drop.key, v_keep.key)
    on conflict (owner_principal_id, old_key) do update set new_key = excluded.new_key, merged_at = now();
    update workspace.page_key_redirects r set new_key = v_keep.key
    where r.owner_principal_id = v_who.id and r.new_key = v_drop.key;

    update workspace.page_duplicates d set status = 'merged', decided_at = now() where d.id = v_dup.id;
    update workspace.page_duplicates d set status = 'dismissed', decided_at = now()
    where d.status = 'open' and v_drop.id in (d.page_a, d.page_b);

    return jsonb_build_object('kept', v_keep.id, 'key', v_keep.key, 'merged', v_drop.key,
                              'content_hash', v_saved.content_hash);
end;
$$;

-- page_import (0089_auto_topics.sql), plus: the row's own hand topics (none when absent).
create or replace function workspace.page_import(p_owner_email text, p_page jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, public, pg_temp
as $$
declare
    v_owner    workspace.principals%rowtype := workspace._active_principal_by_email(p_owner_email);
    v_key      text := lower(btrim(coalesce(p_page->>'key', '')));
    v_drawer   text := btrim(coalesce(p_page->>'drawer', ''));
    v_created  timestamptz;
    v_updated  timestamptz;
    v_restore  boolean := coalesce(p_page->'restore' = 'true'::jsonb, false);
    v_key_only boolean := coalesce(p_page->'key_only' = 'true'::jsonb, false);
    v_page     jsonb := p_page - 'created' - 'updated' - 'attendees' - 'restore' - 'key_only' - 'hand_topics';
    v_linked   text[] := array[]::text[];
    v_kept     text[] := array[]::text[];
    v_related  text[];
    v_fields   jsonb;
    v_attendee text;
    v_hit      text;
    v_ids      text[];
    v_names    text[];
    v_allowed  text[];
    v_match    record;
    v_saved    record;
begin
    if v_owner.id is null then
        raise exception 'no active person with that email' using errcode = '22023';
    end if;

    begin
        v_created := nullif(btrim(coalesce(p_page->>'created', '')), '')::timestamptz;
        v_updated := nullif(btrim(coalesce(p_page->>'updated', '')), '')::timestamptz;
    exception when others then
        raise exception 'created and updated must be dates' using errcode = '22023';
    end;
    v_created := coalesce(v_created, v_updated);
    v_updated := coalesce(v_updated, v_created);
    if v_updated > now() then
        raise exception 'created and updated cannot be in the future' using errcode = '22023';
    end if;
    if v_created > v_updated then
        raise exception 'created cannot be later than updated' using errcode = '22023';
    end if;
    if p_page ? 'attendees' and jsonb_typeof(p_page->'attendees') <> 'array' then
        raise exception 'attendees must be a list' using errcode = '22023';
    end if;

    if exists (select 1 from workspace.pages p
               where p.owner_principal_id = v_owner.id and p.key = v_key and p.deleted_at is null) then
        return jsonb_build_object('status', 'exists', 'key', v_key, 'restore', v_restore,
                                  'key_only', v_key_only);
    end if;
    v_ids := workspace._page_identities(coalesce(p_page->'fields', '{}'::jsonb)) || v_key;
    v_names := workspace._page_names(p_page->>'title',
                                     workspace._jsonb_lower_list(p_page->'aliases'), v_key);
    -- A restore looks for the key only: a backup page IS that page, and two
    -- of the owner's pages may share a name ("Weekly sync"). So does a
    -- key-only page (0079): a meeting is the same meeting only under the
    -- same key (meeting id, or date-slug key), never by title.
    if not v_restore and not v_key_only then
        select p.key,
               case when (workspace._page_identities(p.fields) || p.key) && v_ids then 'email or domain'
                    else 'name' end as how
          into v_match
        from workspace.pages p
        where p.owner_principal_id = v_owner.id and p.deleted_at is null and p.drawer = v_drawer
          and ((workspace._page_identities(p.fields) || p.key) && v_ids
               or workspace._page_names(p.title, p.aliases, p.key) && v_names)
        order by case when (workspace._page_identities(p.fields) || p.key) && v_ids then 0 else 1 end, p.updated_at desc
        limit 1;
        if v_match.key is not null then
            return jsonb_build_object('status', 'matched', 'key', v_match.key, 'how', v_match.how, 'proposed', v_key,
                                      'restore', false, 'key_only', false);
        end if;
    end if;

    if jsonb_typeof(p_page->'attendees') = 'array' then
        for v_attendee in
            select btrim(x) from jsonb_array_elements_text(p_page->'attendees') x
            where length(btrim(x)) between 1 and 300
        loop
            v_hit := workspace._import_attendee_key(v_owner.id, v_attendee);
            if v_hit is not null and v_hit <> v_key then
                if not (v_hit = any (v_linked)) then
                    v_linked := v_linked || v_hit;
                end if;
            elsif not (v_attendee = any (v_kept)) then
                v_kept := v_kept || v_attendee;
            end if;
        end loop;
        v_related := workspace._jsonb_text_array(p_page->'related', 'related');
        v_related := v_related || array(select k from unnest(v_linked) k where not (k = any (v_related)));
        v_fields := coalesce(nullif(p_page->'fields', 'null'::jsonb), '{}'::jsonb);
        if cardinality(v_kept) > 0 then
            v_fields := v_fields || jsonb_build_object('attendees', to_jsonb(v_kept));
        end if;
        v_page := v_page || jsonb_build_object('related', to_jsonb(v_related), 'fields', v_fields);
    end if;

    v_allowed := array(select g.domain from workspace.access_grants g where g.principal_id = v_owner.id)
                 || workspace._topic_implicit(v_owner);
    select * into v_saved from workspace._page_save_as(v_owner.id, v_allowed, v_page, null);
    -- 0093: the hand topics the backup row carries; none when it has none.
    perform set_config('kbe.hand_topics', 'given', true);
    update workspace.pages p
       set hand_topics = array(select lower(btrim(t)) from unnest(workspace._jsonb_text_array(p_page->'hand_topics', 'hand_topics')) t)
     where p.id = v_saved.id;
    perform set_config('kbe.hand_topics', '', true);
    if coalesce(p_page->'private' = 'true'::jsonb, false) then
        update workspace.pages p set private = true where p.id = v_saved.id;
    end if;

    if v_created is not null then
        update workspace.pages p set created_at = v_created, updated_at = v_updated
        where p.id = v_saved.id;
        update workspace.page_history h set saved_at = v_updated
        where h.page_id = v_saved.id;
    end if;

    return jsonb_build_object('status', 'created', 'key', v_saved.key, 'id', v_saved.id,
                              'linked', to_jsonb(v_linked), 'kept', to_jsonb(v_kept),
                              'restore', v_restore, 'key_only', v_key_only);
end;
$$;

-- backup_pages (0089_auto_topics.sql), plus: hand_topics, so an import gets them back.
create or replace function workspace.backup_pages(p_after uuid default null, p_limit integer default 200)
returns jsonb
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$
    select coalesce(jsonb_agg(x.page order by x.id), '[]'::jsonb)
    from (
        select p.id, jsonb_build_object(
            'id', p.id, 'key', p.key, 'drawer', p.drawer, 'template', p.template,
            'title', p.title, 'aliases', to_jsonb(p.aliases), 'description', p.description,
            'fields', p.fields, 'topics', to_jsonb(p.topics), 'status', p.status,
            'reviewed', p.reviewed, 'tags', to_jsonb(p.tags), 'related', to_jsonb(p.related),
            'sources', p.sources, 'generated', p.generated, 'verified', p.verified,
            'body', p.body, 'created_at', p.created_at, 'updated_at', p.updated_at,
            'private', p.private, 'hand_topics', to_jsonb(p.hand_topics),
            'owner', coalesce(o.email, o.handle),
            'links', coalesce((select jsonb_agg(jsonb_build_object('target_key', l.target_key, 'reason', l.reason)
                                                order by l.target_key, l.reason)
                               from workspace.page_links l where l.page_id = p.id), '[]'::jsonb)) as page
        from workspace.pages p
        join workspace.principals o on o.id = p.owner_principal_id
        where p.deleted_at is null
          and (p_after is null or p.id > p_after)
        order by p.id
        limit least(greatest(coalesce(p_limit, 200), 1), 500)
    ) x;
$$;

-- app_topic_page_move (0090_topics_redesign.sql), plus: the owner's move sets the hand topics.
create or replace function workspace.app_topic_page_move(p_email text, p_page_id uuid, p_from text, p_to text)
returns boolean
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who  workspace.principals%rowtype := workspace._engine_owner_require(p_email);
    v_page workspace.pages%rowtype;
    v_new  text[];
    v_done boolean;
begin
    perform pg_advisory_xact_lock(hashtext('kbe_topic_create'));
    select * into v_page from workspace.pages p
    where p.id = p_page_id and p.owner_principal_id = v_who.id and p.deleted_at is null
    for update;
    if not found then
        raise exception 'no such page of yours' using errcode = '22023';
    end if;
    if p_to is not null and not exists (select 1 from workspace.topic_catalogue c where c.slug = p_to) then
        raise exception 'unknown topic' using errcode = '22023';
    end if;
    v_new := array(select t from unnest(v_page.topics) t where t is distinct from p_from);
    if p_to is not null then
        v_new := v_new || p_to;
    end if;
    -- 0093: the owner's own move: the page's hand topics follow.
    perform set_config('kbe.hand_topics', 'on', true);
    v_done := workspace._topic_page_set(p_page_id, v_new, v_who.id, true);
    perform set_config('kbe.hand_topics', '', true);
    if v_done then
        insert into workspace.topic_corrections (kind, page_title, from_topic, to_topic, made_by)
        values ('move', v_page.title,
                (select c.name from workspace.topic_catalogue c where c.slug = p_from),
                (select c.name from workspace.topic_catalogue c where c.slug = p_to), v_who.id);
    end if;
    return v_done;
end;
$$;

-- entity_find (0089_auto_topics.sql), plus: a reader sees only shared or granted topics and no sources.
create or replace function workspace.entity_find(
    p_oauth_subject text,
    p_query         text,
    p_drawer        text    default null,
    p_limit         integer default 20
)
returns table (
    id            uuid,
    owner_handle  text,
    owner_name    text,
    is_own        boolean,
    drawer        text,
    key           text,
    title         text,
    aliases       text[],
    description   text,
    fields        jsonb,
    topics        text[],
    status        text,
    reviewed      timestamptz,
    tags          text[],
    related       text[],
    sources       jsonb,
    body          text,
    content_hash  text,
    template      text,
    generated     jsonb,
    verified      jsonb,
    created_at    timestamptz,
    updated_at    timestamptz,
    matched_on    text
)
language plpgsql
stable
security definer
set search_path = workspace, public, pg_temp
as $$
#variable_conflict use_column
declare
    v_principal uuid := workspace._principal_id_for_oauth_subject(p_oauth_subject);
    v_granted   text[];
    v_q         text := lower(btrim(coalesce(p_query, '')));
begin
    if v_principal is null or v_q = '' then
        return;
    end if;
    v_granted := coalesce(
        workspace.resolve_domains_for_oauth_subject(p_oauth_subject), array[]::text[]);

    return query
    select p.id, o.handle, o.display_name, p.owner_principal_id = v_principal,
           p.drawer, p.key, p.title, p.aliases, p.description, p.fields,
           -- 0093: a reader sees only the topics shared or granted to them,
           -- and never the page's source item ids.
           case when p.owner_principal_id = v_principal then p.topics
                else array(select t from unnest(p.topics) t where t = any (p.share_topics) or t = any (v_granted)) end,
           p.status, p.reviewed, p.tags, p.related,
           case when p.owner_principal_id = v_principal then p.sources else '[]'::jsonb end,
           p.body,
           p.content_hash, p.template, p.generated, p.verified,
           p.created_at, p.updated_at,
           case when p.key = v_q then 'key'
                when exists (select 1 from unnest(p.aliases) a where lower(a) = v_q) then 'alias'
                else 'title' end
    from workspace.pages p
    join workspace.principals o on o.id = p.owner_principal_id
    where p.deleted_at is null
      and (p_drawer is null or p.drawer = p_drawer)
      and (p.key = v_q
           or lower(p.title) = v_q
           or exists (select 1 from unnest(p.aliases) a where lower(a) = v_q))
      and workspace._page_readable(p, v_granted, v_principal)
    order by (p.owner_principal_id = v_principal) desc,
             (p.key = v_q) desc,
             p.updated_at desc
    limit greatest(1, least(coalesce(p_limit, 20), 100));
end;
$$;

-- ── Remove source ───────────────────────────────────────────────────────────

-- What removing one source from a page would open: the topics its share
-- list would gain, and who (beyond its owner) holds them. Removing an
-- untagged source can widen the list; removing a tagged one never does.
create or replace function workspace._page_unlink_gains(p_page workspace.pages, p_item uuid)
returns jsonb
language sql
stable
set search_path = workspace, pg_temp
as $$
    with after as (
        select workspace._page_share_topics_if(p_page.owner_principal_id,
                   coalesce((select jsonb_agg(e) from jsonb_array_elements(p_page.sources) e
                             where e->>'item' is distinct from p_item::text), '[]'::jsonb),
                   p_page.private, p_page.hand_topics, null, null) as topics
    ), gains as (
        select array(select t from after, unnest(after.topics) t where not (t = any (p_page.share_topics)) order by 1) as topics
    )
    select jsonb_build_object(
        'share_before', to_jsonb(p_page.share_topics),
        'share_after', to_jsonb((select topics from after)),
        'gains', to_jsonb((select topics from gains)),
        'readers', coalesce((
            select jsonb_agg(jsonb_build_object('name', pr.display_name, 'email', pr.email) order by pr.display_name, pr.email)
            from workspace.principals pr, gains
            where pr.active and pr.id <> p_page.owner_principal_id
              and workspace._resolve_domains_for_principal(pr) && gains.topics), '[]'::jsonb));
$$;

-- For the owner's confirm: what removing this source opens. Null when the
-- caller has no such page or the page names no such source.
create or replace function workspace.app_page_source_unlink_preview(p_email text, p_page_id uuid, p_item uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who  workspace.principals%rowtype := workspace._app_person(p_email);
    v_page workspace.pages%rowtype;
begin
    select * into v_page from workspace.pages p
    where p.id = p_page_id and p.owner_principal_id = v_who.id and p.deleted_at is null;
    if not found or not exists (select 1 from jsonb_array_elements(v_page.sources) e where e->>'item' = p_item::text) then
        return null;
    end if;
    return workspace._page_unlink_gains(v_page, p_item);
end;
$$;

-- "Remove source": the owner unlinks a wrong source from their page,
-- audited ('unlink'); the share list recomputes. p_expected is the list of
-- topics the owner saw it would gain: when that is different now (checked
-- under the lock), nothing changes and {changed: true, gains, readers}
-- comes back for the owner to look again. Otherwise {unlinked, share_topics}.
create or replace function workspace.app_page_source_unlink(p_email text, p_page_id uuid, p_item uuid, p_expected text[])
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who   workspace.principals%rowtype := workspace._app_person(p_email);
    v_page  workspace.pages%rowtype;
    v_gains jsonb;
    v_entry jsonb;
    v_item  workspace.source_items%rowtype;
begin
    -- The topic lock first, then rows: the order every topic writer uses.
    perform pg_advisory_xact_lock(hashtext('kbe_topic_create'));
    select * into v_page from workspace.pages p
    where p.id = p_page_id and p.owner_principal_id = v_who.id and p.deleted_at is null
    for update;
    if not found then
        raise exception 'you have no such page' using errcode = '22023';
    end if;
    select e into v_entry from jsonb_array_elements(v_page.sources) e where e->>'item' = p_item::text limit 1;
    if v_entry is null then
        raise exception 'the page has no such source' using errcode = '22023';
    end if;
    v_gains := workspace._page_unlink_gains(v_page, p_item);
    if array(select t from jsonb_array_elements_text(v_gains->'gains') t order by 1)
       is distinct from array(select t from unnest(coalesce(p_expected, array[]::text[])) t order by 1) then
        return v_gains || jsonb_build_object('changed', true);
    end if;
    select * into v_item from workspace.source_items i where i.id = p_item;
    update workspace.pages p
       set sources = coalesce((select jsonb_agg(e) from jsonb_array_elements(p.sources) e
                               where e->>'item' is distinct from p_item::text), '[]'::jsonb)
     where p.id = v_page.id;
    update workspace.pages p set content_hash = workspace._page_content_hash(p) where p.id = v_page.id
    returning * into v_page;
    insert into workspace.page_history (page_id, content_hash, snapshot, saved_by, saved_at)
    values (v_page.id, v_page.content_hash, workspace._page_content(v_page) || jsonb_build_object('key', v_page.key), v_who.id, now());
    -- For an unlink, before and after are the page's share list.
    insert into workspace.source_item_tag_audit
        (item_id, item_source, item_source_id, page_id, topic, actor, action, topics_before, topics_after)
    values (v_item.id, coalesce(v_item.source, v_entry->>'source', '(unknown)'),
            coalesce(v_item.source_id, v_entry->>'source_id', p_item::text),
            v_page.id, null, v_who.id, 'unlink',
            array(select jsonb_array_elements_text(v_gains->'share_before')), v_page.share_topics);
    return jsonb_build_object('unlinked', 1, 'share_topics', to_jsonb(v_page.share_topics));
end;
$$;

-- ── every rule that asks "may anyone else read this page?" ──────────────────

-- _admin_do_grant (0089_auto_topics.sql): what a grant opens is counted by the share list.
create or replace function workspace._admin_do_grant(
    p_who workspace.principals, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_topic  text := p_args->>'topic';
    v_person workspace.principals%rowtype;
    v_domain workspace.domains%rowtype;
    v_count  integer;
    v_private integer;
    v_titles text;
begin
    if v_topic = 'unclassified' then
        raise exception '"unclassified" can never be granted through these tools'
            using errcode = 'KB001';
    end if;
    v_person := workspace._admin_person(p_args->>'person_email');
    if not v_person.active then
        raise exception 'that person is deactivated' using errcode = '22023';
    end if;
    select * into v_domain from workspace.domains d where d.domain = v_topic;
    if not found then
        raise exception 'unknown topic' using errcode = '22023';
    end if;
    if v_domain.sensitive and not coalesce((p_args->>'sensitive_ack')::boolean, false) then
        raise exception 'this topic is marked sensitive; granting it needs the explicit sensitive acknowledgement'
            using errcode = 'KB001';
    end if;
    if exists (select 1 from workspace.access_grants g
               where g.principal_id = v_person.id and g.domain = v_topic) then
        raise exception 'that person already has this topic' using errcode = '22023';
    end if;

    -- 0093: a grant opens the pages whose share list holds the topic; the
    -- rest filed under it (untagged or private) stay their owner's.
    select count(*) filter (where v_topic = any (p.share_topics)),
           count(*) filter (where not (v_topic = any (p.share_topics)) and v_topic = any (p.topics))
      into v_count, v_private
    from workspace.pages p
    where p.deleted_at is null and (v_topic = any (p.topics) or v_topic = any (p.share_topics));
    -- Titles only of pages the administrator asking may see themselves.
    select string_agg(format('- %s (%s)', x.title, x.drawer), E'\n' order by x.updated_at desc) into v_titles
    from (select p.title, p.drawer, p.updated_at from workspace.pages p
          where p.deleted_at is null and v_topic = any (p.share_topics)
            and workspace._page_readable(p, workspace._resolve_domains_for_principal(p_who), p_who.id)
          order by p.updated_at desc limit 10) x;

    if p_apply then
        insert into workspace.access_grants (principal_id, domain, granted_by)
        values (v_person.id, v_topic, p_who.handle);
    end if;

    return jsonb_build_object(
        'text', format('Grant the topic "%s" (%s) to %s (%s). They will be able to search and read every document in it.',
                       v_domain.label, v_topic, v_person.display_name, v_person.email)
            || case when v_domain.sensitive then ' This topic is marked SENSITIVE.' else '' end
            || format(E'\nThe topic holds %s pages they will see.', v_count)
            || case when v_private > 0
                    then format(' %s more pages are filed under it but stay visible only to their owner (not shared by a source tag, or private).', v_private) else '' end
            || case when exists (select 1 from workspace.topic_catalogue c where c.slug = v_topic and c.personal)
                    then format(E'\nThis is a personal topic: its %s pages are personal.', v_count + v_private) else '' end
            || case when v_titles is not null
                    then format(E' The latest you can see:\n%s', v_titles) else '' end,
        'audit', jsonb_build_object('target', v_person.handle, 'topic', v_topic,
                                    'sensitive', v_domain.sensitive));
end;
$$;

-- curator_candidates (0089_auto_topics.sql), unchanged but for one thing: who else reads a page is its share list.
create or replace function workspace.curator_candidates(
    p_item_id uuid,
    p_keys    text[],
    p_query   text,
    p_limit   integer default 8
)
returns table (
    id            uuid,
    drawer        text,
    key           text,
    template      text,
    title         text,
    aliases       text[],
    description   text,
    fields        jsonb,
    topics        text[],
    status        text,
    tags          text[],
    related       text[],
    sources       jsonb,
    generated     jsonb,
    verified      jsonb,
    body          text,
    content_hash  text,
    matched_on    text
)
language plpgsql
stable
security definer
set search_path = workspace, public, pg_temp
as $$
#variable_conflict use_column
declare
    v_owner   uuid;
    v_allowed text[];
    v_auto    boolean := workspace._curator_item_auto(p_item_id);
    v_private boolean := workspace._curator_item_private(p_item_id);
    v_keys    text[] := array(select distinct lower(btrim(k)) from unnest(coalesce(p_keys, array[]::text[])) k
                              where length(btrim(k)) > 0);
    v_query   tsquery := websearch_to_tsquery('english', coalesce(p_query, ''));
    v_limit   integer := greatest(1, least(coalesce(p_limit, 8), 20));
begin
    select sc.owner_id, sc.allowed into v_owner, v_allowed
    from workspace._curator_item_scope(p_item_id) sc;

    return query
    with mine as (
        select p.*
        from workspace.pages p
        where p.owner_principal_id = v_owner
          and p.deleted_at is null
          and workspace._curator_reach(p.topics, v_allowed, v_auto)
          -- A private item never reaches a page anyone else can read.
          and (not v_private or workspace._page_owner_only(p.share_topics, p.private))
    ),
    by_key as (
        select m.id,
               case when m.key = any(v_keys) then 'key'
                    when workspace._page_identities(m.fields) && v_keys then 'identity'
                    else 'alias' end as how,
               0 as rnk
        from mine m
        where m.key = any(v_keys)
           or workspace._page_identities(m.fields) && v_keys
           or exists (select 1 from unnest(m.aliases) a where lower(a) = any(v_keys))
    ),
    by_text as (
        select m.id, 'search'::text as how,
               row_number() over (order by ts_rank_cd(m.tsv, v_query) desc)::int as rnk
        from mine m
        where m.tsv @@ v_query
          and not exists (select 1 from by_key k where k.id = m.id)
        order by ts_rank_cd(m.tsv, v_query) desc
        limit v_limit
    ),
    hits as (
        select * from by_key
        union all
        select * from by_text
    )
    select m.id, m.drawer, m.key, m.template, m.title, m.aliases, m.description, m.fields,
           m.topics, m.status, m.tags, m.related, m.sources, m.generated, m.verified,
           m.body, m.content_hash, h.how
    from hits h
    join mine m on m.id = h.id
    order by h.rnk, (m.topics = v_allowed) desc, m.updated_at desc
    limit v_limit;
end;
$$;

-- curator_contact_touch (0089_auto_topics.sql), unchanged but for one thing: who else reads a page is its share list.
create or replace function workspace.curator_contact_touch(p_item_id uuid, p_drawers text[])
returns integer
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_owner   uuid;
    v_allowed text[];
    v_auto    boolean := workspace._curator_item_auto(p_item_id);
    v_private boolean := workspace._curator_item_private(p_item_id);
    v_item    workspace.source_items%rowtype;
    v_mine    text[];
    v_emails  text[];
    v_values  text[];
    v_date    text;
    v_count   integer;
begin
    select sc.owner_id, sc.allowed into v_owner, v_allowed
    from workspace._curator_item_scope(p_item_id) sc;
    select * into v_item from workspace.source_items s where s.id = p_item_id;
    if v_item.curator_outcome is null
       or v_item.curator_outcome not in ('applied', 'queued', 'mixed', 'no_change')
       or (v_item.flagged and v_item.released_at is null)
       or coalesce(cardinality(p_drawers), 0) = 0 then
        return 0;
    end if;
    if (coalesce(v_item.source_created_at, v_item.received_at) at time zone 'UTC')::date
       > (now() at time zone 'UTC')::date + 1 then
        return 0;
    end if;
    v_date := to_char(coalesce(v_item.source_created_at, v_item.received_at) at time zone 'UTC', 'YYYY-MM-DD');

    v_mine := array(
        select distinct lower(btrim(e)) from unnest(array[
            (select o.email from workspace.principals o where o.id = v_owner),
            workspace._engine_owner_email(),
            v_item.metadata->>'account']) e
        where e is not null and btrim(e) <> '');
    v_emails := array(
        select a from unnest(workspace._contact_addresses(v_item.metadata)) a
        where a <> all (v_mine)
        limit 100);
    v_values := array(
        select distinct v from (
            select a as v from unnest(v_emails) a
            union
            select d from (select split_part(a, '@', 2) as d from unnest(v_emails) a) x
            where not workspace._src_free_mail(d)
              and d <> all (array(select split_part(m, '@', 2) from unnest(v_mine) m))
        ) y);
    if cardinality(v_values) = 0 then
        return 0;
    end if;

    with hit as (
        select p.id from workspace.pages p
        where p.owner_principal_id = v_owner
          and p.deleted_at is null
          and workspace._curator_reach(p.topics, v_allowed, v_auto)
          -- A private item never reaches a page anyone else can read.
          and (not v_private or workspace._page_owner_only(p.share_topics, p.private))
          and p.drawer = any(p_drawers)
          and (p.key = any(v_values) or workspace._page_identities(p.fields) && v_values)
          and workspace._later_contact(v_date, p.fields->>'last_contact') is not null
        for update
    )
    update workspace.pages p
       set fields = jsonb_set(p.fields, '{last_contact}', to_jsonb(v_date))
      from hit
     where p.id = hit.id;
    get diagnostics v_count = row_count;
    return v_count;
end;
$$;

-- curator_name_match (0089_auto_topics.sql), unchanged but for one thing: who else reads a page is its share list.
create or replace function workspace.curator_name_match(
    p_item_id   uuid,
    p_drawer    text,
    p_names     text[],
    p_embedding vector(384) default null,
    p_limit     integer default 3
)
returns table (id uuid, key text, title text, score real, how text)
language plpgsql
stable
security definer
set search_path = workspace, public, pg_temp
as $$
#variable_conflict use_column
declare
    v_owner   uuid;
    v_allowed text[];
    v_auto    boolean := workspace._curator_item_auto(p_item_id);
    v_private boolean := workspace._curator_item_private(p_item_id);
    v_names   text[] := array(select distinct workspace._name_norm(n) from unnest(coalesce(p_names, array[]::text[])) n
                              where workspace._name_norm(n) <> '');
begin
    select sc.owner_id, sc.allowed into v_owner, v_allowed
    from workspace._curator_item_scope(p_item_id) sc;

    return query
    select x.id, x.key, x.title, x.score, x.how
    from (
        select p.id, p.key, p.title,
               case when workspace._page_names(p.title, p.aliases, p.key) && v_names then 1::real
                    when p_embedding is not null and p.embedding is not null
                         then greatest(0, 1 - (p.embedding <=> p_embedding))::real
                    else 0::real end as score,
               case when workspace._page_names(p.title, p.aliases, p.key) && v_names then 'name'
                    else 'embedding' end as how
        from workspace.pages p
        where p.owner_principal_id = v_owner
          and p.deleted_at is null
          and workspace._curator_reach(p.topics, v_allowed, v_auto)
          -- A private item never reaches a page anyone else can read.
          and (not v_private or workspace._page_owner_only(p.share_topics, p.private))
          and p.drawer = p_drawer
    ) x
    where x.score > 0
    order by x.score desc
    limit greatest(1, least(coalesce(p_limit, 3), 10));
end;
$$;

-- curator_page_index (0089_auto_topics.sql), unchanged but for one thing: who else reads a page is its share list.
create or replace function workspace.curator_page_index(
    p_item_id   uuid,
    p_keys      text[],
    p_query     text,
    p_embedding vector(384) default null,
    p_limit     integer default 60
)
returns table (
    id           uuid,
    drawer       text,
    key          text,
    title        text,
    aliases      text[],
    description  text,
    identities   text[],
    score        real,
    matched_on   text
)
language plpgsql
stable
security definer
set search_path = workspace, public, pg_temp
as $$
#variable_conflict use_column
declare
    v_owner   uuid;
    v_allowed text[];
    v_auto    boolean := workspace._curator_item_auto(p_item_id);
    v_private boolean := workspace._curator_item_private(p_item_id);
    v_keys    text[] := array(select distinct lower(btrim(k)) from unnest(coalesce(p_keys, array[]::text[])) k
                              where length(btrim(k)) > 0);
    v_query   tsquery := websearch_to_tsquery('english', coalesce(p_query, ''));
    v_limit   integer := greatest(1, least(coalesce(p_limit, 60), 200));
begin
    select sc.owner_id, sc.allowed into v_owner, v_allowed
    from workspace._curator_item_scope(p_item_id) sc;

    return query
    with mine as (
        select p.id, p.drawer, p.key, p.title, p.aliases, p.description,
               workspace._page_identities(p.fields) as ids, p.tsv, p.embedding, p.updated_at
        from workspace.pages p
        where p.owner_principal_id = v_owner
          and p.deleted_at is null
          and workspace._curator_reach(p.topics, v_allowed, v_auto)
          -- A private item never reaches a page anyone else can read.
          and (not v_private or workspace._page_owner_only(p.share_topics, p.private))
    ),
    scored as (
        select m.*,
               case when m.key = any(v_keys) then 'key'
                    when m.ids && v_keys then 'identity'
                    when exists (select 1 from unnest(m.aliases) a where lower(a) = any(v_keys)) then 'alias'
                    when p_embedding is not null and m.embedding is not null then 'similar'
                    when m.tsv @@ v_query then 'search'
                    else 'recent' end as how,
               (case when m.tsv @@ v_query then least(ts_rank_cd(m.tsv, v_query), 1.0) else 0 end
                + case when p_embedding is not null and m.embedding is not null
                       then greatest(0, 1 - (m.embedding <=> p_embedding)) else 0 end)::real as s
        from mine m
    )
    select s.id, s.drawer, s.key, s.title, s.aliases, s.description, s.ids,
           case when s.how in ('key', 'identity', 'alias') then 2::real else s.s end,
           s.how
    from scored s
    order by case when s.how in ('key', 'identity', 'alias') then 0 else 1 end, s.s desc, s.updated_at desc
    limit v_limit;
end;
$$;

-- curator_page_save (0092_curator_topic_twin.sql), unchanged but for one thing: who else reads a page is its share list.
create or replace function workspace.curator_page_save(
    p_item_id       uuid,
    p_page          jsonb,
    p_expected_hash text default null
)
returns table (
    id            uuid,
    key           text,
    content_hash  text,
    created       boolean,
    changed       boolean,
    updated_at    timestamptz
)
language plpgsql
volatile
security definer
set search_path = workspace, public, pg_temp
as $$
#variable_conflict use_column
declare
    v_owner   uuid;
    v_allowed text[];
    v_topics  text[];
    v_saved   record;
    v_auto    boolean := workspace._curator_item_auto(p_item_id);
    v_pending boolean;
begin
    select sc.owner_id, sc.allowed into v_owner, v_allowed
    from workspace._curator_item_scope(p_item_id) sc;

    v_topics := array(select distinct lower(t)
                      from unnest(workspace._jsonb_text_array(p_page->'topics', 'topics')) t
                      order by 1);
    v_pending := p_expected_hash is null and cardinality(v_topics) = 0
        and coalesce(p_page->'topics_pending' = 'true'::jsonb, false)
        and v_auto
        -- A missing filing mode counts as NOT business here on purpose: no
        -- untopiced create, so the stricter 0089 rule (exactly the item's topics) applies.
        and coalesce((select s.auto_personal from workspace.source_items s where s.id = p_item_id), 'whole') in ('none', 'mixed')
        and not exists (select 1 from workspace.topic_catalogue c where c.personal and c.slug = any (v_allowed));
    if v_topics is distinct from v_allowed and not v_pending
       and not (p_expected_hash is not null
                and workspace._curator_reach(v_topics, v_allowed, v_auto)) then
        raise exception 'a page from this item must have exactly the item''s topic' using errcode = '22023';
    end if;
    -- A private item never writes into a page anyone else can read: it may
    -- make a new page (made private below) or update a page only its owner reads.
    if p_expected_hash is not null and workspace._curator_item_private(p_item_id) and exists (
        select 1 from workspace.pages p
        where p.owner_principal_id = v_owner and p.deleted_at is null
          and p.key = lower(btrim(coalesce(p_page->>'key', ''))) and p.topics = v_topics
          and not workspace._page_owner_only(p.share_topics, p.private)) then
        raise exception 'a private item cannot update a page other people can read' using errcode = '22023';
    end if;

    -- 0092: never a new page on a key the owner has in other topics
    -- (KBT01: the curator updates that page; KBT02: the owner decides).
    if p_expected_hash is null then
        perform workspace._curator_topic_twin_check(p_item_id, v_owner, lower(btrim(coalesce(p_page->>'key', ''))), v_topics, v_pending);
    end if;
    select * into v_saved from workspace._page_save_as(v_owner, v_allowed, p_page, p_expected_hash, true);
    -- A page written from a private item is private, whatever its sources list says.
    if exists (select 1 from workspace.source_items i
               where i.id = p_item_id and workspace._item_private(i.metadata)) then
        update workspace.pages p set private = true where p.id = v_saved.id and not p.private;
    end if;
    -- 0090: a new untopiced page of the owner's, from an item with no rule
    -- topics, is due for its own filing.
    if v_saved.created and cardinality(v_topics) = 0 and v_owner = workspace._topic_owner()
       and exists (select 1 from workspace.source_items s where s.id = p_item_id and cardinality(s.topics) = 0) then
        update workspace.pages p set topics_retry_at = now()
        where p.id = v_saved.id and p.topics_filed_at is null and cardinality(p.topics) = 0;
    end if;
    return query select v_saved.id, v_saved.key, v_saved.content_hash, v_saved.created, v_saved.changed, v_saved.updated_at;
end;
$$;

-- curator_shared_twin (0091_curator_shared_twin.sql), unchanged but for one thing: who else reads a page is its share list.
create or replace function workspace.curator_shared_twin(
    p_item_id uuid,
    p_drawer  text,
    p_key     text,
    p_title   text,
    p_strong  boolean
)
returns text
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_owner uuid;
    v_key   text := lower(btrim(coalesce(p_key, '')));
    v_name  text := workspace._name_norm(p_title);
begin
    if not workspace._curator_item_private(p_item_id) then
        return null;
    end if;
    begin
        select sc.owner_id into v_owner from workspace._curator_item_scope(p_item_id) sc;
    exception
        when sqlstate '22023' or sqlstate '42501' then
            return null;
    end;
    if v_owner is null then
        return null;
    end if;
    if v_key <> '' and exists (
        select 1 from workspace.pages p
        where p.owner_principal_id = v_owner
          and p.deleted_at is null
          and p.drawer = p_drawer
          and not workspace._page_owner_only(p.share_topics, p.private)
          and (p.key = v_key or workspace._page_identities(p.fields) && array[v_key])) then
        return 'key';
    end if;
    if p_strong and v_key <> '' then
        return null;
    end if;
    if v_name <> '' and exists (
        select 1 from workspace.pages p
        where p.owner_principal_id = v_owner
          and p.deleted_at is null
          and p.drawer = p_drawer
          and not workspace._page_owner_only(p.share_topics, p.private)
          and workspace._page_names(p.title, p.aliases, p.key) && array[v_name]) then
        return 'name';
    end if;
    return null;
end;
$$;

-- curator_topic_twin_page (0092_curator_topic_twin.sql), unchanged but for one thing: who else reads a page is its share list.
create or replace function workspace.curator_topic_twin_page(p_item_id uuid, p_page_id uuid)
returns table (
    id uuid, drawer text, key text, template text, title text, aliases text[], description text,
    fields jsonb, topics text[], status text, tags text[], related text[], sources jsonb,
    generated jsonb, verified jsonb, body text, content_hash text, matched_on text
)
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
#variable_conflict use_column
declare
    v_owner uuid;
begin
    select sc.owner_id into v_owner from workspace._curator_item_scope(p_item_id) sc;
    return query
    select p.id, p.drawer, p.key, p.template, p.title, p.aliases, p.description, p.fields, p.topics,
           p.status, p.tags, p.related, p.sources, p.generated, p.verified, p.body, p.content_hash, 'key'::text
    from workspace.pages p
    where p.id = p_page_id and p.owner_principal_id = v_owner and p.deleted_at is null
      and workspace._page_owner_only(p.share_topics, p.private);
end;
$$;

-- _topic_twin_decide (0092_curator_topic_twin.sql), unchanged but for one thing: who else reads a page is its share list.
create or replace function workspace._topic_twin_decide(
    p_item_id uuid, p_page workspace.pages, p_new text[], p_pending boolean, p_rule boolean
)
returns text
language sql
stable
set search_path = workspace, pg_temp
as $$
    with d as (
        select workspace._page_tagged(p_page) as tagged,
               workspace._page_decided_topics(p_page) as decided,
               workspace._topic_twin_topics(p_page.topics, p_new, p_rule, p_pending) as target
    )
    select case
        when d.tagged or p_rule then 'separate'
        when workspace._page_owner_only(p_page.share_topics, p_page.private)
             and workspace._page_owner_only(case when p_rule then p_new else array[]::text[] end, workspace._curator_item_private(p_item_id))
             and not exists (select 1 from unnest(p_page.topics) t
                             where not (t = any (d.target)) and t = any (d.decided))
            then 'merge'
        else 'review' end
    from d;
$$;

revoke all on function workspace._page_source_ids(jsonb) from public;
revoke all on function workspace._page_source_ids(jsonb) from anon, authenticated;
revoke all on function workspace._page_share_topics_if(uuid, jsonb, boolean, text[], uuid[], text) from public;
revoke all on function workspace._page_share_topics_if(uuid, jsonb, boolean, text[], uuid[], text) from anon, authenticated;
revoke all on function workspace._page_share_topics(workspace.pages) from public;
revoke all on function workspace._page_share_topics(workspace.pages) from anon, authenticated;
revoke all on function workspace._pages_share_topics_set() from public;
revoke all on function workspace._pages_share_topics_set() from anon, authenticated;
revoke all on function workspace._source_items_share_topics() from public;
revoke all on function workspace._source_items_share_topics() from anon, authenticated;
revoke all on function workspace.app_page_share_state(text, uuid) from public;
revoke all on function workspace.app_page_share_state(text, uuid) from anon, authenticated;
grant execute on function workspace.app_page_share_state(text, uuid) to kb_engine;
revoke all on function workspace._page_unlink_gains(workspace.pages, uuid) from public;
revoke all on function workspace._page_unlink_gains(workspace.pages, uuid) from anon, authenticated;
revoke all on function workspace.app_page_source_unlink_preview(text, uuid, uuid) from public;
revoke all on function workspace.app_page_source_unlink_preview(text, uuid, uuid) from anon, authenticated;
grant execute on function workspace.app_page_source_unlink_preview(text, uuid, uuid) to kb_engine;
revoke all on function workspace.app_page_source_unlink(text, uuid, uuid, text[]) from public;
revoke all on function workspace.app_page_source_unlink(text, uuid, uuid, text[]) from anon, authenticated;
grant execute on function workspace.app_page_source_unlink(text, uuid, uuid, text[]) to kb_engine;
revoke all on function workspace.app_page_share_preview(text, uuid, text) from public;
revoke all on function workspace.app_page_share_preview(text, uuid, text) from anon, authenticated;
grant execute on function workspace.app_page_share_preview(text, uuid, text) to kb_engine;
revoke all on function workspace._page_share_items(workspace.pages, text) from public;
revoke all on function workspace._page_share_items(workspace.pages, text) from anon, authenticated;
revoke all on function workspace._page_share_others(workspace.pages, text, uuid[]) from public;
revoke all on function workspace._page_share_others(workspace.pages, text, uuid[]) from anon, authenticated;
revoke all on function workspace._pages_hand_topics_guard() from public;
revoke all on function workspace._pages_hand_topics_guard() from anon, authenticated;
revoke all on function workspace.app_page_share_via_tag(text, uuid, text, uuid[]) from public;
revoke all on function workspace.app_page_share_via_tag(text, uuid, text, uuid[]) from anon, authenticated;
grant execute on function workspace.app_page_share_via_tag(text, uuid, text, uuid[]) to kb_engine;

-- ROLLBACK: re-apply _page_readable and _admin_do_grant from 0089, the
-- curator functions above from their migrations (0089, 0091, 0092),
-- _page_save_as (both signatures) from 0063/0086, app_topic_page_move from
-- 0090, entity_find, page_import and backup_pages from 0089,
-- app_page_restore from 0086 and app_page_merge from 0067, then
-- drop trigger source_items_share_topics on workspace.source_items;
-- drop trigger pages_share_topics on workspace.pages; drop trigger pages_hand_topics on workspace.pages;
-- drop function workspace.app_page_source_unlink(text, uuid, uuid, text[]),
--      workspace.app_page_source_unlink_preview(text, uuid, uuid), workspace._page_unlink_gains(workspace.pages, uuid),
--      workspace.app_page_share_via_tag(text, uuid, text, uuid[]), workspace.app_page_share_state(text, uuid),
--      workspace.app_page_share_preview(text, uuid, text), workspace._page_share_others(workspace.pages, text, uuid[]),
--      workspace._page_share_items(workspace.pages, text), workspace._page_share_topics(workspace.pages),
--      workspace._page_share_topics_if(uuid, jsonb, boolean, text[], uuid[], text),
--      workspace._source_items_share_topics(), workspace._pages_share_topics_set(), workspace._pages_hand_topics_guard(),
--      workspace._page_source_ids(jsonb);
-- drop table workspace.source_item_tag_audit;
-- drop index workspace.pages_sources_items;
-- alter table workspace.pages drop column share_topics, drop column hand_topics;

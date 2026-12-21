-- 0117_member_find.sql
-- Quantabase 1.1, slice S7 (part B): "Find pages for this topic", and one bulk "put these
-- pages in the topic" step for a person's own topic. The Engine owner is included.
--
-- AN OWN TOPIC IS A LABEL, NOT A SCOPE FOR THE WRITER. Reach (_curator_reach and the item's
-- allowed topics) ignores own-topic slugs on BOTH sides, and curator_page_save never writes an own
-- slug into pages.topics. Why: sharing a page that has source items works by tagging those items
-- with the topic; the tag used to put the slug into the item's topics, so a tagged item could no
-- longer reach its own page and a twin followed. With own slugs ignored, an item and its page
-- behave as if the slug were not there. With NO own topic on any item or page the answers are
-- byte-identical to before (proved in the test against the old bodies). With an own slug on an item
-- the answers differ on purpose (see the test, section "stated behaviour"). Team topics are not
-- own topics: an untagged item still does NOT reach a page shared in a team topic.
--
-- THE INVARIANT (checked on EVERY insert and update of a page, after share_topics is computed):
--   an own-topic slug stays in share_topics ONLY IF the owner said yes to this page for this topic.
--   "Said yes" is exactly: the slug is in pages.hand_topics (the owner's own act; a guard protects
--   that column) or an own_topic_pages row with how = 'yes'. Nothing else counts: not pages.topics,
--   not a 'writer' row (sorting is not a yes), not 'waiting'.
-- So a tagged source never shares anything by itself: a page that has no yes gets the slug taken
-- out of share_topics and a 'waiting' row, which lists it for the owner's yes ("A source in this
-- topic was added to this page. It is waiting for your yes."). That holds for a NEW page and for an
-- existing one, and it does not depend on what changed in the write.
-- A page WITH a yes that gets only tagged sources stays shared (a source rule keeps it that way);
-- one that gets an untagged source stops being shared at once (every source must carry the topic).
--
-- ROWS (own_topic_pages.how): 'writer' = the member filer listed it (0116); 'waiting' = a tagged
-- source arrived and the owner has not said yes; 'yes' = the owner said yes (bulk step, Find).
-- "Listed in the topic" is any row (or the page's topics); "shared" needs a yes. Pages shared when
-- this migration runs are grandfathered with a 'yes' row (they were shared by a tag the owner set).
--
-- WHAT IS ADDED
--   _without_own_topics            the slugs of a list that are not an own topic (asks own_topics)
--   _own_topic_yes                 "did the owner say yes to this page for this topic"
--   _curator_item_scope / _curator_item_auto / _curator_reach   ignore own slugs (exact lines)
--   curator_page_save              strips own slugs from the topics it writes (exact lines)
--   app_page_share_via_tag         S4's single-page "share by tag" is the owner's yes: it writes the 'yes' row (exact lines)
--   _pages_own_topic_fence + trigger pages_share_topics_own_fence   the invariant; a page filed under a Personal
--                                  topic keeps no own slug in share_topics (the owner's alone)
--   _own_topic_pages               a page shared before has its own reason; 'waiting' too
--   app_my_topics                  shared / waiting / stopped counts per topic
--   app_ledger                     members_usd per day (the member steps' own cost line)
--   member_topic_finds             one open find per person, candidates kept until the yes
--   app_my_topic_find_request/_state/_cancel, app_my_topic_pages_preview/_apply
--   curator_member_find_next/_pages/_finish   the writer's side (kb_engine only)
-- Not changed: _page_share_topics_if, _page_visible, _page_readable, _resolve_domains_for_principal,
-- curator_candidates, curator_page_index, curator_name_match,
-- curator_item_file, curator_page_file and every other owner-path function.
--
-- Run order: after 0116. Idempotent.

-- A. Helpers -----------------------------------------------------------------------------------

create or replace function workspace._without_own_topics(p_topics text[])
returns text[]
language sql
stable
set search_path = workspace, pg_temp
as $$
    select coalesce(array(select u.t from unnest(p_topics) with ordinality u(t, n)
                          where not exists (select 1 from workspace.own_topics o where o.slug = u.t)
                          order by u.n), array[]::text[]);
$$;

-- Did the owner say yes to this page for this topic: a hand topic, or a 'yes' row.
create or replace function workspace._own_topic_yes(p_hand text[], p_page_id uuid, p_slug text)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select p_slug = any (coalesce(p_hand, array[]::text[]))
        or exists (select 1 from workspace.own_topic_pages t where t.page_id = p_page_id and t.topic = p_slug and t.how = 'yes');
$$;

-- B. The invariant ---------------------------------------------------------------------------------

alter table workspace.own_topic_pages drop constraint if exists own_topic_pages_how;
update workspace.own_topic_pages set how = 'yes' where how = 'find';
update workspace.own_topic_pages set how = 'waiting' where how not in ('writer', 'waiting', 'yes');
alter table workspace.own_topic_pages
    add constraint own_topic_pages_how check (how in ('writer', 'waiting', 'yes'));
comment on table workspace.own_topic_pages is
    'Which pages sit in which own topic (0116, 0117): how = writer (the member filer listed it), waiting (a tagged source arrived, no yes yet) or yes (the owner said yes). Only a hand topic or a yes row lets an own slug stay in share_topics (trigger pages_share_topics_own_fence); the other rows only list the page for its owner.';

-- Grandfather: a page that is shared in an own topic when this runs keeps it (it was shared by a tag the owner set).
insert into workspace.own_topic_pages (topic, page_id, how)
select t, p.id, 'yes'
from workspace.pages p
cross join lateral unnest(p.share_topics) t
where exists (select 1 from workspace.own_topics o where o.slug = t)
  and not (t = any (p.hand_topics))
on conflict (topic, page_id) do update set how = 'yes';

-- BEFORE insert or update, after pages_share_topics computed share_topics: take out every own slug
-- the owner never said yes to, and remember which. Runs on EVERY write, whatever changed.
create or replace function workspace._pages_own_topic_fence()
returns trigger
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_drop text[];
begin
    if cardinality(new.share_topics) = 0 then
        return new;
    end if;
    -- A page filed under a Personal topic keeps no own slug at all, yes or not (it is the owner's alone).
    if workspace._topics_personal(new.topics) then
        new.share_topics := array(select t from unnest(new.share_topics) t
                                  where not exists (select 1 from workspace.own_topics o where o.slug = t) order by t);
        return new;
    end if;
    v_drop := array(
        select t from unnest(new.share_topics) t
        where exists (select 1 from workspace.own_topics o where o.slug = t)
          and not workspace._own_topic_yes(new.hand_topics, new.id, t));
    if cardinality(v_drop) > 0 then
        new.share_topics := array(select t from unnest(new.share_topics) t where not (t = any (v_drop)) order by t);
        perform set_config('kbe.fence.p' || replace(new.id::text, '-', ''), array_to_string(v_drop, ','), true);
    end if;
    return new;
end;
$$;

-- AFTER the row is written: a stripped slug lists the page for its owner's yes ('waiting').
create or replace function workspace._pages_own_topic_after()
returns trigger
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_key  text := 'kbe.fence.p' || replace(new.id::text, '-', '');
    v_wait text := nullif(current_setting('kbe.fence.p' || replace(new.id::text, '-', ''), true), '');
begin
    if v_wait is not null then
        insert into workspace.own_topic_pages (topic, page_id, how)
        select t, new.id, 'waiting' from unnest(string_to_array(v_wait, ',')) t
        where exists (select 1 from workspace.own_topics o where o.slug = t)
        on conflict (topic, page_id) do update set how = 'waiting' where workspace.own_topic_pages.how = 'writer';
        perform set_config(v_key, '', true);
    end if;
    return null;
end;
$$;

-- Both fire after pages_share_topics (trigger names fire in order).
drop trigger if exists pages_share_topics_own_fence on workspace.pages;
create trigger pages_share_topics_own_fence
    before insert or update on workspace.pages
    for each row execute function workspace._pages_own_topic_fence();
drop trigger if exists pages_z_own_topic_after on workspace.pages;
create trigger pages_z_own_topic_after
    after insert or update on workspace.pages
    for each row execute function workspace._pages_own_topic_after();


-- C. The redefined functions: each equals its last earlier text plus the listed lines ---------------

create or replace function workspace._curator_item_scope(p_item_id uuid)
returns table (owner_id uuid, allowed text[], released boolean)
language plpgsql
stable
set search_path = workspace, pg_temp
as $$
declare
    v_item  workspace.source_items%rowtype;
    v_owner workspace.principals%rowtype;
begin
    select * into v_item from workspace.source_items s
    where s.id = p_item_id and s.deleted_at is null;
    if not found then
        raise exception 'no such item' using errcode = '22023';
    end if;
    select * into v_owner from workspace.principals o
    where o.id = v_item.owner_principal_id and o.active is true;
    if not found then
        raise exception 'the item''s owner is not active' using errcode = '42501';
    end if;
    return query select
        v_owner.id,
        array(select t from unnest(workspace._without_own_topics(
                                  case when cardinality(workspace._without_own_topics(v_item.topics)) > 0
                                       then v_item.topics
                                       else v_item.auto_topics || v_item.topics end)) t
              where t = any(workspace._resolve_domains_for_principal(v_owner))
              order by 1),
        v_item.released_at is not null;
end;
$$;

create or replace function workspace._curator_item_auto(p_item_id uuid)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select coalesce((select cardinality(workspace._without_own_topics(s.topics)) = 0 and s.auto_filed_at is not null
                     from workspace.source_items s where s.id = p_item_id), false);
$$;

create or replace function workspace._curator_reach(p_page_topics text[], p_allowed text[], p_auto boolean)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select case when p_page_topics is null or p_allowed is null
                then p_page_topics = p_allowed
                     or (p_auto and p_page_topics <@ p_allowed
                         and (cardinality(p_page_topics) > 0
                              or not exists (select 1 from workspace.topic_catalogue c
                                             where c.personal and c.slug = any (p_allowed))))
                else workspace._without_own_topics(p_page_topics) = workspace._without_own_topics(p_allowed)
                     or (p_auto and workspace._without_own_topics(p_page_topics) <@ workspace._without_own_topics(p_allowed)
                         and (cardinality(workspace._without_own_topics(p_page_topics)) > 0
                              or not exists (select 1 from workspace.topic_catalogue c
                                             where c.personal and c.slug = any (p_allowed))))
           end;
$$;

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
    v_raw     text[];
    v_keep    text[];
begin
    select sc.owner_id, sc.allowed into v_owner, v_allowed
    from workspace._curator_item_scope(p_item_id) sc;

    v_topics := array(select distinct lower(t)
                      from unnest(workspace._jsonb_text_array(p_page->'topics', 'topics')) t
                      order by 1);
    -- 0117: an own topic is a label. The page is written without own slugs; an item that carries only
    -- own tags and was filed automatically writes its automatic topics.
    v_raw := v_topics;
    v_topics := workspace._without_own_topics(v_topics);
    if cardinality(v_topics) = 0 and cardinality(v_raw) > 0 and v_auto then
        v_topics := v_allowed;
    end if;
    if v_topics is distinct from v_raw then
        p_page := jsonb_set(p_page, '{topics}', to_jsonb(v_topics), true);
    end if;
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
          and p.key = lower(btrim(coalesce(p_page->>'key', ''))) and workspace._without_own_topics(p.topics) = v_topics
          and not workspace._page_owner_only(p.share_topics, p.private)) then
        raise exception 'a private item cannot update a page other people can read' using errcode = '22023';
    end if;

    -- 0092: never a new page on a key the owner has in other topics
    -- (KBT01: the curator updates that page; KBT02: the owner decides).
    if p_expected_hash is null then
        perform workspace._curator_topic_twin_check(p_item_id, v_owner, lower(btrim(coalesce(p_page->>'key', ''))), v_topics, v_pending);
    end if;
    -- 0117: a page the writer updates keeps the own slugs it already carries (a hand filing, an old write).
    if p_expected_hash is not null then
        select array(select t from unnest(p.topics) t where not (t = any (workspace._without_own_topics(p.topics))) order by t)
          into v_keep
        from workspace.pages p
        where p.owner_principal_id = v_owner and p.deleted_at is null
          and p.key = lower(btrim(coalesce(p_page->>'key', ''))) and workspace._without_own_topics(p.topics) = v_topics
        order by (p.content_hash = p_expected_hash) desc nulls last, p.updated_at desc
        limit 1;
        if cardinality(coalesce(v_keep, array[]::text[])) > 0 then
            v_topics := array(select distinct t from unnest(v_topics || v_keep) t order by 1);
            v_allowed := array(select distinct t from unnest(v_allowed || v_keep) t order by 1);
            p_page := jsonb_set(p_page, '{topics}', to_jsonb(v_topics), true);
        end if;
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

create or replace function workspace.app_page_share_via_tag(p_email text, p_page_id uuid, p_topic text, p_expected uuid[])
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who    workspace.principals%rowtype := workspace._app_writer(p_email);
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
    if not (v_topic = any (workspace._fileable_topics(v_who))) then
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
    -- 0117: this button is the owner's yes for this page and topic.
    insert into workspace.own_topic_pages (topic, page_id, how)
    select v_topic, v_page.id, 'yes' where exists (select 1 from workspace.own_topics o where o.slug = v_topic)
    on conflict (topic, page_id) do update set how = 'yes';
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
    perform workspace._share_log_write('page_in', v_topic, null, v_page.id, v_who.id, null);
    update workspace.pages p set share_topics = p.share_topics where p.id = v_page.id;
    return jsonb_build_object('tagged', v_n,
        'share_topics', to_jsonb((select p.share_topics from workspace.pages p where p.id = v_page.id)));
end;
$$;

create or replace function workspace._own_topic_pages(p_owner uuid, p_slug text, p_person uuid)
returns table (
    id uuid, key text, title text, drawer text, description text, aliases text[], tsv tsvector,
    updated_at timestamptz, readable boolean, reason text
)
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$
    select p.id, p.key, p.title, p.drawer, p.description, p.aliases, p.tsv, p.updated_at,
           r.ok,
           case when r.ok then null
                when p.private then 'It is a private page.'
                when workspace._topics_personal(p.topics) then 'It is in a Personal topic.'
                when exists (select 1 from workspace.own_topic_pages w where w.page_id = p.id and w.topic = p_slug and w.how = 'waiting')
                    then 'A source in this topic was added to this page. It is waiting for your yes.'
                when exists (select 1 from workspace.share_log l where l.kind = 'page_in' and l.topic = p_slug and l.page_id = p.id)
                    then 'It was shared before. A new source arrived that is not in this topic yet. Say yes to put it in, or add a source rule.'
                when jsonb_typeof(p.sources) = 'array' and jsonb_array_length(p.sources) > 0
                     and not (p_slug = any (p.share_topics))
                    then 'It is built from a source that is not in this topic.'
                when workspace._topics_personal(p.topics) then 'It is in a Personal topic.'
                else 'It is not shared in this topic.' end
    from workspace.pages p
    cross join lateral (select (p_slug = any (p.share_topics)
                                and workspace._page_readable(p, array[p_slug], p_person)) as ok) r
    where p.owner_principal_id = p_owner and p.deleted_at is null
      and (workspace._in_own_topic(p.topics, p.id, p_slug) or p_slug = any (p.share_topics));
$$;

create or replace function workspace.app_my_topics(p_email text)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._app_person(p_email);
begin
    return jsonb_build_object(
        'can_manage', v_who.role is distinct from 'viewer' and coalesce(v_who.kind, 'person') <> 'agent',
        'topics', coalesce((
            select jsonb_agg(jsonb_build_object(
                       'topic', o.slug, 'name', o.name, 'description', o.description,
                       'pages', (select count(*) from workspace.pages p
                                 where p.owner_principal_id = v_who.id and p.deleted_at is null and workspace._in_own_topic(p.topics, p.id, o.slug)),
                       'not_shared', (select count(*) from workspace.pages p
                                      where p.owner_principal_id = v_who.id and p.deleted_at is null
                                        and workspace._in_own_topic(p.topics, p.id, o.slug) and (p.private or not (o.slug = any (p.share_topics)))),
                       'shared', (select count(*) from workspace.pages p
                                  where p.owner_principal_id = v_who.id and p.deleted_at is null and not p.private
                                    and workspace._in_own_topic(p.topics, p.id, o.slug) and o.slug = any (p.share_topics)),
                       'waiting', (select count(*) from workspace.pages p
                                   where p.owner_principal_id = v_who.id and p.deleted_at is null and not p.private
                                     and workspace._in_own_topic(p.topics, p.id, o.slug) and not (o.slug = any (p.share_topics))
                                     and (exists (select 1 from workspace.own_topic_pages w where w.page_id = p.id and w.topic = o.slug and w.how = 'waiting')
                                          or exists (select 1 from workspace.share_log l where l.kind = 'page_in' and l.topic = o.slug and l.page_id = p.id))),
                       'stopped', (select count(*) from workspace.pages p
                                   where p.owner_principal_id = v_who.id and p.deleted_at is null and not p.private
                                     and workspace._in_own_topic(p.topics, p.id, o.slug) and not (o.slug = any (p.share_topics))
                                     and exists (select 1 from workspace.share_log l
                                                 where l.kind = 'page_in' and l.topic = o.slug and l.page_id = p.id)),
                       'shared_with', coalesce((
                           select jsonb_agg(jsonb_build_object('id', q.id, 'name', q.display_name) order by lower(q.display_name), q.id)
                           from workspace.access_grants g join workspace.principals q on q.id = g.principal_id
                           where g.domain = o.slug and g.principal_id <> v_who.id), '[]'::jsonb))
                   order by lower(o.name), o.slug)
            from workspace.own_topics o where o.owner_principal_id = v_who.id), '[]'::jsonb));
end;
$$;

create or replace function workspace.app_ledger(p_email text)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype;
    v_s   workspace.pipeline_settings%rowtype;
    v_since timestamptz := workspace._month_start();
begin
    v_who := workspace._admin_require(p_email);
    select * into v_s from workspace.pipeline_settings where id;
    return jsonb_build_object(
        'is_owner', lower(btrim(v_who.email)) is not distinct from workspace._engine_owner_email(),
        'since', v_since,
        'now', now(),
        'spent_usd', round(workspace._month_spend(), 4),
        'budget_usd', v_s.budget_usd,
        'budget_pct', v_s.budget_pct,
        'budget_action', v_s.budget_action,
        'budget_paused', workspace._budget_paused(),
        'switched_this_month', v_s.budget_switched_month = (v_since at time zone 'utc')::date,
        'writer_model', (select c.writer_model from workspace.curator_settings c where c.id),
        'items_in', (select count(*) from workspace.source_items s where s.received_at >= v_since),
        'items_done', (select coalesce(sum((r.stats->>'items')::numeric), 0) from workspace.curator_runs r
                       where r.started_at >= v_since and jsonb_typeof(r.stats->'items') = 'number'
                         and jsonb_typeof(r.stats->'usd') = 'number'),
        'items_skipped', (select coalesce(sum((r.stats->>'triage_no_change')::numeric), 0) from workspace.curator_runs r
                          where r.started_at >= v_since and jsonb_typeof(r.stats->'triage_no_change') = 'number'),
        'cataloguer_usd', (select round(coalesce(sum((r.stats->>'usd_summaries')::numeric), 0), 4) from workspace.curator_runs r
                           where r.started_at >= v_since and jsonb_typeof(r.stats->'usd_summaries') = 'number'
                             and jsonb_typeof(r.stats->'usd') = 'number'),
        'days', (select coalesce(jsonb_agg(jsonb_build_object('day', d.day,
                                                              'author_usd', round(greatest(d.author, 0), 4),
                                                              'cataloguer_usd', round(d.cataloguer, 4),
                                                              'members_usd', round(d.members, 4),
                                                              'other_usd', round(greatest(d.total - greatest(d.author, 0) - d.cataloguer - d.members, 0), 4))
                                           order by d.day), '[]'::jsonb)
                 from (select (r.started_at at time zone 'utc')::date as day,
                              sum((r.stats->>'usd')::numeric) as total,
                              sum(case when jsonb_typeof(r.stats->'usd_summaries') = 'number'
                                       then (r.stats->>'usd_summaries')::numeric else 0 end) as cataloguer,
                              sum(case when jsonb_typeof(r.stats->'usd_members') = 'number'
                                       then (r.stats->>'usd_members')::numeric else 0 end) as members,
                              sum((case when jsonb_typeof(r.stats->('usd:' || coalesce(r.stats->>'writer_model', ''))) = 'number'
                                        then (r.stats->>('usd:' || (r.stats->>'writer_model')))::numeric else 0 end)
                                  - (case when r.stats->>'summary_model' = r.stats->>'writer_model'
                                               and jsonb_typeof(r.stats->'usd_summaries') = 'number'
                                          then (r.stats->>'usd_summaries')::numeric else 0 end)) as author
                       from workspace.curator_runs r
                       where r.started_at >= v_since and jsonb_typeof(r.stats->'usd') = 'number'
                       group by 1) d),
        'changes', (select coalesce(jsonb_agg(jsonb_build_object('at', l.changed_at, 'by', l.changed_by, 'setting', l.setting,
                                                                 'old', l.old_value, 'new', l.new_value) order by l.changed_at), '[]'::jsonb)
                    from workspace.pipeline_settings_log l where l.changed_at >= v_since));
end;
$$;


-- D. Find pages: the request table ---------------------------------------------------------

create table if not exists workspace.member_topic_finds (
    id                 uuid primary key default gen_random_uuid(),
    owner_principal_id uuid not null references workspace.principals (id) on delete cascade,
    topic              text not null references workspace.own_topics (slug) on delete cascade,
    requested_at       timestamptz not null default now(),
    started_at         timestamptz,
    finished_at        timestamptz,
    candidates         uuid[] not null default '{}',
    pages_read         integer not null default 0,
    pages_to_read      integer not null default 0,
    error              text
);
comment on table workspace.member_topic_finds is
    'One "Find pages for this topic" run (0117): the pages the writer thinks fit, kept here until the owner says yes. Nothing is filed by it.';
create unique index if not exists member_topic_finds_one_open
    on workspace.member_topic_finds (owner_principal_id) where finished_at is null;
alter table workspace.member_topic_finds enable row level security;
revoke all on workspace.member_topic_finds from public, anon, authenticated, service_role, kb_engine;
do $$
begin
    if exists (select 1 from pg_roles where rolname = 'kb_support') then
        revoke all on workspace.member_topic_finds from kb_support;
    end if;
end $$;

-- The most pages one find reads.
create or replace function workspace._find_cap()
returns integer language sql immutable as $$ select 300; $$;

-- The pages a find may read: the owner's live, not private, not Personal pages the owner has not said yes to
-- (waiting and writer-listed pages are included: the owner may say yes now).
create or replace function workspace._find_pages(p_owner uuid, p_slug text)
returns setof workspace.pages
language sql
stable
set search_path = workspace, pg_temp
as $$
    select p.* from workspace.pages p
    where p.owner_principal_id = p_owner and p.deleted_at is null and not p.private
      and not workspace._topics_personal(p.topics)
      and not (p_slug = any (p.share_topics))
      and not workspace._own_topic_yes(p.hand_topics, p.id, p_slug);
$$;

-- E. The bulk step: what a yes would do, and doing it ----------------------------------------------

-- Each requested page of this owner: ok (can be shared now), blocked (with the reason) or already shared.
create or replace function workspace._own_pages_check(p_owner uuid, p_slug text, p_ids uuid[])
returns table (id uuid, title text, drawer text, state text, reason text)
language sql
stable
set search_path = workspace, pg_temp
as $$
    select p.id, p.title, p.drawer,
           case when p_slug = any (p.share_topics) then 'already'
                when p.private or workspace._topics_personal(p.topics) then 'blocked'
                when jsonb_typeof(p.sources) = 'array' and jsonb_array_length(p.sources) > 0
                     and not (p_slug = any (workspace._page_share_topics_if(p.owner_principal_id, p.sources, false, p.hand_topics,
                                                                           workspace._page_source_ids(p.sources), p_slug)))
                    then 'blocked'
                else 'ok' end,
           case when p_slug = any (p.share_topics) then null
                when p.private then 'It is a private page.'
                when workspace._topics_personal(p.topics) then 'It is in a Personal topic.'
                when jsonb_typeof(p.sources) = 'array' and jsonb_array_length(p.sources) > 0
                     and not (p_slug = any (workspace._page_share_topics_if(p.owner_principal_id, p.sources, false, p.hand_topics,
                                                                           workspace._page_source_ids(p.sources), p_slug)))
                    then 'A source of this page is gone or is not yours, so it cannot be shared.'
                else null end
    from workspace.pages p
    where p.id = any (coalesce(p_ids, array[]::uuid[])) and p.owner_principal_id = p_owner and p.deleted_at is null
    order by p.title, p.id;
$$;

-- Pages that become readable as a side effect (they share a source item with a ticked page).
create or replace function workspace._own_pages_others(p_owner uuid, p_slug text, p_ids uuid[])
returns jsonb
language sql
stable
set search_path = workspace, pg_temp
as $$
    select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'title', o.title, 'drawer', o.drawer) order by o.title, o.id), '[]'::jsonb)
    from (select distinct (x->>'id')::uuid as id, x->>'title' as title, x->>'drawer' as drawer
          from workspace._own_pages_check(p_owner, p_slug, p_ids) c
          join workspace.pages p on p.id = c.id
          cross join lateral jsonb_array_elements(workspace._page_share_others(p, p_slug, workspace._page_share_items(p, p_slug))) x
          where c.state = 'ok'
            and not ((x->>'id')::uuid = any (coalesce(p_ids, array[]::uuid[])))) o;
$$;

create or replace function workspace.app_my_topic_pages_preview(p_email text, p_topic text, p_page_ids uuid[])
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._own_person(p_email);
    v_t   workspace.own_topics%rowtype := workspace._own_topic_of(v_who.id, p_topic);
begin
    if p_page_ids is null or cardinality(p_page_ids) > 200 then
        raise exception 'Put at most 200 pages in a topic at a time.' using errcode = '22023';
    end if;
    return jsonb_build_object(
        'topic', v_t.slug, 'name', v_t.name,
        'who', coalesce((select jsonb_agg(q.display_name order by lower(q.display_name), q.id)
                         from workspace.access_grants g join workspace.principals q on q.id = g.principal_id
                         where g.domain = v_t.slug and g.principal_id <> v_who.id and q.active), '[]'::jsonb),
        'ok', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'title', c.title, 'drawer', c.drawer)) from workspace._own_pages_check(v_who.id, v_t.slug, p_page_ids) c where c.state = 'ok'), '[]'::jsonb),
        'blocked', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'title', c.title, 'drawer', c.drawer, 'reason', c.reason)) from workspace._own_pages_check(v_who.id, v_t.slug, p_page_ids) c where c.state = 'blocked'), '[]'::jsonb),
        'already', (select count(*) from workspace._own_pages_check(v_who.id, v_t.slug, p_page_ids) c where c.state = 'already'),
        'others', workspace._own_pages_others(v_who.id, v_t.slug, p_page_ids));
end;
$$;

-- The owner's yes on one page that has source items: the 'yes' row first (so the fence lets the slug
-- stay), then the sources that do not carry the topic are tagged, then the page row is written again so
-- share_topics is computed once more. Also right for a 'waiting' page (every source already tagged).
create or replace function workspace._own_page_yes(p_who uuid, p_page workspace.pages, p_topic text)
returns void
language plpgsql
volatile
set search_path = workspace, pg_temp
as $$
declare
    v_item  record;
    v_after text[];
begin
    insert into workspace.own_topic_pages (topic, page_id, how) values (p_topic, p_page.id, 'yes')
    on conflict (topic, page_id) do update set how = 'yes';
    for v_item in
        select i.id, i.topics, i.source, i.source_id from workspace.source_items i
        where i.id = any (workspace._page_share_items(p_page, p_topic))
        order by i.id
        for update
    loop
        v_after := array(select distinct t from unnest(v_item.topics || p_topic) t order by 1);
        update workspace.source_items s set topics = v_after where s.id = v_item.id;
        insert into workspace.source_item_tag_audit
            (item_id, item_source, item_source_id, page_id, topic, actor, action, topics_before, topics_after)
        values (v_item.id, v_item.source, v_item.source_id, p_page.id, p_topic, p_who, 'share_via_tag', v_item.topics, v_after);
    end loop;
    update workspace.pages p set share_topics = p.share_topics where p.id = p_page.id;
    perform workspace._share_log_write('page_in', p_topic, null, p_page.id, p_who, null);
end;
$$;

-- The yes. Each ticked page that can be shared gets the owner's yes: a page with source items a 'yes' row
-- and tagged sources (pages.topics is NOT touched); a page with no source item a hand topic. Pages that
-- share a source item with a ticked page are NOT opened by this: the fence needs a yes per page, so they
-- show as waiting.
create or replace function workspace.app_my_topic_pages_apply(
    p_email text, p_topic text, p_page_ids uuid[], p_find uuid default null)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who    workspace.principals%rowtype := workspace._own_person(p_email);
    v_t      workspace.own_topics%rowtype := workspace._own_topic_of(v_who.id, p_topic);
    v_page   workspace.pages%rowtype;
    v_c      record;
    v_n      integer := 0;
    v_failed jsonb := '[]'::jsonb;
    v_already integer := 0;
begin
    if p_page_ids is null or cardinality(p_page_ids) > 200 then
        raise exception 'Put at most 200 pages in a topic at a time.' using errcode = '22023';
    end if;
    -- The topic lock first, then rows: the order every topic writer uses.
    perform pg_advisory_xact_lock(hashtext('kbe_topic_create'));
    for v_c in select * from workspace._own_pages_check(v_who.id, v_t.slug, p_page_ids) c order by c.id loop
        if v_c.state = 'already' then
            v_already := v_already + 1;
            continue;
        elsif v_c.state = 'blocked' then
            v_failed := v_failed || jsonb_build_object('id', v_c.id, 'title', v_c.title, 'reason', v_c.reason);
            continue;
        end if;
        begin
            select * into v_page from workspace.pages p where p.id = v_c.id for update;
            if jsonb_typeof(v_page.sources) = 'array' and jsonb_array_length(v_page.sources) > 0 then
                perform workspace._own_page_yes(v_who.id, v_page, v_t.slug);
            else
                if v_t.slug = any (v_page.topics) then
                    -- already filed there by something other than a hand act: make it the owner's hand topic
                    perform set_config('kbe.hand_topics', 'given', true);
                    update workspace.pages p set hand_topics = array(select distinct t from unnest(p.hand_topics || v_t.slug) t order by 1)
                    where p.id = v_page.id;
                else
                    perform set_config('kbe.hand_topics', 'on', true);
                    perform workspace._topic_page_set(v_page.id, array(select distinct t from unnest(v_page.topics || v_t.slug) t order by 1), v_who.id, true);
                end if;
                perform set_config('kbe.hand_topics', '', true);
                perform workspace._share_log_write('page_in', v_t.slug, null, v_page.id, v_who.id, null);
            end if;
            if not exists (select 1 from workspace.pages p where p.id = v_page.id and v_t.slug = any (p.share_topics)) then
                raise exception 'The page could not be shared in this topic.' using errcode = '22023';
            end if;
            v_n := v_n + 1;
        exception when others then
            perform set_config('kbe.hand_topics', '', true);
            v_failed := v_failed || jsonb_build_object('id', v_c.id, 'title', v_c.title, 'reason', sqlerrm);
        end;
    end loop;
    if p_find is not null then
        delete from workspace.member_topic_finds f where f.id = p_find and f.owner_principal_id = v_who.id;
    end if;
    return jsonb_build_object('changed', false, 'shared', v_n, 'already', v_already, 'failed', v_failed);
end;
$$;

-- F. Find pages: request, state, cancel ---------------------------------------------------------------

create or replace function workspace.app_my_topic_find_request(p_email text, p_topic text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._own_person(p_email);
    v_t   workspace.own_topics%rowtype := workspace._own_topic_of(v_who.id, p_topic);
    v_n   integer;
    v_id  uuid;
begin
    perform pg_advisory_xact_lock(hashtext('kbe_own_topic_find'), hashtext(v_who.id::text));
    if exists (select 1 from workspace.member_topic_finds f where f.owner_principal_id = v_who.id and f.finished_at is null) then
        raise exception 'A search for pages is already running.' using errcode = '22023';
    end if;
    delete from workspace.member_topic_finds f where f.owner_principal_id = v_who.id and f.topic = v_t.slug;
    select count(*) into v_n from workspace._find_pages(v_who.id, v_t.slug);
    v_n := least(v_n, workspace._find_cap());
    insert into workspace.member_topic_finds (owner_principal_id, topic, pages_to_read, finished_at)
    values (v_who.id, v_t.slug, v_n, case when v_n = 0 then now() end)
    returning id into v_id;
    return jsonb_build_object('find', v_id, 'pages_to_read', v_n);
end;
$$;

create or replace function workspace.app_my_topic_find_state(p_email text, p_topic text)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._own_person(p_email);
    v_t   workspace.own_topics%rowtype := workspace._own_topic_of(v_who.id, p_topic);
    v_f   workspace.member_topic_finds%rowtype;
begin
    select * into v_f from workspace.member_topic_finds f
    where f.owner_principal_id = v_who.id and f.topic = v_t.slug
    order by f.requested_at desc limit 1;
    if not found then
        return jsonb_build_object('status', 'none', 'topic', v_t.slug, 'name', v_t.name);
    end if;
    return jsonb_build_object(
        'status', case when v_f.finished_at is null then (case when v_f.started_at is null then 'waiting' else 'running' end)
                       when v_f.error is not null then 'error' else 'done' end,
        'topic', v_t.slug, 'name', v_t.name, 'find', v_f.id, 'error', v_f.error,
        'pages_read', v_f.pages_read, 'pages_to_read', v_f.pages_to_read,
        'rows', coalesce((
            select jsonb_agg(jsonb_build_object('id', p.id, 'title', p.title, 'drawer', p.drawer, 'updated_at', p.updated_at)
                             order by p.updated_at desc, p.id)
            from workspace.pages p
            where p.id = any (v_f.candidates) and p.owner_principal_id = v_who.id and p.deleted_at is null
              and not p.private and not (v_t.slug = any (p.share_topics))), '[]'::jsonb));
end;
$$;

create or replace function workspace.app_my_topic_find_cancel(p_email text, p_topic text)
returns boolean
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._own_person(p_email);
    v_t   workspace.own_topics%rowtype := workspace._own_topic_of(v_who.id, p_topic);
begin
    delete from workspace.member_topic_finds f where f.owner_principal_id = v_who.id and f.topic = v_t.slug;
    return found;
end;
$$;

-- G. The writer's side of a find (kb_engine only) ---------------------------------------------------

create or replace function workspace.curator_member_find_next()
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_f workspace.member_topic_finds%rowtype;
    v_t workspace.own_topics%rowtype;
begin
    select f.* into v_f from workspace.member_topic_finds f
    join workspace.principals o on o.id = f.owner_principal_id and o.active is true
         and o.role is distinct from 'viewer' and coalesce(o.kind, 'person') <> 'agent'
    where f.finished_at is null and (f.started_at is null or f.started_at < now() - interval '30 minutes')
    order by f.requested_at limit 1 for update of f skip locked;
    if not found then
        return null;
    end if;
    select * into v_t from workspace.own_topics o where o.slug = v_f.topic;
    update workspace.member_topic_finds f set started_at = now() where f.id = v_f.id;
    return jsonb_build_object('id', v_f.id, 'topic', v_t.slug, 'name', v_t.name, 'description', v_t.description,
                              'limit', greatest(v_f.pages_to_read - v_f.pages_read, 0));
end;
$$;

create or replace function workspace.curator_member_find_pages(p_find uuid, p_after uuid default null, p_limit integer default 25)
returns jsonb
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$
    select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'drawer', p.drawer, 'title', p.title,
                'description', coalesce(p.description, ''), 'text', workspace._topic_page_brief(p, 160)) order by p.id), '[]'::jsonb)
    from (select x.* from workspace.member_topic_finds f
          cross join lateral workspace._find_pages(f.owner_principal_id, f.topic) x
          where f.id = p_find and f.finished_at is null and (p_after is null or x.id > p_after)
          order by x.id
          limit greatest(1, least(coalesce(p_limit, 25), 25))) p;
$$;

create or replace function workspace.curator_member_find_finish(
    p_find uuid, p_ids uuid[], p_read integer, p_done boolean, p_error text default null)
returns void
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_f workspace.member_topic_finds%rowtype;
    v_keep uuid[];
begin
    select * into v_f from workspace.member_topic_finds f where f.id = p_find and f.finished_at is null for update;
    if not found then
        return;
    end if;
    v_keep := array(select x.id from workspace._find_pages(v_f.owner_principal_id, v_f.topic) x
                    where x.id = any (coalesce(p_ids, array[]::uuid[])));
    update workspace.member_topic_finds f
       set candidates = array(select distinct c from unnest(f.candidates || v_keep) c),
           pages_read = f.pages_read + greatest(coalesce(p_read, 0), 0),
           error = left(p_error, 300),
           finished_at = case when coalesce(p_done, false) or p_error is not null
                                   or f.pages_read + greatest(coalesce(p_read, 0), 0) >= f.pages_to_read then now() end,
           started_at = case when coalesce(p_done, false) or p_error is not null then f.started_at end
     where f.id = p_find;
end;
$$;

-- H. Grants ------------------------------------------------------------------------------------------

revoke all on function workspace._without_own_topics(text[]) from public, anon, authenticated;
revoke all on function workspace._own_topic_yes(text[], uuid, text) from public, anon, authenticated;
revoke all on function workspace._own_page_yes(uuid, workspace.pages, text) from public, anon, authenticated;
revoke all on function workspace._find_cap() from public, anon, authenticated;
revoke all on function workspace._find_pages(uuid, text) from public, anon, authenticated;
revoke all on function workspace._own_pages_check(uuid, text, uuid[]) from public, anon, authenticated;
revoke all on function workspace._own_pages_others(uuid, text, uuid[]) from public, anon, authenticated;
revoke all on function workspace._pages_own_topic_fence() from public, anon, authenticated;
revoke all on function workspace._pages_own_topic_after() from public, anon, authenticated;
revoke all on function workspace.app_my_topic_pages_preview(text, text, uuid[]) from public, anon, authenticated;
revoke all on function workspace.app_my_topic_pages_apply(text, text, uuid[], uuid) from public, anon, authenticated;
revoke all on function workspace.app_my_topic_find_request(text, text) from public, anon, authenticated;
revoke all on function workspace.app_my_topic_find_state(text, text) from public, anon, authenticated;
revoke all on function workspace.app_my_topic_find_cancel(text, text) from public, anon, authenticated;
revoke all on function workspace.curator_member_find_next() from public, anon, authenticated;
revoke all on function workspace.curator_member_find_pages(uuid, uuid, integer) from public, anon, authenticated;
revoke all on function workspace.curator_member_find_finish(uuid, uuid[], integer, boolean, text) from public, anon, authenticated;
grant execute on function workspace.app_my_topic_pages_preview(text, text, uuid[]) to kb_engine;
grant execute on function workspace.app_my_topic_pages_apply(text, text, uuid[], uuid) to kb_engine;
grant execute on function workspace.app_my_topic_find_request(text, text) to kb_engine;
grant execute on function workspace.app_my_topic_find_state(text, text) to kb_engine;
grant execute on function workspace.app_my_topic_find_cancel(text, text) to kb_engine;
grant execute on function workspace.curator_member_find_next() to kb_engine;
grant execute on function workspace.curator_member_find_pages(uuid, uuid, integer) to kb_engine;
grant execute on function workspace.curator_member_find_finish(uuid, uuid[], integer, boolean, text) to kb_engine;

-- VERIFY ---------------------------------------------------------------------------------------------
-- select count(*), how from workspace.own_topic_pages group by how;
--
-- ROLLBACK -------------------------------------------------------------------------------------------
-- Re-apply 0116 (_own_topic_pages, app_my_topics) and the earlier _curator_item_scope, _curator_item_auto,
-- _curator_reach (0089), curator_page_save (0110), _own_topic_pages and app_my_topics (0116), app_ledger (0104); then
-- drop trigger pages_share_topics_own_fence, pages_z_own_topic_after on workspace.pages;
-- drop the functions named above and the table workspace.member_topic_finds.

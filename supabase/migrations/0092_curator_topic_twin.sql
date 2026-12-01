-- 0092: a new page on a key the owner already has in another topic is
-- merged into it, made as its own per-topic page, or left to the owner.
--
-- Pages are unique on (owner, key, topics), so two live pages with one key
-- in different topics were allowed. Seen live: a session note sent twice
-- (version 1, then 2). Version 1 made a decision page, filed under an
-- owner-only topic; version 2 was filed personal, the curator could not
-- see the first page (other topics are out of its reach) and made a second
-- page with the same key under Personal. 0091 covers only a private item
-- next to a shared page.
--
-- A separate per-topic page never widens who reads content: it holds only
-- the new item's content, in the new item's topics. Only a MERGE can. So
-- now, when the curator makes a NEW page (curator_page_save with no
-- expected hash) and the owner has no live page on the key in these
-- topics but has one in other topics (_topic_twin_decide):
--   merge     neither side tagged (the page has no source item with rule
--             topics and is not hand-written or imported; the new item has
--             no rule topics), both owner-only (_page_owner_only), and the
--             merge takes no Personal topic off the page: refused with
--             KBT01, HINT the page's id. The curator redoes the write as an
--             UPDATE of that page (the new sections are added to its body;
--             nothing old is lost) and saves it with
--             curator_topic_twin_merge, which moves it to the new item's
--             topics: Personal stays; otherwise the new item's topics; an
--             auto-filed business item keeps the page's topics.
--   separate  either side tagged (_page_tagged, or the item's rule topics):
--             the per-topic page is made, as before 0092 (the CRM case:
--             acme.com under two source tags). Content never crosses the
--             source-tag boundary through a merge, either way.
--   review    anything else (or several pages, not all 'separate'):
--             refused with KBT02. The curator sends it to review
--             (curator_reviews, proposal.reason_code 'topic_twin') and makes
--             no twin; once the owner approves, the page is made as
--             proposed (_topic_twin_approved reads the code, never the
--             text). A review approved before 0092 that meets KBT02 is put
--             back to pending with the code (curator_review_retwin), in
--             place, so it is never lost.
-- The topic lock (hashtext('kbe_topic_create')) is taken before the check
-- and the insert, and before any page row lock (the order every topic
-- writer uses), so two creates of one key are decided one after the other.
--
-- curator_page_save (as 0090, plus the check above) and curator_review_add
-- (as 0053, plus: a topic_twin ask updates a code-less ask for the same
-- item and key in place, never a second ask) are redefined; the rest is new. Safe to run twice.

-- Does any of these topics belong to the Personal topic?
create or replace function workspace._topics_personal(p_topics text[])
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select exists (select 1 from workspace.topic_catalogue c
                   where c.personal and c.slug = any (coalesce(p_topics, array[]::text[])));
$$;

-- The topics a merged page takes: rule topics win, then personal over
-- non-personal; an untopiced new page keeps the page's own.
create or replace function workspace._topic_twin_topics(
    p_page_topics text[], p_new_topics text[], p_rule boolean, p_pending boolean
)
returns text[]
language sql
stable
set search_path = workspace, pg_temp
as $$
    select case
        when p_pending then p_page_topics
        when p_rule then p_new_topics
        when workspace._topics_personal(p_page_topics) and not workspace._topics_personal(p_new_topics) then p_page_topics
        else p_new_topics end;
$$;

-- Has the owner approved making this item's page despite the twin? Read
-- from the review's reason code, never its text.
create or replace function workspace._topic_twin_approved(p_item_id uuid, p_key text)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select exists (select 1 from workspace.curator_reviews r
                   where r.item_id = p_item_id and r.page_key = p_key and r.kind = 'new_page'
                     and r.status = 'approved' and r.proposal->>'reason_code' = 'topic_twin');
$$;

-- The page's topics that a decision put there, never to be taken off by a
-- merge: a topic one of its source items had by source rule, and the
-- Personal topic. A topicked page with no source item at all (written by
-- hand or imported) counts all its topics as decided.
create or replace function workspace._page_decided_topics(p_page workspace.pages)
returns text[]
language sql
stable
set search_path = workspace, pg_temp
as $$
    with src as (
        select i.topics
        from jsonb_array_elements(case when jsonb_typeof(p_page.sources) = 'array' then p_page.sources else '[]'::jsonb end) s
        join workspace.source_items i
          on i.id = case when s->>'item' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                         then (s->>'item')::uuid end
    )
    select case when not exists (select 1 from src) then coalesce(p_page.topics, array[]::text[])
           else array(select t from unnest(p_page.topics) t
                      where exists (select 1 from src where t = any (src.topics))
                         or workspace._topics_personal(array[t])
                      order by 1) end;
$$;

-- Is the page's content on the tagged side of the source-tag boundary? A
-- source item of it had rule topics, or it has no source item at all
-- (written by hand or imported: its topics, even none, are a decision).
create or replace function workspace._page_tagged(p_page workspace.pages)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    with src as (
        select i.topics
        from jsonb_array_elements(case when jsonb_typeof(p_page.sources) = 'array' then p_page.sources else '[]'::jsonb end) s
        join workspace.source_items i
          on i.id = case when s->>'item' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                         then (s->>'item')::uuid end
    )
    select not exists (select 1 from src) or exists (select 1 from src where cardinality(src.topics) > 0);
$$;

-- What to do with a new page on a key this one page already holds in
-- other topics (the new item's topics, whether its page waits untopiced,
-- whether they are rule topics). Content never crosses the source-tag
-- boundary through a merge, either way:
--   'merge'     page and new item both untagged (no rule topics; an auto
--               Personal filing counts as untagged), both owner-only, and
--               the merge takes no decided topic (Personal) off the page
--   'separate'  either side tagged (the page by _page_tagged, the item by
--               rule topics): two pages, each with its own content. A
--               separate page never widens: it holds only the new content,
--               in the new item's topics
--   'review'    anything else (both untagged but someone else reads one
--               side): the owner decides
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
        when workspace._page_owner_only(p_page.topics, p_page.private)
             and workspace._page_owner_only(p_new, workspace._curator_item_private(p_item_id))
             and not exists (select 1 from unnest(p_page.topics) t
                             where not (t = any (d.target)) and t = any (d.decided))
            then 'merge'
        else 'review' end
    from d;
$$;

-- For a new page on a key the owner has in other topics: nothing when the
-- page may be made ('separate', or the owner approved it), else KBT01
-- (HINT: the page's id) when the curator may merge into it, KBT02 when the
-- owner decides. The topic lock is taken first, so two creates of one key
-- in different topics are decided one after the other.
create or replace function workspace._curator_topic_twin_check(
    p_item_id uuid, p_owner uuid, p_key text, p_topics text[], p_pending boolean
)
returns void
language plpgsql
volatile
set search_path = workspace, pg_temp
as $$
declare
    v_twins workspace.pages[];
    v_rule  boolean := coalesce((select cardinality(s.topics) > 0 from workspace.source_items s where s.id = p_item_id), false);
    v_ways  text[];
begin
    perform pg_advisory_xact_lock(hashtext('kbe_topic_create'));
    if exists (select 1 from workspace.pages p
               where p.owner_principal_id = p_owner and p.key = p_key and p.deleted_at is null
                 and p.topics = p_topics)
       or workspace._topic_twin_approved(p_item_id, p_key) then
        return;
    end if;
    v_twins := array(select p from workspace.pages p
                     where p.owner_principal_id = p_owner and p.key = p_key and p.deleted_at is null
                       and p.topics <> p_topics
                     order by p.id for share);
    if cardinality(v_twins) = 0 then
        return;
    end if;
    v_ways := array(select workspace._topic_twin_decide(p_item_id, t, p_topics, p_pending, v_rule) from unnest(v_twins) t);
    if 'separate' = all (v_ways) then
        return;
    end if;
    if cardinality(v_twins) = 1 and v_ways[1] = 'merge' then
        raise exception 'the same page exists in another topic, only the owner reads both: update that page'
            using errcode = 'KBT01', hint = v_twins[1].id::text;
    end if;
    raise exception 'the same page exists in another topic; merging could let more people read it, so the owner decides'
        using errcode = 'KBT02';
end;
$$;

-- A review the owner approved before 0092 that now meets a twin (KBT02):
-- back to pending, with the twin reason code and sentence, so the owner
-- sees it again and their next yes makes the page. Never left stale. The
-- row is updated in place (no second row an ON CONFLICT could drop).
create or replace function workspace.curator_review_retwin(p_id uuid, p_reason text)
returns boolean
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
begin
    update workspace.curator_reviews r
       set status = 'pending', decided_at = null, decided_by = null, error = null,
           proposal = r.proposal || jsonb_build_object('reason_code', 'topic_twin'),
           reasons = case when p_reason = any (r.reasons) or coalesce(btrim(p_reason), '') = '' then r.reasons
                          else r.reasons || p_reason end
     where r.id = p_id and r.kind = 'new_page' and r.status = 'approved';
    return found;
end;
$$;

-- The topics an item's new content goes to, as curator_page_save files a
-- new page: the item's topics, or none (waiting) for an auto-filed
-- business item; and whether they are rule topics.
create or replace function workspace._curator_item_new_topics(p_item_id uuid, p_allowed text[])
returns table (topics text[], pending boolean, rule boolean)
language sql
stable
set search_path = workspace, pg_temp
as $$
    select case when w.pending then array[]::text[] else coalesce(p_allowed, array[]::text[]) end, w.pending, w.rule
    from (select cardinality(s.topics) > 0 as rule,
                 cardinality(s.topics) = 0 and workspace._curator_item_auto(p_item_id)
                 and coalesce(s.auto_personal, 'whole') in ('none', 'mixed')
                 and not workspace._topics_personal(p_allowed) as pending
          from workspace.source_items s where s.id = p_item_id) w;
$$;

-- The owner-only page a KBT01 named, for the curator to update: only the
-- item owner's live, owner-only page (the candidates' columns).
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
      and workspace._page_owner_only(p.topics, p.private);
end;
$$;

-- Save the curator's update of that page (the page read with
-- curator_topic_twin_page; p_expected_hash its content_hash) and move it to
-- the new item's topics. Refused (22023) when either side is no longer
-- owner-only or the page changed: the curator then sends it to review.
create or replace function workspace.curator_topic_twin_merge(
    p_item_id uuid, p_page_id uuid, p_page jsonb, p_expected_hash text
)
returns table (id uuid, key text, content_hash text, created boolean, changed boolean, updated_at timestamptz)
language plpgsql
volatile
security definer
set search_path = workspace, public, pg_temp
as $$
#variable_conflict use_column
declare
    v_owner   uuid;
    v_allowed text[];
    v_new     record;
    v_page    workspace.pages%rowtype;
    v_topics  text[];
    v_private boolean := workspace._curator_item_private(p_item_id);
    v_saved   record;
begin
    select sc.owner_id, sc.allowed into v_owner, v_allowed from workspace._curator_item_scope(p_item_id) sc;
    select * into v_new from workspace._curator_item_new_topics(p_item_id, v_allowed);
    perform pg_advisory_xact_lock(hashtext('kbe_topic_create'));
    select * into v_page from workspace.pages p
    where p.id = p_page_id and p.owner_principal_id = v_owner and p.deleted_at is null
    for update;
    if not found or lower(btrim(coalesce(p_page->>'key', ''))) <> v_page.key then
        raise exception 'no such page to update' using errcode = '22023';
    end if;
    if p_expected_hash is distinct from v_page.content_hash then
        raise exception 'the page has changed since it was read; read it again' using errcode = '22023';
    end if;
    if workspace._topic_twin_decide(p_item_id, v_page, v_new.topics, v_new.pending, v_new.rule) <> 'merge' then
        raise exception 'the same page exists in another topic; merging could let more people read it, so the owner decides'
            using errcode = '22023';
    end if;
    v_topics := workspace._topic_twin_topics(v_page.topics, v_new.topics, v_new.rule, v_new.pending);
    if workspace._topic_page_set(v_page.id, v_topics, v_owner, true) then
        update workspace.pages p set topics_tries = 0, topics_retry_at = null where p.id = v_page.id
        returning * into v_page;
    end if;
    select * into v_saved from workspace._page_save_as(v_owner, v_topics,
        p_page || jsonb_build_object('topics', to_jsonb(v_topics)), v_page.content_hash, true);
    -- A page written from a private item is private (as curator_page_save).
    if v_private then
        update workspace.pages p set private = true where p.id = v_saved.id and not p.private;
    end if;
    return query select v_saved.id, v_saved.key, v_saved.content_hash, v_saved.created, v_saved.changed, v_saved.updated_at;
end;
$$;

-- As in 0053, plus: a topic_twin review (proposal.reason_code) never makes
-- a second ask. When a review for the same item, key and kind is already
-- pending or approved without the code (made before 0092, or for another
-- reason), THAT row is updated in place: the twin proposal and code, the
-- new reasons added to the old ones, back to pending for the owner's yes. A row that already has the
-- code is left as it is (null, as before).
create or replace function workspace.curator_review_add(
    p_item_id   uuid,
    p_page_id   uuid,
    p_page_key  text,
    p_kind      text,
    p_reasons   text[],
    p_proposal  jsonb,
    p_base_hash text
)
returns uuid
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_owner uuid;
    v_id    uuid;
begin
    select sc.owner_id into v_owner from workspace._curator_item_scope(p_item_id) sc;
    if p_page_id is not null and not exists (
        select 1 from workspace.pages p where p.id = p_page_id and p.owner_principal_id = v_owner) then
        raise exception 'that page is not the item owner''s' using errcode = '22023';
    end if;
    if p_proposal->>'reason_code' = 'topic_twin' then
        update workspace.curator_reviews r
           set proposal = p_proposal,
               reasons = r.reasons || array(select x from unnest(coalesce(p_reasons, array[]::text[])) x
                                            where not (x = any (r.reasons))),
               page_id = p_page_id, base_hash = p_base_hash, status = 'pending',
               decided_at = null, decided_by = null, error = null
         where r.item_id = p_item_id and r.page_key = lower(btrim(p_page_key)) and r.kind = p_kind
           and r.status in ('pending', 'approved')
           and r.proposal->>'reason_code' is distinct from 'topic_twin'
        returning r.id into v_id;
        if v_id is not null then
            return v_id;
        end if;
    end if;
    insert into workspace.curator_reviews
        (owner_principal_id, item_id, page_id, page_key, kind, reasons, proposal, base_hash)
    values (v_owner, p_item_id, p_page_id, lower(btrim(p_page_key)), p_kind,
            coalesce(p_reasons, array[]::text[]), p_proposal, p_base_hash)
    on conflict (item_id, page_key, kind) where status in ('pending', 'approved') do nothing
    returning id into v_id;
    return v_id;
end;
$$;

-- As in 0090, plus the twin check before a new page is made.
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
          and not workspace._page_owner_only(p.topics, p.private)) then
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

revoke all on function workspace._topics_personal(text[]) from public;
revoke all on function workspace._topics_personal(text[]) from anon, authenticated;
revoke all on function workspace._topic_twin_topics(text[], text[], boolean, boolean) from public;
revoke all on function workspace._topic_twin_topics(text[], text[], boolean, boolean) from anon, authenticated;
revoke all on function workspace._topic_twin_approved(uuid, text) from public;
revoke all on function workspace._topic_twin_approved(uuid, text) from anon, authenticated;
revoke all on function workspace._curator_topic_twin_check(uuid, uuid, text, text[], boolean) from public;
revoke all on function workspace._curator_topic_twin_check(uuid, uuid, text, text[], boolean) from anon, authenticated;
revoke all on function workspace._page_decided_topics(workspace.pages) from public;
revoke all on function workspace._page_decided_topics(workspace.pages) from anon, authenticated;
revoke all on function workspace._page_tagged(workspace.pages) from public;
revoke all on function workspace._page_tagged(workspace.pages) from anon, authenticated;
revoke all on function workspace._topic_twin_decide(uuid, workspace.pages, text[], boolean, boolean) from public;
revoke all on function workspace._topic_twin_decide(uuid, workspace.pages, text[], boolean, boolean) from anon, authenticated;
revoke all on function workspace.curator_review_retwin(uuid, text) from public;
revoke all on function workspace.curator_review_retwin(uuid, text) from anon, authenticated;
grant execute on function workspace.curator_review_retwin(uuid, text) to kb_engine;
revoke all on function workspace._curator_item_new_topics(uuid, text[]) from public;
revoke all on function workspace._curator_item_new_topics(uuid, text[]) from anon, authenticated;
revoke all on function workspace.curator_topic_twin_page(uuid, uuid) from public;
revoke all on function workspace.curator_topic_twin_page(uuid, uuid) from anon, authenticated;
grant execute on function workspace.curator_topic_twin_page(uuid, uuid) to kb_engine;
revoke all on function workspace.curator_topic_twin_merge(uuid, uuid, jsonb, text) from public;
revoke all on function workspace.curator_topic_twin_merge(uuid, uuid, jsonb, text) from anon, authenticated;
grant execute on function workspace.curator_topic_twin_merge(uuid, uuid, jsonb, text) to kb_engine;
revoke all on function workspace.curator_review_add(uuid, uuid, text, text, text[], jsonb, text) from public;
revoke all on function workspace.curator_review_add(uuid, uuid, text, text, text[], jsonb, text) from anon, authenticated;
grant execute on function workspace.curator_review_add(uuid, uuid, text, text, text[], jsonb, text) to kb_engine;
revoke all on function workspace.curator_page_save(uuid, jsonb, text) from public;
revoke all on function workspace.curator_page_save(uuid, jsonb, text) from anon, authenticated;
grant execute on function workspace.curator_page_save(uuid, jsonb, text) to kb_engine;

-- ROLLBACK: re-apply the curator_page_save of 0090 and the
-- curator_review_add of 0053, then
-- drop function workspace.curator_topic_twin_merge(uuid, uuid, jsonb, text),
--      workspace.curator_topic_twin_page(uuid, uuid),
--      workspace._curator_item_new_topics(uuid, text[]),
--      workspace.curator_review_retwin(uuid, text),
--      workspace._curator_topic_twin_check(uuid, uuid, text, text[], boolean),
--      workspace._topic_twin_decide(uuid, workspace.pages, text[], boolean, boolean),
--      workspace._page_decided_topics(workspace.pages),
--      workspace._page_tagged(workspace.pages),
--      workspace._topic_twin_approved(uuid, text),
--      workspace._topic_twin_topics(text[], text[], boolean, boolean),
--      workspace._topics_personal(text[]);

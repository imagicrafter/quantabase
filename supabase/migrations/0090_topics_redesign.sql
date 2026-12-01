-- 0090_topics_redesign.sql
--
-- Automatic topics that work. On a live Engine 0089 left most pages with no
-- topic: a new topic was made only when 3 asks shared the exact normalised
-- name (they rarely do), and a page that got no topic was marked filed and
-- never looked at again. Pages also inherited their item's topics, so a
-- page about one thing could land in a topic about another.
--
-- Supersedes the unmerged 0090_topic_proposers_filed (PR #86): its "no topic
-- decided means not filed", its lock order and its one-time second chance
-- are kept here; its early-asker filing is not needed, because the curator
-- no longer asks for new topics by name (the asks path of 0089 stays for
-- old callers and its tests).
--
-- HOW PAGES ARE FILED NOW (engine/src/curator/topic-*.ts; this file decides
-- what is safe)
--   * Every page is filed by its OWN title and summary, by meaning, against
--     the existing topics (the cheap model; curator_page_file). 0..2 topics.
--   * A page that fits no topic is NOT marked filed. It is tried again
--     after 1, 2, 4, 8, 16 then 30 days (pages.topics_tries,
--     topics_retry_at; _topic_retry_after); after 8 tries it waits until
--     the catalogue changes. Any new or renamed topic makes every waiting
--     page due again (trigger topic_catalogue_retry).
--   * A new page from an auto-filed BUSINESS item may be saved untopiced
--     (topics_pending in the page JSON: curator_page_save) and is then
--     filed on its own, the same run. Untopiced means owner-only, so this
--     only ever narrows who sees a page. Without the flag the 0089 rule
--     holds (exactly the item's topics); a personal item or an item with
--     rule topics never uses it.
--   * A new topic is made only when enough unfiled pages (curator_settings.
--     topic_min_pages, default 3) share a theme no topic covers
--     (curator_topic_create): the curator's model names the theme and lists
--     the pages; this file checks them. Never from a private page, a page
--     built from a personal item, a page already filed, or another
--     person's page. The pages are locked and re-checked before they are
--     filed, so an owner's move made meanwhile wins (app_topic_page_move now
--     takes the topic lock too). A name that is the same as a topic's
--     (loosely: case, plurals, "&") files under that topic. A name only
--     LIKE a business topic's (one's words all inside the other's, "CRM"
--     and "Client CRM": _topic_same) makes and files nothing ('similar'),
--     since that topic may be shared. A deleted name never returns, nor a
--     shorter name inside it; a longer one is a new theme. Synonyms
--     ("Hiring", "Recruiting") are not caught here; the model is told never
--     to overlap a topic. At most 15 curator topics; never a personal topic.
--   * An item whose filing call failed or was unusable is not filed and is
--     retried with the same backoff (curator_item_file_later, _due); its
--     new pages stay untopiced (owner-only) and are not filed until it has
--     an answer (_page_awaits_item). After 8 tries an item is stuck: the
--     Topics screen counts and lists it (app_topic_catalogue,
--     app_topic_items_stuck), and "Try again" starts it over
--     (app_topic_item_retry). An item that gets rule topics stops waiting,
--     and waits again if they are removed before it was ever filed
--     (trigger source_items_rule_topics_end_wait). A new topic is sensitive and granted to nobody
--     (0089): the owner alone sees its pages until they share it.
--   * The gap pass (curator_topic_gap_claim) offers the unfit pages to the
--     model at most once every 20 hours, when there are enough of them.
--   * The catalogue the model reads weighs each topic (curator_topic_
--     catalogue): log(1 + pages) + 2 when the owner kept it (made it,
--     renamed it, moved or merged pages into it, or shared it). The mark is
--     kept on the topic (topic_catalogue.owner_kept), so a rename keeps it.
--   * Pages a failed model call read count one try (curator_page_retry_
--     later), so one bad batch never blocks the rest.
--
-- NO GUESSING "PERSONAL"
--   0089 read any personal answer but "none" and "mixed" as "whole". Now
--   the answer is trimmed and lower-cased and only an explicit none, whole
--   or mixed files anything (curator_item_file, curator_page_file). An
--   unclear item is recorded auto_personal 'unclear' and not filed: its
--   pages are treated as personal (_page_from_personal_item), so they only
--   ever go under Personal, never count toward a new topic and never feed
--   the taxonomy. An unclear page answer leaves the page waiting for its
--   retry. The model is still told to answer "whole" when unsure.
--
-- THE ONE-TIME RE-FILE
--   This file gives pages filed with no topic a second chance (as PR #86:
--   topics_filed_at cleared; only the owner's live untopiced pages that
--   never had a topic, with no move correction on their title, not emptied
--   by a topic delete, and no other live page on their key). When unsure, a
--   page is not re-filed. Nothing is filed until the owner asks on the
--   Topics screen. They can ask for a dry run first (topic_backfill_
--   requests.dry_run): the curator reads the pages, proposes themes and
--   writes the planned assignments to the request's plan, changing nothing.
--   A live request right after it (within 7 days) starts from that plan:
--   the same themes and decisions; only pages new or changed since are
--   decided again, and the run says how many.
--   topic_refile_preview() gives the counts without any model call.
--
-- Safe to run twice.

-- ── columns ─────────────────────────────────────────────────────────────────

alter table workspace.pages
    add column if not exists topics_tries    smallint    not null default 0,
    add column if not exists topics_retry_at timestamptz;

comment on column workspace.pages.topics_retry_at is
    'When the curator may try to file this untopiced page again (0090). Null: never tried, or filed. infinity: stopped until the catalogue changes.';

create index if not exists pages_topics_retry
    on workspace.pages (topics_retry_at)
    where topics_filed_at is null and deleted_at is null and topics_retry_at is not null;

-- An item whose filing call failed or was unusable waits for a retry (N-c):
-- not filed, and its new pages are not filed either until it has an answer.
alter table workspace.source_items
    add column if not exists auto_file_tries    smallint    not null default 0,
    add column if not exists auto_file_retry_at timestamptz;

alter table workspace.curator_settings
    add column if not exists topic_min_pages integer not null default 3,
    add column if not exists topic_gap_at    timestamptz;

do $$
begin
    if not exists (select 1 from pg_constraint where conname = 'curator_settings_topic_min_pages') then
        alter table workspace.curator_settings
            add constraint curator_settings_topic_min_pages check (topic_min_pages between 2 and 20);
    end if;
end $$;

alter table workspace.topic_catalogue
    add column if not exists owner_kept boolean not null default false;

comment on column workspace.topic_catalogue.owner_kept is
    'The owner renamed it, or moved or merged pages into it (0090): it weighs more. Kept by slug, so a rename keeps it.';

alter table workspace.topic_backfill_requests
    add column if not exists dry_run boolean not null default false,
    add column if not exists plan    jsonb;

-- ── helpers (no grants) ─────────────────────────────────────────────────────

-- When an unfit page may be tried again after its p_tries-th try: 1, 2, 4,
-- 8, 16, then 30 days; after 8 tries only when the catalogue changes.
create or replace function workspace._topic_retry_after(p_tries integer)
returns timestamptz
language sql
stable
set search_path = workspace, pg_temp
as $$
    select case when coalesce(p_tries, 0) >= 8 then 'infinity'::timestamptz
                else now() + make_interval(days => least(power(2, greatest(coalesce(p_tries, 1), 1) - 1)::integer, 30)) end;
$$;

-- Is a page built from an item filed as personal, or whose personal answer
-- was unclear (0090: 'unclear' is treated as 'whole', never as business)?
create or replace function workspace._page_from_personal_item(p_sources jsonb)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select jsonb_typeof(p_sources) = 'array' and exists (
        select 1 from jsonb_array_elements(p_sources) s
        join workspace.source_items i
          on i.id = case when s->>'item' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                         then (s->>'item')::uuid end
        where i.auto_personal in ('whole', 'unclear'));
$$;

-- Is a page built from an item whose filing failed and waits for a retry
-- (N-c)? Such a page is not filed until the item has an answer.
create or replace function workspace._page_awaits_item(p_sources jsonb)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select jsonb_typeof(p_sources) = 'array' and exists (
        select 1 from jsonb_array_elements(p_sources) s
        join workspace.source_items i
          on i.id = case when s->>'item' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                         then (s->>'item')::uuid end
        where i.auto_file_retry_at is not null and i.auto_filed_at is null and i.deleted_at is null
          and cardinality(i.topics) = 0);
$$;

-- An item that gets rule topics is no longer waiting for its filing: rule
-- topics always win, so the wait ends and its pages are not held (N1). If
-- the rule topics are removed again from an item never filed (no
-- auto_filed_at, no recorded answer), the wait comes back at once, so the
-- item pass files it before any of its pages can be filed.
create or replace function workspace._item_rule_topics_end_wait()
returns trigger
language plpgsql
set search_path = workspace, pg_temp
as $$
begin
    if cardinality(new.topics) > 0 and (new.auto_file_retry_at is not null or new.auto_file_tries > 0) then
        new.auto_file_retry_at := null;
        new.auto_file_tries := 0;
    elsif cardinality(new.topics) = 0 and cardinality(coalesce(old.topics, array[]::text[])) > 0
          and new.auto_filed_at is null and new.auto_personal is null and new.deleted_at is null
          and new.owner_principal_id = workspace._topic_owner() then
        new.auto_file_retry_at := now();
        new.auto_file_tries := 0;
    end if;
    return new;
end;
$$;

drop trigger if exists source_items_rule_topics_end_wait on workspace.source_items;
create trigger source_items_rule_topics_end_wait
    before update of topics on workspace.source_items
    for each row
    execute function workspace._item_rule_topics_end_wait();

-- May this page help make, or be filed by, a new business topic? The
-- owner's live untopiced page, not filed, not private, not personal.
create or replace function workspace._topic_gap_page(p workspace.pages)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select p.owner_principal_id = workspace._topic_owner() and p.deleted_at is null
       and cardinality(p.topics) = 0 and p.topics_filed_at is null and not p.private
       and not workspace._page_from_personal_item(p.sources)
       and not workspace._page_awaits_item(p.sources);
$$;

-- The short text the filing model reads for one page: its summary, else
-- its description, else the start of its body.
create or replace function workspace._topic_page_brief(p workspace.pages, p_chars integer)
returns text
language sql
stable
set search_path = workspace, pg_temp
as $$
    select left(regexp_replace(coalesce(nullif(btrim(p.distillation), ''), nullif(btrim(p.description), ''),
                                        regexp_replace(p.body, '^#[^\n]*\n', '')), '\s+', ' ', 'g'), p_chars);
$$;

-- The words of a loose topic name that carry meaning (stop words left out).
create or replace function workspace._topic_words(p_norm text)
returns text[]
language sql
immutable
set search_path = workspace, pg_temp
as $$
    select coalesce(array_agg(distinct w order by w), array[]::text[])
    from unnest(regexp_split_to_array(coalesce(p_norm, ''), ' ')) w
    where w <> '' and w not in ('a', 'an', 'and', 'the', 'of', 'for', 'to', 'in', 'on', 'with', 'by', 'at', 'or');
$$;

-- Are two loose names the same topic: equal, or one's words all inside the
-- other's ("Acme" and "Acme Plumbing")? Synonyms ("Hiring", "Recruiting")
-- are not caught here; the model is told never to overlap a topic.
create or replace function workspace._topic_same(p_a text, p_b text)
returns boolean
language sql
immutable
set search_path = workspace, pg_temp
as $$
    select p_a = p_b or (cardinality(workspace._topic_words(p_a)) > 0 and cardinality(workspace._topic_words(p_b)) > 0
        and (workspace._topic_words(p_a) <@ workspace._topic_words(p_b) or workspace._topic_words(p_b) <@ workspace._topic_words(p_a)));
$$;

-- ── a new or renamed topic: the waiting pages are due again ────────────────

-- Only a new topic or a new name (not a description edit) makes the
-- waiting pages due again, those that gave up after 8 tries included.
create or replace function workspace._topic_catalogue_retry()
returns trigger
language plpgsql
set search_path = workspace, pg_temp
as $$
begin
    update workspace.pages p set topics_retry_at = now()
    where p.owner_principal_id = workspace._topic_owner()
      and p.deleted_at is null and cardinality(p.topics) = 0 and p.topics_filed_at is null
      and p.topics_tries > 0 and p.topics_retry_at > now();
    return null;
end;
$$;

drop trigger if exists topic_catalogue_retry on workspace.topic_catalogue;
create trigger topic_catalogue_retry
    after insert or update of name on workspace.topic_catalogue
    for each row
    execute function workspace._topic_catalogue_retry();

-- ── curator_page_file: no topic decided means not filed ────────────────────

-- As in 0089, plus:
--   * the topic lock before any row lock (the order curator_topic_create
--     and _topic_decide use), so two filings never deadlock;
--   * when no topic is decided the page is NOT marked filed: it is tried
--     again later (_topic_retry_after). An unclear personal answer (not
--     none, whole or mixed, trimmed, any case) decides no topic. A refusal (another page on its key
--     already has those topics) is still marked filed, for the owner.
create or replace function workspace.curator_page_file(
    p_page_id  uuid,
    p_topics   text[],
    p_personal text,
    p_new      jsonb default null
)
returns boolean
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_page   workspace.pages%rowtype;
    v_topics text[];
    v_mode   text := lower(btrim(coalesce(p_personal, '')));
begin
    perform pg_advisory_xact_lock(hashtext('kbe_topic_create'));
    select * into v_page from workspace.pages p
    where p.id = p_page_id and p.deleted_at is null
      and p.owner_principal_id = workspace._topic_owner()
    for update;
    if not found or cardinality(v_page.topics) > 0 or v_page.topics_filed_at is not null then
        return false;
    end if;
    -- Its item's filing failed and waits for a retry (N-c): left as it is.
    if workspace._page_awaits_item(v_page.sources) then
        return false;
    end if;
    -- Built from an item filed as personal: personal topics only.
    if workspace._page_from_personal_item(v_page.sources) then
        v_mode := 'whole';
    end if;
    -- An unclear personal answer files nothing (0090): one try, retried later.
    if v_mode in ('none', 'whole', 'mixed') then
        v_topics := workspace._topic_decide(p_page_id, p_topics, v_mode, p_new);
    else
        v_topics := array[]::text[];
    end if;
    if cardinality(v_topics) = 0 then
        update workspace.pages p
           set topics_tries = least(p.topics_tries + 1, 100),
               topics_retry_at = workspace._topic_retry_after(p.topics_tries + 1)
         where p.id = p_page_id;
        return false;
    end if;
    begin
        if workspace._topic_page_set(p_page_id, v_topics, v_page.owner_principal_id, true) then
            update workspace.pages p set topics_tries = 0, topics_retry_at = null where p.id = p_page_id;
            return true;
        end if;
        return false;
    exception when sqlstate '22023' then
        -- Another page on this key already has those topics: left unfiled
        -- for the owner (the Topics screen), and not offered again.
        update workspace.pages p set topics_filed_at = now(), topics_retry_at = null where p.id = p_page_id;
        return false;
    end;
end;
$$;

-- ── the pages a filing pass reads ───────────────────────────────────────────

-- The owner's untopiced pages not filed, by id after p_after (a cursor, so
-- a dry run that writes nothing still moves on):
--   'all'  every one not waiting on a retry (the owner's filing request);
--   'due'  only those whose retry time has come (the automatic pass: new
--          pages from auto-filed items, and unfit pages). Pages from before
--          0089 have no retry time: they wait for the owner's request.
-- Never the whole body.
create or replace function workspace.curator_topic_pages(p_limit integer, p_mode text, p_after uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
begin
    if p_mode is null or p_mode not in ('all', 'due') then
        raise exception 'mode must be all or due' using errcode = '22023';
    end if;
    return (
        select coalesce(jsonb_agg(jsonb_build_object(
            'id', p.id, 'drawer', p.drawer, 'title', p.title, 'private', p.private, 'hash', p.content_hash,
            'description', coalesce(p.description, ''), 'text', workspace._topic_page_brief(p, 400))
            order by p.id), '[]'::jsonb)
        from (select * from workspace.pages p
              where p.owner_principal_id = workspace._topic_owner()
                and p.deleted_at is null and cardinality(p.topics) = 0 and p.topics_filed_at is null
                and not workspace._page_awaits_item(p.sources)
                and (p_after is null or p.id > p_after)
                and case when p_mode = 'due' then p.topics_retry_at <= now()
                         else p.topics_retry_at is null or p.topics_retry_at <= now() end
              order by p.id
              limit greatest(1, least(coalesce(p_limit, 25), 100))) p);
end;
$$;

-- S2 (review): pages a failed model call read (an error, a refusal, a
-- timeout) count one try and wait for their retry, so one bad batch never
-- blocks the pages after it. Only the owner's untopiced unfiled pages.
create or replace function workspace.curator_page_retry_later(p_page_ids uuid[])
returns integer
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_n integer;
begin
    update workspace.pages p
       set topics_tries = least(p.topics_tries + 1, 100),
           topics_retry_at = workspace._topic_retry_after(p.topics_tries + 1)
     where p.id = any (coalesce(p_page_ids, array[]::uuid[]))
       and p.owner_principal_id = workspace._topic_owner()
       and p.deleted_at is null and cardinality(p.topics) = 0 and p.topics_filed_at is null;
    get diagnostics v_n = row_count;
    return v_n;
end;
$$;

-- As in 0089, minus the pages waiting on a retry (curator_topic_pages 'all').
create or replace function workspace.curator_backfill_pages(p_limit integer)
returns jsonb
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$
    select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'drawer', p.drawer, 'title', p.title,
        'description', coalesce(p.description, ''), 'text', left(p.body, 1500))
        order by p.updated_at desc), '[]'::jsonb)
    from (select * from workspace.pages p
          where p.owner_principal_id = workspace._topic_owner()
            and p.deleted_at is null and cardinality(p.topics) = 0 and p.topics_filed_at is null
            and (p.topics_retry_at is null or p.topics_retry_at <= now())
            and not workspace._page_awaits_item(p.sources)
          order by p.updated_at desc
          limit greatest(1, least(coalesce(p_limit, 10), 50))) p;
$$;

-- What the taxonomy pass reads: the owner's business pages (title, drawer,
-- a short summary), newest first. Never a private page, a page built from
-- a personal item or a page in a personal topic, so no theme name is ever
-- drawn from them.
create or replace function workspace.curator_topic_corpus(p_limit integer)
returns jsonb
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$
    select coalesce(jsonb_agg(jsonb_build_object('title', p.title, 'drawer', p.drawer, 'text', workspace._topic_page_brief(p, 160))
                              order by p.updated_at desc), '[]'::jsonb)
    from (select * from workspace.pages p
          where p.owner_principal_id = workspace._topic_owner()
            and p.deleted_at is null and not p.private
            and not workspace._page_from_personal_item(p.sources)
            and not workspace._page_awaits_item(p.sources)
            and not (p.topics && array(select c.slug from workspace.topic_catalogue c where c.personal))
          order by p.updated_at desc
          limit greatest(1, least(coalesce(p_limit, 600), 1000))) p;
$$;

-- ── a new topic for pages that share a theme ────────────────────────────────

-- Make (or find) the business topic p_name and file the given pages under
-- it, when at least topic_min_pages of them may take it (_topic_gap_page).
-- Returns {"status": created | existing | similar | too_few | deleted | cap | refused,
-- "slug", "filed"}. One maker at a time (the topic lock, then row locks).
create or replace function workspace.curator_topic_create(p_name text, p_description text, p_page_ids uuid[])
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_owner workspace.principals%rowtype;
    v_name  text := left(btrim(coalesce(p_name, '')), 60);
    v_desc  text := left(btrim(coalesce(p_description, '')), 300);
    v_norm  text := workspace._topic_norm(left(btrim(coalesce(p_name, '')), 60));
    v_min   integer := coalesce((select s.topic_min_pages from workspace.curator_settings s where s.id), 3);
    v_ids   uuid[];
    v_slug  text;
    v_like  text;
    v_made  boolean := false;
    v_id    uuid;
    v_n     integer := 0;
begin
    perform pg_advisory_xact_lock(hashtext('kbe_topic_create'));
    select * into v_owner from workspace.principals o where o.id = workspace._topic_owner();
    if not found or v_norm = '' then
        return jsonb_build_object('status', 'refused', 'filed', 0);
    end if;
    -- A deleted name never returns: neither itself nor a shorter name whose
    -- words are all inside it ("Fern" for a deleted "Fern Supplies"). A
    -- longer name that contains a deleted one is a new theme (R2).
    if exists (select 1 from workspace.topic_names n
               where n.deleted_at is not null
                 and (n.norm = v_norm
                      or (cardinality(workspace._topic_words(v_norm)) > 0
                          and workspace._topic_words(v_norm) <@ workspace._topic_words(n.norm)))) then
        return jsonb_build_object('status', 'deleted', 'filed', 0);
    end if;
    -- Only the same name (loosely, _topic_find) files under an existing topic.
    -- A name merely like a business topic's ("CRM" and "Client CRM") makes
    -- nothing and files nothing (R1): it may be a shared topic. Personal
    -- topics are left out of this likeness ("Personal Training Sales", N-b).
    v_slug := workspace._topic_find(v_norm);
    if v_slug is null then
        v_like := coalesce(
            (select c.slug from workspace.topic_catalogue c
             where not c.personal
               and (workspace._topic_same(workspace._topic_norm(c.name), v_norm)
                    or workspace._topic_same(workspace._topic_norm(c.slug), v_norm))
             order by c.created_at limit 1),
            (select n.slug from workspace.topic_names n join workspace.topic_catalogue c on c.slug = n.slug
             where not c.personal and workspace._topic_same(n.norm, v_norm) limit 1));
        if v_like is not null then
            return jsonb_build_object('status', 'similar', 'slug', v_like, 'filed', 0);
        end if;
    end if;
    -- The rows are locked (topic lock first, then rows, in id order) before
    -- they are checked, so an owner's move made meanwhile is seen and wins
    -- (B2): a page that no longer qualifies is left as it is.
    perform 1 from workspace.pages p where p.id = any (coalesce(p_page_ids, array[]::uuid[])) order by p.id for update;
    v_ids := array(select p.id from workspace.pages p
                   where p.id = any (coalesce(p_page_ids, array[]::uuid[])) and workspace._topic_gap_page(p)
                   order by p.id);
    if cardinality(v_ids) < v_min then
        return jsonb_build_object('status', 'too_few', 'filed', 0);
    end if;
    if v_slug is not null then
        -- An existing topic: only a business topic the owner holds.
        if exists (select 1 from workspace.topic_catalogue c where c.slug = v_slug and c.personal)
           or not (v_slug = any (workspace._resolve_domains_for_principal(v_owner))) then
            return jsonb_build_object('status', 'refused', 'slug', v_slug, 'filed', 0);
        end if;
    else
        if (select count(*) from workspace.topic_catalogue c where c.created_by = 'curator') >= 15 then
            return jsonb_build_object('status', 'cap', 'filed', 0);
        end if;
        v_slug := workspace._topic_new_slug(v_name);
        insert into workspace.domains (domain, label, description, sensitive)
        values (v_slug, v_name, nullif(v_desc, ''), true)
        on conflict (domain) do nothing;
        insert into workspace.topic_catalogue (slug, name, description, personal, created_by)
        values (v_slug, v_name, v_desc, false, 'curator')
        on conflict (slug) do nothing;
        v_made := true;
    end if;
    foreach v_id in array v_ids loop
        begin
            if workspace._topic_page_set(v_id, array[v_slug], v_owner.id, true) then
                update workspace.pages p set topics_tries = 0, topics_retry_at = null where p.id = v_id;
                v_n := v_n + 1;
            end if;
        exception when sqlstate '22023' then
            -- Another page on this key is already in the topic: left for the owner.
            update workspace.pages p set topics_filed_at = now(), topics_retry_at = null where p.id = v_id;
        end;
    end loop;
    return jsonb_build_object('status', case when v_made then 'created' else 'existing' end, 'slug', v_slug, 'filed', v_n);
end;
$$;

-- The gap pass: the unfit pages (tried, no topic) that may make a new
-- topic, at most once every 20 hours and only when there are enough of
-- them. Null when not due. Claiming stamps the time.
create or replace function workspace.curator_topic_gap_claim(p_limit integer)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_min   integer;
    v_last  timestamptz;
    v_pages jsonb;
begin
    select coalesce(s.topic_min_pages, 3), s.topic_gap_at into v_min, v_last
    from workspace.curator_settings s where s.id for update;
    if v_last is not null and v_last > now() - interval '20 hours' then
        return null;
    end if;
    select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'title', x.title, 'drawer', x.drawer, 'text', x.brief)
                              order by x.updated_at desc), '[]'::jsonb)
      into v_pages
    from (select p.id, p.title, p.drawer, p.updated_at, workspace._topic_page_brief(p, 200) as brief
          from workspace.pages p
          where workspace._topic_gap_page(p) and p.topics_tries > 0
          order by p.updated_at desc
          limit greatest(1, least(coalesce(p_limit, 150), 300))) x;
    if jsonb_array_length(v_pages) < coalesce(v_min, 3) then
        return null;
    end if;
    update workspace.curator_settings s set topic_gap_at = now() where s.id;
    return jsonb_build_object('min', coalesce(v_min, 3), 'pages', v_pages);
end;
$$;

-- ── the catalogue the curator reads: weighted ───────────────────────────────

-- As in 0089, plus each topic's weight and whether the owner kept it (made
-- it, renamed it, moved or merged pages into it, or shared it), and the
-- min pages for a new topic. Heavier topics come first.
create or replace function workspace.curator_topic_catalogue()
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_owner uuid := workspace._topic_owner();
begin
    return jsonb_build_object(
        'topics', coalesce((
            select jsonb_agg(jsonb_build_object(
                'slug', t.slug, 'name', t.name, 'description', t.description,
                'personal', t.personal, 'created_by', t.created_by,
                'pages', t.pages, 'kept', t.kept,
                'weight', round((ln(1 + t.pages) + case when t.kept then 2 else 0 end)::numeric, 2),
                'examples', t.examples)
                order by t.personal, (ln(1 + t.pages) + case when t.kept then 2 else 0 end) desc, t.name)
            from (
                select c.slug, c.name, c.description, c.personal, c.created_by,
                       (select count(*) from workspace.pages p
                        where p.owner_principal_id = v_owner and p.deleted_at is null and c.slug = any (p.topics)) as pages,
                       (c.created_by = 'owner'
                        or exists (select 1 from workspace.access_grants g
                                   where g.domain = c.slug and g.principal_id is distinct from v_owner)
                        or c.owner_kept) as kept,
                       coalesce((
                           select jsonb_agg(x.title) from (
                               select p.title from workspace.pages p
                               where p.owner_principal_id = v_owner and p.deleted_at is null and c.slug = any (p.topics)
                               order by p.updated_at desc limit 3) x), '[]'::jsonb) as examples
                from workspace.topic_catalogue c
                where c.slug = any (workspace._resolve_domains_for_principal(
                    (select o from workspace.principals o where o.id = v_owner)))) t), '[]'::jsonb),
        'corrections', coalesce((
            select jsonb_agg(jsonb_build_object(
                'kind', x.kind, 'page_title', x.page_title, 'from', x.from_topic, 'to', x.to_topic)
                order by x.made_at desc)
            from (select * from workspace.topic_corrections order by made_at desc limit 20) x), '[]'::jsonb),
        'curator_made', (select count(*) from workspace.topic_catalogue c where c.created_by = 'curator'),
        'cap', 15,
        'min_pages', coalesce((select s.topic_min_pages from workspace.curator_settings s where s.id), 3));
end;
$$;

-- ── curator_page_save: a new page may wait for its own filing ──────────────

-- As in 0089, plus: a NEW page from an auto-filed business item (no rule
-- topics, not personal) may be saved with no topics when the page asks for
-- it ("topics_pending": true); the page is then filed on its own by the
-- next filing pass. Any new untopiced page of the Engine owner's from an
-- item with no rule topics is due for that pass at once.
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

-- ── curator_item_file: the topic lock first; no guessing "personal" ────────

-- As in 0089, plus the topic lock is taken before the item's row lock, and
-- an unclear personal answer no longer counts as "whole": the answer is
-- trimmed and lower-cased, and anything but none, whole or mixed leaves the
-- item unfiled (owner-only) and recorded 'unclear': its pages then only
-- ever go under Personal (_page_from_personal_item).
create or replace function workspace.curator_item_file(
    p_item_id  uuid,
    p_topics   text[],
    p_personal text,
    p_new      jsonb default null
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_item   workspace.source_items%rowtype;
    v_topics text[];
    v_mode   text := lower(btrim(coalesce(p_personal, '')));
begin
    perform pg_advisory_xact_lock(hashtext('kbe_topic_create'));
    select * into v_item from workspace.source_items s
    where s.id = p_item_id and s.deleted_at is null for update;
    if not found then
        raise exception 'no such item' using errcode = '22023';
    end if;
    if cardinality(v_item.topics) > 0 or v_item.owner_principal_id is distinct from workspace._topic_owner() then
        return jsonb_build_object('filed', false, 'topics', to_jsonb(v_item.topics), 'personal', null);
    end if;
    if v_item.auto_filed_at is not null then
        return jsonb_build_object('filed', true, 'topics', to_jsonb(v_item.auto_topics),
                                  'personal', v_item.auto_personal, 'repeat', true);
    end if;
    -- 0090: only an explicit none, whole or mixed (trimmed, any case) files
    -- the item. Anything else leaves it unfiled: owner-only, as before
    -- filing, and its new pages are filed on their own.
    if v_mode not in ('none', 'whole', 'mixed') then
        -- Recorded 'unclear' (not filed): its pages are treated as personal
        -- (_page_from_personal_item), so they never reach a shared topic.
        update workspace.source_items s set auto_personal = 'unclear', auto_topics = '{}',
               auto_file_retry_at = null, auto_file_tries = 0
         where s.id = p_item_id;
        return jsonb_build_object('filed', false, 'topics', '[]'::jsonb, 'personal', null, 'unclear', true);
    end if;
    v_topics := workspace._topic_decide(p_item_id, p_topics, v_mode, p_new);
    update workspace.source_items s
       set auto_topics = v_topics, auto_personal = v_mode, auto_filed_at = now(),
           auto_file_retry_at = null, auto_file_tries = 0
     where s.id = p_item_id;
    return jsonb_build_object('filed', true, 'topics', to_jsonb(v_topics), 'personal', v_mode,
        'kept_off_shared', workspace._item_private(v_item.metadata)
                           and not workspace._page_owner_only(v_topics, false));
end;
$$;

-- ── topic deletes and merges: the topic lock first (N2) ────────────────────

-- As in 0089, plus the topic lock before any row lock (the order filing and
-- app_topic_page_move use), so a delete or merge never deadlocks with them.
create or replace function workspace._topic_remove(p_who uuid, p_topic text, p_into text)
returns integer
language plpgsql
volatile
set search_path = workspace, pg_temp
as $$
declare
    v_old  workspace.topic_catalogue%rowtype;
    v_page record;
    v_n    integer := 0;
begin
    perform pg_advisory_xact_lock(hashtext('kbe_topic_create'));
    select * into v_old from workspace.topic_catalogue c where c.slug = p_topic for update;
    if not found then
        raise exception 'unknown topic' using errcode = '22023';
    end if;
    if p_topic = 'personal' then
        raise exception 'the Personal topic always exists' using errcode = '22023';
    end if;
    if exists (select 1 from workspace.access_grants g where g.domain = p_topic and g.principal_id <> p_who) then
        raise exception 'this topic is shared; take it away from people first' using errcode = '22023';
    end if;
    if v_old.personal and p_into is not null
       and not exists (select 1 from workspace.topic_catalogue c where c.slug = p_into and c.personal) then
        raise exception 'a personal topic never merges into a business topic' using errcode = '22023';
    end if;
    for v_page in
        select p.id, p.topics from workspace.pages p
        where p.owner_principal_id = p_who and p.deleted_at is null and p_topic = any (p.topics)
    loop
        perform workspace._topic_page_set(v_page.id,
            array(select t from unnest(v_page.topics) t where t <> p_topic)
                || case when p_into is null then array[]::text[] else array[p_into] end,
            p_who, true);
        v_n := v_n + 1;
    end loop;
    update workspace.source_items s set auto_topics = array(select t from unnest(s.auto_topics) t where t <> p_topic)
     where p_topic = any (s.auto_topics);
    delete from workspace.topic_catalogue c where c.slug = p_topic;
    insert into workspace.topic_names (norm, slug, deleted_at)
    select n, case when p_into is null then null else p_into end, case when p_into is null then now() end
    from unnest(array[workspace._topic_norm(v_old.name), workspace._topic_norm(p_topic)]) n
    where n <> ''
    on conflict (norm) do update set slug = excluded.slug, deleted_at = excluded.deleted_at;
    if not exists (select 1 from workspace.documents doc where p_topic = any (doc.domains))
       and not exists (select 1 from workspace.source_tags t where t.topic = p_topic)
       and not exists (select 1 from workspace.pages p where p_topic = any (p.topics))
       and not exists (select 1 from workspace.source_items s where p_topic = any (s.topics)) then
        delete from workspace.access_grants g where g.domain = p_topic;
        delete from workspace.domains d where d.domain = p_topic;
    end if;
    return v_n;
end;
$$;

create or replace function workspace.app_topic_delete(p_email text, p_topic text)
returns integer
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._engine_owner_require(p_email);
begin
    perform pg_advisory_xact_lock(hashtext('kbe_topic_create'));
    insert into workspace.topic_corrections (kind, from_topic, made_by)
    select 'delete', c.name, v_who.id from workspace.topic_catalogue c where c.slug = p_topic;
    return workspace._topic_remove(v_who.id, p_topic, null);
end;
$$;

create or replace function workspace._admin_do_topic_merge(
    p_who workspace.principals, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_from   workspace.topic_catalogue%rowtype;
    v_into   workspace.topic_catalogue%rowtype;
    v_count  integer;
    v_priv   integer;
    v_titles text;
    v_who_sees text;
    v_n      integer;
begin
    perform workspace._engine_owner_require(p_who.email);
    if p_apply then
        perform pg_advisory_xact_lock(hashtext('kbe_topic_create'));
    end if;
    select * into v_from from workspace.topic_catalogue c where c.slug = p_args->>'from';
    select * into v_into from workspace.topic_catalogue c where c.slug = p_args->>'into';
    if v_from.slug is null or v_into.slug is null or v_from.slug = v_into.slug then
        raise exception 'choose two different topics' using errcode = '22023';
    end if;
    if v_from.personal and not v_into.personal then
        raise exception 'a personal topic never merges into a business topic' using errcode = '22023';
    end if;
    select count(*), count(*) filter (where p.private) into v_count, v_priv
    from workspace.pages p
    where p.owner_principal_id = p_who.id and p.deleted_at is null and v_from.slug = any (p.topics);
    select string_agg(format('- %s (%s)', x.title, x.drawer), E'\n' order by x.updated_at desc) into v_titles
    from (select p.title, p.drawer, p.updated_at from workspace.pages p
          where p.owner_principal_id = p_who.id and p.deleted_at is null and not p.private
            and v_from.slug = any (p.topics)
          order by p.updated_at desc limit 10) x;
    v_who_sees := case
        when not coalesce((select d.sensitive from workspace.domains d where d.domain = v_into.slug), true)
            then 'every administrator (it is not sensitive)'
        else coalesce((select string_agg(o.display_name, ', ' order by o.display_name)
                       from workspace.access_grants g join workspace.principals o on o.id = g.principal_id
                       where g.domain = v_into.slug and o.id <> p_who.id), 'only you') end;
    if p_apply then
        v_n := workspace._topic_remove(p_who.id, v_from.slug, v_into.slug);
        insert into workspace.topic_corrections (kind, from_topic, to_topic, made_by)
        values ('merge', v_from.name, v_into.name, p_who.id);
    end if;
    return jsonb_build_object(
        'text', format('Merge the topic "%s" into "%s". %s pages move; %s of them are private and stay visible only to you. "%s" is seen by: %s.',
                       v_from.name, v_into.name, v_count, v_priv, v_into.name, v_who_sees)
            || case when v_titles is not null then format(E' The latest:\n%s', v_titles) else '' end,
        'audit', jsonb_build_object('topic', v_from.slug, 'into', v_into.slug, 'pages', v_count));
end;
$$;

-- ── an item whose filing failed: retried with a backoff (N-c) ──────────────

-- The filing call failed or its reply was unusable: the owner's unfiled
-- item with no rule topics counts one try and waits (1, 2, 4 ... 30 days;
-- after 8 tries it stays waiting). Its new pages wait with it. False for
-- any other item.
create or replace function workspace.curator_item_file_later(p_item_id uuid)
returns boolean
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
begin
    update workspace.source_items s
       set auto_file_tries = least(s.auto_file_tries + 1, 100),
           auto_file_retry_at = workspace._topic_retry_after(s.auto_file_tries + 1)
     where s.id = p_item_id and s.deleted_at is null and cardinality(s.topics) = 0
       and s.auto_filed_at is null and s.owner_principal_id = workspace._topic_owner();
    return found;
end;
$$;

-- The items whose filing retry is due: what the filing prompt reads.
create or replace function workspace.curator_item_file_due(p_limit integer)
returns jsonb
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$
    select coalesce(jsonb_agg(jsonb_build_object(
        'id', s.id, 'source', s.source, 'source_id', s.source_id, 'version', s.version, 'title', s.title,
        'body', left(s.body, 3000), 'topics', to_jsonb(s.topics), 'metadata', s.metadata,
        'source_created_at', s.source_created_at, 'received_at', s.received_at)
        order by s.auto_file_retry_at), '[]'::jsonb)
    from (select * from workspace.source_items s
          where s.auto_file_retry_at <= now() and s.auto_filed_at is null and s.deleted_at is null
            and cardinality(s.topics) = 0 and s.owner_principal_id = workspace._topic_owner()
          order by s.auto_file_retry_at
          limit greatest(1, least(coalesce(p_limit, 10), 20))) s;
$$;

-- The owner's stuck items (8 tries, no answer): the Topics screen lists them.
create or replace function workspace.app_topic_items_stuck(p_email text)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._engine_owner_require(p_email);
begin
    return coalesce((
        select jsonb_agg(jsonb_build_object('id', s.id, 'title', coalesce(s.title, ''), 'source', s.source,
                                            'tries', s.auto_file_tries, 'received_at', s.received_at)
                         order by s.received_at desc)
        from (select * from workspace.source_items s
              where s.owner_principal_id = v_who.id and s.deleted_at is null and s.auto_filed_at is null
                and cardinality(s.topics) = 0 and s.auto_file_retry_at = 'infinity'
              order by s.received_at desc limit 200) s), '[]'::jsonb);
end;
$$;

-- "Try again": the owner's stuck item (p_item_id), or every stuck item
-- (null), starts over: tries reset, due at the next run. How many.
create or replace function workspace.app_topic_item_retry(p_email text, p_item_id uuid)
returns integer
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._engine_owner_require(p_email);
    v_n   integer;
begin
    update workspace.source_items s set auto_file_tries = 0, auto_file_retry_at = now()
    where s.owner_principal_id = v_who.id and s.deleted_at is null and s.auto_filed_at is null
      and cardinality(s.topics) = 0 and s.auto_file_retry_at = 'infinity' and (p_item_id is null or s.id = p_item_id);
    get diagnostics v_n = row_count;
    return v_n;
end;
$$;

-- ── the owner's topic edits: the topic lock first (N-a) ────────────────────

-- As in 0089, plus the topic lock before any row lock (the order filing uses).
create or replace function workspace.app_topic_rename(p_email text, p_topic text, p_name text, p_description text)
returns void
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who  workspace.principals%rowtype := workspace._engine_owner_require(p_email);
    v_old  workspace.topic_catalogue%rowtype;
    v_name text := btrim(coalesce(p_name, ''));
    v_desc text := btrim(coalesce(p_description, ''));
    v_dupe text;
begin
    perform pg_advisory_xact_lock(hashtext('kbe_topic_create'));
    select * into v_old from workspace.topic_catalogue c where c.slug = p_topic for update;
    if not found then
        raise exception 'unknown topic' using errcode = '22023';
    end if;
    if length(v_name) not between 1 and 60 or length(v_desc) > 300 then
        raise exception 'a name is 1 to 60 characters and a description at most 300' using errcode = '22023';
    end if;
    v_dupe := workspace._topic_find(workspace._topic_norm(v_name));
    if v_dupe is not null and v_dupe <> p_topic then
        raise exception 'another topic already has that name; merge the two instead' using errcode = '22023';
    end if;
    update workspace.topic_catalogue c set name = v_name, description = v_desc where c.slug = p_topic;
    update workspace.domains d set label = v_name, description = nullif(v_desc, '') where d.domain = p_topic;
    if workspace._topic_norm(v_old.name) <> workspace._topic_norm(v_name) then
        insert into workspace.topic_names (norm, slug) values (workspace._topic_norm(v_old.name), p_topic)
        on conflict (norm) do update set slug = excluded.slug, deleted_at = null;
        insert into workspace.topic_corrections (kind, from_topic, to_topic, made_by)
        values ('rename', v_old.name, v_name, v_who.id);
    end if;
end;
$$;

create or replace function workspace.app_topic_personal_set(p_email text, p_topic text, p_personal boolean)
returns void
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._engine_owner_require(p_email);
begin
    perform pg_advisory_xact_lock(hashtext('kbe_topic_create'));
    if p_topic in ('personal', 'personal-private') and not coalesce(p_personal, false) then
        raise exception 'the Personal topic is always personal' using errcode = '22023';
    end if;
    -- A personal topic is one the curator made that only the owner can see:
    -- sensitive, granted to nobody else. Never a config topic.
    if coalesce(p_personal, false) and not exists (
        select 1 from workspace.topic_catalogue c where c.slug = p_topic and c.created_by = 'curator') then
        raise exception 'only a topic the curator made can be personal' using errcode = '22023';
    end if;
    if coalesce(p_personal, false) and not workspace._topic_private(p_topic) then
        raise exception 'only a topic nobody else can see can be personal: it must be sensitive and shared with nobody'
            using errcode = '22023';
    end if;
    update workspace.topic_catalogue c set personal = coalesce(p_personal, false) where c.slug = p_topic;
    if not found then
        raise exception 'unknown topic' using errcode = '22023';
    end if;
end;
$$;

-- ── filing requests: a dry run, and its plan ────────────────────────────────

drop function if exists workspace.app_topic_backfill_request(text, integer);
create or replace function workspace.app_topic_backfill_request(p_email text, p_limit integer, p_dry_run boolean default false)
returns uuid
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who  workspace.principals%rowtype := workspace._engine_owner_require(p_email);
    v_id   uuid;
    v_plan jsonb;
begin
    if p_limit is null or p_limit not between 1 and 500 then
        raise exception 'file 1 to 500 pages at a time' using errcode = '22023';
    end if;
    if exists (select 1 from workspace.topic_backfill_requests r where r.finished_at is null) then
        raise exception 'a filing run is already waiting or running' using errcode = '22023';
    end if;
    -- A live request right after a finished dry run (within 7 days) starts
    -- from its plan: the same themes, and its decisions for the pages still
    -- unfiled (S1). The curator re-decides only pages the dry run did not
    -- see or whose topics are gone, and says how many.
    if not coalesce(p_dry_run, false) then
        select jsonb_build_object('from_dry_run', r.id, 'themes', coalesce(r.plan->'themes', '[]'::jsonb),
                                  'decisions', coalesce(r.plan->'decisions', '{}'::jsonb))
          into v_plan
        from (select * from workspace.topic_backfill_requests x order by x.requested_at desc limit 1) r
        where r.dry_run and r.finished_at is not null and r.error is null
          and r.finished_at > now() - interval '7 days' and jsonb_typeof(r.plan) = 'object';
    end if;
    insert into workspace.topic_backfill_requests (requested_by, page_limit, dry_run, plan)
    values (v_who.id, p_limit, coalesce(p_dry_run, false), v_plan) returning id into v_id;
    return v_id;
end;
$$;

-- As in 0089, plus dry_run and the plan so far (the themes a resumed run reuses).
create or replace function workspace.curator_backfill_next()
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_req workspace.topic_backfill_requests%rowtype;
begin
    select * into v_req from workspace.topic_backfill_requests r
    where r.finished_at is null
      and (r.started_at is null or r.started_at < now() - interval '30 minutes')
    order by r.requested_at limit 1 for update skip locked;
    if not found then
        return null;
    end if;
    update workspace.topic_backfill_requests r set started_at = now() where r.id = v_req.id;
    return jsonb_build_object('id', v_req.id, 'limit', greatest(v_req.page_limit - v_req.pages_read, 0),
                              'dry_run', v_req.dry_run, 'plan', v_req.plan);
end;
$$;

drop function if exists workspace.curator_backfill_finish(uuid, integer, integer, boolean, text);
create or replace function workspace.curator_backfill_finish(
    p_id uuid, p_filed integer, p_read integer, p_done boolean, p_error text default null, p_plan jsonb default null)
returns void
language sql
volatile
security definer
set search_path = workspace, pg_temp
as $$
    update workspace.topic_backfill_requests r
       set filed = r.filed + greatest(coalesce(p_filed, 0), 0),
           pages_read = r.pages_read + greatest(coalesce(p_read, 0), 0),
           finished_at = case when p_done or p_error is not null
                                   or r.pages_read + greatest(coalesce(p_read, 0), 0) >= r.page_limit then now() end,
           started_at = case when p_done or p_error is not null then r.started_at end,
           error = left(p_error, 300),
           plan = case when p_plan is not null and jsonb_typeof(p_plan) = 'object' and length(p_plan::text) <= 200000
                       then p_plan else r.plan end
     where r.id = p_id;
$$;

-- The counts the owner sees before a re-file, with no model call. For the
-- SQL editor (granted to nobody): select workspace.topic_refile_preview();
create or replace function workspace.topic_refile_preview()
returns jsonb
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$
    with mine as (
        select * from workspace.pages p
        where p.owner_principal_id = workspace._topic_owner() and p.deleted_at is null)
    select jsonb_build_object(
        'pages', (select count(*) from mine),
        'filed', (select count(*) from mine where cardinality(topics) > 0),
        'unfiled', (select count(*) from mine where cardinality(topics) = 0 and topics_filed_at is null and topics_tries = 0),
        'unfit', (select count(*) from mine where cardinality(topics) = 0 and topics_filed_at is null and topics_tries > 0),
        'refused', (select count(*) from mine where cardinality(topics) = 0 and topics_filed_at is not null),
        'private_unfiled', (select count(*) from mine where cardinality(topics) = 0 and topics_filed_at is null and private),
        'topics', (select count(*) from workspace.topic_catalogue c where not c.personal),
        'curator_made', (select count(*) from workspace.topic_catalogue c where c.created_by = 'curator'),
        'min_pages', coalesce((select s.topic_min_pages from workspace.curator_settings s where s.id), 3));
$$;

-- ── app_topic_catalogue: unfit pages and the dry run's plan ────────────────

-- As in 0089, plus 'unfit' (tried, no topic yet: retried later; 'unfiled'
-- no longer counts them) and the latest request's dry_run and plan.
create or replace function workspace.app_topic_catalogue(p_email text)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._engine_owner_require(p_email);
begin
    return jsonb_build_object(
        'topics', coalesce((
            select jsonb_agg(jsonb_build_object(
                'slug', c.slug, 'name', c.name, 'description', c.description, 'personal', c.personal,
                'created_by', c.created_by, 'created_at', c.created_at,
                'pages', (select count(*) from workspace.pages p
                          where p.owner_principal_id = v_who.id and p.deleted_at is null and c.slug = any (p.topics)),
                'private_pages', (select count(*) from workspace.pages p
                          where p.owner_principal_id = v_who.id and p.deleted_at is null and p.private
                            and c.slug = any (p.topics)),
                'sensitive', coalesce((select d.sensitive from workspace.domains d where d.domain = c.slug), true),
                'shared_with', coalesce((
                    select jsonb_agg(o.display_name order by o.display_name)
                    from workspace.access_grants g join workspace.principals o on o.id = g.principal_id
                    where g.domain = c.slug and o.id <> v_who.id), '[]'::jsonb))
                order by c.personal, c.name)
            from workspace.topic_catalogue c), '[]'::jsonb),
        'unfiled', (select count(*) from workspace.pages p
                    where p.owner_principal_id = v_who.id and p.deleted_at is null
                      and cardinality(p.topics) = 0 and p.topics_filed_at is null and p.topics_tries = 0),
        'unfit', (select count(*) from workspace.pages p
                  where p.owner_principal_id = v_who.id and p.deleted_at is null
                    and cardinality(p.topics) = 0 and p.topics_filed_at is null and p.topics_tries > 0),
        'personal_pages', (select count(*) from workspace.pages p
                           where p.owner_principal_id = v_who.id and p.deleted_at is null
                             and p.topics && array(select c.slug from workspace.topic_catalogue c where c.personal)),
        'curator_made', (select count(*) from workspace.topic_catalogue c where c.created_by = 'curator'),
        'cap', 15,
        'min_pages', coalesce((select s.topic_min_pages from workspace.curator_settings s where s.id), 3),
        'items_waiting', (select count(*) from workspace.source_items s
                          where s.owner_principal_id = v_who.id and s.deleted_at is null and s.auto_filed_at is null
                            and cardinality(s.topics) = 0
                            and s.auto_file_retry_at is not null and s.auto_file_retry_at <> 'infinity'),
        'items_stuck', (select count(*) from workspace.source_items s
                        where s.owner_principal_id = v_who.id and s.deleted_at is null and s.auto_filed_at is null
                          and cardinality(s.topics) = 0 and s.auto_file_retry_at = 'infinity'),
        'corpus_pages', least(1000, (select count(*) from workspace.pages p
                         where p.owner_principal_id = v_who.id and p.deleted_at is null and not p.private
                           and not workspace._page_from_personal_item(p.sources)
                           and not workspace._page_awaits_item(p.sources)
                           and not (p.topics && array(select c.slug from workspace.topic_catalogue c where c.personal)))),
        'private_kept_off', (select count(*) from workspace.source_items s
                             where s.owner_principal_id = v_who.id and s.deleted_at is null
                               and s.auto_filed_at is not null and workspace._item_private(s.metadata)
                               and not workspace._page_owner_only(s.auto_topics, false)),
        'triage_model', (select s.triage_model from workspace.curator_settings s where s.id),
        'backfill', (select jsonb_build_object('requested_at', r.requested_at, 'started_at', r.started_at,
                                               'finished_at', r.finished_at, 'filed', r.filed,
                                               'limit', r.page_limit, 'error', r.error,
                                               'dry_run', r.dry_run, 'plan', r.plan)
                     from workspace.topic_backfill_requests r order by r.requested_at desc limit 1));
end;
$$;

-- ── the owner's keep mark, by topic id (N6) ────────────────────────────────

-- A rename, merge or move INTO a topic marks it kept. The correction names
-- the topic; it is found by its current name or an old one, at that moment,
-- and the mark stays on the slug through later renames.
create or replace function workspace._topic_correction_kept()
returns trigger
language plpgsql
set search_path = workspace, pg_temp
as $$
begin
    if new.kind in ('rename', 'merge', 'move') and coalesce(new.to_topic, '') <> '' then
        update workspace.topic_catalogue c set owner_kept = true
        where c.slug = workspace._topic_find(workspace._topic_norm(new.to_topic)) and not c.owner_kept;
    end if;
    return null;
end;
$$;

drop trigger if exists topic_correction_kept on workspace.topic_corrections;
create trigger topic_correction_kept
    after insert on workspace.topic_corrections
    for each row
    execute function workspace._topic_correction_kept();

-- The corrections made before 0090.
update workspace.topic_catalogue c set owner_kept = true
where not c.owner_kept and exists (
    select 1 from workspace.topic_corrections k
    where k.kind in ('rename', 'merge', 'move') and coalesce(k.to_topic, '') <> ''
      and workspace._topic_find(workspace._topic_norm(k.to_topic)) = c.slug);

-- ── app_topic_page_move: the topic lock first (B2) ─────────────────────────

-- As in 0089, plus the topic lock before the page's row lock, the order
-- curator_topic_create and the filing use: a move never races a filing.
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
    v_done := workspace._topic_page_set(p_page_id, v_new, v_who.id, true);
    if v_done then
        insert into workspace.topic_corrections (kind, page_title, from_topic, to_topic, made_by)
        values ('move', v_page.title,
                (select c.name from workspace.topic_catalogue c where c.slug = p_from),
                (select c.name from workspace.topic_catalogue c where c.slug = p_to), v_who.id);
    end if;
    return v_done;
end;
$$;

-- ── one-time: a second chance for pages filed with no topic (as PR #86) ────

-- The Engine owner's live untopiced pages marked filed that never had a
-- topic (no page_history snapshot with topics, so no owner move or topic
-- delete emptied them), with no 'move' correction on their title and no
-- other live page of the owner's on the same key (a possible refusal), and
-- not emptied by a topic delete (marked filed within a minute of one).
-- Only topics_filed_at changes. Nothing is filed until the owner asks.
update workspace.pages p set topics_filed_at = null
where p.owner_principal_id = workspace._topic_owner()
  and p.deleted_at is null
  and cardinality(p.topics) = 0
  and p.topics_filed_at is not null
  and not exists (select 1 from workspace.page_history h
                  where h.page_id = p.id and jsonb_typeof(h.snapshot->'topics') = 'array'
                    and jsonb_array_length(h.snapshot->'topics') > 0)
  and not exists (select 1 from workspace.topic_corrections c
                  where c.kind = 'move' and c.page_title = p.title)
  -- A topic delete empties its pages and marks them filed in the same
  -- moment; page_history_prune may have dropped the snapshot that showed
  -- the topic, so such pages are kept out by the delete itself (N4).
  and not exists (select 1 from workspace.topic_corrections c
                  where c.kind = 'delete'
                    and c.made_at between p.topics_filed_at - interval '1 minute' and p.topics_filed_at + interval '1 minute')
  and not exists (select 1 from workspace.pages o
                  where o.owner_principal_id = p.owner_principal_id and o.key = p.key
                    and o.deleted_at is null and o.id <> p.id);

-- ── grants ──────────────────────────────────────────────────────────────────

do $$
declare
    v_fn regprocedure;
begin
    for v_fn in
        select p.oid::regprocedure from pg_proc p
        where p.pronamespace = 'workspace'::regnamespace
          and p.proname in ('_topic_retry_after', '_page_from_personal_item', '_topic_gap_page',
                            '_topic_page_brief', '_topic_catalogue_retry', 'topic_refile_preview',
                            '_topic_words', '_topic_same', '_topic_correction_kept', '_page_awaits_item',
                            '_item_rule_topics_end_wait', '_topic_remove', '_admin_do_topic_merge')
    loop
        execute format('revoke all on function %s from public', v_fn);
        execute format('revoke all on function %s from anon, authenticated', v_fn);
    end loop;
    for v_fn in
        select p.oid::regprocedure from pg_proc p
        where p.pronamespace = 'workspace'::regnamespace
          and p.proname in ('curator_page_file', 'curator_topic_pages', 'curator_backfill_pages',
                            'curator_topic_corpus', 'curator_topic_create', 'curator_topic_gap_claim',
                            'curator_topic_catalogue', 'curator_page_save', 'curator_item_file',
                            'app_topic_backfill_request', 'curator_backfill_next', 'curator_backfill_finish',
                            'app_topic_catalogue', 'curator_page_retry_later', 'app_topic_page_move',
                            'curator_item_file_later', 'curator_item_file_due', 'app_topic_rename',
                            'app_topic_personal_set', 'app_topic_items_stuck', 'app_topic_item_retry',
                            'app_topic_delete')
    loop
        execute format('revoke all on function %s from public', v_fn);
        execute format('revoke all on function %s from anon, authenticated', v_fn);
        execute format('grant execute on function %s to kb_engine', v_fn);
    end loop;
end $$;

-- VERIFY ------------------------------------------------------------------
-- select workspace.topic_refile_preview();
-- select count(*) from workspace.pages where topics_filed_at is null and cardinality(topics) = 0;
-- select slug, name, created_by from workspace.topic_catalogue order by created_at;
--
-- ROLLBACK ----------------------------------------------------------------
-- Re-apply from 0089: curator_page_file, curator_backfill_pages,
-- curator_topic_catalogue, curator_page_save, curator_item_file,
-- curator_backfill_next, app_topic_catalogue; then
-- drop function workspace.app_topic_backfill_request(text, integer, boolean),
--   workspace.curator_backfill_finish(uuid, integer, integer, boolean, text, jsonb);
-- and re-apply the 0089 two versions of both;
-- drop trigger topic_catalogue_retry on workspace.topic_catalogue;
-- drop function workspace._topic_catalogue_retry(), workspace.curator_topic_pages(integer, text, uuid),
--   workspace.curator_topic_corpus(integer), workspace.curator_topic_create(text, text, uuid[]),
--   workspace.curator_topic_gap_claim(integer), workspace.topic_refile_preview(),
--   workspace._topic_page_brief(workspace.pages, integer), workspace._topic_gap_page(workspace.pages),
--   workspace._page_from_personal_item(jsonb), workspace._topic_retry_after(integer);
-- alter table workspace.pages drop column topics_tries, drop column topics_retry_at;
-- alter table workspace.curator_settings drop column topic_min_pages, drop column topic_gap_at;
-- alter table workspace.topic_backfill_requests drop column dry_run, drop column plan;
-- The one-time topics_filed_at reset is not undone (the pages are only offered again).

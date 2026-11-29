-- 0089_auto_topics.sql
--
-- Pages are filed into topics automatically, with no approval queue. Topics
-- stay the sharing unit: a person granted a topic sees its pages.
--
-- THE CATALOGUE (topic_catalogue)
--   One small list of topics per Engine: every topic from the config (made
--   'owner') plus the ones the curator makes ('curator'). Each has a plain
--   name and description and may be marked personal. "personal" (Personal)
--   is made the first time something personal is filed. The Engine owner
--   holds, without a grant row, the curator-made topics and the personal
--   ones (_topic_implicit); both are sensitive and shared with nobody until
--   the owner grants them. A sensitive CONFIG topic still needs a grant row,
--   even for the owner (the 0014 rule).
--
-- PRIVATE PAGES (pages.private)
--   A page built from a private item (metadata.private: a private source
--   rule kept it) is private: visible to its owner only, whatever its
--   topics. Private items are still filed, so the owner's pages stay
--   organised; filing never shares them. A trigger marks a page private on
--   insert and when an update adds a private item; nothing makes it public
--   again except the owner's own action (app_page_private_clear, logged).
--   Every page read (_page_visible callers), the backup and the import keep
--   the rule.
--
-- HOW AN ITEM IS FILED (curator_item_file, called once per item)
--   The curator's cheap model picks 1 or 2 catalogue topics and says whether
--   the item is personal: none, whole or mixed. This file decides the rest:
--     * only the Engine owner's items are filed, and only items no source
--       rule filed (rule topics always win);
--     * whole, or an answer that is not none/mixed: personal topics only,
--       "personal" when none was picked. Never a business topic;
--     * none or mixed: business topics only, never a personal one;
--     * a NEW topic is only made when the 3rd item or page in 60 days asks
--       for it (topic_proposals), never past 15 curator-made topics, never
--       one the owner deleted (topic_names tombstones), and a near-duplicate
--       name (case, plurals, "&"/"and") files under the existing topic;
--     * a new topic is sensitive: no administrator holds it implicitly, and
--       it is never granted to anyone here.
--   The filed topics are kept in source_items.auto_topics, never in
--   source_items.topics (the owner's rule topics, which _src_refile resets).
--
-- WHAT A FILED ITEM MAY WRITE
--   New pages get exactly its topics. It may also update the owner's pages
--   whose topics are a SUBSET of its topics (the owner-only pages from before
--   filing, '{}'), never a page in another topic: content only ever reaches
--   people who may already see the item's topics. An update never changes a
--   page's topics.
--
-- LEARNING FROM THE OWNER (no model training)
--   curator_topic_catalogue gives the curator each topic's description, page
--   count and latest page titles (rebuilt from the pages on every call), and
--   the owner's last 20 corrections. Moving a page, renaming, merging and
--   deleting a topic are recorded in topic_corrections; a deleted topic's
--   name is tombstoned and never proposed again.
--
-- ONE-TIME FILING OF EXISTING PAGES
--   The owner asks for it on the Topics screen (topic_backfill_requests);
--   the next curator run files at most that many unfiled pages. Only the
--   topics change: one page_history row per page whose topics changed, the
--   summary queue is never touched, the body never.
--
-- GRANTS
--   Granting a topic (admin_grant_topic, the People screen) now previews the
--   topic's page count and latest page titles before the confirmation.

-- ── tables ─────────────────────────────────────────────────────────────────

create table if not exists workspace.topic_catalogue (
    slug        text        primary key references workspace.domains(domain) on delete cascade,
    name        text        not null,
    description text        not null default '',
    personal    boolean     not null default false,
    created_by  text        not null,
    created_at  timestamptz not null default now(),
    constraint topic_catalogue_by check (created_by in ('curator', 'owner')),
    constraint topic_catalogue_name_len check (length(btrim(name)) between 1 and 60),
    constraint topic_catalogue_desc_len check (length(description) <= 300)
);

comment on table workspace.topic_catalogue is
    'The topics the curator files pages under. The Engine owner holds all of them.';

-- One row per item or page that asked for a topic not in the catalogue.
create table if not exists workspace.topic_proposals (
    norm        text        not null,
    subject_id  uuid        not null,
    name        text        not null,
    description text        not null default '',
    personal    boolean     not null default false,
    proposed_at timestamptz not null default now(),
    primary key (norm, subject_id)
);

-- Old names that file under a topic (renames, merges) and tombstones (deleted).
create table if not exists workspace.topic_names (
    norm       text        primary key,
    slug       text        references workspace.topic_catalogue(slug) on delete cascade,
    deleted_at timestamptz,
    constraint topic_names_alias_or_tombstone check ((slug is null) = (deleted_at is not null))
);

create table if not exists workspace.topic_corrections (
    id         uuid        primary key default gen_random_uuid(),
    kind       text        not null,
    page_title text,
    from_topic text,
    to_topic   text,
    made_by    uuid        references workspace.principals(id) on delete set null,
    made_at    timestamptz not null default now(),
    constraint topic_corrections_kind check (kind in ('move', 'rename', 'merge', 'delete'))
);

create index if not exists topic_corrections_made_at on workspace.topic_corrections (made_at desc);

create table if not exists workspace.topic_backfill_requests (
    id           uuid        primary key default gen_random_uuid(),
    requested_by uuid        references workspace.principals(id) on delete set null,
    page_limit   integer     not null,
    requested_at timestamptz not null default now(),
    started_at   timestamptz,
    finished_at  timestamptz,
    filed        integer     not null default 0,
    error        text,
    constraint topic_backfill_limit check (page_limit between 1 and 500)
);

do $$
declare
    v_t text;
begin
    foreach v_t in array array['topic_catalogue', 'topic_proposals', 'topic_names',
                               'topic_corrections', 'topic_backfill_requests'] loop
        execute format('alter table workspace.%I enable row level security', v_t);
        execute format('revoke all on workspace.%I from public', v_t);
        execute format('revoke all on workspace.%I from anon, authenticated', v_t);
    end loop;
end $$;

alter table workspace.source_items
    add column if not exists auto_topics   text[]      not null default '{}',
    add column if not exists auto_personal text,
    add column if not exists auto_filed_at timestamptz;

alter table workspace.pages
    add column if not exists topics_filed_at timestamptz,
    add column if not exists private boolean not null default false;

comment on column workspace.pages.private is
    'Owner-only whatever its topics (0089): built from a private item. Only the owner clears it.';

alter table workspace.topic_backfill_requests
    add column if not exists pages_read integer not null default 0;

-- ── helpers (no grants) ─────────────────────────────────────────────────────

-- A topic name compared loosely: lower case, "&" is "and", punctuation and
-- dashes are spaces, a plain plural is singular. "Client Deals", "client
-- deal" and "client-deals" are one name.
create or replace function workspace._topic_norm(p_name text)
returns text
language sql
immutable
set search_path = workspace, pg_temp
as $$
    select coalesce(string_agg(
        case when w ~ 'ies$' and length(w) > 4 then regexp_replace(w, 'ies$', 'y')
             when w ~ '[^s]s$' and length(w) > 3 then left(w, -1)
             else w end, ' ' order by n), '')
    from unnest(regexp_split_to_array(btrim(regexp_replace(
             replace(lower(coalesce(p_name, '')), '&', ' and '), '[^a-z0-9]+', ' ', 'g')), ' '))
         with ordinality as t(w, n)
    where w <> '';
$$;

-- The Engine owner's principal id (_engine_owner_email, 0056), active only.
create or replace function workspace._topic_owner()
returns uuid
language sql
stable
set search_path = workspace, pg_temp
as $$
    select p.id from workspace.principals p
    where p.active and p.email is not null
      and lower(btrim(p.email)) = workspace._engine_owner_email()
    order by p.created_at limit 1;
$$;

-- Is this item private (a private source rule kept it; metadata.private)?
create or replace function workspace._item_private(p_meta jsonb)
returns boolean
language sql
immutable
set search_path = workspace, pg_temp
as $$
    select coalesce(p_meta->'private' = 'true'::jsonb, false);
$$;

-- A topic nobody but the Engine owner can see: sensitive (so no
-- administrator holds it implicitly) and granted to nobody else.
create or replace function workspace._topic_private(p_slug text)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select exists (select 1 from workspace.domains d where d.domain = p_slug and d.sensitive)
       and not exists (select 1 from workspace.access_grants g
                       where g.domain = p_slug and g.principal_id is distinct from workspace._topic_owner());
$$;

-- The topics the Engine owner holds without a grant row: the ones the
-- curator made and the Personal default (all sensitive). Never a config
-- topic: a sensitive config topic still needs a grant, even for the owner.
create or replace function workspace._topic_implicit(p workspace.principals)
returns text[]
language sql
stable
set search_path = workspace, pg_temp
as $$
    select case when p.id is not null and p.active and p.id = workspace._topic_owner()
                then array(select c.slug from workspace.topic_catalogue c
                           where c.created_by = 'curator'
                              or (c.personal and c.slug in ('personal', 'personal-private'))
                           order by 1)
                else array[]::text[] end;
$$;

-- Pages built from a private item are private: on insert, and when an
-- update adds a private item to the sources. A private page is never made
-- public here; only app_page_private_clear does that (it sets
-- kbe.private_clear to the page id for its own update).
create or replace function workspace._pages_private_mark()
returns trigger
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_old text[] := array[]::text[];
begin
    if tg_op = 'UPDATE' then
        if old.private and not new.private
           and coalesce(current_setting('kbe.private_clear', true), '') is distinct from new.id::text then
            new.private := true;
        end if;
        if jsonb_typeof(old.sources) = 'array' then
            v_old := array(select s->>'item' from jsonb_array_elements(old.sources) s where s ? 'item');
        end if;
    end if;
    if not new.private and jsonb_typeof(new.sources) = 'array' and exists (
        select 1 from jsonb_array_elements(new.sources) s
        join workspace.source_items i
          on i.id = case when s->>'item' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                         then (s->>'item')::uuid end
        where not (s->>'item' = any (v_old)) and workspace._item_private(i.metadata)) then
        new.private := true;
    end if;
    return new;
end;
$$;

drop trigger if exists pages_private_mark on workspace.pages;
create trigger pages_private_mark
    before insert or update of sources, private on workspace.pages
    for each row
    execute function workspace._pages_private_mark();

-- Pages already built from a private item.
update workspace.pages p set private = true
where not p.private and jsonb_typeof(p.sources) = 'array' and exists (
    select 1 from jsonb_array_elements(p.sources) s
    join workspace.source_items i
      on i.id = case when s->>'item' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                     then (s->>'item')::uuid end
    where workspace._item_private(i.metadata));

-- The catalogue topic a loose name stands for: its name, its slug, or an old
-- name (rename, merge). Null when none.
create or replace function workspace._topic_find(p_norm text)
returns text
language sql
stable
set search_path = workspace, pg_temp
as $$
    select coalesce(
        (select c.slug from workspace.topic_catalogue c
         where workspace._topic_norm(c.name) = p_norm or workspace._topic_norm(c.slug) = p_norm
         order by c.created_at limit 1),
        (select n.slug from workspace.topic_names n where n.norm = p_norm and n.slug is not null));
$$;

-- A free topic id for a new name: lower case and dashes, at most 40, unique.
create or replace function workspace._topic_new_slug(p_name text)
returns text
language plpgsql
stable
set search_path = workspace, pg_temp
as $$
declare
    v_base text := btrim(left(btrim(regexp_replace(lower(coalesce(p_name, '')), '[^a-z0-9]+', '-', 'g'), '-'), 36), '-');
    v_slug text;
    v_n    integer := 1;
begin
    if v_base = '' then
        v_base := 'topic';
    elsif v_base !~ '^[a-z]' then
        v_base := 't-' || v_base;
    end if;
    if v_base = 'unclassified' then
        v_base := 'unclassified-topic';
    end if;
    v_slug := v_base;
    while exists (select 1 from workspace.domains d where d.domain = v_slug) loop
        v_n := v_n + 1;
        v_slug := v_base || '-' || v_n;
    end loop;
    return v_slug;
end;
$$;

-- The "personal" topic, made when missing. Its slug.
create or replace function workspace._topic_personal_default()
returns text
language plpgsql
volatile
set search_path = workspace, pg_temp
as $$
declare
    v_slug text := 'personal';
begin
    if exists (select 1 from workspace.domains d where d.domain = v_slug)
       and not workspace._topic_private(v_slug) then
        v_slug := 'personal-private';
    end if;
    insert into workspace.domains (domain, label, description, sensitive)
    values (v_slug, 'Personal', 'The owner''s private life: family, health, hobbies, own job. Never shared.', true)
    on conflict (domain) do nothing;
    insert into workspace.topic_catalogue (slug, name, description, personal, created_by)
    values (v_slug, 'Personal', 'The owner''s private life: family, health, hobbies, clubs, their own job.', true, 'owner')
    on conflict (slug) do update set personal = true;
    return v_slug;
end;
$$;

-- The filing rules, for one item or page of the owner's. Returns the
-- topics, sorted. p_new: {"name", "description"} or null.
create or replace function workspace._topic_decide(
    p_subject  uuid,
    p_topics   text[],
    p_personal text,
    p_new      jsonb
)
returns text[]
language plpgsql
volatile
set search_path = workspace, pg_temp
as $$
declare
    v_whole boolean := coalesce(p_personal, '') not in ('none', 'mixed');
    v_owner workspace.principals%rowtype;
    v_held  text[];
    v_pick  text[];
    v_name  text := left(btrim(coalesce(p_new->>'name', '')), 60);
    v_desc  text := left(btrim(coalesce(p_new->>'description', '')), 300);
    v_norm  text;
    v_slug  text;
    v_count integer;
begin
    select * into v_owner from workspace.principals o where o.id = workspace._topic_owner();
    v_held := workspace._resolve_domains_for_principal(v_owner);
    v_pick := array(
        select c.slug
        from unnest(coalesce(p_topics, array[]::text[])) with ordinality as t(s, n)
        join workspace.topic_catalogue c on c.slug = lower(btrim(t.s))
        where c.slug = any (v_held)
        group by c.slug order by min(t.n) limit 2);

    v_norm := workspace._topic_norm(v_name);
    if p_new is not null and jsonb_typeof(p_new) = 'object' and v_norm <> ''
       and cardinality(v_pick) < 2 then
        -- One maker at a time: the count, the cap and the name are read and
        -- written under one lock, so two runs never make the same topic or
        -- pass the cap together.
        perform pg_advisory_xact_lock(hashtext('kbe_topic_create'));
        if not exists (select 1 from workspace.topic_names n where n.norm = v_norm and n.deleted_at is not null) then
            v_slug := workspace._topic_find(v_norm);
            if v_slug is null then
                insert into workspace.topic_proposals (norm, subject_id, name, description, personal)
                values (v_norm, p_subject, v_name, v_desc, v_whole)
                on conflict (norm, subject_id) do nothing;
                select count(*) into v_count from workspace.topic_proposals p
                where p.norm = v_norm and p.proposed_at > now() - interval '60 days';
                if v_count >= 3 and (select count(*) from workspace.topic_catalogue c where c.created_by = 'curator') < 15 then
                    v_slug := workspace._topic_new_slug(v_name);
                    insert into workspace.domains (domain, label, description, sensitive)
                    values (v_slug, v_name, nullif(v_desc, ''), true)
                    on conflict (domain) do nothing;
                    insert into workspace.topic_catalogue (slug, name, description, personal, created_by)
                    values (v_slug, v_name, v_desc, v_whole, 'curator')
                    on conflict (slug) do nothing;
                    delete from workspace.topic_proposals p where p.norm = v_norm;
                end if;
            end if;
            if v_slug is not null and exists (select 1 from workspace.topic_catalogue c where c.slug = v_slug)
               and (v_slug = any (v_held) or v_slug = any (workspace._topic_implicit(v_owner)))
               and not v_slug = any (v_pick) then
                v_pick := v_pick || v_slug;
            end if;
        end if;
    end if;

    if v_whole then
        -- Personal: only personal topics nobody else can see.
        v_pick := array(select s from unnest(v_pick) s
                        where exists (select 1 from workspace.topic_catalogue c where c.slug = s and c.personal)
                          and workspace._topic_private(s));
        if cardinality(v_pick) = 0 then
            v_pick := array[workspace._topic_personal_default()];
        end if;
    else
        v_pick := array(select s from unnest(v_pick) s
                        where exists (select 1 from workspace.topic_catalogue c where c.slug = s and not c.personal));
    end if;
    return array(select distinct s from unnest(v_pick) s order by 1);
end;
$$;

-- Set a page's topics: the content hash follows, one history row when they
-- changed. The body, updated_at and the summary queue are left alone.
create or replace function workspace._topic_page_set(
    p_page_id uuid, p_topics text[], p_by uuid, p_mark_filed boolean
)
returns boolean
language plpgsql
volatile
set search_path = workspace, pg_temp
as $$
declare
    v_new  text[] := array(select distinct lower(btrim(t)) from unnest(coalesce(p_topics, array[]::text[])) t
                           where btrim(t) <> '' order by 1);
    v_page workspace.pages%rowtype;
begin
    select * into v_page from workspace.pages p where p.id = p_page_id and p.deleted_at is null for update;
    if not found then
        raise exception 'no such page' using errcode = '22023';
    end if;
    if v_page.topics = v_new then
        if p_mark_filed then
            update workspace.pages p set topics_filed_at = coalesce(p.topics_filed_at, now()) where p.id = p_page_id;
        end if;
        return false;
    end if;
    begin
        update workspace.pages p
           set topics = v_new,
               topics_filed_at = case when p_mark_filed then now() else p.topics_filed_at end
         where p.id = p_page_id;
    exception when unique_violation then
        raise exception 'another page on this key is already in those topics; merge the two pages first'
            using errcode = '22023';
    end;
    update workspace.pages p set content_hash = workspace._page_content_hash(p) where p.id = p_page_id
    returning * into v_page;
    insert into workspace.page_history (page_id, content_hash, snapshot, saved_by, saved_at)
    values (v_page.id, v_page.content_hash, workspace._page_content(v_page) || jsonb_build_object('key', v_page.key), p_by, now());
    return true;
end;
$$;

-- Is this item filed automatically (no rule topics, filed)?
create or replace function workspace._curator_item_auto(p_item_id uuid)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select coalesce((select cardinality(s.topics) = 0 and s.auto_filed_at is not null
                     from workspace.source_items s where s.id = p_item_id), false);
$$;

-- May a curator write from this item reach a page with these topics?
-- Exactly its topics, always. A filed BUSINESS item also reaches the
-- owner's pages in a subset of its topics, the untopiced ('{}') ones
-- included. A filed PERSONAL item (its topics are personal ones) reaches
-- only pages that already carry a personal topic in its set: never an
-- untopiced page, never a business page. A business item never reaches a
-- personal page (a personal topic is never in its set).
create or replace function workspace._curator_reach(p_page_topics text[], p_allowed text[], p_auto boolean)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select p_page_topics = p_allowed
        or (p_auto and p_page_topics <@ p_allowed
            and (cardinality(p_page_topics) > 0
                 or not exists (select 1 from workspace.topic_catalogue c
                                where c.personal and c.slug = any (p_allowed))));
$$;

-- Can nobody but the page's owner read a page with these topics? Private,
-- no topics, or only topics that are sensitive and granted to nobody else.
create or replace function workspace._page_owner_only(p_topics text[], p_private boolean)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select coalesce(p_private, false)
        or not exists (select 1 from unnest(coalesce(p_topics, array[]::text[])) t
                       where not workspace._topic_private(t));
$$;

-- Is this a private item (_item_private on its metadata)?
create or replace function workspace._curator_item_private(p_item_id uuid)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select coalesce((select workspace._item_private(s.metadata) from workspace.source_items s where s.id = p_item_id), false);
$$;

-- ── the owner holds the catalogue ───────────────────────────────────────────

-- As in 0014, plus: the Engine owner also holds the curator-made and the
-- personal topics (_topic_implicit). The sensitivity rule is unchanged: a
-- sensitive config topic still needs a grant row, even for the owner, and
-- nobody else gains anything (those topics are sensitive and shared with
-- nobody until the owner grants them).
create or replace function workspace._resolve_domains_for_principal(
    p workspace.principals
)
returns text[]
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_domains text[];
begin
    if p.role = 'administrator' then
        select coalesce(array_agg(distinct d.domain), array[]::text[])
        into v_domains
        from workspace.domains d
        where d.sensitive is false
           or exists (
               select 1 from workspace.access_grants g
               where g.principal_id = p.id
                 and g.domain = d.domain
           );
    else
        select coalesce(array_agg(distinct g.domain), array[]::text[])
        into v_domains
        from workspace.access_grants g
        where g.principal_id = p.id;
    end if;

    v_domains := array(select distinct x from unnest(v_domains || workspace._topic_implicit(p)) x order by 1);
    return v_domains;
end;
$$;

comment on function workspace._resolve_domains_for_principal(workspace.principals) is
    'Internal: granted domains for a principal row. The sensitivity rule lives here '
    'and ONLY here. The Engine owner also holds curator-made and personal topics (0089).';

revoke all on function workspace._resolve_domains_for_principal(workspace.principals) from public;

-- As in 0050, plus: the topics the owner holds without a grant row
-- (_topic_implicit) let the owner WRITE pages in them, never READ another
-- person's page in them. Reading someone else's page in such a topic needs
-- an explicit grant row, as for any sensitive topic. (The owner's own pages
-- are always theirs to read.)
create or replace function workspace._page_visible(
    p_owner     uuid,
    p_topics    text[],
    p_granted   text[],
    p_principal uuid
)
returns boolean
language sql
stable
as $$
    select coalesce(
        p_principal is not null
        and p_owner is not null
        and (
            p_owner = p_principal
            or (
                p_topics && p_granted
                and exists (select 1 from workspace.principals o
                            where o.id = p_owner and o.active is true)
                and exists (
                    select 1 from unnest(p_topics) t
                    where t = any (p_granted)
                      and (p_principal is distinct from workspace._topic_owner()
                           or not exists (select 1 from workspace.topic_catalogue c
                                          where c.slug = t and (c.created_by = 'curator'
                                                or (c.personal and c.slug in ('personal', 'personal-private'))))
                           or exists (select 1 from workspace.access_grants g
                                      where g.principal_id = p_principal and g.domain = t)))
            )
        ),
        false);
$$;

comment on function workspace._page_visible(uuid, text[], text[], uuid) is
    'Internal: may this caller see this page? The one implementation of the '
    'page rule; every page read function calls it. Unknown means no. The '
    'owner''s grant-free topics (0089) never open another person''s page.';

revoke all on function workspace._page_visible(uuid, text[], text[], uuid) from public;
revoke all on function workspace._page_visible(uuid, text[], text[], uuid) from anon, authenticated;

-- ── domains_apply keeps catalogue topics ────────────────────────────────────

-- As in 0060, plus: a declared topic joins the catalogue, and a config never
-- removes a topic the curator made, or "personal".
create or replace function workspace.domains_apply(p_domains jsonb)
returns integer
language plpgsql
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_item     jsonb;
    v_id       text;
    v_locked   boolean;
    v_ids      text[] := array[]::text[];
    v_stale    text;
    v_owner_id uuid;
begin
    if p_domains is null or jsonb_typeof(p_domains) <> 'array' then
        raise exception 'domains must be a list' using errcode = '22023';
    end if;

    for v_item in select * from jsonb_array_elements(p_domains) loop
        v_id := v_item->>'id';
        if v_id is null or v_id !~ '^[a-z][a-z0-9-]*$' then
            raise exception 'topic id % is not valid', coalesce(v_id, '(missing)')
                using errcode = '22023';
        end if;
        if v_id = 'unclassified' then
            raise exception '"unclassified" is reserved and may not be declared'
                using errcode = '22023';
        end if;
        if v_id = any (v_ids) then
            raise exception 'topic % is declared twice', v_id using errcode = '22023';
        end if;
        if coalesce(btrim(v_item->>'label'), '') = '' then
            raise exception 'topic % needs a label', v_id using errcode = '22023';
        end if;
        v_ids := v_ids || v_id;
        v_locked := coalesce((v_item->>'sensitive')::boolean, false);

        if not v_locked and exists (
            select 1 from workspace.domains d where d.domain = v_id and d.sensitive
        ) then
            raise exception
                'topic % is sensitive; a config cannot unlock it. '
                'Keep "sensitive: true", or have an administrator unlock it', v_id
                using errcode = '42501';
        end if;

        insert into workspace.domains (domain, label, sensitive)
        values (v_id, v_item->>'label', v_locked)
        on conflict (domain) do update
            set label = excluded.label,
                sensitive = excluded.sensitive;
        insert into workspace.topic_catalogue (slug, name, created_by)
        values (v_id, left(btrim(v_item->>'label'), 60), 'owner')
        on conflict (slug) do nothing;
    end loop;

    for v_stale in
        select d.domain from workspace.domains d
        where d.domain <> 'unclassified' and d.domain <> all (v_ids)
          and not exists (select 1 from workspace.source_tags t where t.topic = d.domain)
          and not exists (select 1 from workspace.topic_catalogue c
                          where c.slug = d.domain and (c.created_by = 'curator' or c.slug = 'personal'))
        order by d.domain
    loop
        if exists (select 1 from workspace.documents doc where v_stale = any (doc.domains)) then
            raise exception 'topic % still has documents; retag them before removing it', v_stale
                using errcode = '23503';
        end if;
        if exists (select 1 from workspace.access_grants g where g.domain = v_stale) then
            raise exception 'topic % is still granted to someone; remove the grants first', v_stale
                using errcode = '23503';
        end if;
        delete from workspace.domains where domain = v_stale;
    end loop;

    insert into workspace.domains (domain, label, description, sensitive)
    values ('unclassified', 'Unclassified',
            'Items with no topic tag. Only the owner can see them.', true)
    on conflict (domain) do update set sensitive = true;

    select p.id into v_owner_id
    from workspace.principals p
    join workspace.engine_settings s on s.id
    where lower(btrim(p.email)) = lower(btrim(s.config #>> '{engine,owner,email}'));

    delete from workspace.access_grants g
    where g.domain = 'unclassified'
      and g.principal_id is distinct from v_owner_id;

    if v_owner_id is not null then
        insert into workspace.access_grants (principal_id, domain, granted_by)
        values (v_owner_id, 'unclassified', 'engine_config')
        on conflict (principal_id, domain) do nothing;
    end if;

    return coalesce(array_length(v_ids, 1), 0);
end;
$$;

-- ── seed the catalogue (safe to run twice) ──────────────────────────────────

insert into workspace.topic_catalogue (slug, name, description, created_by)
select d.domain, left(d.label, 60), left(coalesce(d.description, ''), 300), 'owner'
from workspace.domains d
where d.domain <> 'unclassified'
on conflict (slug) do nothing;


-- ── the curator's scope ─────────────────────────────────────────────────────

-- As in 0053, plus: an item with no rule topics writes under the topics it
-- was filed under (auto_topics). Still only topics the owner holds.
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
        array(select t from unnest(case when cardinality(v_item.topics) > 0 then v_item.topics
                                        else v_item.auto_topics end) t
              where t = any(workspace._resolve_domains_for_principal(v_owner))
              order by 1),
        v_item.released_at is not null;
end;
$$;

revoke all on function workspace._curator_item_scope(uuid) from public;
revoke all on function workspace._curator_item_scope(uuid) from anon, authenticated;

-- curator_candidates (0067) with the 0089 reach; exact-topic pages first.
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
          and (not v_private or workspace._page_owner_only(p.topics, p.private))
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

-- curator_page_index (0067) with the 0089 reach.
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
          and (not v_private or workspace._page_owner_only(p.topics, p.private))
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

-- curator_name_match (0067) with the 0089 reach.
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
          and (not v_private or workspace._page_owner_only(p.topics, p.private))
          and p.drawer = p_drawer
    ) x
    where x.score > 0
    order by x.score desc
    limit greatest(1, least(coalesce(p_limit, 3), 10));
end;
$$;

-- curator_contact_touch (0086) with the 0089 reach.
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
          and (not v_private or workspace._page_owner_only(p.topics, p.private))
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

-- curator_page_save (0063), plus: a filed item may update one of the
-- owner's pages in its reach (_curator_reach; an update: the expected hash
-- is given); a new page always has exactly its topics; and a page written
-- from a private item is marked private.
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
begin
    select sc.owner_id, sc.allowed into v_owner, v_allowed
    from workspace._curator_item_scope(p_item_id) sc;

    v_topics := array(select distinct lower(t)
                      from unnest(workspace._jsonb_text_array(p_page->'topics', 'topics')) t
                      order by 1);
    if v_topics is distinct from v_allowed
       and not (p_expected_hash is not null
                and workspace._curator_reach(v_topics, v_allowed, workspace._curator_item_auto(p_item_id))) then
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
    return query select v_saved.id, v_saved.key, v_saved.content_hash, v_saved.created, v_saved.changed, v_saved.updated_at;
end;
$$;

-- ── for the curator (kb_engine) ─────────────────────────────────────────────

-- The catalogue as the curator's filing prompt shows it: each topic with
-- its description, page count and latest page titles (rebuilt from the
-- owner's pages every call), and the owner's last 20 corrections.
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
                'slug', c.slug, 'name', c.name, 'description', c.description,
                'personal', c.personal, 'created_by', c.created_by,
                'pages', (select count(*) from workspace.pages p
                          where p.owner_principal_id = v_owner and p.deleted_at is null and c.slug = any (p.topics)),
                'examples', coalesce((
                    select jsonb_agg(x.title) from (
                        select p.title from workspace.pages p
                        where p.owner_principal_id = v_owner and p.deleted_at is null and c.slug = any (p.topics)
                        order by p.updated_at desc limit 3) x), '[]'::jsonb))
                order by c.personal, c.name)
            from workspace.topic_catalogue c
            where c.slug = any (workspace._resolve_domains_for_principal(
                (select o from workspace.principals o where o.id = v_owner)))), '[]'::jsonb),
        'corrections', coalesce((
            select jsonb_agg(jsonb_build_object(
                'kind', x.kind, 'page_title', x.page_title, 'from', x.from_topic, 'to', x.to_topic)
                order by x.made_at desc)
            from (select * from workspace.topic_corrections order by made_at desc limit 20) x), '[]'::jsonb),
        'curator_made', (select count(*) from workspace.topic_catalogue c where c.created_by = 'curator'),
        'cap', 15);
end;
$$;

-- File one item, once. A repeat returns what was filed. Only the Engine
-- owner's items with no rule topics are filed; any other item is left as
-- it is ({"filed": false}).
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
    v_mode   text := case when p_personal in ('none', 'whole', 'mixed') then p_personal else 'whole' end;
begin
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
    v_topics := workspace._topic_decide(p_item_id, p_topics, v_mode, p_new);
    update workspace.source_items s
       set auto_topics = v_topics, auto_personal = v_mode, auto_filed_at = now()
     where s.id = p_item_id;
    return jsonb_build_object('filed', true, 'topics', to_jsonb(v_topics), 'personal', v_mode,
        -- A private item filed under a topic others can read: it can make
        -- private pages there, never update the shared ones (the run counts it).
        'kept_off_shared', workspace._item_private(v_item.metadata)
                           and not workspace._page_owner_only(v_topics, false));
end;
$$;

-- The oldest open filing request, marked started; null when none.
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
    return jsonb_build_object('id', v_req.id, 'limit', greatest(v_req.page_limit - v_req.pages_read, 0));
end;
$$;

-- The owner's pages not filed yet (no topics, never filed), newest first:
-- what the filing model reads. Never the whole body.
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
          order by p.updated_at desc
          limit greatest(1, least(coalesce(p_limit, 10), 50))) p;
$$;

-- File one unfiled page of the owner's. Only its topics change. A page
-- already filed, or that has topics, is left alone (false).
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
    v_mode   text := case when p_personal in ('none', 'whole', 'mixed') then p_personal else 'whole' end;
begin
    select * into v_page from workspace.pages p
    where p.id = p_page_id and p.deleted_at is null
      and p.owner_principal_id = workspace._topic_owner()
    for update;
    if not found or cardinality(v_page.topics) > 0 or v_page.topics_filed_at is not null then
        return false;
    end if;
    -- Built from an item filed as personal: personal topics only.
    if jsonb_typeof(v_page.sources) = 'array' and exists (
        select 1 from jsonb_array_elements(v_page.sources) s
        join workspace.source_items i
          on i.id = case when s->>'item' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                         then (s->>'item')::uuid end
        where i.auto_personal = 'whole') then
        v_mode := 'whole';
    end if;
    v_topics := workspace._topic_decide(p_page_id, p_topics, v_mode, p_new);
    begin
        return workspace._topic_page_set(p_page_id, v_topics, v_page.owner_principal_id, true);
    exception when sqlstate '22023' then
        -- Another page on this key already has those topics: left unfiled
        -- for the owner (the Topics screen), and not offered again.
        update workspace.pages p set topics_filed_at = now() where p.id = p_page_id;
        return false;
    end;
end;
$$;

create or replace function workspace.curator_backfill_finish(
    p_id uuid, p_filed integer, p_read integer, p_done boolean, p_error text default null)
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
           error = left(p_error, 300)
     where r.id = p_id;
$$;

-- ── for the app (the Engine owner) ──────────────────────────────────────────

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
                      and cardinality(p.topics) = 0 and p.topics_filed_at is null),
        'personal_pages', (select count(*) from workspace.pages p
                           where p.owner_principal_id = v_who.id and p.deleted_at is null
                             and p.topics && array(select c.slug from workspace.topic_catalogue c where c.personal)),
        'curator_made', (select count(*) from workspace.topic_catalogue c where c.created_by = 'curator'),
        'cap', 15,
        'private_kept_off', (select count(*) from workspace.source_items s
                             where s.owner_principal_id = v_who.id and s.deleted_at is null
                               and s.auto_filed_at is not null and workspace._item_private(s.metadata)
                               and not workspace._page_owner_only(s.auto_topics, false)),
        'triage_model', (select s.triage_model from workspace.curator_settings s where s.id),
        'backfill', (select jsonb_build_object('requested_at', r.requested_at, 'started_at', r.started_at,
                                               'finished_at', r.finished_at, 'filed', r.filed,
                                               'limit', r.page_limit, 'error', r.error)
                     from workspace.topic_backfill_requests r order by r.requested_at desc limit 1));
end;
$$;

-- The owner's pages in one topic; '' for pages with no topic; '*personal'
-- for every page in a personal topic.
create or replace function workspace.app_topic_pages(p_email text, p_topic text, p_limit integer default 200)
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
        select jsonb_agg(jsonb_build_object('id', p.id, 'title', p.title, 'drawer', p.drawer,
                                            'topics', to_jsonb(p.topics), 'private', p.private,
                                            'updated_at', p.updated_at)
                         order by p.updated_at desc)
        from (select * from workspace.pages p
              where p.owner_principal_id = v_who.id and p.deleted_at is null
                and case when coalesce(p_topic, '') = '' then cardinality(p.topics) = 0
                         when p_topic = '*personal' then
                             p.topics && array(select c.slug from workspace.topic_catalogue c where c.personal)
                         else p_topic = any (p.topics) end
              order by p.updated_at desc
              limit greatest(1, least(coalesce(p_limit, 200), 1000))) p), '[]'::jsonb);
end;
$$;

-- Move one of the owner's pages: p_from taken off (null: none), p_to put on
-- (null: none). The owner's own choice, so personal and business may mix.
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
    select * into v_page from workspace.pages p
    where p.id = p_page_id and p.owner_principal_id = v_who.id and p.deleted_at is null;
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

-- Make one private page follow its topics again. The owner's explicit
-- action, written to the event log.
create or replace function workspace.app_page_private_clear(p_email text, p_page_id uuid)
returns boolean
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._engine_owner_require(p_email);
begin
    if not exists (select 1 from workspace.pages p
                   where p.id = p_page_id and p.owner_principal_id = v_who.id and p.deleted_at is null) then
        raise exception 'no such page of yours' using errcode = '22023';
    end if;
    perform set_config('kbe.private_clear', p_page_id::text, true);
    update workspace.pages p set private = false where p.id = p_page_id and p.private;
    if not found then
        perform set_config('kbe.private_clear', '', true);
        return false;
    end if;
    perform set_config('kbe.private_clear', '', true);
    insert into workspace.events (service, component, event, level, status, attrs)
    values ('kb-engine', 'topics', 'page.private_cleared', 'info', 'ok',
            jsonb_build_object('actor', v_who.handle, 'page', p_page_id));
    return true;
end;
$$;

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

-- Take a topic off every one of the owner's pages; remove it from the
-- catalogue and tombstone its names; drop the topic itself when nothing
-- else uses it. Refused while anyone else is granted it.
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

-- Merging moves pages to another audience, so it is previewed and
-- confirmed like a grant (_admin_preview / _admin_apply, action
-- 'topic_merge'): how many pages move, how many stay private, who will see
-- the others, and the latest ten titles. A personal topic never merges into
-- a business one.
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

-- As in 0042, plus the topic merge.
create or replace function workspace._admin_run(
    p_who workspace.principals, p_action text, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
begin
    case p_action
        when 'person_add'        then return workspace._admin_do_person_add(p_who, p_args, p_apply);
        when 'grant'             then return workspace._admin_do_grant(p_who, p_args, p_apply);
        when 'revoke'            then return workspace._admin_do_revoke(p_who, p_args, p_apply);
        when 'person_deactivate' then return workspace._admin_do_person_deactivate(p_who, p_args, p_apply);
        when 'person_reactivate' then return workspace._admin_do_person_reactivate(p_who, p_args, p_apply);
        when 'topic_merge'       then return workspace._admin_do_topic_merge(p_who, p_args, p_apply);
        else raise exception 'unknown admin action' using errcode = '22023';
    end case;
end;
$$;

create or replace function workspace.app_topic_merge_preview(p_email text, p_from text, p_into text)
returns jsonb language sql security definer set search_path = workspace, pg_temp
as $$
    select workspace._admin_preview(p_email, 'topic_merge', jsonb_build_object('from', p_from, 'into', p_into));
$$;

create or replace function workspace.app_topic_merge_apply(p_email text, p_from text, p_into text, p_code text)
returns jsonb language sql security definer set search_path = workspace, pg_temp
as $$
    select workspace._admin_apply(p_email, 'topic_merge', jsonb_build_object('from', p_from, 'into', p_into), p_code);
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
    insert into workspace.topic_corrections (kind, from_topic, made_by)
    select 'delete', c.name, v_who.id from workspace.topic_catalogue c where c.slug = p_topic;
    return workspace._topic_remove(v_who.id, p_topic, null);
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

-- Ask the curator to file at most p_limit existing pages on its next run.
create or replace function workspace.app_topic_backfill_request(p_email text, p_limit integer)
returns uuid
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._engine_owner_require(p_email);
    v_id  uuid;
begin
    if p_limit is null or p_limit not between 1 and 500 then
        raise exception 'file 1 to 500 pages at a time' using errcode = '22023';
    end if;
    if exists (select 1 from workspace.topic_backfill_requests r where r.finished_at is null) then
        raise exception 'a filing run is already waiting or running' using errcode = '22023';
    end if;
    insert into workspace.topic_backfill_requests (requested_by, page_limit)
    values (v_who.id, p_limit) returning id into v_id;
    return v_id;
end;
$$;

-- ── a grant shows the topic's pages first ───────────────────────────────────

-- As in 0033, plus: the preview names how many pages the topic holds and
-- the latest ten (title and drawer) that the administrator asking may see,
-- so the person says yes to them.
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

    select count(*) filter (where not p.private), count(*) filter (where p.private) into v_count, v_private
    from workspace.pages p
    where p.deleted_at is null and v_topic = any (p.topics);
    -- Titles only of pages the administrator asking may see themselves.
    select string_agg(format('- %s (%s)', x.title, x.drawer), E'\n' order by x.updated_at desc) into v_titles
    from (select p.title, p.drawer, p.updated_at from workspace.pages p
          where p.deleted_at is null and v_topic = any (p.topics) and not p.private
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
                    then format(' %s private pages stay visible only to their owner.', v_private) else '' end
            || case when exists (select 1 from workspace.topic_catalogue c where c.slug = v_topic and c.personal)
                    then format(E'\nThis is a personal topic: its %s pages are personal.', v_count + v_private) else '' end
            || case when v_titles is not null
                    then format(E' The latest you can see:\n%s', v_titles) else '' end,
        'audit', jsonb_build_object('target', v_person.handle, 'topic', v_topic,
                                    'sensitive', v_domain.sensitive));
end;
$$;

-- ── private pages are their owner's alone ───────────────────────────────────

-- May this caller read this page row? _page_visible, with the 0089 rule: a
-- private page is read as if it had no topics, so only its owner sees it,
-- whatever its topics and whoever holds them. Every page read calls this.
create or replace function workspace._page_readable(p workspace.pages, p_granted text[], p_principal uuid)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select workspace._page_visible(p.owner_principal_id,
               case when p.private then array[]::text[] else p.topics end, p_granted, p_principal);
$$;

-- Every page read that used _page_visible, as in the migration named, with
-- one change: it calls _page_readable with the page row instead.

-- entity_find (0050_page_reads.sql): 1 visibility check(s).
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
           p.drawer, p.key, p.title, p.aliases, p.description, p.fields, p.topics,
           p.status, p.reviewed, p.tags, p.related, p.sources, p.body,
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

-- entity_rows (0050_page_reads.sql): 1 visibility check(s).
create or replace function workspace.entity_rows(
    p_oauth_subject text,
    p_drawer        text,
    p_limit         integer default 2000
)
returns table (
    id            uuid,
    owner_handle  text,
    is_own        boolean,
    drawer        text,
    key           text,
    title         text,
    description   text,
    fields        jsonb,
    status        text,
    reviewed      timestamptz,
    updated_at    timestamptz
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
begin
    if v_principal is null then
        return;
    end if;
    v_granted := coalesce(
        workspace.resolve_domains_for_oauth_subject(p_oauth_subject), array[]::text[]);

    return query
    select p.id, o.handle, p.owner_principal_id = v_principal, p.drawer, p.key,
           p.title, p.description, p.fields, p.status, p.reviewed, p.updated_at
    from workspace.pages p
    join workspace.principals o on o.id = p.owner_principal_id
    where p.deleted_at is null
      and (p_drawer is null or p.drawer = p_drawer)
      and workspace._page_readable(p, v_granted, v_principal)
    order by p.key, (p.owner_principal_id = v_principal) desc, p.updated_at desc
    limit greatest(1, least(coalesce(p_limit, 2000), 5000));
end;
$$;

-- page_related (0050_page_reads.sql): 3 visibility check(s).
create or replace function workspace.page_related(
    p_oauth_subject text,
    p_keys          text[],
    p_limit         integer default 10
)
returns table (
    from_key      text,
    direction     text,
    reason        text,
    id            uuid,
    owner_handle  text,
    is_own        boolean,
    drawer        text,
    key           text,
    title         text,
    description   text,
    updated_at    timestamptz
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
    v_keys      text[];
begin
    if v_principal is null then
        return;
    end if;
    v_granted := coalesce(
        workspace.resolve_domains_for_oauth_subject(p_oauth_subject), array[]::text[]);
    select coalesce(array_agg(distinct lower(btrim(k))), array[]::text[]) into v_keys
    from unnest(coalesce(p_keys, array[]::text[])) k
    where length(btrim(k)) > 0;

    return query
    with src as (
        -- The pages the caller may see on the asked keys.
        select s.id, s.key
        from workspace.pages s
        where s.deleted_at is null
          and s.key = any(v_keys)
          and workspace._page_readable(s, v_granted, v_principal)
    ),
    edges as (
        select s.key as from_key, 'out'::text as direction, l.reason, l.target_key as other_key
        from src s join workspace.page_links l on l.page_id = s.id
        union
        select l.target_key, 'in'::text, l.reason, b.key
        from workspace.page_links l
        join workspace.pages b on b.id = l.page_id
        where l.target_key = any(v_keys)
          and b.deleted_at is null
          and workspace._page_readable(b, v_granted, v_principal)
    ),
    hits as (
        select distinct on (p.id)
               e.from_key, e.direction, e.reason, p.id, o.handle,
               p.owner_principal_id = v_principal as own, p.drawer, p.key,
               p.title, p.description, p.updated_at
        from edges e
        join workspace.pages p on p.key = e.other_key and p.deleted_at is null
        join workspace.principals o on o.id = p.owner_principal_id
        where not (p.key = any(v_keys))
          and workspace._page_readable(p, v_granted, v_principal)
        order by p.id, e.direction desc, e.reason
    )
    select h.from_key, h.direction, h.reason, h.id, h.handle, h.own, h.drawer,
           h.key, h.title, h.description, h.updated_at
    from hits h
    order by h.own desc, h.updated_at desc
    limit greatest(1, least(coalesce(p_limit, 10), 50)) * 3;
end;
$$;

-- _pages_search_core (0075_cataloguer_index_clerk.sql): 1 visibility check(s).
create or replace function workspace._pages_search_core(
    p_principal     uuid,
    p_granted       text[],
    query_text      text,
    query_embedding vector(384),
    match_count     integer default 10
)
returns table (
    id            uuid,
    owner_handle  text,
    is_own        boolean,
    drawer        text,
    key           text,
    title         text,
    description   text,
    distillation  text,
    fields        jsonb,
    updated_at    timestamptz,
    score         double precision
)
language plpgsql
stable
security definer
set search_path = workspace, public, pg_temp
as $$
#variable_conflict use_column
declare
    v_granted   text[]  := coalesce(p_granted, array[]::text[]);
    v_query     tsquery := websearch_to_tsquery('english', coalesce(query_text, ''));
    v_count     integer := greatest(1, least(coalesce(match_count, 10), 50));
begin
    if p_principal is null then
        return;
    end if;

    return query
    with visible as (
        select p.*
        from workspace.pages p
        where p.deleted_at is null
          and workspace._page_readable(p, v_granted, p_principal)
    ),
    kw as (
        select v.id as page_id,
               row_number() over (order by ts_rank_cd(v.tsv, v_query) desc) as rnk
        from visible v
        where v.tsv @@ v_query
        order by ts_rank_cd(v.tsv, v_query) desc
        limit 200
    ),
    vec as (
        select v.id as page_id,
               row_number() over (order by v.embedding <=> query_embedding) as rnk
        from visible v
        where v.embedding is not null and query_embedding is not null
        order by v.embedding <=> query_embedding
        limit 200
    ),
    fused as (
        select coalesce(k.page_id, x.page_id) as page_id,
               coalesce(1.0::double precision / (60 + k.rnk), 0.0)
             + coalesce(1.0::double precision / (60 + x.rnk), 0.0) as rrf
        from kw k
        full outer join vec x on x.page_id = k.page_id
    )
    select p.id, o.handle, p.owner_principal_id = p_principal, p.drawer, p.key,
           p.title, p.description, p.distillation, p.fields, p.updated_at, f.rrf
    from fused f
    join workspace.pages p on p.id = f.page_id
    join workspace.principals o on o.id = p.owner_principal_id
    order by f.rrf desc
    limit v_count * 3;
end;
$$;

-- entity_list_rows (0087_app_entity_rows.sql): 1 visibility check(s).
create or replace function workspace.entity_list_rows(
    p_oauth_subject text,
    p_drawer        text,
    p_has_field     text    default null,
    p_desc          boolean default false,
    p_limit         integer default 2000
)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, public, pg_temp
as $$
declare
    v_principal uuid := workspace._principal_id_for_oauth_subject(p_oauth_subject);
    v_granted   text[];
    v_limit     integer := greatest(1, least(coalesce(p_limit, 2000), 5000));
    v_field     text := nullif(btrim(coalesce(p_has_field, '')), '');
    v_rows      jsonb;
    v_count     integer;
begin
    if v_principal is null then
        return jsonb_build_object('rows', '[]'::jsonb, 'truncated', false);
    end if;
    if v_field is not null and v_field !~ '^[a-z][a-z0-9_-]{0,63}$' then
        raise exception 'unknown field' using errcode = '22023';
    end if;
    v_granted := coalesce(
        workspace.resolve_domains_for_oauth_subject(p_oauth_subject), array[]::text[]);

    select coalesce(jsonb_agg(jsonb_build_object(
               'id', r.id, 'owner_handle', r.handle, 'is_own', r.is_own, 'drawer', r.drawer,
               'key', r.key, 'title', r.title, 'description', r.description, 'fields', r.fields,
               'status', r.status, 'reviewed', r.reviewed, 'updated_at', r.updated_at)
             order by r.n), '[]'::jsonb),
           count(*)
      into v_rows, v_count
    from (select p.id, o.handle, p.owner_principal_id = v_principal as is_own, p.drawer, p.key,
                 p.title, p.description, p.fields, p.status, p.reviewed, p.updated_at,
                 row_number() over (order by
                     case when v_field is not null and not coalesce(p_desc, false) then p.fields ->> v_field end asc,
                     case when v_field is not null and coalesce(p_desc, false) then p.fields ->> v_field end desc,
                     p.key, (p.owner_principal_id = v_principal) desc, p.updated_at desc, p.id) as n
          from workspace.pages p
          join workspace.principals o on o.id = p.owner_principal_id
          where p.deleted_at is null
            and (p_drawer is null or p.drawer = p_drawer)
            and workspace._page_readable(p, v_granted, v_principal)
            and (v_field is null
                 or coalesce(btrim(p.fields ->> v_field), '') <> '')
          order by n
          limit v_limit + 1) r;

    if v_count > v_limit then
        v_rows := v_rows - v_limit;
    end if;
    return jsonb_build_object('rows', v_rows, 'truncated', v_count > v_limit);
end;
$$;

-- page_import (0079_page_import_key_only.sql), plus: the owner may import into the topics they hold
-- without a grant row (_topic_implicit), and "private": true is kept.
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
    v_page     jsonb := p_page - 'created' - 'updated' - 'attendees' - 'restore' - 'key_only';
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

-- backup_pages (0056_backup_import.sql), plus the private flag, so a restore keeps it.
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
            'private', p.private,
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

-- ── grants ──────────────────────────────────────────────────────────────────

do $$
declare
    v_fn regprocedure;
begin
    for v_fn in
        select p.oid::regprocedure from pg_proc p
        where p.pronamespace = 'workspace'::regnamespace
          and p.proname in ('_topic_norm', '_topic_owner', '_topic_find', '_topic_new_slug',
                            '_topic_personal_default', '_topic_decide', '_topic_page_set',
                            '_curator_item_auto', '_curator_reach', '_topic_remove', '_admin_do_grant',
                            '_item_private', '_topic_private', '_topic_implicit', '_pages_private_mark',
                            '_admin_do_topic_merge', '_admin_run', '_page_readable', '_page_visible',
                            '_page_owner_only', '_curator_item_private')
    loop
        execute format('revoke all on function %s from public', v_fn);
        execute format('revoke all on function %s from anon, authenticated', v_fn);
    end loop;
    for v_fn in
        select p.oid::regprocedure from pg_proc p
        where p.pronamespace = 'workspace'::regnamespace
          and p.proname in ('curator_topic_catalogue', 'curator_item_file', 'curator_backfill_next',
                            'curator_backfill_pages', 'curator_page_file', 'curator_backfill_finish',
                            'app_topic_catalogue', 'app_topic_pages', 'app_topic_page_move',
                            'app_topic_rename', 'app_topic_merge_preview', 'app_topic_merge_apply',
                            'app_topic_delete', 'app_page_private_clear',
                            'app_topic_personal_set', 'app_topic_backfill_request',
                            'curator_candidates', 'curator_page_index', 'curator_name_match',
                            'curator_contact_touch', 'curator_page_save')
    loop
        execute format('revoke all on function %s from public', v_fn);
        execute format('revoke all on function %s from anon, authenticated', v_fn);
        execute format('grant execute on function %s to kb_engine', v_fn);
    end loop;
end $$;

-- VERIFY ------------------------------------------------------------------
-- select slug, name, personal, created_by from workspace.topic_catalogue order by slug;
-- select workspace.curator_topic_catalogue();
-- select count(*) from workspace.pages where topics_filed_at is null and cardinality(topics) = 0;
--
-- ROLLBACK ----------------------------------------------------------------
-- Re-apply 0014 (_resolve_domains_for_principal), 0033 (_admin_do_grant),
-- 0042 (_admin_run), 0050 (entity_find, entity_rows, page_related), 0056
-- (backup_pages), 0075 (_pages_search_core), 0079 (page_import), 0087
-- (entity_list_rows),
-- 0053 (_curator_item_scope), 0060 (domains_apply), 0063 (curator_page_save),
-- 0067 (curator_candidates, curator_page_index, curator_name_match) and 0086
-- (curator_contact_touch); then
-- drop function workspace.curator_topic_catalogue(), workspace.curator_item_file(uuid, text[], text, jsonb),
--   workspace.curator_backfill_next(), workspace.curator_backfill_pages(integer),
--   workspace.curator_page_file(uuid, text[], text, jsonb),
--   workspace.curator_backfill_finish(uuid, integer, integer, boolean, text), workspace.app_topic_catalogue(text),
--   workspace.app_topic_pages(text, text, integer), workspace.app_topic_page_move(text, uuid, text, text),
--   workspace.app_topic_rename(text, text, text, text), workspace.app_topic_merge_preview(text, text, text),
--   workspace.app_topic_merge_apply(text, text, text, text), workspace.app_page_private_clear(text, uuid),
--   workspace.app_topic_delete(text, text), workspace.app_topic_personal_set(text, text, boolean),
--   workspace.app_topic_backfill_request(text, integer), workspace._topic_remove(uuid, text, text),
--   workspace._topic_page_set(uuid, text[], uuid, boolean), workspace._topic_decide(uuid, text[], text, jsonb),
--   workspace._topic_personal_default(), workspace._topic_new_slug(text), workspace._topic_find(text),
--   workspace._topic_owner(), workspace._topic_norm(text), workspace._curator_item_auto(uuid),
--   workspace._curator_reach(text[], text[], boolean);
-- drop table workspace.topic_backfill_requests, workspace.topic_corrections, workspace.topic_names,
--   workspace.topic_proposals, workspace.topic_catalogue;
-- alter table workspace.source_items drop column auto_topics, drop column auto_personal, drop column auto_filed_at;
-- drop trigger pages_private_mark on workspace.pages; drop function workspace._pages_private_mark(),
--   workspace._item_private(jsonb), workspace._topic_private(text), workspace._topic_implicit(workspace.principals),
--   workspace._admin_do_topic_merge(workspace.principals, jsonb, boolean),
--   workspace._page_readable(workspace.pages, text[], uuid); re-apply 0050 (_page_visible);
-- alter table workspace.pages drop column topics_filed_at, drop column private;

-- 0116_member_filing.sql
-- Quantabase 1.1, slice S7 (part A): the writer files a member's NEW pages into
-- the member's own topics. It only organises. It never shares.
--
-- WHY A TABLE. A page's topics column (pages.topics) is read by the writer's
-- reach rule (_curator_reach) and the twin check: a page whose topics are not
-- the item's topics cannot be updated by a later item for the same key, and a
-- second page (a twin) is made. An own topic is a label for sharing, not a scope
-- for the writer. So what the member filer decides lives in its own table,
-- own_topic_pages, which no writer, reach or twin path reads.
--
-- WHAT IS ADDED
--   own_topic_pages          membership only: (own topic, page). Never feeds share_topics or
--                            any access function. A page in a topic by a row here and by
--                            nothing else is readable by its owner only.
--   own_topic_looked         one row per page the member filer has looked at (or must retry).
--   curator_settings.member_filing_since
--                            set to now() by this migration: only pages made after it are
--                            looked at, each once. Old pages are PART B's "Find pages".
--   _in_own_topic            "is this page in this own topic": pages.topics or a row above.
--   curator_member_next      ONE person's bundle: their own topics and their waiting new pages.
--   curator_member_file_page the answer for one page; the database keeps only slugs that are
--                            in the page owner's own topics (at most two).
--   curator_member_retry_later  puts pages back with the usual back-off (3 tries, then done).
--   three S4 functions       count a topic's pages through _in_own_topic (section E).
-- Every new function runs as kb_engine only (the background writer); no person calls one.
-- Not changed: _curator_item_scope, _curator_reach, curator_page_save, curator_item_file,
-- curator_page_file, _page_share_topics_if, _page_visible, _page_readable,
-- _resolve_domains_for_principal, and every other owner-path function.
-- The Engine owner is not part of this step (their filing stays as it is).
--
-- Run order: after 0115. Idempotent.

-- A. S6 follow-up: the 0115 one-off functions must never be called again ---------------

comment on function workspace._admins_keep_reads() is
    'Ran once in 0115. Never call again: it would give administrators back topics that were stopped.';
comment on function workspace._admin_old_read_rule(workspace.principals) is
    'Ran once in 0115. Never call again: it would give administrators back topics that were stopped.';

-- B. Tables ------------------------------------------------------------------------------

create table if not exists workspace.own_topic_pages (
    topic    text        not null references workspace.own_topics (slug) on delete cascade,
    page_id  uuid        not null references workspace.pages (id) on delete cascade,
    added_at timestamptz not null default now(),
    how      text        not null default 'writer',
    constraint own_topic_pages_pk primary key (topic, page_id),
    constraint own_topic_pages_how check (how in ('writer', 'find'))
);
comment on table workspace.own_topic_pages is
    'Which pages sit in which own topic because the writer or "Find pages" put them there (0116). Membership only: it never feeds share_topics or any access function, and no writer, reach or twin path reads it. Hand-made membership stays in pages.topics.';
create index if not exists own_topic_pages_page on workspace.own_topic_pages (page_id);
alter table workspace.own_topic_pages enable row level security;
revoke all on workspace.own_topic_pages from public, anon, authenticated, service_role, kb_engine;

create table if not exists workspace.own_topic_looked (
    page_id   uuid primary key references workspace.pages (id) on delete cascade,
    looked_at timestamptz,
    tries     integer     not null default 0,
    retry_at  timestamptz
);
comment on table workspace.own_topic_looked is
    'Pages the member filer has looked at (looked_at set) or must try again (retry_at) (0116). A page is looked at once.';
alter table workspace.own_topic_looked enable row level security;
revoke all on workspace.own_topic_looked from public, anon, authenticated, service_role, kb_engine;
do $$
begin
    if exists (select 1 from pg_roles where rolname = 'kb_support') then
        revoke all on workspace.own_topic_pages from kb_support;
        revoke all on workspace.own_topic_looked from kb_support;
    end if;
end $$;

alter table workspace.curator_settings add column if not exists member_filing_since timestamptz;
comment on column workspace.curator_settings.member_filing_since is
    'Only pages made after this are looked at by the member filer (0116, set when the migration ran). Null: the member filer is off.';
update workspace.curator_settings set member_filing_since = now() where member_filing_since is null;

-- C. Helpers -----------------------------------------------------------------------------

create or replace function workspace._in_own_topic(p_topics text[], p_page_id uuid, p_slug text)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select p_slug = any (coalesce(p_topics, array[]::text[]))
        or exists (select 1 from workspace.own_topic_pages t where t.page_id = p_page_id and t.topic = p_slug);
$$;

-- A person the member filer works for: active, not a viewer, not an agent, not the Engine owner.
create or replace function workspace._member_can_file(p workspace.principals)
returns boolean
language sql
stable
set search_path = workspace, pg_temp
as $$
    select p.id is not null and p.active is true
       and p.role is distinct from 'viewer'
       and coalesce(p.kind, 'person') <> 'agent'
       and p.id is distinct from workspace._topic_owner();
$$;

-- D. The member filer's functions (kb_engine only) ----------------------------------------

-- The oldest waiting person's bundle (their own topics + their waiting new pages), or null.
create or replace function workspace.curator_member_next(p_limit integer default 10)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_since  timestamptz := (select s.member_filing_since from workspace.curator_settings s where s.id);
    v_n      integer := greatest(1, least(coalesce(p_limit, 10), 25));
    v_person uuid;
begin
    if v_since is null then
        return null;
    end if;
    select p.owner_principal_id into v_person
    from workspace.pages p
    join workspace.principals o on o.id = p.owner_principal_id and workspace._member_can_file(o)
    left join workspace.own_topic_looked l on l.page_id = p.id
    where p.deleted_at is null and not p.private and p.created_at > v_since
      and (l.page_id is null or (l.looked_at is null and (l.retry_at is null or l.retry_at <= now())))
      and not workspace._topics_personal(p.topics)
      and exists (select 1 from workspace.own_topics t where t.owner_principal_id = p.owner_principal_id)
    order by p.created_at, p.id
    limit 1;
    if v_person is null then
        return null;
    end if;
    return jsonb_build_object(
        'person', v_person,
        'topics', coalesce((
            select jsonb_agg(jsonb_build_object('slug', t.slug, 'name', t.name, 'description', t.description,
                       'pages', (select count(*) from workspace.pages x
                                 where x.owner_principal_id = v_person and x.deleted_at is null
                                   and workspace._in_own_topic(x.topics, x.id, t.slug)))
                       order by lower(t.name), t.slug)
            from workspace.own_topics t where t.owner_principal_id = v_person), '[]'::jsonb),
        'pages', coalesce((
            select jsonb_agg(jsonb_build_object('id', w.id, 'drawer', w.drawer, 'title', w.title,
                       'description', coalesce(w.description, ''), 'text', workspace._topic_page_brief(w, 400))
                       order by w.created_at, w.id)
            from (select p.* from workspace.pages p
                  left join workspace.own_topic_looked l on l.page_id = p.id
                  where p.owner_principal_id = v_person
                    and p.deleted_at is null and not p.private and p.created_at > v_since
                    and (l.page_id is null or (l.looked_at is null and (l.retry_at is null or l.retry_at <= now())))
                    and not workspace._topics_personal(p.topics)
                  order by p.created_at, p.id
                  limit v_n) w), '[]'::jsonb));
end;
$$;

-- One page's answer. Only slugs in the page OWNER's own topics are kept (at most two); an
-- empty answer is fine. The page is marked looked at either way.
create or replace function workspace.curator_member_file_page(p_page_id uuid, p_topics text[])
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_page workspace.pages%rowtype;
    v_who  workspace.principals%rowtype;
    v_keep text[];
begin
    select * into v_page from workspace.pages p
    where p.id = p_page_id and p.deleted_at is null and not p.private;
    if not found then
        return jsonb_build_object('filed', 0, 'topics', '[]'::jsonb);
    end if;
    select * into v_who from workspace.principals o where o.id = v_page.owner_principal_id;
    if not workspace._member_can_file(v_who) or workspace._topics_personal(v_page.topics) then
        return jsonb_build_object('filed', 0, 'topics', '[]'::jsonb);
    end if;
    v_keep := array(
        select o.slug
        from unnest(coalesce(p_topics, array[]::text[])) with ordinality as t(s, n)
        join workspace.own_topics o on o.slug = lower(btrim(t.s)) and o.owner_principal_id = v_who.id
        group by o.slug order by min(t.n) limit 2);
    begin
        insert into workspace.own_topic_pages (topic, page_id, how)
        select s, v_page.id, 'writer' from unnest(v_keep) s
        on conflict do nothing;
    exception when foreign_key_violation then
        v_keep := array[]::text[];
    end;
    insert into workspace.own_topic_looked (page_id, looked_at) values (v_page.id, now())
    on conflict (page_id) do update set looked_at = now(), retry_at = null;
    return jsonb_build_object('filed', cardinality(v_keep), 'topics', to_jsonb(v_keep));
end;
$$;

-- Pages the model could not answer for: try again later (the usual back-off); on the third try
-- the page is done, with nothing filed.
create or replace function workspace.curator_member_retry_later(p_page_ids uuid[])
returns integer
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_n integer;
begin
    if p_page_ids is null or cardinality(p_page_ids) = 0 or cardinality(p_page_ids) > 50 then
        return 0;
    end if;
    insert into workspace.own_topic_looked as l (page_id, tries, retry_at)
    select p.id, 1, workspace._topic_retry_after(1)
    from workspace.pages p
    where p.id = any (p_page_ids) and p.deleted_at is null
    on conflict (page_id) do update
       set tries = l.tries + 1,
           retry_at = workspace._topic_retry_after(l.tries + 1),
           looked_at = case when l.looked_at is not null or l.tries + 1 >= 3 then coalesce(l.looked_at, now()) end
     where l.looked_at is null;
    get diagnostics v_n = row_count;
    return v_n;
end;
$$;


-- E. The three S4 places that count a topic's pages ----------------------------------------
-- Each differs from its 0113 text only where it asks "is the page in this topic".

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

create or replace function workspace.app_my_topic_remove_preview(p_email text, p_topic text)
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
    return jsonb_build_object(
        'topic', v_t.slug, 'name', v_t.name,
        'shares', (select count(*) from workspace.access_grants g
                   where g.domain = v_t.slug and g.principal_id <> v_who.id),
        'pages', (select count(*) from workspace.pages p
                  where p.deleted_at is null and p.owner_principal_id = v_who.id and workspace._in_own_topic(p.topics, p.id, v_t.slug)),
        'items', (select count(*) from workspace.source_items s
                  where s.deleted_at is null and (v_t.slug = any (s.topics) or v_t.slug = any (s.auto_topics))),
        'rules', (select count(*) from workspace.source_accounts a
                  cross join lateral workspace._src_current(a.id) cur
                  cross join lateral jsonb_array_elements(cur.rules) r
                  where r->>'topic' = v_t.slug));
end;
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
                       'shared_with', coalesce((
                           select jsonb_agg(jsonb_build_object('id', q.id, 'name', q.display_name) order by lower(q.display_name), q.id)
                           from workspace.access_grants g join workspace.principals q on q.id = g.principal_id
                           where g.domain = o.slug and g.principal_id <> v_who.id), '[]'::jsonb))
                   order by lower(o.name), o.slug)
            from workspace.own_topics o where o.owner_principal_id = v_who.id), '[]'::jsonb));
end;
$$;


-- F. Grants ------------------------------------------------------------------------------

revoke all on function workspace._in_own_topic(text[], uuid, text) from public, anon, authenticated;
revoke all on function workspace._member_can_file(workspace.principals) from public, anon, authenticated;
revoke all on function workspace.curator_member_next(integer) from public, anon, authenticated;
revoke all on function workspace.curator_member_file_page(uuid, text[]) from public, anon, authenticated;
revoke all on function workspace.curator_member_retry_later(uuid[]) from public, anon, authenticated;
grant execute on function workspace.curator_member_next(integer) to kb_engine;
grant execute on function workspace.curator_member_file_page(uuid, text[]) to kb_engine;
grant execute on function workspace.curator_member_retry_later(uuid[]) to kb_engine;

-- VERIFY ---------------------------------------------------------------------------------
-- select workspace.curator_member_next(5);
-- select topic, count(*) from workspace.own_topic_pages group by 1;
--
-- ROLLBACK -------------------------------------------------------------------------------
-- Re-apply 0113 for _own_topic_pages, app_my_topic_remove_preview and app_my_topics, then:
-- drop function if exists workspace.curator_member_next(integer), workspace.curator_member_file_page(uuid, text[]),
--   workspace.curator_member_retry_later(uuid[]), workspace._member_can_file(workspace.principals),
--   workspace._in_own_topic(text[], uuid, text);
-- drop table if exists workspace.own_topic_pages, workspace.own_topic_looked;
-- alter table workspace.curator_settings drop column if exists member_filing_since;

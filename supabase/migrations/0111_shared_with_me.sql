-- 0111_shared_with_me.sql
--
-- Quantabase 1.1, slice S2: "Shared with me" in the app.
--
-- The app showed a person only their own pages. Pages other people shared
-- with them could be read through Claude only. These four functions show
-- those pages in the app, and show NO MORE than the read tools already
-- return to the same person (entity_find, entity_rows, document_get).
--
-- The one rule is the existing one: _page_readable, with the caller's held
-- topics from _resolve_domains_for_principal (what the tools use). Nothing
-- here changes who can read anything. New functions only; no existing
-- function is touched.
--
-- Returned, per page: id, key, shelf, template, title, description, fields,
-- text, updated date, checked date and status, owner's name and handle, the
-- topics that make it readable to this caller (the page's share topics that
-- the caller holds: a subset of what entity_find returns), and related keys.
-- NOT returned: sources, history, the share list, the private flag, pins,
-- created date, content hash, topics the caller does not hold.
--
--   _shared_pages(person, id, body, search)   internal; every other-person page
--                                             this person may read, once each
--   app_shared_tree(email)                    who shares with me: people, topics, counts
--   app_shared_pages(email, owner, topic, query, sort, offset, limit)
--                                             the list, with the total
--   app_shared_page_view(email, id)           one page for reading; null when
--                                             missing or not readable (the same answer)
--   app_shared_link_check(email, keys)        of these page keys, the ones this
--                                             person can read (their own page first)

create or replace function workspace._shared_pages(
    p_who    workspace.principals,
    p_id     uuid    default null,
    p_body   boolean default false,
    p_search boolean default false
)
returns table (
    id           uuid,
    key          text,
    drawer       text,
    template     text,
    title        text,
    description  text,
    aliases      text[],
    tsv          tsvector,
    body         text,
    fields       jsonb,
    related      text[],
    status       text,
    reviewed     timestamptz,
    updated_at   timestamptz,
    owner_handle text,
    owner_name   text,
    topics       text[]
)
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
#variable_conflict use_column
declare
    v_granted text[] := coalesce(workspace._resolve_domains_for_principal(p_who), array[]::text[]);
begin
    return query
    -- The text only when asked (the one-page view); the other-names and search vector only for
    -- the list. The tree and the list never carry a page's text.
    select p.id, p.key, p.drawer, p.template, p.title, p.description,
           case when p_search then p.aliases end, case when p_search then p.tsv end,
           case when p_body then p.body end,
           p.fields, p.related, p.status, p.reviewed, p.updated_at, o.handle, o.display_name,
           -- Only the topics that make THIS page readable to THIS person: each share topic is
           -- tested alone by the one rule (the Engine owner's clause included).
           array(select t from unnest(p.share_topics) t
                 where workspace._page_readable(
                           jsonb_populate_record(p, jsonb_build_object('share_topics', jsonb_build_array(t))),
                           v_granted, p_who.id)
                 order by t)
    from workspace.pages p
    join workspace.principals o on o.id = p.owner_principal_id
    where (p_id is null or p.id = p_id)
      and p.deleted_at is null
      and p.owner_principal_id <> p_who.id
      and workspace._page_readable(p, v_granted, p_who.id);
end;
$$;

create or replace function workspace.app_shared_tree(p_email text)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._app_person(p_email);
begin
    -- One pass over the shared pages (no text, no search vector), then people and topics from it.
    return jsonb_build_object('people', coalesce((
        with s as materialized (
            select x.owner_handle, x.owner_name, x.updated_at, x.topics
            from workspace._shared_pages(v_who) x),
        pt as (
            select s.owner_handle, u.topic, count(*) as n
            from s, unnest(s.topics) u(topic)
            group by s.owner_handle, u.topic),
        pp as (
            select s.owner_handle, max(s.owner_name) as owner_name, count(*) as pages, max(s.updated_at) as newest
            from s group by s.owner_handle)
        select jsonb_agg(jsonb_build_object(
                   'handle', pp.owner_handle, 'name', pp.owner_name, 'pages', pp.pages, 'newest', pp.newest,
                   'topics', (select jsonb_agg(jsonb_build_object(
                                          'topic', pt.topic,
                                          'name', coalesce(c.name, d.label, pt.topic),
                                          'pages', pt.n) order by pt.topic)
                              from pt
                              left join workspace.topic_catalogue c on c.slug = pt.topic
                              left join workspace.domains d on d.domain = pt.topic
                              where pt.owner_handle = pp.owner_handle))
               order by pp.newest desc, pp.owner_name)
        from pp), '[]'::jsonb));
end;
$$;

create or replace function workspace.app_shared_pages(
    p_email  text,
    p_owner  text    default null,
    p_topic  text    default null,
    p_query  text    default null,
    p_sort   text    default 'updated',
    p_offset integer default 0,
    p_limit  integer default 50
)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
#variable_conflict use_column
declare
    v_who   workspace.principals%rowtype := workspace._app_person(p_email);
    v_q     text := nullif(lower(btrim(coalesce(p_query, ''))), '');
    v_tsq   tsquery;
    v_owner text := nullif(btrim(coalesce(p_owner, '')), '');
    v_topic text := nullif(btrim(coalesce(p_topic, '')), '');
    v_off   integer := greatest(0, coalesce(p_offset, 0));
    v_lim   integer := greatest(1, least(coalesce(p_limit, 50), 200));
    v_total integer;
    v_rows  jsonb;
begin
    if v_q is not null then
        v_q := left(v_q, 100);
        v_tsq := websearch_to_tsquery('english', v_q);
    end if;
    return (
        with hits as (
            select s.*,
                   case
                       when v_q is null then 1
                       when strpos(lower(s.title), v_q) > 0 or strpos(s.key, v_q) > 0
                            or strpos(lower(coalesce(array_to_string(s.aliases, ' '), '')), v_q) > 0 then 1
                       when strpos(lower(coalesce(s.description, '')), v_q) > 0 then 2
                       else 3
                   end as grp
            from workspace._shared_pages(v_who, null, false, true) s
            where (v_owner is null or s.owner_handle = v_owner)
              and (v_topic is null or v_topic = any (s.topics))
              and (v_q is null
                   or strpos(lower(s.title), v_q) > 0 or strpos(s.key, v_q) > 0
                   or strpos(lower(coalesce(array_to_string(s.aliases, ' '), '')), v_q) > 0
                   or strpos(lower(coalesce(s.description, '')), v_q) > 0
                   or (v_tsq is not null and numnode(v_tsq) > 0 and s.tsv @@ v_tsq))
        )
        select jsonb_build_object(
            'total', (select count(*) from hits),
            'rows', coalesce((
                select jsonb_agg(jsonb_build_object(
                           'id', r.id, 'title', r.title, 'description', r.description, 'drawer', r.drawer,
                           'owner_handle', r.owner_handle, 'owner_name', r.owner_name, 'topics', to_jsonb(r.topics),
                           'status', r.status, 'reviewed', r.reviewed, 'updated_at', r.updated_at)
                         order by r.n)
                from (select h.*, row_number() over (order by
                                 case when p_sort = 'title' then lower(h.title) end asc,
                                 case when p_sort = 'owner' then lower(h.owner_name) end asc,
                                 case when p_sort not in ('title', 'owner') then h.grp end asc,
                                 h.updated_at desc, h.id) as n
                      from hits h) r
                where r.n > v_off and r.n <= v_off + v_lim), '[]'::jsonb)));
end;
$$;

create or replace function workspace.app_shared_page_view(p_email text, p_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._app_person(p_email);
begin
    return (
        select jsonb_build_object(
                   'id', s.id, 'key', s.key, 'drawer', s.drawer, 'template', s.template,
                   'title', s.title, 'description', s.description, 'fields', s.fields, 'body', s.body,
                   'status', s.status, 'reviewed', s.reviewed, 'updated_at', s.updated_at,
                   'owner_handle', s.owner_handle, 'owner_name', s.owner_name,
                   'topics', to_jsonb(s.topics), 'related', to_jsonb(s.related))
        from workspace._shared_pages(v_who, p_id, true, false) s
        where s.id = p_id);
end;
$$;

-- Of these page keys, the ones the person can read: their own page on the key
-- first, else the newest page they may read. Only readable pages are looked
-- at, so a newer unreadable page on the same key can never win or leak.
create or replace function workspace.app_shared_link_check(p_email text, p_keys text[])
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who     workspace.principals%rowtype := workspace._app_person(p_email);
    v_granted text[] := coalesce(workspace._resolve_domains_for_principal(v_who), array[]::text[]);
    v_keys    text[];
begin
    -- At most 50 keys, the first 50 as given: the cap is applied BEFORE the aggregate.
    select coalesce(array_agg(q.k order by q.o), array[]::text[]) into v_keys
    from (select lower(btrim(t.k)) as k, min(t.ord) as o
          from unnest(coalesce(p_keys, array[]::text[])) with ordinality t(k, ord)
          where length(btrim(t.k)) > 0 and length(btrim(t.k)) <= 200
          group by lower(btrim(t.k))
          order by min(t.ord)
          limit 50) q;
    return coalesce((
        select jsonb_agg(jsonb_build_object('key', x.key, 'id', x.id, 'title', x.title, 'drawer', x.drawer,
                                            'own', x.own, 'shared', not x.own)
                         order by x.key)
        from (select distinct on (p.key) p.key, p.id, p.title, p.drawer, p.owner_principal_id = v_who.id as own
              from workspace.pages p
              where p.deleted_at is null
                and p.key = any (v_keys)
                and workspace._page_readable(p, v_granted, v_who.id)
              order by p.key, (p.owner_principal_id = v_who.id) desc, p.updated_at desc, p.id) x), '[]'::jsonb);
end;
$$;

revoke all on function workspace._shared_pages(workspace.principals, uuid, boolean, boolean) from public, anon, authenticated;
revoke all on function workspace.app_shared_tree(text) from public, anon, authenticated;
revoke all on function workspace.app_shared_pages(text, text, text, text, text, integer, integer) from public, anon, authenticated;
revoke all on function workspace.app_shared_page_view(text, uuid) from public, anon, authenticated;
revoke all on function workspace.app_shared_link_check(text, text[]) from public, anon, authenticated;
grant execute on function workspace.app_shared_tree(text) to kb_engine;
grant execute on function workspace.app_shared_pages(text, text, text, text, text, integer, integer) to kb_engine;
grant execute on function workspace.app_shared_page_view(text, uuid) to kb_engine;
grant execute on function workspace.app_shared_link_check(text, text[]) to kb_engine;

-- ROLLBACK -------------------------------------------------------------------
-- drop function if exists workspace.app_shared_link_check(text, text[]);
-- drop function if exists workspace.app_shared_page_view(text, uuid);
-- drop function if exists workspace.app_shared_pages(text, text, text, text, text, integer, integer);
-- drop function if exists workspace.app_shared_tree(text);
-- drop function if exists workspace._shared_pages(workspace.principals, uuid, boolean, boolean);

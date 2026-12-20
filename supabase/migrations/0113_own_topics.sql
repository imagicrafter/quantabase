-- 0113_own_topics.sql
--
-- Quantabase 1.1, slice S4: a member makes a topic of their own and shares it.
--
-- THE RULE ON SCREEN: your pages are yours. You share a topic with people.
-- Until you do, only you see it.
--
-- Holding = a grant row. The maker gets an ordinary grant on the topic, so the
-- three ways to put pages in a topic that already work for "a topic you hold"
-- (source rules, hand topics on a save, Share via tag) offer it to its owner
-- with NO change to any access function: _resolve_domains_for_principal,
-- _page_visible, _page_readable, _topic_implicit, _topic_private are untouched.
--
-- What makes it invisible to everyone else, administrators and the Engine owner
-- included, until shared:
--   * the topic is stored sensitive, so an administrator holds it only with a
--     grant row;
--   * it has NO row in topic_catalogue, so the Engine owner's implicit rule
--     (curator-made and Personal topics) never matches it, the curator never
--     files into it, and the Topics screens never list it;
--   * its slug is random ("t-" and 12 hex characters), never made from the name,
--     so two people may each have "Clients" and no list shows a name;
--   * the name and description live in workspace.own_topics, which no
--     administrator function reads;
--   * a guard on access_grants refuses a grant on an own topic except from the
--     functions below (so no administrator tool, role change or direct write
--     can make anyone else hold it), and refuses taking the owner's own grant
--     away except by removing the topic.
-- An administrator still sees THAT a member topic exists and who holds it (the
-- slug in the people lists), and can stop any share (admin revoke).
--
-- ONE source of truth for who owns a topic: domains.owner_principal_id (0112).
-- own_topics carries its own owner column bound to it by a composite foreign
-- key (domain, owner_principal_id), so the two cannot drift.
--
-- Also here: the S3 follow-up (the share-log net matches the transaction by
-- time as well as txid), Shared with me shows a member topic by its name, and
-- the functions of the Sharing screen. Everything is granted to kb_engine only.

-- A. The table ----------------------------------------------------------------------

alter table workspace.domains
    add constraint domains_domain_owner_key unique (domain, owner_principal_id);

create table if not exists workspace.own_topics (
    slug               text primary key,
    owner_principal_id uuid not null,
    name               text not null,
    description        text not null default '',
    created_at         timestamptz not null default now(),
    constraint own_topics_domain_owner
        foreign key (slug, owner_principal_id)
        references workspace.domains (domain, owner_principal_id) on delete cascade,
    constraint own_topics_name_len check (char_length(name) between 1 and 60),
    constraint own_topics_description_len check (char_length(description) <= 200)
);
comment on table workspace.own_topics is
    'A member''s own topics (0113): name and description of the topics whose domains row carries the owner. No administrator function reads it.';
create unique index if not exists own_topics_name_per_owner
    on workspace.own_topics (owner_principal_id, lower(name));
alter table workspace.own_topics enable row level security;
revoke all on workspace.own_topics from public, anon, authenticated, service_role, kb_engine;
do $$
begin
    if exists (select 1 from pg_roles where rolname = 'kb_support') then
        revoke all on workspace.own_topics from kb_support;
    end if;
end $$;

-- B. The guard on grants ----------------------------------------------------------------

create or replace function workspace._own_topic_grants_guard()
returns trigger
language plpgsql
security definer
set search_path = workspace, pg_temp
as $$
begin
    if tg_op in ('INSERT', 'UPDATE') then
        if exists (select 1 from workspace.own_topics o where o.slug = new.domain)
           and (tg_op = 'INSERT' or new.domain is distinct from old.domain or new.principal_id is distinct from old.principal_id)
           and current_setting('kbe.own_topic_grant', true) is distinct from new.domain then
            raise exception 'unknown topic' using errcode = '22023';
        end if;
    end if;
    if tg_op in ('DELETE', 'UPDATE') then
        if exists (select 1 from workspace.own_topics o
                   where o.slug = old.domain and o.owner_principal_id = old.principal_id)
           and (tg_op = 'DELETE' or new.domain is distinct from old.domain or new.principal_id is distinct from old.principal_id)
           and current_setting('kbe.own_topic_remove', true) is distinct from old.domain then
            raise exception 'The owner keeps their own topic. Remove the topic instead.' using errcode = '22023';
        end if;
    end if;
    return case when tg_op = 'DELETE' then old else new end;
end;
$$;
drop trigger if exists own_topic_grants_guard on workspace.access_grants;
create trigger own_topic_grants_guard
    before insert or update or delete on workspace.access_grants
    for each row execute function workspace._own_topic_grants_guard();

-- C. Helpers (internal; not granted) --------------------------------------------------------

-- The caller of a writing Sharing function: an active person who can write (a viewer is
-- refused with the plain words, S1) and not an agent (an agent has no app).
create or replace function workspace._own_person(p_email text)
returns workspace.principals
language plpgsql
stable
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._app_writer(p_email);
begin
    if coalesce(v_who.kind, 'person') = 'agent' then
        raise exception 'An agent has no Sharing screen.' using errcode = '42501';
    end if;
    return v_who;
end;
$$;

-- The own topic p_slug of p_owner. A team topic, another person's topic and a made-up slug all
-- get the same words.
create or replace function workspace._own_topic_of(p_owner uuid, p_slug text)
returns workspace.own_topics
language plpgsql
stable
set search_path = workspace, pg_temp
as $$
declare
    v_t workspace.own_topics%rowtype;
begin
    select * into v_t from workspace.own_topics o
    where o.slug = lower(btrim(coalesce(p_slug, ''))) and o.owner_principal_id = p_owner;
    if not found then
        raise exception 'no such topic' using errcode = '22023';
    end if;
    return v_t;
end;
$$;

-- A name made fit: spaces squeezed, 1 to 60 characters, no control characters.
create or replace function workspace._own_topic_name(p_name text)
returns text
language plpgsql
immutable
set search_path = workspace, pg_temp
as $$
declare
    v text := btrim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g'));
begin
    if char_length(v) < 1 or char_length(v) > 60 or v ~ '[[:cntrl:]]' then
        raise exception 'A topic name is 1 to 60 characters.' using errcode = '22023';
    end if;
    return v;
end;
$$;

-- The owner's live pages that carry the topic, each with: may THIS person read it through this
-- topic once they hold it (the one page rule, computed for them with the topic added; nothing is
-- inserted), and if not, why. Only the owner's own pages are ever looked at.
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
      and (p_slug = any (p.topics) or p_slug = any (p.share_topics));
$$;

-- D. Make, rename, remove -----------------------------------------------------------------

create or replace function workspace.app_my_topic_add(p_email text, p_name text, p_description text default '')
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who  workspace.principals%rowtype := workspace._own_person(p_email);
    v_name text := workspace._own_topic_name(p_name);
    v_desc text := btrim(coalesce(p_description, ''));
    v_slug text;
begin
    if char_length(v_desc) > 200 then
        raise exception 'A description is at most 200 characters.' using errcode = '22023';
    end if;
    perform pg_advisory_xact_lock(hashtext('kbe_own_topic'), hashtext(v_who.id::text));
    if (select count(*) from workspace.own_topics o where o.owner_principal_id = v_who.id) >= 50 then
        raise exception 'You can have at most 50 topics of your own.' using errcode = '22023';
    end if;
    if exists (select 1 from workspace.own_topics o
               where o.owner_principal_id = v_who.id and lower(o.name) = lower(v_name)) then
        raise exception 'You already have a topic with that name.' using errcode = '22023';
    end if;
    loop
        v_slug := 't-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 12);
        exit when not exists (select 1 from workspace.domains d where d.domain = v_slug);
    end loop;
    -- Sensitive, owner on the domains row, no catalogue row, a label that tells nothing.
    insert into workspace.domains (domain, label, sensitive, owner_principal_id)
    values (v_slug, 'A member topic', true, v_who.id);
    insert into workspace.own_topics (slug, owner_principal_id, name, description)
    values (v_slug, v_who.id, v_name, v_desc);
    -- The maker holds it: an ordinary grant, logged as a share by themselves.
    perform workspace._share_log_write('share', v_slug, v_who.id, null, v_who.id, null);
    perform set_config('kbe.own_topic_grant', v_slug, true);
    insert into workspace.access_grants (principal_id, domain, granted_by)
    values (v_who.id, v_slug, v_who.handle);
    perform set_config('kbe.own_topic_grant', '', true);
    return jsonb_build_object('topic', v_slug, 'name', v_name, 'description', v_desc);
end;
$$;

create or replace function workspace.app_my_topic_rename(p_email text, p_topic text, p_name text, p_description text default null)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who  workspace.principals%rowtype := workspace._own_person(p_email);
    v_t    workspace.own_topics%rowtype := workspace._own_topic_of(v_who.id, p_topic);
    v_name text := workspace._own_topic_name(p_name);
    v_desc text := case when p_description is null then v_t.description else btrim(p_description) end;
begin
    if char_length(v_desc) > 200 then
        raise exception 'A description is at most 200 characters.' using errcode = '22023';
    end if;
    if exists (select 1 from workspace.own_topics o
               where o.owner_principal_id = v_who.id and lower(o.name) = lower(v_name) and o.slug <> v_t.slug) then
        raise exception 'You already have a topic with that name.' using errcode = '22023';
    end if;
    update workspace.own_topics o set name = v_name, description = v_desc where o.slug = v_t.slug;
    return jsonb_build_object('topic', v_t.slug, 'name', v_name, 'description', v_desc);
end;
$$;

-- The topics a person may FILE pages under or offer in a source rule: the ones they hold, except
-- another person's own topic. An own topic carries only its owner's pages.
create or replace function workspace._fileable_topics(p_who workspace.principals)
returns text[]
language sql
stable
set search_path = workspace, pg_temp
as $$
    select array(select t from unnest(coalesce(workspace._resolve_domains_for_principal(p_who), array[]::text[])) t
                 where not exists (select 1 from workspace.own_topics o
                                   where o.slug = t and o.owner_principal_id <> p_who.id)
                 order by 1);
$$;

-- What removing the topic would do, in counts. Nothing else is deleted.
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
                  where p.deleted_at is null and p.owner_principal_id = v_who.id and v_t.slug = any (p.topics)),
        'items', (select count(*) from workspace.source_items s
                  where s.deleted_at is null and (v_t.slug = any (s.topics) or v_t.slug = any (s.auto_topics))),
        'rules', (select count(*) from workspace.source_accounts a
                  cross join lateral workspace._src_current(a.id) cur
                  cross join lateral jsonb_array_elements(cur.rules) r
                  where r->>'topic' = v_t.slug));
end;
$$;

create or replace function workspace.app_my_topic_remove_apply(p_email text, p_topic text, p_confirm boolean default false)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who   workspace.principals%rowtype := workspace._own_person(p_email);
    v_t     workspace.own_topics%rowtype := workspace._own_topic_of(v_who.id, p_topic);
    v_prev  jsonb;
    v_page  record;
begin
    if not coalesce(p_confirm, false) then
        raise exception 'Confirm to remove the topic.' using errcode = '22023';
    end if;
    -- The topic lock first, then rows: the order every topic writer uses.
    perform pg_advisory_xact_lock(hashtext('kbe_topic_create'));
    v_prev := workspace.app_my_topic_remove_preview(p_email, v_t.slug);
    -- 1. Every share stops, one log row each (the owner's own grant too), by the owner.
    perform workspace._share_log_write('stop', v_t.slug, g.principal_id, null, v_who.id, null)
    from workspace.access_grants g where g.domain = v_t.slug order by g.principal_id;
    perform set_config('kbe.own_topic_remove', v_t.slug, true);
    delete from workspace.access_grants g where g.domain = v_t.slug;
    -- 2. Pages: the topic leaves every page that carries it (hand topics follow the guard).
    for v_page in
        select p.id, p.owner_principal_id, p.topics from workspace.pages p
        where p.deleted_at is null and v_t.slug = any (p.topics)
        order by p.id
    loop
        perform workspace._topic_page_set(v_page.id, array_remove(v_page.topics, v_t.slug), v_page.owner_principal_id, false);
    end loop;
    -- A removed page keeps no dead slug (its history is not rewritten).
    update workspace.pages p set topics = array_remove(p.topics, v_t.slug)
     where p.deleted_at is not null and v_t.slug = any (p.topics);
    -- 3. Source items: the rule topic leaves them (the pages built from them recompute).
    update workspace.source_items s
       set topics = array_remove(s.topics, v_t.slug), auto_topics = array_remove(s.auto_topics, v_t.slug)
     where v_t.slug = any (s.topics) or v_t.slug = any (s.auto_topics);
    -- 4. Source rules that name it are left as saved; the rules screen already marks a rule whose
    --    topic the person no longer holds as broken (_src_rule_broken). Then the topic itself.
    delete from workspace.source_tags t where t.topic = v_t.slug;
    delete from workspace.domains d where d.domain = v_t.slug;
    perform set_config('kbe.own_topic_remove', '', true);
    return v_prev;
end;
$$;

-- The owner's pages in this topic that nobody could read through it, with the plain reason
-- (the second list of the share preview, without needing a person).
create or replace function workspace.app_my_topic_not_shared(p_email text, p_topic text, p_limit integer default 50, p_offset integer default 0)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who    workspace.principals%rowtype := workspace._own_person(p_email);
    v_t      workspace.own_topics%rowtype := workspace._own_topic_of(v_who.id, p_topic);
    v_nobody uuid := gen_random_uuid();
    v_lim    integer := greatest(1, least(coalesce(p_limit, 50), 200));
    v_off    integer := greatest(0, coalesce(p_offset, 0));
begin
    return jsonb_build_object(
        'topic', v_t.slug, 'name', v_t.name,
        'total', (select count(*) from workspace._own_topic_pages(v_who.id, v_t.slug, v_nobody) x where not x.readable),
        'rows', coalesce((
            select jsonb_agg(jsonb_build_object('id', r.id, 'title', r.title, 'drawer', r.drawer,
                                                'updated_at', r.updated_at, 'reason', r.reason) order by r.n)
            from (select x.*, row_number() over (order by x.updated_at desc, x.id) as n
                  from workspace._own_topic_pages(v_who.id, v_t.slug, v_nobody) x where not x.readable) r
            where r.n > v_off and r.n <= v_off + v_lim), '[]'::jsonb));
end;
$$;

-- E. Share, search as, stop ---------------------------------------------------------------------

-- The person a share is for: an active person or agent on this Engine, never the owner.
create or replace function workspace._own_topic_target(p_owner uuid, p_person uuid)
returns workspace.principals
language plpgsql
stable
set search_path = workspace, pg_temp
as $$
declare
    v_p workspace.principals%rowtype;
begin
    select * into v_p from workspace.principals p where p.id = p_person and p.active is true;
    if not found or v_p.id = p_owner then
        raise exception 'no such person' using errcode = '22023';
    end if;
    return v_p;
end;
$$;

-- Everything that would become readable, and what would not, with the reason. p_list is
-- 'readable' or 'blocked': the rows of one list, paged; both totals always.
create or replace function workspace.app_my_topic_share_preview(
    p_email text, p_topic text, p_person uuid,
    p_list text default 'readable', p_limit integer default 50, p_offset integer default 0
)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who  workspace.principals%rowtype := workspace._own_person(p_email);
    v_t    workspace.own_topics%rowtype := workspace._own_topic_of(v_who.id, p_topic);
    v_to   workspace.principals%rowtype := workspace._own_topic_target(v_who.id, p_person);
    v_lim  integer := greatest(1, least(coalesce(p_limit, 50), 200));
    v_off  integer := greatest(0, coalesce(p_offset, 0));
    v_want boolean := coalesce(p_list, 'readable') <> 'blocked';
begin
    return jsonb_build_object(
        'topic', v_t.slug, 'name', v_t.name,
        'person', jsonb_build_object('id', v_to.id, 'name', v_to.display_name,
                                     'email', case when v_to.kind = 'agent' then null else v_to.email end,
                                     'kind', case when v_to.kind = 'agent' then 'Agent'
                                                  when v_to.role = 'administrator' then 'Administrator'
                                                  when v_to.role = 'viewer' then 'Viewer' else 'Member' end),
        'already', exists (select 1 from workspace.access_grants g where g.principal_id = v_to.id and g.domain = v_t.slug),
        'list', case when v_want then 'readable' else 'blocked' end,
        'readable_total', (select count(*) from workspace._own_topic_pages(v_who.id, v_t.slug, v_to.id) x where x.readable),
        'blocked_total', (select count(*) from workspace._own_topic_pages(v_who.id, v_t.slug, v_to.id) x where not x.readable),
        'rows', coalesce((
            select jsonb_agg(jsonb_build_object('id', r.id, 'title', r.title, 'drawer', r.drawer,
                                                'updated_at', r.updated_at, 'reason', r.reason)
                             order by r.n)
            from (select x.*, row_number() over (order by x.updated_at desc, x.id) as n
                  from workspace._own_topic_pages(v_who.id, v_t.slug, v_to.id) x
                  where x.readable = v_want) r
            where r.n > v_off and r.n <= v_off + v_lim), '[]'::jsonb));
end;
$$;

-- p_confirm is the count of readable pages the owner was shown; a different count now means what
-- the share would open changed since they looked, and nothing is done.
create or replace function workspace.app_my_topic_share_apply(p_email text, p_topic text, p_person uuid, p_confirm integer)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._own_person(p_email);
    v_t   workspace.own_topics%rowtype := workspace._own_topic_of(v_who.id, p_topic);
    v_to  workspace.principals%rowtype := workspace._own_topic_target(v_who.id, p_person);
    v_n   integer;
begin
    if exists (select 1 from workspace.access_grants g where g.principal_id = v_to.id and g.domain = v_t.slug) then
        raise exception 'That person already has this topic.' using errcode = '22023';
    end if;
    select count(*) into v_n from workspace._own_topic_pages(v_who.id, v_t.slug, v_to.id) x where x.readable;
    if p_confirm is distinct from v_n then
        return jsonb_build_object('changed', true, 'readable_total', v_n);
    end if;
    perform workspace._share_log_write('share', v_t.slug, v_to.id, null, v_who.id, null);
    perform set_config('kbe.own_topic_grant', v_t.slug, true);
    insert into workspace.access_grants (principal_id, domain, granted_by)
    values (v_to.id, v_t.slug, v_who.handle);
    perform set_config('kbe.own_topic_grant', '', true);
    return jsonb_build_object('shared', true, 'readable_total', v_n);
end;
$$;

-- "Search as this person": what their search would return from the caller's OWN pages in this
-- topic after the share. The same matching as app_shared_pages. Never another person's page.
create or replace function workspace.app_my_topic_share_search(
    p_email text, p_topic text, p_person uuid, p_query text, p_limit integer default 50
)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._own_person(p_email);
    v_t   workspace.own_topics%rowtype := workspace._own_topic_of(v_who.id, p_topic);
    v_to  workspace.principals%rowtype := workspace._own_topic_target(v_who.id, p_person);
    v_q   text := nullif(lower(btrim(coalesce(p_query, ''))), '');
    v_tsq tsquery;
    v_lim integer := greatest(1, least(coalesce(p_limit, 50), 200));
begin
    if v_q is null then
        return jsonb_build_object('total', 0, 'rows', '[]'::jsonb);
    end if;
    v_q := left(v_q, 100);
    v_tsq := websearch_to_tsquery('english', v_q);
    return (
        with hits as (
            select s.id, s.title, s.drawer, s.updated_at,
                   case
                       when strpos(lower(s.title), v_q) > 0 or strpos(s.key, v_q) > 0
                            or strpos(lower(coalesce(array_to_string(s.aliases, ' '), '')), v_q) > 0 then 1
                       when strpos(lower(coalesce(s.description, '')), v_q) > 0 then 2
                       else 3
                   end as grp
            from workspace._own_topic_pages(v_who.id, v_t.slug, v_to.id) s
            where s.readable
              and (strpos(lower(s.title), v_q) > 0 or strpos(s.key, v_q) > 0
                   or strpos(lower(coalesce(array_to_string(s.aliases, ' '), '')), v_q) > 0
                   or strpos(lower(coalesce(s.description, '')), v_q) > 0
                   or (v_tsq is not null and numnode(v_tsq) > 0 and s.tsv @@ v_tsq)))
        select jsonb_build_object(
            'total', (select count(*) from hits),
            'rows', coalesce((
                select jsonb_agg(jsonb_build_object('id', r.id, 'title', r.title, 'drawer', r.drawer,
                                                    'updated_at', r.updated_at) order by r.n)
                from (select h.*, row_number() over (order by h.grp, h.updated_at desc, h.id) as n from hits h) r
                where r.n <= v_lim), '[]'::jsonb)));
end;
$$;

-- The owner stops a share. It only narrows. The owner's own grant is never stopped this way.
create or replace function workspace.app_my_topic_stop(p_email text, p_topic text, p_person uuid)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._own_person(p_email);
    v_t   workspace.own_topics%rowtype := workspace._own_topic_of(v_who.id, p_topic);
begin
    if p_person is not distinct from v_who.id then
        raise exception 'The owner keeps their own topic. Remove the topic instead.' using errcode = '22023';
    end if;
    if not exists (select 1 from workspace.access_grants g where g.principal_id = p_person and g.domain = v_t.slug) then
        raise exception 'no such person' using errcode = '22023';
    end if;
    perform workspace._share_log_write('stop', v_t.slug, p_person, null, v_who.id, null);
    delete from workspace.access_grants g where g.principal_id = p_person and g.domain = v_t.slug;
    return jsonb_build_object('stopped', true);
end;
$$;

-- F. Leave: the one write a viewer may do. It only narrows the caller's own reading. --------------

create or replace function workspace.app_shared_leave(p_email text, p_topic text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._app_person(p_email);
    v_t   workspace.own_topics%rowtype;
begin
    if coalesce(v_who.kind, 'person') = 'agent' then
        raise exception 'An agent has no Sharing screen.' using errcode = '42501';
    end if;
    select * into v_t from workspace.own_topics o
    where o.slug = lower(btrim(coalesce(p_topic, ''))) and o.owner_principal_id <> v_who.id
      and exists (select 1 from workspace.access_grants g where g.principal_id = v_who.id and g.domain = o.slug);
    if not found then
        raise exception 'no such topic' using errcode = '22023';
    end if;
    perform workspace._share_log_write('stop', v_t.slug, v_who.id, null, v_who.id, null);
    delete from workspace.access_grants g where g.principal_id = v_who.id and g.domain = v_t.slug;
    return jsonb_build_object('left', true);
end;
$$;

-- G. The people picker and the lists of the screen ------------------------------------------------

create or replace function workspace.app_people_for_sharing(p_email text)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._own_person(p_email);
begin
    return coalesce((
        select jsonb_agg(jsonb_build_object(
                   'id', p.id, 'name', p.display_name,
                   'email', case when p.kind = 'agent' then null else p.email end,
                   'kind', case when p.kind = 'agent' then 'Agent'
                                when p.role = 'administrator' then 'Administrator'
                                when p.role = 'viewer' then 'Viewer' else 'Member' end)
               order by lower(p.display_name), p.id)
        from workspace.principals p
        where p.active is true and p.id <> v_who.id), '[]'::jsonb);
end;
$$;

-- The caller's own topics for the screen.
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
                                 where p.owner_principal_id = v_who.id and p.deleted_at is null and o.slug = any (p.topics)),
                       'not_shared', (select count(*) from workspace.pages p
                                      where p.owner_principal_id = v_who.id and p.deleted_at is null
                                        and o.slug = any (p.topics) and (p.private or not (o.slug = any (p.share_topics)))),
                       'shared_with', coalesce((
                           select jsonb_agg(jsonb_build_object('id', q.id, 'name', q.display_name) order by lower(q.display_name), q.id)
                           from workspace.access_grants g join workspace.principals q on q.id = g.principal_id
                           where g.domain = o.slug and g.principal_id <> v_who.id), '[]'::jsonb))
                   order by lower(o.name), o.slug)
            from workspace.own_topics o where o.owner_principal_id = v_who.id), '[]'::jsonb));
end;
$$;

-- The own topics other people shared with the caller (to read and to leave).
create or replace function workspace.app_shared_topics(p_email text)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._app_person(p_email);
begin
    return coalesce((
        select jsonb_agg(jsonb_build_object(
                   'topic', o.slug, 'name', o.name, 'owner_name', q.display_name, 'owner_handle', q.handle,
                   'pages', (select count(*) from workspace._shared_pages(v_who) x
                             where x.owner_handle = q.handle and o.slug = any (x.topics)))
               order by lower(q.display_name), lower(o.name), o.slug)
        from workspace.access_grants g
        join workspace.own_topics o on o.slug = g.domain
        join workspace.principals q on q.id = o.owner_principal_id
        where g.principal_id = v_who.id and o.owner_principal_id <> v_who.id), '[]'::jsonb);
end;
$$;

-- Names for the topic slugs the caller owns or holds (and only those): the caller's own topic by
-- its name, another person's by "Name (Owner name)". A slug the caller does not hold is simply
-- absent, the same as one that does not exist.
create or replace function workspace.app_topic_names(p_email text)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._app_person(p_email);
begin
    return coalesce((
        select jsonb_object_agg(o.slug, case when o.owner_principal_id = v_who.id then o.name
                                             else o.name || ' (' || q.display_name || ')' end)
        from workspace.own_topics o
        join workspace.principals q on q.id = o.owner_principal_id
        where o.owner_principal_id = v_who.id
           or exists (select 1 from workspace.access_grants g where g.principal_id = v_who.id and g.domain = o.slug)),
        '{}'::jsonb);
end;
$$;

-- H. Existing functions, each as it was plus the exact lines in
--    scripts/kbe/tests/test_own_topics_migration.py.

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
    -- 0113: a member's own topic is never granted by an administrator tool (the answer of a made-up one).
    if not found or exists (select 1 from workspace.own_topics o where o.slug = v_topic) then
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
        perform workspace._share_log_write('share', v_topic, v_person.id, null, p_who.id, null);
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
        if exists (select 1 from workspace.own_topics o where o.slug = v_id) then
            raise exception 'topic id % is not valid', v_id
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
          and not exists (select 1 from workspace.own_topics o where o.slug = d.domain)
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

    perform workspace._share_log_write('stop', 'unclassified', g.principal_id, null, null, 'config')
    from workspace.access_grants g
    where g.domain = 'unclassified' and g.principal_id is distinct from v_owner_id;
    delete from workspace.access_grants g
    where g.domain = 'unclassified'
      and g.principal_id is distinct from v_owner_id;

    if v_owner_id is not null then
        if not exists (select 1 from workspace.access_grants g
                       where g.principal_id = v_owner_id and g.domain = 'unclassified') then
            perform workspace._share_log_write('share', 'unclassified', v_owner_id, null, null, 'config');
        end if;
        insert into workspace.access_grants (principal_id, domain, granted_by)
        values (v_owner_id, 'unclassified', 'engine_config')
        on conflict (principal_id, domain) do nothing;
    end if;

    return coalesce(array_length(v_ids, 1), 0);
end;
$$;

create or replace function workspace._share_log_gap(p_kind text, p_topic text, p_person uuid)
returns void
language plpgsql
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_last text;
begin
    select l.kind into v_last
    from workspace.share_log l
    where l.txid = txid_current() and l.at = transaction_timestamp() and l.kind in ('share', 'stop') and l.topic = p_topic and l.person_id = p_person
    order by l.id desc limit 1;
    if v_last = p_kind then
        return;
    end if;
    perform workspace._share_log_write(
        p_kind, p_topic, p_person, null, null,
        case when exists (select 1 from workspace.principals p where p.id = p_person)
             then 'direct change' else 'person removed' end);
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
                                          'name', coalesce(own.name || ' (' || oo.display_name || ')', c.name, d.label, pt.topic),
                                          'pages', pt.n) order by pt.topic)
                              from pt
                              left join workspace.topic_catalogue c on c.slug = pt.topic
                              left join workspace.domains d on d.domain = pt.topic
                              left join workspace.own_topics own on own.slug = pt.topic
                              left join workspace.principals oo on oo.id = own.owner_principal_id
                              where pt.owner_handle = pp.owner_handle))
               order by pp.newest desc, pp.owner_name)
        from pp), '[]'::jsonb));
end;
$$;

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
                   and not exists (select 1 from workspace.own_topics o where o.slug = t and o.owner_principal_id <> p_owner)
                 order by 1)
    from shared;
$$;

create or replace function workspace._src_held(p_owner uuid)
returns text[]
language sql
stable
set search_path = workspace, pg_temp
as $$
    select array(select t from unnest(coalesce(workspace._resolve_domains_for_principal(p), array[]::text[])) t
                 where t <> 'unclassified'
                   and not exists (select 1 from workspace.own_topics o where o.slug = t and o.owner_principal_id <> p_owner)
                 order by 1)
    from workspace.principals p where p.id = p_owner and p.active is true;
$$;

create or replace function workspace.app_page_save(p_email text, p_page jsonb, p_expected_hash text)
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
    v_who workspace.principals%rowtype := workspace._app_writer(p_email);
begin
    return query
    select * from workspace._page_save_as(
        v_who.id,
        workspace._fileable_topics(v_who),
        p_page,
        p_expected_hash);
end;
$$;

create or replace function workspace.page_save(
    p_oauth_subject text,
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
begin
    return query
    select * from workspace._page_save_as(
        workspace._writer_id_for_oauth_subject(p_oauth_subject),
        workspace._fileable_topics((select p from workspace.principals p
                                    where p.id = workspace._writer_id_for_oauth_subject(p_oauth_subject))),
        p_page,
        p_expected_hash);
end;
$$;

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
    v_who  workspace.principals%rowtype := workspace._app_writer(p_email);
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
        workspace._fileable_topics(v_who),
        v_snap,
        p_expected_hash, false);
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
        perform workspace._share_log_write('page_in', v_topic, null, v_page.id, v_who.id, null);
        v_n := v_n + 1;
    end loop;
    return jsonb_build_object('tagged', v_n,
        'share_topics', to_jsonb((select p.share_topics from workspace.pages p where p.id = v_page.id)));
end;
$$;

-- Grants ---------------------------------------------------------------------------------------

revoke all on function workspace._own_topic_grants_guard() from public, anon, authenticated;
revoke all on function workspace._own_person(text) from public, anon, authenticated;
revoke all on function workspace._own_topic_of(uuid, text) from public, anon, authenticated;
revoke all on function workspace._own_topic_name(text) from public, anon, authenticated;
revoke all on function workspace._own_topic_pages(uuid, text, uuid) from public, anon, authenticated;
revoke all on function workspace._own_topic_target(uuid, uuid) from public, anon, authenticated;
revoke all on function workspace._fileable_topics(workspace.principals) from public, anon, authenticated;
revoke all on function workspace.app_my_topic_add(text, text, text) from public, anon, authenticated;
revoke all on function workspace.app_my_topic_rename(text, text, text, text) from public, anon, authenticated;
revoke all on function workspace.app_my_topic_remove_preview(text, text) from public, anon, authenticated;
revoke all on function workspace.app_my_topic_remove_apply(text, text, boolean) from public, anon, authenticated;
revoke all on function workspace.app_my_topic_share_preview(text, text, uuid, text, integer, integer) from public, anon, authenticated;
revoke all on function workspace.app_my_topic_share_apply(text, text, uuid, integer) from public, anon, authenticated;
revoke all on function workspace.app_my_topic_share_search(text, text, uuid, text, integer) from public, anon, authenticated;
revoke all on function workspace.app_my_topic_stop(text, text, uuid) from public, anon, authenticated;
revoke all on function workspace.app_my_topic_not_shared(text, text, integer, integer) from public, anon, authenticated;
revoke all on function workspace.app_shared_leave(text, text) from public, anon, authenticated;
revoke all on function workspace.app_people_for_sharing(text) from public, anon, authenticated;
revoke all on function workspace.app_my_topics(text) from public, anon, authenticated;
revoke all on function workspace.app_shared_topics(text) from public, anon, authenticated;
revoke all on function workspace.app_topic_names(text) from public, anon, authenticated;
grant execute on function workspace.app_my_topic_add(text, text, text) to kb_engine;
grant execute on function workspace.app_my_topic_rename(text, text, text, text) to kb_engine;
grant execute on function workspace.app_my_topic_remove_preview(text, text) to kb_engine;
grant execute on function workspace.app_my_topic_remove_apply(text, text, boolean) to kb_engine;
grant execute on function workspace.app_my_topic_share_preview(text, text, uuid, text, integer, integer) to kb_engine;
grant execute on function workspace.app_my_topic_share_apply(text, text, uuid, integer) to kb_engine;
grant execute on function workspace.app_my_topic_share_search(text, text, uuid, text, integer) to kb_engine;
grant execute on function workspace.app_my_topic_stop(text, text, uuid) to kb_engine;
grant execute on function workspace.app_my_topic_not_shared(text, text, integer, integer) to kb_engine;
grant execute on function workspace.app_shared_leave(text, text) to kb_engine;
grant execute on function workspace.app_people_for_sharing(text) to kb_engine;
grant execute on function workspace.app_my_topics(text) to kb_engine;
grant execute on function workspace.app_shared_topics(text) to kb_engine;
grant execute on function workspace.app_topic_names(text) to kb_engine;

-- ROLLBACK -------------------------------------------------------------------
-- Remove the topics first (app_my_topic_remove_apply, or delete the grants and domains by hand
-- with set_config('kbe.own_topic_remove', slug, true)), then restore _admin_do_grant, domains_apply, _page_share_topics_if, _src_held, app_page_save, app_page_restore, app_page_share_via_tag,
-- _share_log_gap and app_shared_tree from their earlier migrations, then:
-- drop function if exists workspace.app_topic_names(text);
-- drop function if exists workspace.app_shared_topics(text);
-- drop function if exists workspace.app_my_topics(text);
-- drop function if exists workspace.app_people_for_sharing(text);
-- drop function if exists workspace.app_shared_leave(text, text);
-- drop function if exists workspace.app_my_topic_not_shared(text, text, integer, integer);
-- drop function if exists workspace.app_my_topic_stop(text, text, uuid);
-- drop function if exists workspace.app_my_topic_share_search(text, text, uuid, text, integer);
-- drop function if exists workspace.app_my_topic_share_apply(text, text, uuid, integer);
-- drop function if exists workspace.app_my_topic_share_preview(text, text, uuid, text, integer, integer);
-- drop function if exists workspace.app_my_topic_remove_apply(text, text, boolean);
-- drop function if exists workspace.app_my_topic_remove_preview(text, text);
-- drop function if exists workspace.app_my_topic_rename(text, text, text, text);
-- drop function if exists workspace.app_my_topic_add(text, text, text);
-- drop function if exists workspace._own_topic_target(uuid, uuid);
-- drop function if exists workspace._fileable_topics(workspace.principals);
-- drop function if exists workspace._own_topic_pages(uuid, text, uuid);
-- drop function if exists workspace._own_topic_name(text);
-- drop function if exists workspace._own_topic_of(uuid, text);
-- drop function if exists workspace._own_person(text);
-- drop trigger if exists own_topic_grants_guard on workspace.access_grants;
-- drop function if exists workspace._own_topic_grants_guard();
-- drop table if exists workspace.own_topics;
-- alter table workspace.domains drop constraint if exists domains_domain_owner_key;

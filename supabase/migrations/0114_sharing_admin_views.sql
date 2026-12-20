-- 0114_sharing_admin_views.sql
--
-- Quantabase 1.1, slice S5: the administrator's "Who sees what" screen and a People
-- screen that lists only people.
--
-- READ FUNCTIONS ONLY. No table, no trigger, no change to any access function, to
-- grant or to revoke. Everything below is for administrators (_admin_require) and
-- shows an administrator facts they can already get today, in one place:
--
--   app_sharing_matrix(email, kind, topic, limit, offset)
--       topics down, who reads each. kind 'team' = topics the administrators manage;
--       kind 'person' = a member's own topic (0113): ONLY its owner's name, who holds
--       it and since when. Never its name, description, page count or page.
--       Without a topic: a page of topics, each with its first 12 holders and the count.
--       With a topic: that one topic, and limit/offset page its holders.
--   app_sharing_person(email, person)
--       everything one person can read, with how (grant row, administrator rule, ...).
--   app_sharing_see_as(email, person, query, limit)
--       what that person's search would find through TEAM topics, LIMITED TO PAGES THE
--       ADMINISTRATOR CAN ALSO READ: a page is listed only when _page_readable is true
--       for the administrator and for the person.
--   app_sharing_changes(email, limit, offset)
--       the share log in display form: names only, and for a member's own topic only
--       "a topic of <owner>" (never its slug or name).
--   app_people_overview(email, limit, offset)
--       people only (agents have their own screen): kind, state, "connected to Claude",
--       and how many topics each reads.
--
-- "Who reads what" is never a second copy of the rule: it is whatever
-- _resolve_domains_for_principal says, called ONCE per person per request. The
-- "via" label (grant / administrator / engine owner) only describes how, by comparing
-- with the grant rows. When a later slice changes the rule, these functions follow it.

-- ── the matrix ────────────────────────────────────────────────────────────────────────

create or replace function workspace.app_sharing_matrix(
    p_email text, p_kind text default 'team', p_topic text default null,
    p_limit integer default 25, p_offset integer default 0
)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who  workspace.principals%rowtype := workspace._admin_require(p_email);
    v_lim  integer := greatest(1, least(coalesce(p_limit, 25), 100));
    v_off  integer := greatest(0, coalesce(p_offset, 0));
    v_team boolean;
begin
    if p_kind not in ('team', 'person') then
        raise exception 'kind is team or person' using errcode = '22023';
    end if;
    v_team := p_kind = 'team';
    return (
        with people as materialized (
            -- ONE pass: the read rule is asked once per person, never per cell.
            select pe.id, pe.display_name, pe.email, pe.role, pe.active, coalesce(pe.kind, 'person') as kind,
                   array(select t from unnest(coalesce(workspace._resolve_domains_for_principal(pe), array[]::text[])) t
                         where t <> 'unclassified') as held
            from workspace.principals pe
        ), topics as (
            select d.domain as slug, d.label, d.sensitive, d.owner_principal_id, (o.slug is not null) as is_person
            from workspace.domains d
            left join workspace.own_topics o on o.slug = d.domain
            where d.domain <> 'unclassified'
              and (o.slug is not null) = (not v_team)
              and (p_topic is null or d.domain = p_topic)
        ), numbered as (
            select t.*, row_number() over (
                       order by case when v_team then t.slug else lower(coalesce(ow.display_name, '')) || t.slug end) as n
            from topics t left join workspace.principals ow on ow.id = t.owner_principal_id
        ), shown as (
            -- One named topic: that topic (its HOLDERS are paged instead). Otherwise: a page of topics.
            select * from numbered where p_topic is not null or (n > v_off and n <= v_off + v_lim)
        ), holders as (
            select s.slug, pe.id, pe.display_name, pe.email, pe.kind, pe.active,
                   case when exists (select 1 from workspace.access_grants g where g.principal_id = pe.id and g.domain = s.slug) then 'grant'
                        when not s.sensitive and pe.role = 'administrator' then 'administrator'
                        else 'engine owner' end as via,
                   (pe.id = s.owner_principal_id) as is_owner,
                   case when s.is_person then (
                        select case when lg.kind = 'share' and not lg.backfilled then lg.at end
                        from (select l.kind, l.at, l.backfilled from workspace.share_log l
                              where l.topic = s.slug and l.person_id = pe.id and l.kind in ('share', 'stop')
                              order by l.id desc limit 1) lg) end as since
            from shown s join people pe on s.slug = any (pe.held)
        )
        select jsonb_build_object(
            'kind', p_kind,
            'total', (select count(*) from topics),
            'people_total', (select count(*) from people pe where pe.active),
            -- The columns of the table: only worth drawing for a small team (the screen decides; 12).
            'people', case when (select count(*) from people pe where pe.active) <= 12
                           then coalesce((select jsonb_agg(jsonb_build_object('id', pe.id, 'name', pe.display_name, 'email', pe.email, 'kind', pe.kind)
                                                           order by lower(pe.display_name), pe.id)
                                          from people pe where pe.active), '[]'::jsonb)
                           else '[]'::jsonb end,
            'topics', coalesce((
                select jsonb_agg(jsonb_build_object(
                        'slug', s.slug,
                        'label', case when s.is_person then null else s.label end,
                        'sensitive', case when s.is_person then null else s.sensitive end,
                        'owner_id', case when s.is_person then s.owner_principal_id end,
                        'owner_name', case when s.is_person then (select ow.display_name from workspace.principals ow where ow.id = s.owner_principal_id) end,
                        'holders_total', (select count(*) from holders h where h.slug = s.slug),
                        'holders', coalesce((
                            select jsonb_agg(jsonb_build_object(
                                       'id', h.id, 'name', h.display_name, 'email', h.email, 'kind', h.kind, 'active', h.active,
                                       'via', h.via, 'owner', coalesce(h.is_owner, false), 'since', h.since)
                                   order by h.active desc, lower(h.display_name), h.id)
                            from (select * from holders hh where hh.slug = s.slug
                                  order by hh.active desc, lower(hh.display_name), hh.id
                                  limit case when p_topic is null then 12 else v_lim end
                                  offset case when p_topic is null then 0 else v_off end) h), '[]'::jsonb))
                    order by s.n)
                from shown s), '[]'::jsonb))
    );
end;
$$;

-- ── by person ───────────────────────────────────────────────────────────────────────────

create or replace function workspace.app_sharing_person(p_email text, p_person uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._admin_require(p_email);
    v_p   workspace.principals%rowtype;
    v_held text[];
begin
    select * into v_p from workspace.principals q where q.id = p_person;
    if not found then
        raise exception 'no such person' using errcode = '22023';
    end if;
    v_held := array(select t from unnest(coalesce(workspace._resolve_domains_for_principal(v_p), array[]::text[])) t
                    where t <> 'unclassified');
    return jsonb_build_object(
        'person', jsonb_build_object('id', v_p.id, 'name', v_p.display_name, 'email', v_p.email,
                                     'role', v_p.role, 'kind', coalesce(v_p.kind, 'person'), 'active', v_p.active),
        'topics', coalesce((
            select jsonb_agg(jsonb_build_object(
                    'slug', d.domain,
                    'kind', case when o.slug is null then 'team' else 'person' end,
                    'label', case when o.slug is null then d.label end,
                    'sensitive', case when o.slug is null then d.sensitive end,
                    'owner_id', case when o.slug is not null then d.owner_principal_id end,
                    'owner_name', case when o.slug is not null then ow.display_name end,
                    'own', (o.slug is not null and d.owner_principal_id = v_p.id),
                    'via', case when exists (select 1 from workspace.access_grants g where g.principal_id = v_p.id and g.domain = d.domain) then 'grant'
                                when not d.sensitive and v_p.role = 'administrator' then 'administrator'
                                else 'engine owner' end,
                    'since', case when o.slug is not null then (
                        select case when lg.kind = 'share' and not lg.backfilled then lg.at end
                        from (select l.kind, l.at, l.backfilled from workspace.share_log l
                              where l.topic = d.domain and l.person_id = v_p.id and l.kind in ('share', 'stop')
                              order by l.id desc limit 1) lg) end)
                order by (o.slug is not null), lower(coalesce(ow.display_name, '')), d.domain)
            from workspace.domains d
            left join workspace.own_topics o on o.slug = d.domain
            left join workspace.principals ow on ow.id = d.owner_principal_id
            where d.domain = any (v_held)), '[]'::jsonb));
end;
$$;

-- ── see as this person (team topics only; never more than the administrator can read) ───────

create or replace function workspace.app_sharing_see_as(
    p_email text, p_person uuid, p_query text, p_limit integer default 50
)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who  workspace.principals%rowtype := workspace._admin_require(p_email);
    v_p    workspace.principals%rowtype;
    v_q    text := nullif(lower(btrim(coalesce(p_query, ''))), '');
    v_tsq  tsquery;
    v_lim  integer := greatest(1, least(coalesce(p_limit, 50), 200));
    v_team text[] := array(select d.domain from workspace.domains d
                           where not exists (select 1 from workspace.own_topics o where o.slug = d.domain));
    v_ha   text[];
    v_hp   text[];
begin
    select * into v_p from workspace.principals q where q.id = p_person and q.active is true;
    if not found then
        raise exception 'no such person' using errcode = '22023';
    end if;
    if v_q is null then
        return jsonb_build_object('total', 0, 'rows', '[]'::jsonb);
    end if;
    v_q := left(v_q, 100);
    v_tsq := websearch_to_tsquery('english', v_q);
    -- Both sides are whatever the read rule says TODAY (no second copy of it; it follows the rule
    -- when it changes), limited to team topics so a member's own topic is never searched here.
    v_ha := array(select t from unnest(coalesce(workspace._resolve_domains_for_principal(v_who), array[]::text[])) t where t = any (v_team));
    v_hp := array(select t from unnest(coalesce(workspace._resolve_domains_for_principal(v_p), array[]::text[])) t where t = any (v_team));
    return (
        with hits as (
            select s.id, s.title, s.drawer, s.updated_at,
                   case
                       when strpos(lower(s.title), v_q) > 0 or strpos(s.key, v_q) > 0
                            or strpos(lower(coalesce(array_to_string(s.aliases, ' '), '')), v_q) > 0 then 1
                       when strpos(lower(coalesce(s.description, '')), v_q) > 0 then 2
                       else 3
                   end as grp
            from workspace.pages s
            where s.deleted_at is null
              and s.share_topics && v_team
              -- The intersection: readable by the administrator AND by the person.
              and workspace._page_readable(s, v_ha, v_who.id)
              and workspace._page_readable(s, v_hp, v_p.id)
              and (strpos(lower(s.title), v_q) > 0 or strpos(s.key, v_q) > 0
                   or strpos(lower(coalesce(array_to_string(s.aliases, ' '), '')), v_q) > 0
                   or strpos(lower(coalesce(s.description, '')), v_q) > 0
                   or (v_tsq is not null and numnode(v_tsq) > 0 and s.tsv @@ v_tsq)))
        select jsonb_build_object(
            'total', (select count(*) from hits),
            'rows', coalesce((
                select jsonb_agg(jsonb_build_object('id', r.id, 'title', r.title, 'drawer', r.drawer, 'updated_at', r.updated_at) order by r.n)
                from (select h.*, row_number() over (order by h.grp, h.updated_at desc, h.id) as n from hits h) r
                where r.n <= v_lim), '[]'::jsonb)));
end;
$$;

-- ── recent changes, in display form ─────────────────────────────────────────────────────────

create or replace function workspace.app_sharing_changes(p_email text, p_limit integer default 50, p_offset integer default 0)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._admin_require(p_email);
    v_lim integer := greatest(1, least(coalesce(p_limit, 50), 200));
    v_off integer := greatest(0, coalesce(p_offset, 0));
begin
    return jsonb_build_object(
        'total', (select count(*) from workspace.share_log),
        'rows', coalesce((
            select jsonb_agg(jsonb_build_object(
                    'id', r.id, 'at', r.at, 'kind', r.kind,
                    'actor_name', r.actor_name, 'actor_admin', (a.role = 'administrator'),
                    'person_name', r.person_name, 'reason', r.reason, 'backfilled', r.backfilled,
                    -- A member's own topic (live, or removed: its random slug is recognisable) never shows
                    -- its slug or name; only whose it is, when that is known.
                    'topic_kind', case when o.slug is not null then 'person'
                                       when r.topic ~ '^t-[0-9a-f]{12}$' then 'person'
                                       else 'team' end,
                    'topic_owner', case when o.slug is not null then ow.display_name end,
                    'topic', case when o.slug is null and r.topic !~ '^t-[0-9a-f]{12}$' then r.topic end,
                    'topic_label', case when o.slug is null and r.topic !~ '^t-[0-9a-f]{12}$' then d.label end)
                order by r.id desc)
            from (select * from workspace.share_log l order by l.id desc limit v_lim offset v_off) r
            left join workspace.principals a on a.id = r.actor_id
            left join workspace.own_topics o on o.slug = r.topic
            left join workspace.principals ow on ow.id = o.owner_principal_id
            left join workspace.domains d on d.domain = r.topic), '[]'::jsonb));
end;
$$;

-- ── People, only people ─────────────────────────────────────────────────────────────────────

create or replace function workspace.app_people_overview(p_email text, p_limit integer default 50, p_offset integer default 0)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._admin_require(p_email);
    v_lim integer := greatest(1, least(coalesce(p_limit, 50), 50));
    v_off integer := greatest(0, coalesce(p_offset, 0));
begin
    return jsonb_build_object(
        'total', (select count(*) from workspace.principals q where coalesce(q.kind, 'person') <> 'agent'),
        'agents', (select count(*) from workspace.principals q where q.kind = 'agent'),
        'rows', coalesce((
            select jsonb_agg(jsonb_build_object(
                    'id', r.id, 'name', r.display_name, 'email', r.email, 'role', r.role, 'active', r.active,
                    -- Has this person connected Claude (the first sign-in pins their login)? Not the web app.
                    'connected', (r.oauth_subject is not null),
                    -- One call of the read rule per listed person (at most 50 a page).
                    'topics_read', (select cardinality(array(
                        select t from unnest(coalesce(workspace._resolve_domains_for_principal(pe), array[]::text[])) t
                        where t <> 'unclassified'))
                        from workspace.principals pe where pe.id = r.id))
                order by r.n)
            from (select q.*, row_number() over (order by q.active desc, lower(q.display_name), q.id) as n
                  from workspace.principals q where coalesce(q.kind, 'person') <> 'agent') r
            where r.n > v_off and r.n <= v_off + v_lim), '[]'::jsonb));
end;
$$;

-- ── grants ───────────────────────────────────────────────────────────────────────────────

revoke all on function workspace.app_sharing_matrix(text, text, text, integer, integer) from public, anon, authenticated;
revoke all on function workspace.app_sharing_person(text, uuid) from public, anon, authenticated;
revoke all on function workspace.app_sharing_see_as(text, uuid, text, integer) from public, anon, authenticated;
revoke all on function workspace.app_sharing_changes(text, integer, integer) from public, anon, authenticated;
revoke all on function workspace.app_people_overview(text, integer, integer) from public, anon, authenticated;
grant execute on function workspace.app_sharing_matrix(text, text, text, integer, integer) to kb_engine;
grant execute on function workspace.app_sharing_person(text, uuid) to kb_engine;
grant execute on function workspace.app_sharing_see_as(text, uuid, text, integer) to kb_engine;
grant execute on function workspace.app_sharing_changes(text, integer, integer) to kb_engine;
grant execute on function workspace.app_people_overview(text, integer, integer) to kb_engine;

-- ROLLBACK -------------------------------------------------------------------
-- drop function if exists workspace.app_people_overview(text, integer, integer);
-- drop function if exists workspace.app_sharing_changes(text, integer, integer);
-- drop function if exists workspace.app_sharing_see_as(text, uuid, text, integer);
-- drop function if exists workspace.app_sharing_person(text, uuid);
-- drop function if exists workspace.app_sharing_matrix(text, text, text, integer, integer);

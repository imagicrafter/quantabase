-- 0121_personal_topic_never_shared.sql
--
-- A Personal topic is its owner's alone, and Who sees what answers for a small team in people, not programs.
--
--   A  A Personal topic cannot be shared: Share (the preview and the apply) refuses it with "A Personal topic is yours alone
--      and cannot be shared". A share that already stands on one, for anyone but the topic's owner or the Engine owner, ends
--      here through the normal stop path: the share log gets a stop row with the reason "a Personal topic is never shared",
--      and a notice counts them. Nobody gains access to anything.
--   C  app_agents_list also says which team topics each agent reads (id and label), so the Agents screen can show them with Share
--      and Stop. A member's own topic is only counted there, never named.
--   B  app_sharing_matrix: the columns are people (programs are counted apart, as agents_total); the table is offered for up
--      to 6 people (the screen also looks at the topic count); topics say whether they are Personal; a topic's holders can be
--      searched by name (p_q). app_sharing_person says which of a person's topics are Personal.
--
-- Safe to run twice.

-- A ---------------------------------------------------------------------------------------------------------------------

alter table workspace.share_log drop constraint if exists share_log_reason;
alter table workspace.share_log add constraint share_log_reason check (reason is null
    or reason in ('config', 'person removed', 'direct change', 'before the log began',
                  'kept when administrators began to read by grant', 'a Personal topic is never shared'));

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
    -- 0121: a Personal topic is its owner's alone.
    if exists (select 1 from workspace.topic_catalogue c where c.slug = v_topic and c.personal)
       or v_topic in ('personal', 'personal-private') then
        raise exception 'A Personal topic is yours alone and cannot be shared' using errcode = '22023';
    end if;
    if v_domain.sensitive and not coalesce((p_args->>'sensitive_ack')::boolean, false) then
        raise exception 'this topic is Restricted; sharing it needs the explicit sensitive acknowledgement'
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
            || case when v_domain.sensitive then ' This topic is Restricted: it needs a second yes to share.' else '' end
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

create or replace function workspace._personal_shares_end()
returns integer
language plpgsql
security definer
set search_path = workspace, pg_temp
as $$
declare
    r record;
    v_owner text := lower(coalesce((select e.config #>> '{engine,owner,email}' from workspace.engine_settings e where e.id), ''));
    v_n integer := 0;
begin
    for r in
        select g.principal_id, g.domain
        from workspace.access_grants g
        join workspace.domains d on d.domain = g.domain
        join workspace.principals p on p.id = g.principal_id
        where (g.domain in ('personal', 'personal-private')
               or exists (select 1 from workspace.topic_catalogue c where c.slug = g.domain and c.personal))
          and g.principal_id is distinct from d.owner_principal_id
          and lower(coalesce(p.email, '')) <> v_owner
    loop
        perform workspace._share_log_write('stop', r.domain, r.principal_id, null, null, 'a Personal topic is never shared');
        delete from workspace.access_grants g where g.principal_id = r.principal_id and g.domain = r.domain;
        v_n := v_n + 1;
    end loop;
    return v_n;
end;
$$;
revoke all on function workspace._personal_shares_end() from public, anon, authenticated;

do $$
declare v_n integer := workspace._personal_shares_end();
begin
    raise notice '0121: % share(s) on a Personal topic ended', v_n;
end $$;

-- B ---------------------------------------------------------------------------------------------------------------------

drop function if exists workspace.app_sharing_matrix(text, text, text, integer, integer);
create or replace function workspace.app_sharing_matrix(
    p_email text, p_kind text default 'team', p_topic text default null,
    p_limit integer default 25, p_offset integer default 0, p_q text default null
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
            select d.domain as slug, d.label, d.sensitive, d.owner_principal_id, (o.slug is not null) as is_person,
                   (coalesce(c.personal, false) or d.domain in ('personal', 'personal-private')) as personal
            from workspace.domains d
            left join workspace.own_topics o on o.slug = d.domain
            left join workspace.topic_catalogue c on c.slug = d.domain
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
                        else 'engine owner' end as via,
                   (pe.id = s.owner_principal_id) as is_owner,
                   case when s.is_person then (
                        select case when lg.kind = 'share' and not lg.backfilled then lg.at end
                        from (select l.kind, l.at, l.backfilled from workspace.share_log l
                              where l.topic = s.slug and l.person_id = pe.id and l.kind in ('share', 'stop')
                              order by l.id desc limit 1) lg) end as since
            from shown s join people pe on s.slug = any (pe.held)
            where p_q is null or position(lower(btrim(p_q)) in lower(pe.display_name)) > 0
        )
        select jsonb_build_object(
            'kind', p_kind,
            'total', (select count(*) from topics),
            'personal_total', (select count(*) from topics where personal),
            -- 0121: people only. An agent is a program: it is not a column, and it is counted apart.
            'people_total', (select count(*) from people pe where pe.active and pe.kind <> 'agent'),
            'agents_total', (select count(*) from people pe where pe.active and pe.kind = 'agent'),
            -- The columns of the table: only worth drawing for a small team (the screen decides; 6).
            'people', case when (select count(*) from people pe where pe.active and pe.kind <> 'agent') <= 6
                           then coalesce((select jsonb_agg(jsonb_build_object('id', pe.id, 'name', pe.display_name, 'email', pe.email, 'kind', pe.kind)
                                                           order by lower(pe.display_name), pe.id)
                                          from people pe where pe.active and pe.kind <> 'agent'), '[]'::jsonb)
                           else '[]'::jsonb end,
            'topics', coalesce((
                select jsonb_agg(jsonb_build_object(
                        'slug', s.slug,
                        'personal', s.personal,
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
                    'personal', (coalesce(tc.personal, false) or d.domain in ('personal', 'personal-private')),
                    'kind', case when o.slug is null then 'team' else 'person' end,
                    'label', case when o.slug is null then d.label end,
                    'sensitive', case when o.slug is null then d.sensitive end,
                    'owner_id', case when o.slug is not null then d.owner_principal_id end,
                    'owner_name', case when o.slug is not null then ow.display_name end,
                    'own', (o.slug is not null and d.owner_principal_id = v_p.id),
                    'via', case when exists (select 1 from workspace.access_grants g where g.principal_id = v_p.id and g.domain = d.domain) then 'grant'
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
            left join workspace.topic_catalogue tc on tc.slug = d.domain
            where d.domain = any (v_held)), '[]'::jsonb));
end;
$$;

revoke all on function workspace.app_sharing_matrix(text, text, text, integer, integer, text) from public, anon, authenticated;
grant execute on function workspace.app_sharing_matrix(text, text, text, integer, integer, text) to kb_engine;

-- C ---------------------------------------------------------------------------------------------------------------------

create or replace function workspace.app_agents_list(p_email text)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
begin
    perform workspace._admin_require(p_email);
    return coalesce((
        select jsonb_agg(jsonb_build_object(
            'handle', a.handle,
            'name', a.display_name,
            'email', a.email,
            'client_tail', right(regexp_replace(substr(a.oauth_subject, 6), '\.access$', ''), 6),
            'active', a.active,
            'added_at', a.created_at,
            'added_by', (select b.display_name from workspace.principals b where b.id = a.added_by),
            'last_used_at', a.last_used_at,
            'topics', coalesce((
                select jsonb_agg(d.label order by d.label)
                from workspace.access_grants g
                join workspace.domains d on d.domain = g.domain
                where g.principal_id = a.id), '[]'::jsonb),
            -- 0121: the team topics it reads, to show with Stop; a member's own topic is counted, not named.
            'team_topics', coalesce((
                select jsonb_agg(jsonb_build_object('slug', d.domain, 'label', d.label, 'sensitive', d.sensitive) order by d.label, d.domain)
                from workspace.access_grants g
                join workspace.domains d on d.domain = g.domain
                where g.principal_id = a.id
                  and not exists (select 1 from workspace.own_topics o where o.slug = d.domain)), '[]'::jsonb),
            'member_topics', (select count(*) from workspace.access_grants g
                              where g.principal_id = a.id and exists (select 1 from workspace.own_topics o where o.slug = g.domain)))
            order by a.active desc, lower(a.display_name), a.handle)
        from workspace.principals a
        where a.kind = 'agent'), '[]'::jsonb);
end;
$$;

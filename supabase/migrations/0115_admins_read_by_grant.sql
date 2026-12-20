-- 0115_admins_read_by_grant.sql -- Quantabase 1.1, slice S6: administrators read only what is shared with them.
--
-- Until now an administrator read every topic not marked sensitive with no grant row (_resolve_domains_for_principal,
-- 0089). The owner decided: an administrator manages people and can see and stop every share, but READS a topic only when
-- it is shared with them, like anyone else.
--
-- THE PROMISE: the moment after this migration every person reads exactly what they read the moment before. So, in this
-- same migration and BEFORE the rule changes, every administrator (active or switched off) gets an explicit grant row for
-- each topic they read today and hold no row for. From then on those grants are ordinary: visible on Who sees what, and
-- Stop works on them. This migration only NARROWS the read rule; it never adds a read for anyone.
--
--   A  share_log reason list: one new fixed reason, "kept when administrators began to read by grant".
--   B  _admin_old_read_rule: a COPY of the old rule (0089), internal, granted to nobody. It exists only for the backfill.
--   C  _admins_keep_reads(): the backfill (a function, so the test runs the real code). Idempotent.
--      Run once, here, before the rule changes.
--   D  _resolve_domains_for_principal: an administrator's set is their grant rows, like a member's, plus the Engine owner's
--      own clauses (_topic_implicit: unclassified, curator-made and Personal topics), which are NOT touched here.
--   E  A new team topic is never born unreadable: app_topic_add gives the maker a grant; a topic made from config
--      (domains_apply) gives the Engine owner one when the owner would not already hold it. Curator-made topics need none:
--      the Engine owner reads them through _topic_implicit.
--   F  Words only: the previews and labels that described the old rule.
--   G  engine_admins_read_by_grant(): lets the app know the database has this rule (an old database keeps the old words).
--
-- app_source_tag_set (0060) is NOT redefined: it is switched off for every app role (S3) and stays untouched.

-- A ---------------------------------------------------------------------------------------------------------------------

alter table workspace.share_log drop constraint if exists share_log_reason;
alter table workspace.share_log add constraint share_log_reason check (reason is null
    or reason in ('config', 'person removed', 'direct change', 'before the log began',
                  'kept when administrators began to read by grant'));

-- B ---------------------------------------------------------------------------------------------------------------------
-- The OLD rule, byte for byte as 0089 had it. It exists ONLY for the backfill in C (and for the test that compares the old
-- answer with the new one). Internal: granted to nobody, never called by the app.

create or replace function workspace._admin_old_read_rule(p workspace.principals)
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

-- C ---------------------------------------------------------------------------------------------------------------------
-- The backfill: for every administrator, active or not, one grant row for each topic they read today (the old rule) and
-- hold no row for and do not already hold through the Engine owner's own clauses. Never a member's own topic. Each is
-- logged as a share with no actor and the new reason. Idempotent: a second run finds nothing to add.

create or replace function workspace._admins_keep_reads()
returns integer
language plpgsql
security definer
set search_path = workspace, pg_temp
as $$
declare
    r record;
    v_n integer := 0;
begin
    for r in
        select p.id as person_id, t.topic
        from workspace.principals p
        cross join lateral unnest(workspace._admin_old_read_rule(p)) as t(topic)
        where p.role = 'administrator'
          and not exists (select 1 from workspace.access_grants g where g.principal_id = p.id and g.domain = t.topic)
          and t.topic <> all (workspace._topic_implicit(p))
          and not exists (select 1 from workspace.own_topics o where o.slug = t.topic)
        order by p.id, t.topic
    loop
        perform workspace._share_log_write('share', r.topic, r.person_id, null, null,
                                           'kept when administrators began to read by grant');
        insert into workspace.access_grants (principal_id, domain, granted_by)
        values (r.person_id, r.topic, 'engine_migration')
        on conflict (principal_id, domain) do nothing;
        v_n := v_n + 1;
    end loop;
    return v_n;
end;
$$;

-- Before the rule changes.
select workspace._admins_keep_reads();

-- D ---------------------------------------------------------------------------------------------------------------------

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
    -- 0115: everyone reads their grant rows (an administrator too), plus the Engine owner's own clauses.
    select coalesce(array_agg(distinct g.domain), array[]::text[])
    into v_domains
    from workspace.access_grants g
    where g.principal_id = p.id;

    v_domains := array(select distinct x from unnest(v_domains || workspace._topic_implicit(p)) x order by 1);
    return v_domains;
end;
$$;

-- E ---------------------------------------------------------------------------------------------------------------------
-- A team topic made from config is given to the Engine owner when the owner would not already hold it (the owner reads the
-- curator-made and Personal topics through _topic_implicit). Only plain topics: a restricted topic stays unreadable until
-- someone shares it, as before. Logged as a share with no actor and the reason 'config'.

create or replace function workspace._topic_born_readable(p_slug text, p_owner uuid)
returns void
language plpgsql
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_owner workspace.principals%rowtype;
begin
    select * into v_owner from workspace.principals p where p.id = p_owner and p.active;
    if not found then
        return;
    end if;
    if not exists (select 1 from workspace.domains d where d.domain = p_slug and not d.sensitive)
       or exists (select 1 from workspace.own_topics o where o.slug = p_slug)
       or p_slug = any (workspace._resolve_domains_for_principal(v_owner)) then
        return;
    end if;
    perform workspace._share_log_write('share', p_slug, v_owner.id, null, null, 'config');
    insert into workspace.access_grants (principal_id, domain, granted_by)
    values (v_owner.id, p_slug, 'engine_config')
    on conflict (principal_id, domain) do nothing;
end;
$$;

-- app_topic_add: the maker reads the topic they make (a grant, logged with themselves as actor); other administrators get nothing.
create or replace function workspace.app_topic_add(
    p_email text, p_topic text, p_label text, p_sensitive boolean)
returns boolean
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_topic text := lower(btrim(coalesce(p_topic, '')));
    v_label text := btrim(coalesce(p_label, ''));
    v_who   workspace.principals%rowtype;
    v_new   boolean;
begin
    v_who := workspace._admin_require(p_email);
    if v_topic !~ '^[a-z][a-z0-9-]{0,39}$' or v_topic = 'unclassified' then
        raise exception 'a topic is 1 to 40 lower-case letters, digits or dashes, starting with a letter'
            using errcode = '22023';
    end if;
    if length(v_label) not between 1 and 80 then
        raise exception 'a label is 1 to 80 characters' using errcode = '22023';
    end if;
    insert into workspace.domains (domain, label, sensitive)
    values (v_topic, v_label, coalesce(p_sensitive, false))
    on conflict (domain) do nothing;
    v_new := found;
    -- 0115: the maker holds the topic they make, as an ordinary grant. Nobody else is given it.
    if v_new then
        perform workspace._share_log_write('share', v_topic, v_who.id, null, v_who.id, null);
        insert into workspace.access_grants (principal_id, domain, granted_by)
        values (v_who.id, v_topic, v_who.handle)
        on conflict (principal_id, domain) do nothing;
    end if;
    return v_new;
end;
$$;

-- domains_apply: as 0113, plus: a topic NEW in this call is given to the Engine owner when the owner would not hold it.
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
    v_new_ids  text[] := array[]::text[];
    v_new_id   text;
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
        if not exists (select 1 from workspace.domains d where d.domain = v_id) then
            v_new_ids := v_new_ids || v_id;
        end if;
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

    -- 0115: no team topic is born readable by nobody.
    if v_owner_id is not null then
        foreach v_new_id in array v_new_ids loop
            perform workspace._topic_born_readable(v_new_id, v_owner_id);
        end loop;
    end if;
    return coalesce(array_length(v_ids, 1), 0);
end;
$$;

-- F: words only. ---------------------------------------------------------------------------------------------------

create or replace function workspace._admin_do_person_reactivate(
    p_who workspace.principals, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_person workspace.principals%rowtype;
    v_topics text[];
    v_count  integer;
begin
    v_person := workspace._admin_person(p_args->>'person_email');
    if v_person.active then
        raise exception 'that person is already active' using errcode = '22023';
    end if;

    select coalesce(array_agg(g.domain order by g.domain), array[]::text[])
    into v_topics
    from workspace.access_grants g
    where g.principal_id = v_person.id;
    v_count := coalesce(array_length(v_topics, 1), 0);

    if p_apply then
        update workspace.principals
        set active = true, token_hash = null
        where id = v_person.id;
    end if;

    return jsonb_build_object(
        'text', format('Reactivate %s (%s), role %s. They get their access to this Engine back at once. ',
                       v_person.display_name, v_person.email, v_person.role)
            || case when v_count = 0
                    then 'No topic is listed for them. '
                    else format('The topics listed for them take effect again: %s. ',
                                array_to_string(v_topics, ', ')) end
            || case when v_person.role = 'administrator'
                    then 'As an ADMINISTRATOR they can manage people and topics. They read only the topics listed for them. '
                    else '' end
            || case when v_person.token_hash is not null
                    then 'A token they held before stops working for good; mint a new one if they need one. '
                    else '' end
            || 'They must still be allowed through the sign-in layer before they can connect; '
            || 'the Engine cannot change that.',
        'audit', jsonb_build_object('target', v_person.handle, 'role', v_person.role,
                                    'topics', v_count));
end;
$$;

create or replace function workspace._admin_do_role_change(
    p_who workspace.principals, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_person  workspace.principals%rowtype;
    v_new     text := p_args->>'role';
    v_pages   integer;
    v_sources integer;
    v_waiting integer;
    v_label   text;
begin
    v_person := workspace._admin_person(p_args->>'person_email');
    if v_new is null or v_new not in ('reader', 'viewer', 'administrator') then
        raise exception 'role must be reader, viewer or administrator' using errcode = '22023';
    end if;
    if v_person.kind = 'agent' then
        raise exception 'an agent login has no kind to change' using errcode = 'KB001';
    end if;
    if v_person.id = p_who.id then
        raise exception 'you cannot change your own kind' using errcode = 'KB001';
    end if;
    if lower(btrim(v_person.email)) is not distinct from workspace._engine_owner_email() then
        raise exception 'the Engine owner stays an administrator' using errcode = 'KB001';
    end if;
    if not v_person.active then
        raise exception 'that person is deactivated; reactivate them first' using errcode = '22023';
    end if;
    if v_person.role = v_new or (v_person.role = 'reviewer' and v_new = 'reader') then
        raise exception 'that person already has that kind' using errcode = '22023';
    end if;
    if v_new = 'administrator' and not coalesce((p_args->>'admin_ack')::boolean, false) then
        raise exception 'making someone an administrator needs the explicit administrator acknowledgement'
            using errcode = 'KB001';
    end if;
    if v_person.role = 'administrator' and not exists (
        select 1 from workspace.principals p
        where p.role = 'administrator' and p.active and p.id <> v_person.id) then
        raise exception 'the last active administrator cannot be changed' using errcode = 'KB001';
    end if;

    select count(*) into v_pages from workspace.pages pg
     where pg.owner_principal_id = v_person.id and pg.deleted_at is null;
    select count(*) into v_sources from workspace.source_accounts a
     where a.owner_principal_id = v_person.id;
    select count(*) into v_waiting from workspace.source_items s
     where s.owner_principal_id = v_person.id and s.curated_at is null and s.deleted_at is null;

    if p_apply then
        update workspace.principals set role = v_new where id = v_person.id;
    end if;

    v_label := case v_new when 'administrator' then 'an Administrator' when 'viewer' then 'a Viewer' else 'a Member' end;
    return jsonb_build_object(
        'text', format('Change %s (%s) to %s. ', v_person.display_name, v_person.email, v_label)
            || case v_new
                when 'viewer' then format(
                    'A Viewer can only read what is shared with them: nothing they could write, add or share. '
                    || '%s pages stay theirs and stay shared exactly as before. %s sources stop being read: '
                    || 'the accounts are kept and %s waiting items wait until they are a Member again. Nothing is deleted.',
                    v_pages, v_sources, v_waiting)
                when 'administrator' then
                    'An administrator can manage people and topics. '
                    || 'They read nothing new: only what is shared with them. Their pages and sources stay theirs.'
                else format(
                    'They can write pages and add sources again. %s pages and %s sources are theirs again; '
                    || '%s waiting items are picked up on the next run.',
                    v_pages, v_sources, v_waiting)
               end
            || case when v_person.role = 'administrator'
                    then ' They stop managing people and topics at once. What was shared with them stays shared.' else '' end,
        'audit', jsonb_build_object('target', v_person.handle, 'from', v_person.role, 'to', v_new,
                                    'pages', v_pages, 'sources', v_sources, 'waiting', v_waiting));
end;
$$;

create or replace function workspace._admin_do_person_add(
    p_who workspace.principals, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_email  text := lower(btrim(p_args->>'email'));
    v_name   text := btrim(coalesce(p_args->>'display_name', ''));
    v_role   text := p_args->>'role';
    v_handle text;
begin
    if v_email is null or length(v_email) > 254
       or v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' then
        raise exception 'that is not a valid email address' using errcode = '22023';
    end if;
    if length(v_name) < 1 or length(v_name) > 120 or v_name ~ '[[:cntrl:]]' then
        raise exception 'display name must be 1 to 120 characters' using errcode = '22023';
    end if;
    if v_role is null or v_role not in ('reader', 'viewer', 'administrator') then
        raise exception 'role must be reader, viewer or administrator' using errcode = '22023';
    end if;
    if v_role = 'administrator' and not coalesce((p_args->>'admin_ack')::boolean, false) then
        raise exception 'adding an administrator needs the explicit administrator acknowledgement'
            using errcode = 'KB001';
    end if;
    if exists (select 1 from workspace.principals p where lower(btrim(p.email)) = v_email) then
        raise exception 'a person with that email already exists' using errcode = '22023';
    end if;

    v_handle := regexp_replace(split_part(v_email, '@', 1), '[^a-z0-9._-]', '-', 'g');
    if exists (select 1 from workspace.principals p where p.handle = v_handle) then
        v_handle := v_handle || '-' || substr(md5(v_email), 1, 6);
    end if;

    if p_apply then
        insert into workspace.principals (handle, display_name, role, email, active)
        values (v_handle, v_name, v_role, v_email, true);
    end if;

    return jsonb_build_object(
        'text', format('Add %s (%s) as %s. ', v_name, v_email,
                   case v_role when 'administrator' then 'an Administrator' when 'viewer' then 'a Viewer (read only)' else 'a Member' end)
            || case when v_role = 'administrator'
                    then 'An administrator can manage people and topics. They start with no topics; share topics with them separately. '
                    when v_role = 'viewer'
                    then 'They can only read what is shared with them, and start with no topics; grant topics separately. '
                    else 'They start with no topics; grant topics separately. ' end
            || 'They must also be allowed through the sign-in layer (the Cloudflare Access policy) '
            || 'before they can connect, unless access is domain-based and their email is on an '
            || 'allowed domain. The Engine holds no Cloudflare credential, so it cannot do that step.',
        'audit', jsonb_build_object('target', v_handle, 'role', v_role));
end;
$$;

create or replace function workspace._admin_do_revoke(
    p_who workspace.principals, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_topic  text := p_args->>'topic';
    v_person workspace.principals%rowtype;
begin
    if v_topic = 'unclassified' then
        raise exception '"unclassified" is managed by the Engine config, not by these tools'
            using errcode = 'KB001';
    end if;
    v_person := workspace._admin_person(p_args->>'person_email');
    if not exists (select 1 from workspace.access_grants g
                   where g.principal_id = v_person.id and g.domain = v_topic) then
        raise exception 'that person does not have this topic' using errcode = '22023';
    end if;

    if p_apply then
        perform workspace._share_log_write('stop', v_topic, v_person.id, null, p_who.id, null);
        delete from workspace.access_grants g
        where g.principal_id = v_person.id and g.domain = v_topic;
    end if;

    return jsonb_build_object(
        'text', format('Remove the topic "%s" from %s (%s).', v_topic, v_person.display_name, v_person.email)
            || ' They will no longer be able to search or read its documents.',
        'audit', jsonb_build_object('target', v_person.handle, 'topic', v_topic));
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
    v_who_sees := coalesce((select string_agg(o.display_name, ', ' order by o.display_name)
                            from workspace.access_grants g join workspace.principals o on o.id = g.principal_id
                            where g.domain = v_into.slug and o.id <> p_who.id), 'only you');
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

-- G ---------------------------------------------------------------------------------------------------------------------
-- True when this database reads by grant for administrators too. An old database has no such function; the app then keeps
-- the old words.

create or replace function workspace.engine_admins_read_by_grant()
returns boolean
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$ select true; $$;

revoke all on function workspace._admin_old_read_rule(workspace.principals) from public, anon, authenticated;
revoke all on function workspace._admins_keep_reads() from public, anon, authenticated;
revoke all on function workspace._topic_born_readable(text, uuid) from public, anon, authenticated;
revoke all on function workspace.engine_admins_read_by_grant() from public, anon, authenticated;
grant execute on function workspace.engine_admins_read_by_grant() to kb_engine;

-- ROLLBACK -------------------------------------------------------------------
-- (restore _resolve_domains_for_principal from 0089, and the redefined functions from 0042, 0054, 0090, 0110, 0112, 0113, 0114; then:)
-- drop function if exists workspace.engine_admins_read_by_grant();
-- drop function if exists workspace._topic_born_readable(text, uuid);
-- drop function if exists workspace._admins_keep_reads();
-- drop function if exists workspace._admin_old_read_rule(workspace.principals);
-- The grant rows the backfill wrote stay: they are ordinary shares (delete them by hand to restore the exact old state);
-- the old rule reads the same with them present.

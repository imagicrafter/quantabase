-- 0112_topic_owners_share_log.sql
--
-- Quantabase 1.1, slice S3: topics get an owner, and every share is logged.
-- NO behaviour change: nobody can see, do or lose anything they could not before.
-- It records two facts the database did not hold: whose topic it is, and who
-- shared what with whom, and when.
--
-- A. workspace.domains.owner_principal_id (null = a team topic, managed by the
--    administrators as today). A topic's owner is never an agent and never a
--    viewer (refused when it is set). If the owner is later switched off or made
--    a viewer the topic keeps its owner: nothing changes hands by itself.
--    Backfill: the topics the curator made, and the Personal topics, belong to the
--    Engine owner. Nothing reads the column yet: _topic_implicit, _topic_private,
--    _page_visible, _page_readable and the grant functions are not redefined.
--    _topic_owner_of(topic) is the internal reader for later slices (not granted).
--
-- B. workspace.share_log: append-only, one row per event. kinds:
--      share    a person was given a topic        stop      it was taken away
--      page_in  one page was put into a shared topic by Share via tag
--      page_out one page left a shared topic (a source was unlinked)
--    Source-rule saves and hand topics are NOT logged page by page (too many rows;
--    the screens read them live from the data).
--    Every path that inserts or deletes an access_grants row ends in the log:
--    the functions that know the caller write their own row FIRST (actor = the
--    caller they already resolved; the actor is never an argument), then change
--    the row. A trigger on access_grants is the net: when no row of this
--    transaction already says this event (the latest row for this topic and
--    person, in this transaction, is of the same kind), it logs it with no actor and
--    a short reason. The lookup consumes nothing: grant, revoke, grant again is three
--    rows. `reason` is one of a short fixed list; nobody types it.
--    The log holds no foreign key and snapshots the names, so a restore into an
--    Engine whose people differ never fails.
--    The log can be read by one administrator-only function, app_share_log (for the
--    Sharing screens). The support login holds no privilege on it.

alter table workspace.domains
    add column if not exists owner_principal_id uuid references workspace.principals (id) on delete restrict;
comment on column workspace.domains.owner_principal_id is
    'The person whose topic this is (0112). Null: a team topic, managed by the administrators. Never an agent or a viewer.';

create or replace function workspace._domains_owner_check()
returns trigger
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype;
begin
    if new.owner_principal_id is null then
        return new;
    end if;
    select * into v_who from workspace.principals p where p.id = new.owner_principal_id;
    if not found or coalesce(v_who.kind, 'person') = 'agent' or v_who.role = 'viewer' then
        raise exception 'A topic can belong only to a person who can write.' using errcode = 'KB001';
    end if;
    return new;
end;
$$;

drop trigger if exists domains_owner_check on workspace.domains;
create trigger domains_owner_check
    before insert or update of owner_principal_id on workspace.domains
    for each row
    when (new.owner_principal_id is not null)
    execute function workspace._domains_owner_check();

create or replace function workspace._topic_owner_of(p_topic text)
returns uuid
language sql
stable
set search_path = workspace, pg_temp
as $$
    select d.owner_principal_id from workspace.domains d where d.domain = p_topic;
$$;

-- Backfill: the topics the curator made, and the Personal topics, are the Engine owner's.
-- (Nothing reads the column yet, so no rule of today can change.) A function, so the
-- test can run the very same statement on a planted Engine.
create or replace function workspace._topic_owners_backfill()
returns integer
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_n integer;
begin
    update workspace.domains d
       set owner_principal_id = workspace._topic_owner()
     where workspace._topic_owner() is not null
       and d.owner_principal_id is null
       and (d.domain in ('personal', 'personal-private')
            or exists (select 1 from workspace.topic_catalogue c
                       where c.slug = d.domain and (c.created_by = 'curator' or c.personal)));
    get diagnostics v_n = row_count;
    return v_n;
end;
$$;
select workspace._topic_owners_backfill();

-- B. The share log ------------------------------------------------------------------

create table if not exists workspace.share_log (
    id          bigint generated always as identity primary key,
    at          timestamptz not null default now(),
    txid        bigint not null default txid_current(),
    actor_id    uuid,
    actor_name  text,
    kind        text not null,
    topic       text not null,
    person_id   uuid,
    person_name text,
    page_id     uuid,
    reason      text,
    backfilled  boolean not null default false,
    constraint share_log_kind check (kind in ('share', 'stop', 'page_in', 'page_out')),
    constraint share_log_reason check (reason is null
        or reason in ('config', 'person removed', 'direct change', 'before the log began')),
    constraint share_log_shape check (
        (kind in ('share', 'stop') and person_id is not null and page_id is null)
        or (kind in ('page_in', 'page_out') and page_id is not null))
);
comment on table workspace.share_log is
    'Append-only log of who shared what with whom (0112). No foreign keys: names are snapshots, so a restore never fails.';
create index if not exists share_log_at_idx on workspace.share_log (at desc, id desc);
create index if not exists share_log_tx_idx on workspace.share_log (txid, topic);

alter table workspace.share_log enable row level security;
revoke all on workspace.share_log from public, anon, authenticated, service_role, kb_engine;
do $$
begin
    if exists (select 1 from pg_roles where rolname = 'kb_support') then
        revoke all on workspace.share_log from kb_support;
    end if;
end $$;

create or replace function workspace._share_log_append_only()
returns trigger
language plpgsql
set search_path = workspace, pg_temp
as $$
begin
    raise exception 'The share log can only be added to.' using errcode = '42501';
end;
$$;
drop trigger if exists share_log_no_change on workspace.share_log;
create trigger share_log_no_change
    before update or delete on workspace.share_log
    for each row execute function workspace._share_log_append_only();
drop trigger if exists share_log_no_truncate on workspace.share_log;
create trigger share_log_no_truncate
    before truncate on workspace.share_log
    for each statement execute function workspace._share_log_append_only();

-- One row. The names are looked up here, so no caller types one.
create or replace function workspace._share_log_write(
    p_kind text, p_topic text, p_person uuid, p_page uuid, p_actor uuid, p_reason text
)
returns void
language plpgsql
security definer
set search_path = workspace, pg_temp
as $$
begin
    insert into workspace.share_log (actor_id, actor_name, kind, topic, person_id, person_name, page_id, reason)
    values (p_actor,
            (select format('%s (%s)', a.display_name, coalesce(a.email, a.handle)) from workspace.principals a where a.id = p_actor),
            p_kind, p_topic, p_person,
            (select format('%s (%s)', q.display_name, coalesce(q.email, q.handle)) from workspace.principals q where q.id = p_person),
            p_page, p_reason);
end;
$$;

-- The net: log a grant-row event no function logged. "Logged" means: the latest share/stop
-- row of this transaction for this topic and person is of the same kind. Nothing is consumed.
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
    where l.txid = txid_current() and l.kind in ('share', 'stop') and l.topic = p_topic and l.person_id = p_person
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

create or replace function workspace._access_grants_log()
returns trigger
language plpgsql
security definer
set search_path = workspace, pg_temp
as $$
begin
    if tg_op in ('DELETE', 'UPDATE') then
        if tg_op = 'DELETE' or old.principal_id is distinct from new.principal_id or old.domain is distinct from new.domain then
            perform workspace._share_log_gap('stop', old.domain, old.principal_id);
        end if;
    end if;
    if tg_op in ('INSERT', 'UPDATE') then
        if tg_op = 'INSERT' or old.principal_id is distinct from new.principal_id or old.domain is distinct from new.domain then
            perform workspace._share_log_gap('share', new.domain, new.principal_id);
        end if;
    end if;
    return null;
end;
$$;

drop trigger if exists access_grants_log on workspace.access_grants;
create trigger access_grants_log
    after insert or update or delete on workspace.access_grants
    for each row execute function workspace._access_grants_log();

-- Administrators only; for the Sharing screens (a later slice).
create or replace function workspace.app_share_log(p_email text, p_limit integer default 50, p_offset integer default 0)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._admin_require(p_email);
begin
    return jsonb_build_object(
        'total', (select count(*) from workspace.share_log),
        'rows', coalesce((
            select jsonb_agg(jsonb_build_object(
                       'id', r.id, 'at', r.at, 'kind', r.kind, 'topic', r.topic,
                       'actor', r.actor_name, 'person', r.person_name, 'page_id', r.page_id,
                       'reason', r.reason, 'backfilled', r.backfilled) order by r.id desc)
            from (select * from workspace.share_log l order by l.id desc
                  limit greatest(1, least(coalesce(p_limit, 50), 500)) offset greatest(0, coalesce(p_offset, 0))) r), '[]'::jsonb));
end;
$$;

-- Backfill: what the database already knew (a function, so the test can run it). One share per grant row, one page_in per
-- Share-via-tag audit row. Marked, so a screen can say "before the log began".
create or replace function workspace._share_log_backfill()
returns void
language plpgsql
security definer
set search_path = workspace, pg_temp
as $$
begin
insert into workspace.share_log (at, actor_id, actor_name, kind, topic, person_id, person_name, reason, backfilled)
select g.granted_at, a.id,
       case when a.id is not null then format('%s (%s)', a.display_name, coalesce(a.email, a.handle)) end,
       'share', g.domain, g.principal_id,
       format('%s (%s)', q.display_name, coalesce(q.email, q.handle)),
       'before the log began', true
from workspace.access_grants g
join workspace.principals q on q.id = g.principal_id
left join workspace.principals a on a.handle = g.granted_by
order by g.granted_at, g.domain;

insert into workspace.share_log (at, actor_id, actor_name, kind, topic, page_id, reason, backfilled)
select t.at, t.actor,
       (select format('%s (%s)', a.display_name, coalesce(a.email, a.handle)) from workspace.principals a where a.id = t.actor),
       'page_in', t.topic, t.page_id, 'before the log began', true
from workspace.source_item_tag_audit t
where t.action = 'share_via_tag' and t.page_id is not null and t.topic is not null
order by t.at, t.id;
end;
$$;
select workspace._share_log_backfill();

-- Functions that write a grant row or a share: each as it was, plus one log row written first.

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
    v_still  boolean;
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

    v_still := v_person.role = 'administrator' and exists (
        select 1 from workspace.domains d where d.domain = v_topic and not d.sensitive);
    return jsonb_build_object(
        'text', format('Remove the topic "%s" from %s (%s).', v_topic, v_person.display_name, v_person.email)
            || case when v_still
                    then ' Note: as an administrator they will still see it, because it is not marked sensitive.'
                    else ' They will no longer be able to search or read its documents.' end,
        'audit', jsonb_build_object('target', v_person.handle, 'topic', v_topic));
end;
$$;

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
        perform workspace._share_log_write('stop', p_topic, g.principal_id, null, p_who, null)
        from workspace.access_grants g where g.domain = p_topic;
        delete from workspace.access_grants g where g.domain = p_topic;
        delete from workspace.domains d where d.domain = p_topic;
    end if;
    return v_n;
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
    if not (v_topic = any (workspace._resolve_domains_for_principal(v_who))) then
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

create or replace function workspace.app_page_source_unlink(p_email text, p_page_id uuid, p_item uuid, p_expected text[])
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who   workspace.principals%rowtype := workspace._app_writer(p_email);
    v_page  workspace.pages%rowtype;
    v_gains jsonb;
    v_entry jsonb;
    v_item  workspace.source_items%rowtype;
begin
    -- The topic lock first, then rows: the order every topic writer uses.
    perform pg_advisory_xact_lock(hashtext('kbe_topic_create'));
    select * into v_page from workspace.pages p
    where p.id = p_page_id and p.owner_principal_id = v_who.id and p.deleted_at is null
    for update;
    if not found then
        raise exception 'you have no such page' using errcode = '22023';
    end if;
    select e into v_entry from jsonb_array_elements(v_page.sources) e where e->>'item' = p_item::text limit 1;
    if v_entry is null then
        raise exception 'the page has no such source' using errcode = '22023';
    end if;
    v_gains := workspace._page_unlink_gains(v_page, p_item);
    if array(select t from jsonb_array_elements_text(v_gains->'gains') t order by 1)
       is distinct from array(select t from unnest(coalesce(p_expected, array[]::text[])) t order by 1) then
        return v_gains || jsonb_build_object('changed', true);
    end if;
    select * into v_item from workspace.source_items i where i.id = p_item;
    update workspace.pages p
       set sources = coalesce((select jsonb_agg(e) from jsonb_array_elements(p.sources) e
                               where e->>'item' is distinct from p_item::text), '[]'::jsonb)
     where p.id = v_page.id;
    update workspace.pages p set content_hash = workspace._page_content_hash(p) where p.id = v_page.id
    returning * into v_page;
    insert into workspace.page_history (page_id, content_hash, snapshot, saved_by, saved_at)
    values (v_page.id, v_page.content_hash, workspace._page_content(v_page) || jsonb_build_object('key', v_page.key), v_who.id, now());
    -- For an unlink, before and after are the page's share list.
    insert into workspace.source_item_tag_audit
        (item_id, item_source, item_source_id, page_id, topic, actor, action, topics_before, topics_after)
    values (v_item.id, coalesce(v_item.source, v_entry->>'source', '(unknown)'),
            coalesce(v_item.source_id, v_entry->>'source_id', p_item::text),
            v_page.id, null, v_who.id, 'unlink',
            array(select jsonb_array_elements_text(v_gains->'share_before')), v_page.share_topics);
    perform workspace._share_log_write('page_out', t, null, v_page.id, v_who.id, null)
    from jsonb_array_elements_text(v_gains->'share_before') t
    where not (v_page.share_topics @> array[t]);
    return jsonb_build_object('unlinked', 1, 'share_topics', to_jsonb(v_page.share_topics));
end;
$$;

revoke all on function workspace._domains_owner_check() from public, anon, authenticated;
revoke all on function workspace._topic_owner_of(text) from public, anon, authenticated;
revoke all on function workspace._share_log_append_only() from public, anon, authenticated;
revoke all on function workspace._share_log_write(text, text, uuid, uuid, uuid, text) from public, anon, authenticated;
revoke all on function workspace._share_log_gap(text, text, uuid) from public, anon, authenticated;
revoke all on function workspace._access_grants_log() from public, anon, authenticated;
revoke all on function workspace._topic_owners_backfill() from public, anon, authenticated;
revoke all on function workspace._share_log_backfill() from public, anon, authenticated;
revoke all on function workspace.app_share_log(text, integer, integer) from public, anon, authenticated;
grant execute on function workspace.app_share_log(text, integer, integer) to kb_engine;

-- ROLLBACK -------------------------------------------------------------------
-- (restore the five redefined functions from their earlier migrations, then:)
-- drop function if exists workspace._share_log_backfill();
-- drop function if exists workspace._topic_owners_backfill();
-- drop function if exists workspace.app_share_log(text, integer, integer);
-- drop trigger if exists access_grants_log on workspace.access_grants;
-- drop function if exists workspace._access_grants_log();
-- drop function if exists workspace._share_log_gap(text, text, uuid);
-- drop function if exists workspace._share_log_write(text, text, uuid, uuid, uuid, text);
-- drop table if exists workspace.share_log;
-- drop function if exists workspace._share_log_append_only();
-- drop trigger if exists domains_owner_check on workspace.domains;
-- drop function if exists workspace._domains_owner_check();
-- drop function if exists workspace._topic_owner_of(text);
-- alter table workspace.domains drop column if exists owner_principal_id;

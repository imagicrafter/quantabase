-- 0086_curator_contact_touch.sql
--
-- Deterministic contact tracking: every curated item moves "last_contact"
-- forward on the people and organisation pages it names. No model.
--
-- curator_contact_touch(item, drawers), called by the curator once per item
-- after curator_item_done, for an item that ended applied, queued, mixed or
-- no_change (never failed, superseded, flagged or still held):
--
--   * Who: the addresses in the item's metadata, as the source rules stored
--     them (0063: provider.from/to/cc for Gmail, provider.participants for
--     Fireflies; the same keys at the top level for older items), and the
--     domains of those addresses. Free-mail domains (_src_free_mail, 0080:
--     gmail.com and the like) are never an organisation.
--   * Never counted: the item owner's and the Engine owner's
--     (_engine_owner_email, 0056) address, the mailbox the item came from
--     (metadata.account), and the domains of those addresses (the owner's
--     own organisation is never a contact of itself). Anyone else counts,
--     a partner with a reader account included.
--   * Which pages: the item owner's live pages in exactly the item's topics
--     (the same reach every curator write has: _curator_item_scope, 0053, so
--     a private item touches only private pages), in one of the drawers
--     named (the curator passes those with a last_contact date field and an
--     identities list), whose key or identities (fields.emails /
--     fields.domains, _page_identities 0067) match. Exact topic equality
--     means a contact is sometimes missed (a page filed under other topics
--     than the item), never written where it should not be.
--   * When: the item's date (source_created_at, else received_at), as
--     YYYY-MM-DD in UTC. last_contact only moves forward, so running it
--     again changes nothing. A date more than a day ahead is ignored.
--   * How: only fields.last_contact changes. The body, content_hash,
--     updated_at and summary_queued_at are left alone, and no page_history
--     row is written: last_contact is bookkeeping the Engine can rebuild
--     from the items, and a snapshot per mail would bury real edits.
--
-- The content hash leaves last_contact out (_page_hash). So a touch never
-- makes a page "changed since it was read": the app editor, a history
-- restore, a duplicates merge, an MCP save with expected_hash and a queued
-- review all still go through. _page_save_as is replaced (from 0063) only
-- to use _page_hash and, for the curator's own saves (p_per_topic), to keep
-- the later last_contact: a model never moves it back. A history restore
-- (app_page_restore, replaced from 0054) keeps it too. A person's own edit
-- in the app or over MCP wins, an earlier date or clearing it included. A
-- stored date more than a day ahead is never kept (a typo can be fixed).
-- A duplicates merge reads both pages when it merges, so it never rolls the
-- date back. Pages saved before 0086 get their hash recomputed once, below
-- (no history row, updated_at and summary_queued_at untouched), so their
-- next save is not an extra version.
--
-- Returns the number of pages changed. Safe to apply twice.

-- The content hash of a page's content object, last_contact left out.
create or replace function workspace._page_hash(p_content jsonb)
returns text
language sql
immutable
set search_path = workspace, pg_temp
as $$
    select encode(sha256(convert_to(
        (p_content || jsonb_build_object('fields', coalesce(p_content->'fields', '{}'::jsonb) - 'last_contact'))::text,
        'UTF8')), 'hex');
$$;

-- A page row's content object, exactly as _page_save_as builds it.
create or replace function workspace._page_content(p workspace.pages)
returns jsonb
language sql
stable
set search_path = workspace, pg_temp
as $$
    select jsonb_build_object(
        'drawer',      p.drawer,
        'template',    p.template,
        'title',       p.title,
        'aliases',     to_jsonb(p.aliases),
        'description', p.description,
        'fields',      p.fields,
        'topics',      to_jsonb(p.topics),
        'status',      p.status,
        'tags',        to_jsonb(p.tags),
        'related',     to_jsonb(p.related),
        'sources',     p.sources,
        'generated',   p.generated,
        'verified',    p.verified,
        'body',        p.body);
$$;

-- A page row's content hash, made exactly as _page_save_as makes it.
create or replace function workspace._page_content_hash(p workspace.pages)
returns text
language sql
stable
set search_path = workspace, pg_temp
as $$
    select workspace._page_hash(workspace._page_content(p));
$$;

-- The stored last_contact when it is a date later than the incoming one
-- (or the incoming one is not a date); null when the incoming value stands.
-- A stored date more than a day ahead never stands (the touch's own cap).
create or replace function workspace._later_contact(p_stored text, p_incoming text)
returns text
language sql
stable
set search_path = workspace, pg_temp
as $$
    select case
        when coalesce(p_stored, '') !~ '^\d{4}-\d{2}-\d{2}$' then null
        when p_stored > to_char((now() at time zone 'UTC')::date + 1, 'YYYY-MM-DD') then null
        when coalesce(p_incoming, '') !~ '^\d{4}-\d{2}-\d{2}$' then p_stored
        when p_stored > p_incoming then p_stored
        else null
    end;
$$;

-- _page_save_as (0063) with the 0086 hash and the later last_contact kept.
create or replace function workspace._page_save_as(
    p_principal     uuid,
    p_allowed       text[],
    p_page          jsonb,
    p_expected_hash text,
    p_per_topic     boolean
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
set search_path = workspace, public, pg_temp
as $$
#variable_conflict use_column
declare
    v_key       text;
    v_drawer    text;
    v_title     text;
    v_status    text;
    v_topics    text[];
    v_content   jsonb;
    v_hash      text;
    v_existing  workspace.pages%rowtype;
    v_id        uuid;
    v_now       timestamptz := now();
    v_lc        text;
begin
    if p_principal is null then
        raise exception 'Your account is not active on this Engine' using errcode = '42501';
    end if;
    if p_page is null or jsonb_typeof(p_page) <> 'object' then
        raise exception 'page must be an object' using errcode = '22023';
    end if;

    v_key := lower(btrim(coalesce(p_page->>'key', '')));
    if length(v_key) not between 1 and 200 or v_key ~ '[[:space:]]' then
        raise exception 'key must be 1 to 200 characters with no spaces' using errcode = '22023';
    end if;
    v_drawer := btrim(coalesce(p_page->>'drawer', ''));
    if v_drawer !~ '^[a-z][a-z0-9-]*$' then
        raise exception 'drawer must be a drawer name such as people' using errcode = '22023';
    end if;
    v_title := btrim(coalesce(p_page->>'title', ''));
    if length(v_title) not between 1 and 300 then
        raise exception 'title must be 1 to 300 characters' using errcode = '22023';
    end if;
    v_status := coalesce(p_page->>'status', 'unreviewed');
    if v_status not in ('draft', 'unreviewed', 'current') then
        raise exception 'status must be draft, unreviewed or current' using errcode = '22023';
    end if;
    if coalesce(jsonb_typeof(p_page->'fields'), 'object') not in ('object', 'null')
       or coalesce(jsonb_typeof(p_page->'sources'), 'array') not in ('array', 'null')
       or coalesce(jsonb_typeof(p_page->'verified'), 'array') not in ('array', 'null') then
        raise exception 'fields must be an object; sources and verified lists' using errcode = '22023';
    end if;
    if length(coalesce(p_page->>'body', '')) > 200000
       or length(coalesce(p_page->>'description', '')) > 500 then
        raise exception 'body (200000) or description (500) is too long' using errcode = '22023';
    end if;

    v_topics := array(select distinct lower(t)
                      from unnest(workspace._jsonb_text_array(p_page->'topics', 'topics')) t
                      order by 1);
    if not (v_topics <@ coalesce(p_allowed, array[]::text[])) then
        raise exception 'a page can only be filed under topics you hold' using errcode = '22023';
    end if;

    v_content := jsonb_build_object(
        'drawer',      v_drawer,
        'template',    nullif(btrim(coalesce(p_page->>'template', '')), ''),
        'title',       v_title,
        'aliases',     to_jsonb(workspace._jsonb_text_array(p_page->'aliases', 'aliases')),
        'description', nullif(btrim(coalesce(p_page->>'description', '')), ''),
        'fields',      coalesce(nullif(p_page->'fields', 'null'::jsonb), '{}'::jsonb),
        'topics',      to_jsonb(v_topics),
        'status',      v_status,
        'tags',        to_jsonb(workspace._jsonb_text_array(p_page->'tags', 'tags')),
        'related',     to_jsonb(workspace._jsonb_text_array(p_page->'related', 'related')),
        'sources',     coalesce(nullif(p_page->'sources', 'null'::jsonb), '[]'::jsonb),
        'generated',   nullif(p_page->'generated', 'null'::jsonb),
        'verified',    coalesce(nullif(p_page->'verified', 'null'::jsonb), '[]'::jsonb),
        'body',        coalesce(p_page->>'body', ''));

    select * into v_existing
    from workspace.pages p
    where p.owner_principal_id = p_principal and p.key = v_key and p.deleted_at is null
      and p.topics = v_topics
    for update;

    if not found and not coalesce(p_per_topic, false) then
        -- A person's save: the page they read on this key, in any topics.
        select * into v_existing
        from workspace.pages p
        where p.owner_principal_id = p_principal and p.key = v_key and p.deleted_at is null
        order by (p.content_hash = p_expected_hash) desc nulls last, p.updated_at desc
        limit 1
        for update;
    end if;

    if found then
        if p_expected_hash is null then
            raise exception 'you already have a page with this key; read it with find_entity and pass its content_hash as expected_hash'
                using errcode = '22023';
        end if;
        if p_expected_hash <> v_existing.content_hash then
            raise exception 'the page has changed since it was read; read it again'
                using errcode = '22023';
        end if;
        -- 0086: a curator save never moves last_contact back; a person's
        -- own edit (app, MCP) wins, an earlier date or clearing it included.
        v_lc := case when coalesce(p_per_topic, false)
                     then workspace._later_contact(v_existing.fields->>'last_contact', v_content->'fields'->>'last_contact') end;
        if v_lc is not null then
            v_content := jsonb_set(v_content, '{fields,last_contact}', to_jsonb(v_lc));
        end if;
        v_hash := workspace._page_hash(v_content);
        if v_hash = v_existing.content_hash
           and (v_existing.fields->'last_contact') is not distinct from (v_content->'fields'->'last_contact') then
            return query select v_existing.id, v_key, v_hash, false, false, v_existing.updated_at;
            return;
        end if;
        update workspace.pages p set
            drawer = v_drawer, template = v_content->>'template', title = v_title,
            aliases = workspace._jsonb_text_array(v_content->'aliases', 'aliases'),
            description = v_content->>'description', fields = v_content->'fields',
            topics = v_topics, status = v_status,
            tags = workspace._jsonb_text_array(v_content->'tags', 'tags'),
            related = workspace._jsonb_text_array(v_content->'related', 'related'),
            sources = v_content->'sources', generated = v_content->'generated',
            verified = v_content->'verified', body = v_content->>'body',
            content_hash = v_hash, summary_queued_at = v_now, updated_at = v_now
        where p.id = v_existing.id;
        v_id := v_existing.id;
    else
        if p_expected_hash is not null then
            raise exception 'you have no page with this key to update' using errcode = '22023';
        end if;
        v_hash := workspace._page_hash(v_content);
        insert into workspace.pages as p (
            owner_principal_id, drawer, key, template, title, aliases, description,
            fields, topics, status, tags, related, sources, generated, verified,
            body, content_hash, summary_queued_at, created_at, updated_at)
        values (
            p_principal, v_drawer, v_key, v_content->>'template', v_title,
            workspace._jsonb_text_array(v_content->'aliases', 'aliases'),
            v_content->>'description', v_content->'fields', v_topics, v_status,
            workspace._jsonb_text_array(v_content->'tags', 'tags'),
            workspace._jsonb_text_array(v_content->'related', 'related'),
            v_content->'sources', v_content->'generated', v_content->'verified',
            v_content->>'body', v_hash, v_now, v_now, v_now)
        returning p.id into v_id;
    end if;

    insert into workspace.page_history (page_id, content_hash, snapshot, saved_by, saved_at)
    values (v_id, v_hash, v_content || jsonb_build_object('key', v_key), p_principal, v_now);

    perform workspace._page_links_rewrite(v_id);

    return query select v_id, v_key, v_hash, v_existing.id is null, true, v_now;
end;
$$;

revoke all on function workspace._page_save_as(uuid, text[], jsonb, text, boolean) from public;
revoke all on function workspace._page_save_as(uuid, text[], jsonb, text, boolean) from anon, authenticated;

-- Every address written in these metadata values, lower case.
create or replace function workspace._contact_addresses(p_meta jsonb)
returns text[]
language sql
immutable
set search_path = workspace, pg_temp
as $$
    select coalesce(array_agg(distinct lower(m[1])), array[]::text[])
    from unnest(array[
            p_meta->'provider'->'from', p_meta->'provider'->'to', p_meta->'provider'->'cc',
            p_meta->'provider'->'participants',
            p_meta->'from', p_meta->'to', p_meta->'cc', p_meta->'participants', p_meta->'attendees']) v,
         regexp_matches(coalesce(v::text, ''), '([a-z0-9._%+-]+@[a-z0-9-]+(?:\.[a-z0-9-]+)*\.[a-z]{2,})', 'gi') m;
$$;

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

    -- The owner's own addresses and the mailbox the item came from: never a contact.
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
    -- Domains: never free mail, never the owner's own organisation.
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
          and p.topics = v_allowed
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


-- app_page_restore (0054), keeping the later last_contact: putting an old
-- version back never rolls the date back.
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
    v_who  workspace.principals%rowtype := workspace._app_person(p_email);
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
        coalesce(workspace._resolve_domains_for_principal(v_who), array[]::text[]),
        v_snap,
        p_expected_hash);
end;
$$;

revoke all on function workspace.app_page_restore(text, uuid, text) from public;
revoke all on function workspace.app_page_restore(text, uuid, text) from anon, authenticated;
grant execute on function workspace.app_page_restore(text, uuid, text) to kb_engine;

-- Pages saved before 0086 hold the old hash (last_contact included): give
-- them the 0086 hash once, so their next save is not an extra version. Only
-- a page whose stored hash is exactly the old one for its content changes;
-- no history row, updated_at and summary_queued_at untouched. A second run
-- changes nothing.
update workspace.pages p
   set content_hash = workspace._page_content_hash(p)
 where p.fields ? 'last_contact'
   and p.content_hash = encode(sha256(convert_to(workspace._page_content(p)::text, 'UTF8')), 'hex')
   and p.content_hash <> workspace._page_content_hash(p);

revoke all on function workspace._page_hash(jsonb) from public;
revoke all on function workspace._page_hash(jsonb) from anon, authenticated;
revoke all on function workspace._page_content(workspace.pages) from public;
revoke all on function workspace._page_content(workspace.pages) from anon, authenticated;
revoke all on function workspace._page_content_hash(workspace.pages) from public;
revoke all on function workspace._page_content_hash(workspace.pages) from anon, authenticated;
revoke all on function workspace._later_contact(text, text) from public;
revoke all on function workspace._later_contact(text, text) from anon, authenticated;
revoke all on function workspace._contact_addresses(jsonb) from public;
revoke all on function workspace._contact_addresses(jsonb) from anon, authenticated;
revoke all on function workspace.curator_contact_touch(uuid, text[]) from public;
revoke all on function workspace.curator_contact_touch(uuid, text[]) from anon, authenticated;
grant execute on function workspace.curator_contact_touch(uuid, text[]) to kb_engine;

-- ROLLBACK
-- Re-apply workspace._page_save_as(uuid, text[], jsonb, text, boolean) from
-- 0063_source_rules.sql and workspace.app_page_restore from
-- 0054_app_screens.sql, then (hashes recomputed here stay valid: the next
-- save of such a page writes one version):
-- drop function if exists workspace.curator_contact_touch(uuid, text[]);
-- drop function if exists workspace._contact_addresses(jsonb);
-- drop function if exists workspace._later_contact(text, text);
-- drop function if exists workspace._page_content_hash(workspace.pages);
-- drop function if exists workspace._page_content(workspace.pages);
-- drop function if exists workspace._page_hash(jsonb);

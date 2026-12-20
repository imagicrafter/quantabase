-- 0110_viewer_role.sql
--
-- Quantabase 1.1, sharing slice S1: a read-only person (role 'viewer'), and
-- changing a person's kind.
--
-- Kinds on screen: Administrator, Member (role 'reader', unchanged in the
-- database), Viewer (new). Agents stay as they are.
--
-- A viewer is a PERSON (kind 'person') who signs in by email and reads what
-- their topics allow, by exactly the rule a reader has today. It changes
-- nothing:
--
--   * the guard that stops an agent owning pages, source items and source
--     accounts also stops a viewer owning NEW ones (KB001). One exception, for
--     source items only: a Fireflies webhook delivery for a viewer's account
--     is recorded and WAITS (the curator skips it), so a person turned into a
--     viewer loses nothing and nothing errors;
--   * every function that writes refuses a viewer with one plain message,
--     "A viewer can read only." (42501). They are the functions below, each
--     its last earlier definition with only the caller lookup changed;
--   * a viewer is never an administrator: every admin function and every
--     owner-only function already refuses a non-administrator, and the new
--     role change below refuses to make a viewer an administrator without the
--     same acknowledgement as adding one;
--   * the curator does not claim a viewer's waiting items. They stay waiting,
--     are not tried, burn no attempt and raise no ticket. Back to Member and
--     the next run picks them up, with no manual step.
--
-- 'reviewer' is retired: existing reviewers become readers. The value stays
-- allowed in the check so an old row never breaks a restore; nothing offers it.
--
-- Also here: admin_role_change_preview / _apply (member <-> viewer, and to
-- administrator with the acknowledgement) and engine_caller_role(email), one
-- call for the MCP transport to learn administrator / viewer / member.
--
-- Error codes as in 0033: 22023 bad argument, 42501 not allowed, KB001
-- refused by a guard, KB002 code not valid.

-- ── The role ────────────────────────────────────────────────────────────────

alter table workspace.principals drop constraint if exists principals_role_values;
alter table workspace.principals
    add constraint principals_role_values
    check (role in ('reader', 'reviewer', 'viewer', 'administrator'));

update workspace.principals set role = 'reader' where role = 'reviewer';

-- ── The refusal ─────────────────────────────────────────────────────────────

-- The id back, unless it is a viewer's: then 42501. A null (unknown) id is
-- passed through, so the caller's own "not active" refusal still comes first.
create or replace function workspace._writer_id(p_id uuid)
returns uuid
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
begin
    if p_id is not null and exists (
        select 1 from workspace.principals p where p.id = p_id and p.role = 'viewer') then
        raise exception 'A viewer can read only.' using errcode = '42501';
    end if;
    return p_id;
end;
$$;

-- _principal_id_for_oauth_subject, refusing a viewer (the MCP write paths).
create or replace function workspace._writer_id_for_oauth_subject(p_sub text)
returns uuid
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$
    select workspace._writer_id(workspace._principal_id_for_oauth_subject(p_sub));
$$;

-- _app_person, refusing a viewer (the app write paths).
create or replace function workspace._app_writer(p_email text)
returns workspace.principals
language plpgsql
stable
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype;
begin
    v_who := workspace._app_person(p_email);
    perform workspace._writer_id(v_who.id);
    return v_who;
end;
$$;

-- ── The guard: an agent or a viewer owns nothing new ────────────────────────

create or replace function workspace._refuse_readonly_owner()
returns trigger
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_kind text;
    v_role text;
begin
    select p.kind, p.role into v_kind, v_role
    from workspace.principals p where p.id = new.owner_principal_id;
    if v_kind = 'agent' then
        raise exception 'an agent login cannot own pages, source items or source accounts' using errcode = 'KB001';
    end if;
    if v_role = 'viewer'
       and not (tg_table_name = 'source_items'
                and coalesce(current_setting('kbe.viewer_item_wait', true), '') = 'on') then
        raise exception 'A viewer can read only.' using errcode = 'KB001';
    end if;
    return new;
end;
$$;

drop trigger if exists pages_refuse_agent_owner on workspace.pages;
create trigger pages_refuse_agent_owner
    before insert or update of owner_principal_id on workspace.pages
    for each row execute function workspace._refuse_readonly_owner();

drop trigger if exists source_items_refuse_agent_owner on workspace.source_items;
create trigger source_items_refuse_agent_owner
    before insert or update of owner_principal_id on workspace.source_items
    for each row execute function workspace._refuse_readonly_owner();

drop trigger if exists source_accounts_refuse_agent_owner on workspace.source_accounts;
create trigger source_accounts_refuse_agent_owner
    before insert or update of owner_principal_id on workspace.source_accounts
    for each row execute function workspace._refuse_readonly_owner();


-- ── Every write function refuses a viewer ───────────────────────────────────
--
-- Each function below is its LAST earlier definition, byte for byte, with ONE
-- change: the line that finds the caller. `_app_person(` becomes `_app_writer(`,
-- and `_principal_id_for_oauth_subject(p_oauth_subject)` becomes
-- `_writer_id_for_oauth_subject(p_oauth_subject)`. A test (scripts/kbe/tests/
-- test_viewer_migration.py) compares each body with its earlier definition and
-- fails on any other difference. Grants and comments are kept by CREATE OR
-- REPLACE.

create or replace function workspace.app_duplicate_dismiss(p_email text, p_id uuid)
returns boolean
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._app_writer(p_email);
begin
    update workspace.page_duplicates d set status = 'dismissed', decided_at = now()
    where d.id = p_id and d.owner_principal_id = v_who.id and d.status = 'open';
    return found;
end;
$$;

create or replace function workspace.app_fireflies_connect(
    p_email           text,
    p_fireflies_email text,
    p_api_key         text,
    p_hook_id         text,
    p_secret          text
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who  workspace.principals%rowtype := workspace._app_writer(p_email);
    v_acct workspace.source_accounts%rowtype;
    v_new  boolean;
begin
    if p_api_key is null or length(p_api_key) not between 10 and 4096 or p_api_key ~ '[[:space:]]' then
        raise exception 'the key must be 10 to 4096 characters with no spaces' using errcode = '22023';
    end if;
    if p_hook_id is null or p_hook_id !~ '^[A-Za-z0-9_-]{32,64}$' then
        raise exception 'bad webhook id' using errcode = '22023';
    end if;
    if p_secret is null or p_secret !~ '^[A-Za-z0-9]{32}$' then
        raise exception 'bad signing secret' using errcode = '22023';
    end if;
    if to_regclass('vault.secrets') is null then
        raise exception 'Supabase Vault is not available on this database' using errcode = '55000';
    end if;
    v_acct := workspace._src_account_for(v_who.id, 'fireflies', p_fireflies_email, v_who.id);

    v_new := not exists (select 1 from workspace.fireflies_hooks h where h.account_id = v_acct.id);
    insert into workspace.fireflies_hooks as h (account_id, hook_id, fireflies_email, key_last4)
    values (v_acct.id, p_hook_id, v_acct.account, right(p_api_key, 4))
    on conflict (account_id) do update set
        key_last4 = excluded.key_last4,
        updated_at = now();

    perform workspace._ff_vault_put(workspace._ff_key_name(v_acct.id), p_api_key);
    if v_new then
        perform workspace._ff_vault_put(workspace._ff_sig_name(v_acct.id), p_secret);
    end if;

    insert into workspace.source_rule_audit (account_id, actor, action, detail)
    values (v_acct.id, v_who.id, 'webhook',
            jsonb_build_object('change', case when v_new then 'connected' else 'key_replaced' end));
    return jsonb_build_object('account_id', v_acct.id, 'account', v_acct.account, 'new', v_new);
end;
$$;

create or replace function workspace.app_fireflies_disconnect(p_email text, p_account_id uuid)
returns boolean
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who  workspace.principals%rowtype := workspace._app_writer(p_email);
    v_acct workspace.source_accounts%rowtype := workspace._src_own_account(v_who.id, p_account_id);
begin
    delete from workspace.fireflies_hooks h where h.account_id = v_acct.id;
    if not found then
        return false;
    end if;
    perform workspace._ff_vault_drop(workspace._ff_key_name(v_acct.id));
    perform workspace._ff_vault_drop(workspace._ff_sig_name(v_acct.id));
    insert into workspace.source_rule_audit (account_id, actor, action, detail)
    values (v_acct.id, v_who.id, 'webhook', jsonb_build_object('change', 'disconnected'));
    return true;
end;
$$;

create or replace function workspace.app_flagged_discard(p_email text, p_id uuid)
returns boolean
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._app_writer(p_email);
begin
    update workspace.source_items s
       set curated_at = now(), curator_outcome = 'no_change',
           curator_error = 'discarded by its owner', curator_claimed_until = null
     where s.id = p_id and s.owner_principal_id = v_who.id
       and s.flagged is true and s.released_at is null and s.deleted_at is null
       and s.curated_at is null;
    return found;
end;
$$;

create or replace function workspace.app_flagged_release(p_email text, p_id uuid)
returns boolean
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._app_writer(p_email);
begin
    update workspace.source_items s
       set released_at = now(), released_by = v_who.id
     where s.id = p_id and s.owner_principal_id = v_who.id
       and s.flagged is true and s.released_at is null and s.deleted_at is null
       and s.curated_at is null;
    return found;
end;
$$;

create or replace function workspace.app_page_mark_reviewed(p_email text, p_id uuid)
returns boolean
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._app_writer(p_email);
begin
    update workspace.pages set reviewed = now(), status = 'current'
    where id = p_id and owner_principal_id = v_who.id and deleted_at is null;
    return found;
end;
$$;

create or replace function workspace.app_page_merge(
    p_email     text,
    p_id        uuid,
    p_keep      uuid,
    p_body      text,
    p_keep_hash text,
    p_drop_hash text
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, public, pg_temp
as $$
declare
    v_who    workspace.principals%rowtype := workspace._app_writer(p_email);
    v_dup    workspace.page_duplicates%rowtype;
    v_keep   workspace.pages%rowtype;
    v_drop   workspace.pages%rowtype;
    v_fields jsonb;
    v_emails text[];
    v_doms   text[];
    v_page   jsonb;
    v_saved  record;
begin
    select * into v_dup from workspace.page_duplicates d
    where d.id = p_id and d.owner_principal_id = v_who.id and d.status = 'open'
    for update;
    if not found then
        raise exception 'there is no such open pair' using errcode = '22023';
    end if;
    if p_keep not in (v_dup.page_a, v_dup.page_b) then
        raise exception 'the page to keep must be one of the pair' using errcode = '22023';
    end if;
    select * into v_keep from workspace.pages p where p.id = p_keep and p.deleted_at is null for update;
    select * into v_drop from workspace.pages p
    where p.id = case when p_keep = v_dup.page_a then v_dup.page_b else v_dup.page_a end
      and p.deleted_at is null for update;
    if v_keep.id is null or v_drop.id is null then
        raise exception 'one of the pages is gone' using errcode = '22023';
    end if;
    if v_keep.owner_principal_id <> v_who.id or v_drop.owner_principal_id <> v_who.id then
        raise exception 'not your pages' using errcode = '42501';
    end if;
    if v_keep.content_hash <> p_keep_hash or v_drop.content_hash <> p_drop_hash then
        raise exception 'a page has changed since it was read; read them again' using errcode = '22023';
    end if;
    if v_keep.topics <> v_drop.topics or v_keep.drawer <> v_drop.drawer then
        raise exception 'only pages in the same drawer and topics can be merged' using errcode = '22023';
    end if;
    if p_body is null or length(btrim(p_body)) = 0 then
        raise exception 'the merged text is empty' using errcode = '22023';
    end if;

    v_emails := array(select distinct x from unnest(
        workspace._jsonb_lower_list(v_keep.fields->'emails') || workspace._jsonb_lower_list(v_drop.fields->'emails')
        || case when v_drop.key ~ '^[^@:[:space:]]+@[^@[:space:]]+$' then array[v_drop.key] else array[]::text[] end) x
        where x <> v_keep.key order by 1);
    v_doms := array(select distinct x from unnest(
        workspace._jsonb_lower_list(v_keep.fields->'domains') || workspace._jsonb_lower_list(v_drop.fields->'domains')
        || case when v_drop.key ~ '^[a-z0-9-]+(\.[a-z0-9-]+)+$' then array[v_drop.key] else array[]::text[] end) x
        where x <> v_keep.key order by 1);
    v_fields := v_drop.fields || v_keep.fields;
    v_fields := case when cardinality(v_emails) > 0 then v_fields || jsonb_build_object('emails', to_jsonb(v_emails))
                     else v_fields - 'emails' end;
    v_fields := case when cardinality(v_doms) > 0 then v_fields || jsonb_build_object('domains', to_jsonb(v_doms))
                     else v_fields - 'domains' end;

    v_page := jsonb_build_object(
        'drawer', v_keep.drawer, 'key', v_keep.key, 'template', v_keep.template, 'title', v_keep.title,
        'aliases', to_jsonb(array(select distinct a from unnest(v_keep.aliases || v_drop.aliases || v_drop.title) a
                                  where workspace._name_norm(a) <> workspace._name_norm(v_keep.title) order by 1)),
        'description', coalesce(v_keep.description, v_drop.description),
        'fields', v_fields,
        'topics', to_jsonb(v_keep.topics),
        'status', v_keep.status,
        'tags', to_jsonb(array(select distinct t from unnest(v_keep.tags || v_drop.tags) t order by 1)),
        'related', to_jsonb(array(select distinct r from unnest(v_keep.related || v_drop.related) r
                                  where r not in (v_keep.key, v_drop.key) order by 1)),
        'sources', v_keep.sources || coalesce((select jsonb_agg(s) from jsonb_array_elements(v_drop.sources) s
                                               where not v_keep.sources @> jsonb_build_array(s)), '[]'::jsonb),
        'generated', v_keep.generated,
        'verified', v_keep.verified,
        'body', p_body);
    select * into v_saved from workspace._page_save_as(v_who.id, v_keep.topics, v_page, v_keep.content_hash, false);

    update workspace.pages p set deleted_at = now() where p.id = v_drop.id;

    -- Links to the old key now lead to the kept page.
    delete from workspace.page_links l
    where l.target_key = v_drop.key
      and exists (select 1 from workspace.page_links k
                  where k.page_id = l.page_id and k.target_key = v_keep.key and k.reason = l.reason);
    update workspace.page_links l set target_key = v_keep.key
    where l.target_key = v_drop.key
      and l.page_id in (select p.id from workspace.pages p where p.owner_principal_id = v_who.id);
    update workspace.pages p
    set related = array(select distinct r from unnest(array_replace(p.related, v_drop.key, v_keep.key)) r
                        where r <> p.key)
    where p.owner_principal_id = v_who.id and p.deleted_at is null and v_drop.key = any(p.related);
    insert into workspace.page_key_redirects (owner_principal_id, old_key, new_key)
    values (v_who.id, v_drop.key, v_keep.key)
    on conflict (owner_principal_id, old_key) do update set new_key = excluded.new_key, merged_at = now();
    update workspace.page_key_redirects r set new_key = v_keep.key
    where r.owner_principal_id = v_who.id and r.new_key = v_drop.key;

    update workspace.page_duplicates d set status = 'merged', decided_at = now() where d.id = v_dup.id;
    update workspace.page_duplicates d set status = 'dismissed', decided_at = now()
    where d.status = 'open' and v_drop.id in (d.page_a, d.page_b);

    return jsonb_build_object('kept', v_keep.id, 'key', v_keep.key, 'merged', v_drop.key,
                              'content_hash', v_saved.content_hash);
end;
$$;

create or replace function workspace.app_page_pin(p_email text, p_id uuid, p_pin boolean)
returns boolean
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._app_writer(p_email);
begin
    if not exists (select 1 from workspace.pages p
                   where p.id = p_id and p.owner_principal_id = v_who.id and p.deleted_at is null) then
        return false;
    end if;
    if p_pin then
        insert into workspace.page_pins (principal_id, page_id) values (v_who.id, p_id)
        on conflict do nothing;
    else
        delete from workspace.page_pins where principal_id = v_who.id and page_id = p_id;
    end if;
    return true;
end;
$$;

create or replace function workspace.app_page_recheck_done(p_email text, p_id uuid)
returns boolean
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._app_writer(p_email);
begin
    update workspace.pages p set recheck_at = null, recheck_reason = null
    where p.id = p_id and p.owner_principal_id = v_who.id and p.deleted_at is null;
    return found;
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
        coalesce(workspace._resolve_domains_for_principal(v_who), array[]::text[]),
        v_snap,
        p_expected_hash, false);
end;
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
        coalesce(workspace._resolve_domains_for_principal(v_who), array[]::text[]),
        p_page,
        p_expected_hash);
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
    return jsonb_build_object('unlinked', 1, 'share_topics', to_jsonb(v_page.share_topics));
end;
$$;

create or replace function workspace.app_review_decide(p_email text, p_id uuid, p_approve boolean)
returns boolean
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._app_writer(p_email);
begin
    if p_approve is null then
        raise exception 'say yes or no' using errcode = '22023';
    end if;
    update workspace.curator_reviews r
       set status = case when p_approve then 'approved' else 'rejected' end,
           decided_at = now(), decided_by = v_who.id
     where r.id = p_id and r.owner_principal_id = v_who.id and r.status = 'pending';
    return found;
end;
$$;

create or replace function workspace.app_source_account_add(p_email text, p_source text, p_account text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who  workspace.principals%rowtype := workspace._app_writer(p_email);
    v_acct workspace.source_accounts%rowtype;
begin
    v_acct := workspace._src_account_for(v_who.id, lower(btrim(coalesce(p_source, ''))), p_account, v_who.id);
    return jsonb_build_object('id', v_acct.id, 'source', v_acct.source, 'account', v_acct.account);
end;
$$;

create or replace function workspace.app_source_backfill(p_email text, p_account_id uuid, p_since timestamptz)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who  workspace.principals%rowtype := workspace._app_writer(p_email);
    v_acct workspace.source_accounts%rowtype := workspace._src_own_account(v_who.id, p_account_id);
begin
    if p_since is null or p_since > now() or p_since < now() - interval '366 days' then
        raise exception 'a backfill goes back at most one year' using errcode = '22023';
    end if;
    update workspace.source_accounts set backfill_from = p_since where id = v_acct.id;
    insert into workspace.source_rule_audit (account_id, actor, action, ruleset_version, detail)
    values (v_acct.id, v_who.id, 'backfill',
            (select c.version from workspace._src_current(v_acct.id) c),
            jsonb_build_object('since', p_since));
    return jsonb_build_object('backfill_from', p_since);
end;
$$;

create or replace function workspace.app_source_recheck(p_email text, p_account_id uuid)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who   workspace.principals%rowtype := workspace._app_writer(p_email);
    v_acct  workspace.source_accounts%rowtype := workspace._src_own_account(v_who.id, p_account_id);
    v_cur   record;
    v_held  text[] := workspace._src_held(v_who.id);
    v_live  text[] := workspace._src_live_labels(v_acct.id);
    v_item  record;
    v_d     jsonb;
    v_filed integer := 0;
    v_gone  integer := 0;
begin
    select * into v_cur from workspace._src_current(v_acct.id);
    for v_item in
        select s.id, s.metadata, s.curated_at from workspace.source_items s
        where s.account_id = v_acct.id and s.rule_state = 'recheck' and s.deleted_at is null
        for update
    loop
        v_d := workspace._source_rules_eval(v_acct.source, v_cur.rules, v_item.metadata->'provider', v_live, v_held);
        if v_d->>'decision' = 'include' then
            update workspace.source_items s set
                topics = workspace._src_decision_topics(v_d),
                rule_id = (v_d->>'rule_id')::uuid, rule_version = (v_d->>'rule_version')::int,
                ruleset_version = v_cur.version, rule_state = null,
                metadata = s.metadata || jsonb_build_object(
                    'private', coalesce((v_d->>'private')::boolean, false),
                    'rule', jsonb_build_object('id', v_d->>'rule_id', 'version', (v_d->>'rule_version')::int,
                                               'set_version', v_cur.version, 'name', v_d->>'name')),
                curated_at = null,
                curator_outcome = null, curator_attempts = 0, curator_claimed_until = null
            where s.id = v_item.id;
            v_filed := v_filed + 1;
        else
            update workspace.source_items s set deleted_at = now(), rule_state = null where s.id = v_item.id;
            v_gone := v_gone + 1;
        end if;
    end loop;
    insert into workspace.source_rule_audit (account_id, actor, action, ruleset_version, detail)
    values (v_acct.id, v_who.id, 'recheck', v_cur.version,
            jsonb_build_object('refiled', v_filed, 'removed', v_gone));
    return jsonb_build_object('refiled', v_filed, 'removed', v_gone);
end;
$$;

create or replace function workspace.app_source_rules_save(
    p_email text, p_account_id uuid, p_rules jsonb, p_expected_version integer)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who   workspace.principals%rowtype := workspace._app_writer(p_email);
    v_acct  workspace.source_accounts%rowtype := workspace._src_own_account(v_who.id, p_account_id);
    v_cur   record;
    v_held  text[] := workspace._src_held(v_who.id);
    v_new   jsonb;
    v_ver   integer;
    v_refile jsonb;
begin
    perform 1 from workspace.source_accounts a where a.id = v_acct.id for update;
    select * into v_cur from workspace._src_current(v_acct.id);
    if p_expected_version is distinct from v_cur.version then
        raise exception 'the rules changed since you opened them; open them again' using errcode = '40001';
    end if;
    v_new := workspace._source_rules_normalize(v_acct, p_rules, v_cur.rules, v_held);
    v_ver := v_cur.version + 1;
    insert into workspace.source_rule_sets (account_id, version, rules, created_by)
    values (v_acct.id, v_ver, v_new, v_who.id);
    v_refile := workspace._src_refile(v_acct, v_new, v_held);
    insert into workspace.source_rule_audit (account_id, actor, action, ruleset_version, detail)
    values (v_acct.id, v_who.id, 'rules_saved', v_ver,
            jsonb_build_object('rules', jsonb_array_length(v_new),
                               'was', jsonb_array_length(v_cur.rules)) || v_refile);
    return jsonb_build_object('version', v_ver, 'rules', jsonb_array_length(v_new)) || v_refile;
end;
$$;

create or replace function workspace.app_source_sample_request(p_email text, p_account_id uuid)
returns boolean
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who  workspace.principals%rowtype := workspace._app_writer(p_email);
    v_acct workspace.source_accounts%rowtype := workspace._src_own_account(v_who.id, p_account_id);
begin
    update workspace.source_accounts set sample_requested_at = now() where id = v_acct.id;
    insert into workspace.source_rule_audit (account_id, actor, action) values (v_acct.id, v_who.id, 'sample_requested');
    return true;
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
        coalesce(workspace.resolve_domains_for_oauth_subject(p_oauth_subject), array[]::text[]),
        p_page,
        p_expected_hash);
end;
$$;

create or replace function workspace.source_item_record(
    p_oauth_subject text,
    p_item          jsonb
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, public, pg_temp
as $$
declare
    v_principal uuid := workspace._writer_id_for_oauth_subject(p_oauth_subject);
begin
    if v_principal is null then
        raise exception 'Your account is not active on this Engine' using errcode = '42501';
    end if;
    return workspace._source_item_record_for(v_principal, p_item);
end;
$$;

create or replace function workspace.source_candidates_report(
    p_oauth_subject text, p_source text, p_account text,
    p_candidates jsonb, p_labels jsonb, p_complete boolean)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_owner uuid := workspace._writer_id_for_oauth_subject(p_oauth_subject);
    v_acct  workspace.source_accounts%rowtype;
    v_kind  text;
    v_l     jsonb;
    v_c     jsonb;
    v_id    text;
    v_name  text;
    v_ids   text[] := array[]::text[];
    v_n     integer := 0;
    v_gone  integer := 0;
    v_meta  jsonb;
begin
    if v_owner is null then
        raise exception 'Your account is not active on this Engine' using errcode = '42501';
    end if;
    v_acct := workspace._src_account_for(v_owner, lower(btrim(coalesce(p_source, ''))), p_account, v_owner);
    v_kind := case v_acct.source when 'gmail' then 'label' else 'channel' end;
    if coalesce(jsonb_typeof(p_labels), 'null') not in ('array', 'null')
       or coalesce(jsonb_typeof(p_candidates), 'null') not in ('array', 'null') then
        raise exception 'labels and candidates are lists' using errcode = '22023';
    end if;
    if jsonb_array_length(coalesce(p_labels, '[]')) > 500 or jsonb_array_length(coalesce(p_candidates, '[]')) > 500 then
        raise exception 'at most 500 labels and 500 candidates' using errcode = '22023';
    end if;

    if p_labels is not null and jsonb_typeof(p_labels) = 'array' then
        for v_l in select * from jsonb_array_elements(p_labels) loop
            v_id := btrim(coalesce(v_l->>'id', ''));
            v_name := btrim(coalesce(v_l->>'name', v_id));
            if length(v_id) not between 1 and 300 or length(v_name) not between 1 and 200 then
                continue;
            end if;
            -- Gmail's own labels never count.
            if v_kind = 'label' and (upper(v_id) in ('INBOX', 'SENT', 'DRAFT', 'SPAM', 'TRASH', 'UNREAD', 'STARRED',
                                                    'IMPORTANT', 'CHAT', 'SNOOZED', 'SCHEDULED', 'YELLOW_STAR',
                                                    'OPENED', 'MUTED')
                                     or upper(v_id) like 'CATEGORY\_%') then
                continue;
            end if;
            if v_id = any (v_ids) then
                continue;
            end if;
            v_ids := v_ids || v_id;
            insert into workspace.source_account_labels as l (account_id, label_id, kind, name)
            values (v_acct.id, v_id, v_kind, v_name)
            on conflict (account_id, label_id) do update
                set name = excluded.name, last_seen_at = now(), deleted_at = null;
        end loop;
        if coalesce(p_complete, false) then
            update workspace.source_account_labels l
               set deleted_at = now()
             where l.account_id = v_acct.id and l.deleted_at is null and not (l.label_id = any (v_ids));
            get diagnostics v_gone = row_count;
            if v_gone > 0 then
                insert into workspace.source_rule_audit (account_id, actor, action, detail)
                values (v_acct.id, v_owner, 'labels_deleted', jsonb_build_object('count', v_gone));
            end if;
            update workspace.source_accounts set labels_reported_at = now() where id = v_acct.id;
        end if;
    end if;

    if p_candidates is not null and jsonb_typeof(p_candidates) = 'array' and jsonb_array_length(p_candidates) > 0 then
        delete from workspace.source_candidates c where c.account_id = v_acct.id;
        for v_c in select * from jsonb_array_elements(p_candidates) loop
            if jsonb_typeof(v_c) <> 'object' then
                continue;
            end if;
            v_meta := workspace._src_meta(v_acct.source, v_c);
            insert into workspace.source_candidates (account_id, item_ref, meta, item_date)
            values (v_acct.id,
                    left(coalesce(v_meta->>'message_id', v_meta->>'meeting_id', 'item'), 300),
                    v_meta,
                    case when (v_meta->>'date') ~ '^\d{4}-\d{2}-\d{2}'
                         then (v_meta->>'date')::timestamptz end);
            v_n := v_n + 1;
        end loop;
        update workspace.source_accounts
           set sample_requested_at = null, sample_reported_at = now()
         where id = v_acct.id;
    end if;
    -- Keep 7 days of sample.
    delete from workspace.source_candidates c
     where c.account_id = v_acct.id and c.item_date < now() - interval '8 days';

    return jsonb_build_object('labels', cardinality(v_ids), 'candidates', v_n);
exception
    when invalid_datetime_format or datetime_field_overflow then
        raise exception 'a candidate date is not a date and time' using errcode = '22023';
end;
$$;

create or replace function workspace.source_contacts_report(
    p_oauth_subject text, p_account text, p_days integer, p_messages integer, p_contacts jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_owner uuid := workspace._writer_id_for_oauth_subject(p_oauth_subject);
    v_acct  workspace.source_accounts%rowtype;
    v_row   workspace.source_contact_suggestions%rowtype;
    v_c     jsonb;
    v_addr  integer := 0;
    v_dom   integer := 0;
begin
    if v_owner is null then
        raise exception 'Your account is not active on this Engine' using errcode = '42501';
    end if;
    if p_days is null or p_days not between 1 and 365 or p_messages is null or p_messages not between 0 and 100000 then
        raise exception 'days is 1 to 365 and messages 0 to 100000' using errcode = '22023';
    end if;
    if coalesce(jsonb_typeof(p_contacts), 'null') <> 'array' then
        raise exception 'contacts is a list' using errcode = '22023';
    end if;
    if jsonb_array_length(p_contacts) > 800 then
        raise exception 'at most 800 suggestions (500 people and 300 domains)' using errcode = '22023';
    end if;
    v_acct := workspace._src_account_for(v_owner, 'gmail', p_account, v_owner);

    delete from workspace.source_contact_suggestions s where s.account_id = v_acct.id;
    for v_c in select * from jsonb_array_elements(p_contacts) loop
        v_row := workspace._src_contact_row(v_c);
        if v_row.kind = 'domain' and workspace._src_free_mail(v_row.value) then
            continue;
        end if;
        if v_row.kind = 'address' and v_row.value = v_acct.account then
            continue;
        end if;
        insert into workspace.source_contact_suggestions
            (account_id, kind, value, sent_to, received_from, threads, replied, people, free_mail, chosen, last_seen)
        values (v_acct.id, v_row.kind, v_row.value, v_row.sent_to, v_row.received_from, v_row.threads,
                v_row.replied, v_row.people,
                v_row.kind = 'address' and workspace._src_free_mail(split_part(v_row.value, '@', 2)),
                v_row.chosen, v_row.last_seen)
        on conflict (account_id, kind, value) do nothing;
        if found then
            if v_row.kind = 'address' then v_addr := v_addr + 1; else v_dom := v_dom + 1; end if;
        end if;
    end loop;

    update workspace.source_accounts
       set contacts_reported_at = now(), contacts_days = p_days, contacts_messages = p_messages
     where id = v_acct.id;
    insert into workspace.source_rule_audit (account_id, actor, action, detail)
    values (v_acct.id, v_owner, 'contacts_reported',
            jsonb_build_object('addresses', v_addr, 'domains', v_dom, 'days', p_days, 'messages', p_messages));
    return jsonb_build_object('addresses', v_addr, 'domains', v_dom);
end;
$$;

create or replace function workspace.source_ingest_plan(p_oauth_subject text, p_source text, p_account text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_owner uuid := workspace._writer_id_for_oauth_subject(p_oauth_subject);
    v_acct  workspace.source_accounts%rowtype;
    v_cur   record;
    v_held  text[];
    v_out   jsonb;
begin
    if v_owner is null then
        raise exception 'Your account is not active on this Engine' using errcode = '42501';
    end if;
    v_acct := workspace._src_account_for(v_owner, lower(btrim(coalesce(p_source, ''))), p_account, v_owner);
    select * into v_cur from workspace._src_current(v_acct.id);
    v_held := workspace._src_held(v_owner);
    v_out := jsonb_build_object(
        'account_id', v_acct.id,
        'source', v_acct.source,
        'account', v_acct.account,
        'version', v_cur.version,
        'rules', workspace._src_rules_display(v_acct.id, v_cur.rules, v_held),
        'labels_known', v_acct.labels_reported_at is not null,
        'cursor', jsonb_build_object(
            'last_seen', v_acct.last_seen_id, 'last_received_at', v_acct.last_received_at,
            'items_received', v_acct.items_received, 'items_saved', v_acct.items_saved,
            'items_skipped', v_acct.items_skipped),
        'sample_requested', v_acct.sample_requested_at is not null,
        'backfill', v_acct.backfill_from is not null,
        'backfill_from', v_acct.backfill_from);
    if v_acct.backfill_from is not null then
        update workspace.source_accounts set backfill_from = null where id = v_acct.id;
        insert into workspace.source_rule_audit (account_id, actor, action, ruleset_version, detail)
        values (v_acct.id, v_owner, 'backfill_served', v_cur.version,
                jsonb_build_object('since', v_acct.backfill_from));
    end if;
    return v_out;
end;
$$;

-- ── Other changes (each its last earlier definition plus the lines named) ──

create or replace function workspace.curator_claim(p_limit integer, p_lease_seconds integer default 600)
returns table (
    id                uuid,
    owner_principal_id uuid,
    owner_email       text,
    source            text,
    source_id         text,
    version           integer,
    title             text,
    body              text,
    topics            text[],
    metadata          jsonb,
    source_created_at timestamptz,
    received_at       timestamptz,
    released          boolean
)
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
#variable_conflict use_column
declare
    v_max integer := (select s.max_attempts from workspace.curator_settings s where s.id);
begin
    update workspace.source_items s
       set curated_at = now(), curator_outcome = 'superseded', curator_claimed_until = null
     where s.curated_at is null and s.deleted_at is null
       and exists (select 1 from workspace.source_items n
                   where n.owner_principal_id = s.owner_principal_id
                     and n.source = s.source and n.source_id = s.source_id
                     and n.version > s.version and n.deleted_at is null);

    return query
    with picked as (
        select s.id
        from workspace.source_items s
        join workspace.principals o on o.id = s.owner_principal_id and o.active is true
                                       and o.role is distinct from 'viewer'
        where s.curated_at is null
          and s.deleted_at is null
          and (s.flagged is false or s.released_at is not null)
          and (s.curator_claimed_until is null or s.curator_claimed_until < now())
          and s.curator_attempts < coalesce(v_max, 3)
        order by s.received_at, s.id
        limit greatest(1, least(coalesce(p_limit, 10), 200))
        for update of s skip locked
    )
    update workspace.source_items s
       set curator_claimed_until = now() + make_interval(secs => greatest(60, least(coalesce(p_lease_seconds, 600), 3600))),
           curator_attempts = s.curator_attempts + 1
      from picked
     where s.id = picked.id
    returning s.id, s.owner_principal_id,
              (select o.email from workspace.principals o where o.id = s.owner_principal_id),
              s.source, s.source_id, s.version, s.title, s.body, s.topics, s.metadata,
              s.source_created_at, s.received_at, s.released_at is not null;
end;
$$;

create or replace function workspace.fireflies_hook_record(p_account_id uuid, p_item jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, public, pg_temp
as $$
declare
    v_acct workspace.source_accounts%rowtype;
begin
    -- A viewer's delivery is recorded and waits (see the item guard, 0110).
    perform set_config('kbe.viewer_item_wait', 'on', true);
    select a.* into v_acct
    from workspace.source_accounts a
    join workspace.fireflies_hooks h on h.account_id = a.id
    where a.id = p_account_id;
    if not found then
        raise exception 'that Fireflies account is not connected' using errcode = '22023';
    end if;
    if p_item is null or jsonb_typeof(p_item) <> 'object' then
        raise exception 'item must be an object' using errcode = '22023';
    end if;
    return workspace._source_item_record_for(
        v_acct.owner_principal_id,
        (p_item - 'topics' - 'owner')
            || jsonb_build_object('source', 'fireflies', 'account', v_acct.account));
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
                    then 'An administrator can see every topic that is not marked sensitive and can manage people and topics. '
                    when v_role = 'viewer'
                    then 'They can only read what is shared with them, and start with no topics; grant topics separately. '
                    else 'They start with no topics; grant topics separately. ' end
            || 'They must also be allowed through the sign-in layer (the Cloudflare Access policy) '
            || 'before they can connect, unless access is domain-based and their email is on an '
            || 'allowed domain. The Engine holds no Cloudflare credential, so it cannot do that step.',
        'audit', jsonb_build_object('target', v_handle, 'role', v_role));
end;
$$;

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
        when 'page_delete'       then return workspace._admin_do_page_delete(p_who, p_args, p_apply);
        when 'page_restore'      then return workspace._admin_do_page_restore(p_who, p_args, p_apply);
        when 'item_recurate'     then return workspace._admin_do_item_rebuild(p_who, p_args, p_apply);
        when 'meeting_refetch'   then return workspace._admin_do_meeting_rebuild(p_who, p_args, p_apply);
        when 'page_rule_add'     then return workspace._admin_do_page_rule_add(p_who, p_args, p_apply);
        when 'page_rule_delete'  then return workspace._admin_do_page_rule_delete(p_who, p_args, p_apply);
        when 'agent_add'         then return workspace._admin_do_agent_add(p_who, p_args, p_apply);
        when 'role_change'       then return workspace._admin_do_role_change(p_who, p_args, p_apply);
        else raise exception 'unknown admin action' using errcode = '22023';
    end case;
end;
$$;

-- ── Role change ─────────────────────────────────────────────────────────────

-- Change a person's kind: reader (Member) <-> viewer, and to administrator
-- with the same acknowledgement that adding one needs. Refused: yourself, the
-- Engine owner, an agent, the last active administrator, a person who is not
-- active, no change. Nothing is deleted: a Member who becomes a Viewer keeps
-- their pages exactly as shared before; their source accounts are kept and
-- new items from them wait (the curator skips a viewer's items).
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
                    'An administrator can see every topic that is not marked sensitive and can manage people and topics. '
                    || 'Their pages and sources stay theirs.'
                else format(
                    'They can write pages and add sources again. %s pages and %s sources are theirs again; '
                    || '%s waiting items are picked up on the next run.',
                    v_pages, v_sources, v_waiting)
               end
            || case when v_person.role = 'administrator'
                    then ' They stop being an administrator at once.' else '' end,
        'audit', jsonb_build_object('target', v_person.handle, 'from', v_person.role, 'to', v_new,
                                    'pages', v_pages, 'sources', v_sources, 'waiting', v_waiting));
end;
$$;

create or replace function workspace.admin_role_change_preview(
    p_email text, p_person_email text, p_role text, p_admin_ack boolean default false
)
returns jsonb language sql security definer set search_path = workspace, pg_temp
as $$
    select workspace._admin_preview(p_email, 'role_change', jsonb_build_object(
        'person_email', lower(btrim(p_person_email)), 'role', p_role,
        'admin_ack', coalesce(p_admin_ack, false)));
$$;

create or replace function workspace.admin_role_change_apply(
    p_email text, p_person_email text, p_role text, p_admin_ack boolean, p_code text
)
returns jsonb language sql security definer set search_path = workspace, pg_temp
as $$
    select workspace._admin_apply(p_email, 'role_change', jsonb_build_object(
        'person_email', lower(btrim(p_person_email)), 'role', p_role,
        'admin_ack', coalesce(p_admin_ack, false)), p_code);
$$;

-- What the MCP transport needs about the caller, in one call: 'administrator',
-- 'viewer', 'reader' (a Member), or null when there is no active person.
create or replace function workspace.engine_caller_role(p_email text)
returns text
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$
    select (workspace._active_principal_by_email(p_email)).role;
$$;

-- ── Grants ──────────────────────────────────────────────────────────────────

revoke all on function workspace._writer_id(uuid) from public, anon, authenticated;
revoke all on function workspace._writer_id_for_oauth_subject(text) from public, anon, authenticated;
revoke all on function workspace._app_writer(text) from public, anon, authenticated;
revoke all on function workspace._refuse_readonly_owner() from public, anon, authenticated;
revoke all on function workspace._admin_do_role_change(workspace.principals, jsonb, boolean) from public, anon, authenticated;
revoke all on function workspace.admin_role_change_preview(text, text, text, boolean) from public, anon, authenticated;
revoke all on function workspace.admin_role_change_apply(text, text, text, boolean, text) from public, anon, authenticated;
revoke all on function workspace.engine_caller_role(text) from public, anon, authenticated;
grant execute on function workspace.admin_role_change_preview(text, text, text, boolean) to kb_engine;
grant execute on function workspace.admin_role_change_apply(text, text, text, boolean, text) to kb_engine;
grant execute on function workspace.engine_caller_role(text) to kb_engine;

-- ROLLBACK -------------------------------------------------------------------
-- (restore each redefined function from its earlier migration, then:)
-- drop function if exists workspace.engine_caller_role(text);
-- drop function if exists workspace.admin_role_change_apply(text, text, text, boolean, text);
-- drop function if exists workspace.admin_role_change_preview(text, text, text, boolean);
-- drop function if exists workspace._admin_do_role_change(workspace.principals, jsonb, boolean);
-- drop trigger if exists source_accounts_refuse_agent_owner on workspace.source_accounts;
-- drop trigger if exists source_items_refuse_agent_owner on workspace.source_items;
-- drop trigger if exists pages_refuse_agent_owner on workspace.pages;
-- (recreate the three triggers on workspace._refuse_agent_owner() as in 0101)
-- drop function if exists workspace._refuse_readonly_owner();
-- drop function if exists workspace._app_writer(text);
-- drop function if exists workspace._writer_id_for_oauth_subject(text);
-- drop function if exists workspace._writer_id(uuid);
-- update workspace.principals set role = 'reader' where role = 'viewer';
-- alter table workspace.principals drop constraint if exists principals_role_values;
-- alter table workspace.principals add constraint principals_role_values
--     check (role in ('reader', 'reviewer', 'administrator'));

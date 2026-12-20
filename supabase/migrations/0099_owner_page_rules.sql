-- 0099_owner_page_rules.sql
--
-- Phase 0, slice 6a: the curator learns from rebuilds.
--
-- A rebuild (0097 item recurate, 0098 meeting refetch) reruns the same
-- curator on the same input: it fixes bad input but repeats a bad choice.
-- So every rebuild now says what was wrong, and where that lesson applies:
--
--   p_reason      "what was wrong?", 3 to 300 characters (required)
--   p_rule_scope  a drawer id, 'all' (every page) or 'none' (the input was
--                 bad, not the curator: nothing to remember)
--
-- With a drawer or 'all', the reason is saved as an owner page rule for the
-- item's owner. The writer reads the owner's rules on every build and the
-- Publisher checks each change against them (slice 6b, the Engine). Both
-- arguments are part of the confirm code, so a yes covers exactly the rule
-- that was shown.
--
--   owner_page_rules                 the rules, at most 25 per owner
--   admin_page_rules                 an administrator lists them
--   admin_page_rule_add_*            add one (two steps)
--   admin_page_rule_delete_*         delete one (two steps)
--   curator_page_rules               the curator reads one owner's rules
--   curator_rule_hold_once           the first change under a new rule waits
--                                    for the owner's yes, once per rule
--
-- The rebuild functions change signature (two new arguments); the old ones
-- are dropped. Error codes as in 0033: 22023 bad argument, 42501 not
-- allowed, KB001 refused by a guard, KB002 code not valid.

create table if not exists workspace.owner_page_rules (
    id                 uuid        primary key default gen_random_uuid(),
    owner_principal_id uuid        not null references workspace.principals(id) on delete cascade,
    drawer             text,
    rule               text        not null,
    origin             text        not null,
    item_id            uuid        references workspace.source_items(id) on delete set null,
    created_by         uuid        references workspace.principals(id) on delete set null,
    held_at            timestamptz,
    created_at         timestamptz not null default now(),
    constraint owner_page_rules_drawer_shape check (drawer is null or drawer ~ '^[a-z][a-z0-9-]{0,39}$'),
    constraint owner_page_rules_rule_len check (length(btrim(rule)) between 3 and 300),
    constraint owner_page_rules_origin_values check (origin in ('rebuild', 'owner'))
);

comment on table workspace.owner_page_rules is
    'How the owner wants pages built, in their words, one rule per row; drawer null means every '
    'page. Taught by rebuilds or added by hand. Reached only through the functions in 0099.';

create unique index if not exists owner_page_rules_once
    on workspace.owner_page_rules (owner_principal_id, coalesce(drawer, ''), lower(btrim(rule)));

alter table workspace.owner_page_rules enable row level security;
revoke all on workspace.owner_page_rules from public;
revoke all on workspace.owner_page_rules from anon, authenticated;


-- ── Helpers ─────────────────────────────────────────────────────────────────

-- The reason and scope a rebuild or an added rule must carry (22023).
create or replace function workspace._rule_args_check(p_reason text, p_scope text, p_none_ok boolean)
returns void
language plpgsql
immutable
set search_path = workspace, pg_temp
as $$
begin
    if p_reason is null or length(btrim(p_reason)) not between 3 and 300 then
        raise exception 'say what was wrong in 3 to 300 characters' using errcode = '22023';
    end if;
    if p_scope is null
       or not (p_scope in ('all', 'none') or p_scope ~ '^[a-z][a-z0-9-]{0,39}$')
       or (p_scope = 'none' and not p_none_ok) then
        raise exception 'scope must be a drawer id, all%', case when p_none_ok then ' or none' else '' end
            using errcode = '22023';
    end if;
end;
$$;

create or replace function workspace._rule_where(p_drawer text)
returns text
language sql
immutable
as $$
    select case when p_drawer is null then 'all pages' else p_drawer || ' pages' end;
$$;

-- Add (or, without p_apply, only check) one rule. Returns {text, rule_id}.
create or replace function workspace._rule_add(
    p_owner uuid, p_who uuid, p_reason text, p_scope text, p_origin text, p_item uuid, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_drawer text := case when p_scope = 'all' then null else p_scope end;
    v_rule   text := btrim(p_reason);
    v_id     uuid;
begin
    if exists (select 1 from workspace.owner_page_rules r
               where r.owner_principal_id = p_owner and coalesce(r.drawer, '') = coalesce(v_drawer, '')
                 and lower(btrim(r.rule)) = lower(v_rule)) then
        raise exception 'that rule is already saved for %', workspace._rule_where(v_drawer) using errcode = 'KB001';
    end if;
    if (select count(*) from workspace.owner_page_rules r where r.owner_principal_id = p_owner) >= 25 then
        raise exception 'there are already 25 page rules; delete one first' using errcode = 'KB001';
    end if;
    if p_apply then
        insert into workspace.owner_page_rules (owner_principal_id, drawer, rule, origin, item_id, created_by)
        values (p_owner, v_drawer, v_rule, p_origin, p_item, p_who)
        returning id into v_id;
    end if;
    return jsonb_build_object(
        'text', format('remember this rule for %s: "%s". The first change under it waits for your yes.',
                       workspace._rule_where(v_drawer), v_rule),
        'rule_id', v_id);
end;
$$;

-- The rule part of a rebuild: {text, audit}.
create or replace function workspace._rebuild_rule(
    p_owner uuid, p_who uuid, p_args jsonb, p_item uuid, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v jsonb;
begin
    if p_args->>'rule_scope' = 'none' then
        return jsonb_build_object(
            'text', 'It will not remember a rule (you said the input was bad, not the curator).',
            'audit', jsonb_build_object('rule_scope', 'none'));
    end if;
    v := workspace._rule_add(p_owner, p_who, p_args->>'reason', p_args->>'rule_scope', 'rebuild', p_item, p_apply);
    return jsonb_build_object(
        'text', 'It will ' || (v->>'text'),
        'audit', jsonb_build_object('rule_scope', p_args->>'rule_scope', 'rule_id', v->'rule_id'));
end;
$$;


-- ── Rebuilds that teach ─────────────────────────────────────────────────────

create or replace function workspace._admin_do_item_rebuild(
    p_who workspace.principals, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_base  jsonb := workspace._admin_do_item_recurate(p_who, p_args, p_apply);
    v_owner uuid  := (select s.owner_principal_id from workspace.source_items s
                      where s.id = (p_args->>'item_id')::uuid);
    v_rule  jsonb;
begin
    v_rule := workspace._rebuild_rule(v_owner, p_who.id, p_args, (p_args->>'item_id')::uuid, p_apply);
    return jsonb_build_object(
        'text', (v_base->>'text') || ' ' || (v_rule->>'text'),
        'audit', (v_base->'audit') || (v_rule->'audit'));
end;
$$;

create or replace function workspace._admin_do_meeting_rebuild(
    p_who workspace.principals, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_base  jsonb := workspace._admin_do_meeting_refetch(p_who, p_args, p_apply);
    v_owner uuid  := (select a.owner_principal_id from workspace.source_accounts a
                      where a.id = (p_args->>'account_id')::uuid);
    v_rule  jsonb;
begin
    v_rule := workspace._rebuild_rule(v_owner, p_who.id, p_args, null, p_apply);
    return jsonb_build_object(
        'text', (v_base->>'text') || ' ' || (v_rule->>'text'),
        'audit', (v_base->'audit') || (v_rule->'audit'));
end;
$$;


-- ── Rules by hand ───────────────────────────────────────────────────────────

create or replace function workspace._admin_do_page_rule_add(
    p_who workspace.principals, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v jsonb := workspace._rule_add(p_who.id, p_who.id, p_args->>'rule', p_args->>'rule_scope', 'owner', null, p_apply);
begin
    return jsonb_build_object(
        'text', 'Remember' || substr(v->>'text', length('remember') + 1),
        'audit', jsonb_build_object('rule_scope', p_args->>'rule_scope', 'rule_id', v->'rule_id',
                                    'caller_kind', p_args->>'caller_kind'));
end;
$$;

create or replace function workspace._admin_do_page_rule_delete(
    p_who workspace.principals, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_rule workspace.owner_page_rules%rowtype;
begin
    select * into v_rule from workspace.owner_page_rules r where r.id = (p_args->>'rule_id')::uuid;
    if v_rule.id is null then
        raise exception 'no page rule with that id' using errcode = '22023';
    end if;
    if p_apply then
        delete from workspace.owner_page_rules r where r.id = v_rule.id;
    end if;
    return jsonb_build_object(
        'text', format('Forget the page rule for %s: "%s". Pages already built stay as they are.',
                       workspace._rule_where(v_rule.drawer), v_rule.rule),
        'audit', jsonb_build_object('rule_id', v_rule.id, 'caller_kind', p_args->>'caller_kind'));
end;
$$;


-- _admin_run as in 0098: the two rebuilds now teach, plus the rule actions.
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
        else raise exception 'unknown admin action' using errcode = '22023';
    end case;
end;
$$;


-- ── Public surface: rebuilds (new signatures) ───────────────────────────────

drop function if exists workspace.admin_item_recurate_preview(jsonb, uuid);
drop function if exists workspace.admin_item_recurate_apply(jsonb, uuid, text);
drop function if exists workspace.admin_meeting_refetch_preview(jsonb, text, uuid);
drop function if exists workspace.admin_meeting_refetch_apply(jsonb, text, uuid, text);

create or replace function workspace._rebuild_args(p_caller jsonb, p_reason text, p_scope text)
returns jsonb
language plpgsql
immutable
set search_path = workspace, pg_temp
as $$
begin
    perform workspace._rule_args_check(p_reason, p_scope, true);
    return jsonb_build_object('reason', btrim(p_reason), 'rule_scope', p_scope, 'caller_kind', p_caller->>'kind');
end;
$$;

create or replace function workspace.admin_item_recurate_preview(
    p_caller jsonb, p_item_id uuid, p_reason text, p_rule_scope text
)
returns jsonb language plpgsql security definer set search_path = workspace, pg_temp
as $$
declare
    v_email text := (workspace._caller_admin(p_caller)).email;
begin
    return workspace._admin_preview(v_email, 'item_recurate',
        jsonb_build_object('item_id', p_item_id) || workspace._rebuild_args(p_caller, p_reason, p_rule_scope));
end;
$$;

create or replace function workspace.admin_item_recurate_apply(
    p_caller jsonb, p_item_id uuid, p_reason text, p_rule_scope text, p_code text
)
returns jsonb language plpgsql security definer set search_path = workspace, pg_temp
as $$
declare
    v_email text := (workspace._caller_admin(p_caller)).email;
begin
    return workspace._admin_apply(v_email, 'item_recurate',
        jsonb_build_object('item_id', p_item_id) || workspace._rebuild_args(p_caller, p_reason, p_rule_scope), p_code);
end;
$$;

-- p_account_id may be null when the meeting reached only one account.
create or replace function workspace.admin_meeting_refetch_preview(
    p_caller jsonb, p_meeting_id text, p_account_id uuid, p_reason text, p_rule_scope text
)
returns jsonb language plpgsql security definer set search_path = workspace, pg_temp
as $$
declare
    v_email text := (workspace._caller_admin(p_caller)).email;
    v_args  jsonb := workspace._rebuild_args(p_caller, p_reason, p_rule_scope);
begin
    return workspace._admin_preview(v_email, 'meeting_refetch',
        jsonb_build_object('account_id', workspace._refetch_account(p_meeting_id, p_account_id),
                           'meeting_id', p_meeting_id) || v_args);
end;
$$;

-- Returns {applied, summary, account_id, meeting_id}: the Engine fetches
-- that meeting for that account next.
create or replace function workspace.admin_meeting_refetch_apply(
    p_caller jsonb, p_meeting_id text, p_account_id uuid, p_reason text, p_rule_scope text, p_code text
)
returns jsonb language plpgsql security definer set search_path = workspace, pg_temp
as $$
declare
    v_email   text  := (workspace._caller_admin(p_caller)).email;
    v_args    jsonb := workspace._rebuild_args(p_caller, p_reason, p_rule_scope);
    v_account uuid  := workspace._refetch_account(p_meeting_id, p_account_id);
begin
    return workspace._admin_apply(v_email, 'meeting_refetch',
               jsonb_build_object('account_id', v_account, 'meeting_id', p_meeting_id) || v_args, p_code)
        || jsonb_build_object('account_id', v_account, 'meeting_id', p_meeting_id);
end;
$$;


-- ── Public surface: rules ───────────────────────────────────────────────────

create or replace function workspace.admin_page_rules(p_caller jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
begin
    perform workspace._caller_admin(p_caller);
    return coalesce((
        select jsonb_agg(jsonb_build_object(
                   'id', r.id, 'drawer', r.drawer, 'rule', r.rule, 'origin', r.origin,
                   'item_id', r.item_id, 'owner_email', p.email, 'held', r.held_at is not null,
                   'created_at', r.created_at)
               order by r.created_at, r.id)
        from workspace.owner_page_rules r
        join workspace.principals p on p.id = r.owner_principal_id), '[]'::jsonb);
end;
$$;

create or replace function workspace.admin_page_rule_add_preview(p_caller jsonb, p_rule text, p_rule_scope text)
returns jsonb language plpgsql security definer set search_path = workspace, pg_temp
as $$
declare
    v_email text := (workspace._caller_admin(p_caller)).email;
begin
    perform workspace._rule_args_check(p_rule, p_rule_scope, false);
    return workspace._admin_preview(v_email, 'page_rule_add',
        jsonb_build_object('rule', btrim(p_rule), 'rule_scope', p_rule_scope, 'caller_kind', p_caller->>'kind'));
end;
$$;

create or replace function workspace.admin_page_rule_add_apply(p_caller jsonb, p_rule text, p_rule_scope text, p_code text)
returns jsonb language plpgsql security definer set search_path = workspace, pg_temp
as $$
declare
    v_email text := (workspace._caller_admin(p_caller)).email;
begin
    perform workspace._rule_args_check(p_rule, p_rule_scope, false);
    return workspace._admin_apply(v_email, 'page_rule_add',
        jsonb_build_object('rule', btrim(p_rule), 'rule_scope', p_rule_scope, 'caller_kind', p_caller->>'kind'), p_code);
end;
$$;

create or replace function workspace.admin_page_rule_delete_preview(p_caller jsonb, p_rule_id uuid)
returns jsonb language plpgsql security definer set search_path = workspace, pg_temp
as $$
begin
    return workspace._admin_preview((workspace._caller_admin(p_caller)).email, 'page_rule_delete',
        jsonb_build_object('rule_id', p_rule_id, 'caller_kind', p_caller->>'kind'));
end;
$$;

create or replace function workspace.admin_page_rule_delete_apply(p_caller jsonb, p_rule_id uuid, p_code text)
returns jsonb language plpgsql security definer set search_path = workspace, pg_temp
as $$
begin
    return workspace._admin_apply((workspace._caller_admin(p_caller)).email, 'page_rule_delete',
        jsonb_build_object('rule_id', p_rule_id, 'caller_kind', p_caller->>'kind'), p_code);
end;
$$;


-- ── The curator's side ──────────────────────────────────────────────────────

-- One owner's rules, oldest first: [{id, drawer, rule, held}].
create or replace function workspace.curator_page_rules(p_owner_principal_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$
    select coalesce(jsonb_agg(jsonb_build_object(
               'id', r.id, 'drawer', r.drawer, 'rule', r.rule, 'held', r.held_at is not null)
           order by r.created_at, r.id), '[]'::jsonb)
    from workspace.owner_page_rules r
    where r.owner_principal_id = p_owner_principal_id;
$$;

-- True the first time only: the curator holds that change for the owner's yes.
create or replace function workspace.curator_rule_hold_once(p_rule_id uuid)
returns boolean
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
begin
    update workspace.owner_page_rules r set held_at = now()
     where r.id = p_rule_id and r.held_at is null;
    return found;
end;
$$;


-- ── Grants ──────────────────────────────────────────────────────────────────

revoke all on function workspace._rule_args_check(text, text, boolean) from public, anon, authenticated;
revoke all on function workspace._rule_where(text) from public, anon, authenticated;
revoke all on function workspace._rule_add(uuid, uuid, text, text, text, uuid, boolean) from public, anon, authenticated;
revoke all on function workspace._rebuild_rule(uuid, uuid, jsonb, uuid, boolean) from public, anon, authenticated;
revoke all on function workspace._rebuild_args(jsonb, text, text) from public, anon, authenticated;
revoke all on function workspace._admin_do_item_rebuild(workspace.principals, jsonb, boolean) from public, anon, authenticated;
revoke all on function workspace._admin_do_meeting_rebuild(workspace.principals, jsonb, boolean) from public, anon, authenticated;
revoke all on function workspace._admin_do_page_rule_add(workspace.principals, jsonb, boolean) from public, anon, authenticated;
revoke all on function workspace._admin_do_page_rule_delete(workspace.principals, jsonb, boolean) from public, anon, authenticated;
revoke all on function workspace._admin_run(workspace.principals, text, jsonb, boolean) from public, anon, authenticated;

revoke all on function workspace.admin_item_recurate_preview(jsonb, uuid, text, text) from public, anon, authenticated;
grant execute on function workspace.admin_item_recurate_preview(jsonb, uuid, text, text) to kb_engine;
revoke all on function workspace.admin_item_recurate_apply(jsonb, uuid, text, text, text) from public, anon, authenticated;
grant execute on function workspace.admin_item_recurate_apply(jsonb, uuid, text, text, text) to kb_engine;
revoke all on function workspace.admin_meeting_refetch_preview(jsonb, text, uuid, text, text) from public, anon, authenticated;
grant execute on function workspace.admin_meeting_refetch_preview(jsonb, text, uuid, text, text) to kb_engine;
revoke all on function workspace.admin_meeting_refetch_apply(jsonb, text, uuid, text, text, text) from public, anon, authenticated;
grant execute on function workspace.admin_meeting_refetch_apply(jsonb, text, uuid, text, text, text) to kb_engine;

revoke all on function workspace.admin_page_rules(jsonb) from public, anon, authenticated;
grant execute on function workspace.admin_page_rules(jsonb) to kb_engine;
revoke all on function workspace.admin_page_rule_add_preview(jsonb, text, text) from public, anon, authenticated;
grant execute on function workspace.admin_page_rule_add_preview(jsonb, text, text) to kb_engine;
revoke all on function workspace.admin_page_rule_add_apply(jsonb, text, text, text) from public, anon, authenticated;
grant execute on function workspace.admin_page_rule_add_apply(jsonb, text, text, text) to kb_engine;
revoke all on function workspace.admin_page_rule_delete_preview(jsonb, uuid) from public, anon, authenticated;
grant execute on function workspace.admin_page_rule_delete_preview(jsonb, uuid) to kb_engine;
revoke all on function workspace.admin_page_rule_delete_apply(jsonb, uuid, text) from public, anon, authenticated;
grant execute on function workspace.admin_page_rule_delete_apply(jsonb, uuid, text) to kb_engine;

revoke all on function workspace.curator_page_rules(uuid) from public, anon, authenticated;
grant execute on function workspace.curator_page_rules(uuid) to kb_engine;
revoke all on function workspace.curator_rule_hold_once(uuid) from public, anon, authenticated;
grant execute on function workspace.curator_rule_hold_once(uuid) to kb_engine;

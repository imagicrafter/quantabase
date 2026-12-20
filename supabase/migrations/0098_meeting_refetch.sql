-- 0098_meeting_refetch.sql
--
-- Phase 0, slice 4: re-fetch a Fireflies meeting that was already delivered.
--
-- Before this, a meeting fetched before a fix (an empty transcript, the old
-- page shape) could only be fetched again by hand SQL: set its delivery back
-- to pending, and clean up the pages its first fetch had written.
--
--   _items_undo                 0097's undo, taken out of item_recurate so
--                               both use it: for a set of item ids, take
--                               their recorded lines off, delete a page only
--                               they made and nobody changed, strip their
--                               source marks; returns one line per page.
--   _refetch_account            which account's delivery a meeting id names
--                               (the account must be given when the same
--                               meeting reached two accounts).
--   admin_meeting_refetch_*     preview/apply (0033 pattern, 0095 caller
--                               shape). Apply undoes what every part and
--                               version of the meeting wrote, hands the
--                               latest version of each part back to the
--                               curator, sets the delivery to 'pending', and
--                               returns {account_id, meeting_id}: the Engine
--                               then fetches the meeting from Fireflies
--                               (fetchBegun, event 'refetch'). A fetch that
--                               never finishes shows as a missed meeting
--                               after 15 minutes, as any other.


-- ── The shared undo ─────────────────────────────────────────────────────────

-- Undo what these items wrote (see _item_undo_plan in 0097). Returns
-- {lines: one sentence per page, recorded: whether any page had recorded
-- lines}. With p_apply it changes the pages and forgets the items' records.
create or replace function workspace._items_undo(
    p_who workspace.principals, p_ids uuid[], p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_plan     record;
    v_text     text[] := array[]::text[];
    v_recorded boolean := false;
    v_now      timestamptz := now();
    v_page     workspace.pages%rowtype;
begin
    for v_plan in select * from workspace._item_undo_plan(p_ids) loop
        if v_plan.action <> 'marks' then
            v_recorded := true;
        end if;
        v_text := v_text || case v_plan.action
            when 'delete' then format('"%s" (%s): made by this item and untouched since; delete it (it can be restored).',
                                      v_plan.title, v_plan.key)
            when 'keep' then format('"%s" (%s): made by this item but changed since; kept as is.',
                                    v_plan.title, v_plan.key)
            when 'lines' then format('"%s" (%s): take %s lines off.', v_plan.title, v_plan.key, v_plan.removed)
            else format('"%s" (%s): its source mark comes off.', v_plan.title, v_plan.key)
        end || case when cardinality(v_plan.missing) > 0
                    then format(' Edited or gone since, so left: %s.',
                                array_to_string(array(select format('"%s"', m) from unnest(v_plan.missing) m), ', '))
                    else '' end;

        if p_apply then
            if v_plan.action = 'delete' then
                update workspace.pages p set deleted_at = v_now where p.id = v_plan.page_id;
            else
                update workspace.pages p
                   set body = v_plan.new_body,
                       sources = coalesce((select jsonb_agg(e.value order by e.n)
                                           from jsonb_array_elements(p.sources) with ordinality e(value, n)
                                           where not (e.value->>'item' = any (p_ids::text[]))), '[]'::jsonb),
                       updated_at = v_now,
                       summary_queued_at = v_now
                 where p.id = v_plan.page_id;
                update workspace.pages p set content_hash = workspace._page_content_hash(p)
                 where p.id = v_plan.page_id
                returning * into v_page;
                insert into workspace.page_history (page_id, content_hash, snapshot, saved_by, saved_at)
                values (v_page.id, v_page.content_hash,
                        workspace._page_content(v_page) || jsonb_build_object('key', v_page.key), p_who.id, v_now);
                perform workspace._page_links_rewrite(v_page.id);
            end if;
        end if;
    end loop;

    if p_apply then
        delete from workspace.curator_page_lines l where l.item_id = any (p_ids);
        delete from workspace.curator_left_out o where o.item_id = any (p_ids);
    end if;

    return jsonb_build_object('lines', to_jsonb(v_text), 'recorded', v_recorded);
end;
$$;

-- The sentence that ends a preview when no page had recorded lines.
create or replace function workspace._items_undo_note(p_undo jsonb)
returns text
language sql
immutable
set search_path = workspace, pg_temp
as $$
    select case when jsonb_array_length(p_undo->'lines') = 0 then 'It wrote to no page. '
                else (select string_agg(l, ' ') from jsonb_array_elements_text(p_undo->'lines') l) || ' ' end
        || case when jsonb_array_length(p_undo->'lines') > 0 and not (p_undo->>'recorded')::boolean
                then 'There is no record of what it wrote (it was curated before this update): '
                     || 'its lines stay, only its source marks come off. '
                else '' end;
$$;

-- 0097's item_recurate, now on the shared undo. Same answers.
create or replace function workspace._admin_do_item_recurate(
    p_who workspace.principals, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_fam  record;
    v_undo jsonb;
begin
    select * into v_fam from workspace._item_family((p_args->>'item_id')::uuid);
    if v_fam.latest is null then
        raise exception 'no item with that id' using errcode = '22023';
    end if;

    v_undo := workspace._items_undo(p_who, v_fam.ids, p_apply);

    if p_apply then
        update workspace.source_items s
           set curated_at = null, curator_outcome = null, curator_error = null,
               curator_attempts = 0, curator_claimed_until = null
         where s.id = v_fam.latest;
    end if;

    return jsonb_build_object(
        'text', format('Re-run the curator on "%s" (%s %s). ', coalesce(v_fam.title, 'untitled'),
                       cardinality(v_fam.ids), case when cardinality(v_fam.ids) = 1 then 'version' else 'versions' end)
            || workspace._items_undo_note(v_undo)
            || 'Then hand the latest version back to the curator.',
        'audit', jsonb_build_object('item_id', v_fam.latest, 'versions', cardinality(v_fam.ids),
                                    'caller_kind', p_args->>'caller_kind'));
end;
$$;


-- ── Re-fetch a meeting ──────────────────────────────────────────────────────

-- The account whose delivery of this meeting is meant. 22023 for a bad id,
-- a meeting never delivered, or one delivered to more than one account when
-- no account is given.
create or replace function workspace._refetch_account(p_meeting_id text, p_account_id uuid)
returns uuid
language plpgsql
stable
set search_path = workspace, pg_temp
as $$
declare
    v_ids uuid[];
begin
    if p_meeting_id is null or p_meeting_id !~ '^[A-Za-z0-9._:-]{1,128}$' then
        raise exception 'bad meeting id' using errcode = '22023';
    end if;
    select array_agg(d.account_id) into v_ids
    from workspace.fireflies_deliveries d
    where d.meeting_id = p_meeting_id
      and (p_account_id is null or d.account_id = p_account_id);
    if coalesce(cardinality(v_ids), 0) = 0 then
        raise exception 'no Fireflies delivery of that meeting%',
            case when p_account_id is null then '' else ' on that account' end using errcode = '22023';
    end if;
    if cardinality(v_ids) > 1 then
        raise exception 'that meeting reached % Fireflies accounts: say which account', cardinality(v_ids)
            using errcode = '22023';
    end if;
    return v_ids[1];
end;
$$;

create or replace function workspace._admin_do_meeting_refetch(
    p_who workspace.principals, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_account  uuid := (p_args->>'account_id')::uuid;
    v_meeting  text := p_args->>'meeting_id';
    v_acct     workspace.source_accounts%rowtype;
    v_delivery workspace.fireflies_deliveries%rowtype;
    v_ids      uuid[];
    v_latest   uuid[];
    v_title    text;
    v_undo     jsonb;
begin
    select * into v_delivery from workspace.fireflies_deliveries d
    where d.account_id = v_account and d.meeting_id = v_meeting
    for update;
    if not found then
        raise exception 'no Fireflies delivery of that meeting on that account' using errcode = '22023';
    end if;
    if v_delivery.status = 'pending' and v_delivery.updated_at > now() - interval '5 minutes' then
        raise exception 'that meeting is being fetched now; try again in a few minutes' using errcode = 'KB001';
    end if;
    if not exists (select 1 from workspace.fireflies_hooks h where h.account_id = v_account) then
        raise exception 'that Fireflies account is no longer connected' using errcode = 'KB001';
    end if;
    select * into v_acct from workspace.source_accounts a where a.id = v_account;

    -- Every part ("<id>", "<id>#part<k>") and every version of it.
    select array_agg(s.id order by s.source_id, s.version) into v_ids
    from workspace.source_items s
    where s.owner_principal_id = v_acct.owner_principal_id
      and s.source = 'fireflies'
      and s.account_id = v_account
      and (s.source_id = v_meeting or left(s.source_id, length(v_meeting) + 5) = v_meeting || '#part');
    v_ids := coalesce(v_ids, array[]::uuid[]);

    select array_agg(x.id), min(x.title) filter (where x.source_id = v_meeting) into v_latest, v_title
    from (select distinct on (s.source_id) s.id, s.source_id, s.title
          from workspace.source_items s
          where s.id = any (v_ids)
          order by s.source_id, s.version desc) x;
    v_latest := coalesce(v_latest, array[]::uuid[]);

    v_undo := workspace._items_undo(p_who, v_ids, p_apply);

    if p_apply then
        update workspace.source_items s
           set curated_at = null, curator_outcome = null, curator_error = null,
               curator_attempts = 0, curator_claimed_until = null
         where s.id = any (v_latest);
        update workspace.fireflies_deliveries d
           set status = 'pending', reason = null, attempts = d.attempts + 1, updated_at = now()
         where d.account_id = v_account and d.meeting_id = v_meeting;
    end if;

    return jsonb_build_object(
        'text', format('Fetch meeting %s%s again from Fireflies (account %s). ',
                       v_meeting, coalesce(format(' "%s"', v_title), ''), v_acct.account)
            || case when cardinality(v_ids) = 0
                    then 'There is no item stored for it (the account''s rules left it out, or it failed), '
                         || 'so there is nothing to undo. '
                    else format('First undo what its %s %s (%s %s) wrote. ',
                                cardinality(v_latest), case when cardinality(v_latest) = 1 then 'part' else 'parts' end,
                                cardinality(v_ids), case when cardinality(v_ids) = 1 then 'version' else 'versions' end)
                         || workspace._items_undo_note(v_undo) end
            || 'Then fetch it and hand it to the curator.',
        'audit', jsonb_build_object('account_id', v_account, 'meeting_id', v_meeting,
                                    'items', cardinality(v_ids), 'caller_kind', p_args->>'caller_kind'));
end;
$$;

-- _admin_run as in 0097, plus meeting_refetch.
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
        when 'item_recurate'     then return workspace._admin_do_item_recurate(p_who, p_args, p_apply);
        when 'meeting_refetch'   then return workspace._admin_do_meeting_refetch(p_who, p_args, p_apply);
        else raise exception 'unknown admin action' using errcode = '22023';
    end case;
end;
$$;


-- ── Public surface ──────────────────────────────────────────────────────────

-- p_account_id may be null when the meeting reached only one account.
create or replace function workspace.admin_meeting_refetch_preview(
    p_caller jsonb, p_meeting_id text, p_account_id uuid
)
returns jsonb language plpgsql security definer set search_path = workspace, pg_temp
as $$
declare
    v_email text := (workspace._caller_admin(p_caller)).email;
begin
    return workspace._admin_preview(v_email, 'meeting_refetch',
        jsonb_build_object('account_id', workspace._refetch_account(p_meeting_id, p_account_id),
                           'meeting_id', p_meeting_id, 'caller_kind', p_caller->>'kind'));
end;
$$;

-- Returns {applied, summary, account_id, meeting_id}: the Engine fetches
-- that meeting for that account next.
create or replace function workspace.admin_meeting_refetch_apply(
    p_caller jsonb, p_meeting_id text, p_account_id uuid, p_code text
)
returns jsonb language plpgsql security definer set search_path = workspace, pg_temp
as $$
declare
    v_email   text := (workspace._caller_admin(p_caller)).email;
    v_account uuid := workspace._refetch_account(p_meeting_id, p_account_id);
begin
    return workspace._admin_apply(v_email, 'meeting_refetch',
               jsonb_build_object('account_id', v_account, 'meeting_id', p_meeting_id,
                                  'caller_kind', p_caller->>'kind'), p_code)
        || jsonb_build_object('account_id', v_account, 'meeting_id', p_meeting_id);
end;
$$;


-- ── Grants ──────────────────────────────────────────────────────────────────

revoke all on function workspace._items_undo(workspace.principals, uuid[], boolean) from public, anon, authenticated;
revoke all on function workspace._items_undo_note(jsonb) from public, anon, authenticated;
revoke all on function workspace._admin_do_item_recurate(workspace.principals, jsonb, boolean) from public, anon, authenticated;
revoke all on function workspace._refetch_account(text, uuid) from public, anon, authenticated;
revoke all on function workspace._admin_do_meeting_refetch(workspace.principals, jsonb, boolean) from public, anon, authenticated;
revoke all on function workspace._admin_run(workspace.principals, text, jsonb, boolean) from public, anon, authenticated;

revoke all on function workspace.admin_meeting_refetch_preview(jsonb, text, uuid) from public, anon, authenticated;
grant execute on function workspace.admin_meeting_refetch_preview(jsonb, text, uuid) to kb_engine;
revoke all on function workspace.admin_meeting_refetch_apply(jsonb, text, uuid, text) from public, anon, authenticated;
grant execute on function workspace.admin_meeting_refetch_apply(jsonb, text, uuid, text) to kb_engine;

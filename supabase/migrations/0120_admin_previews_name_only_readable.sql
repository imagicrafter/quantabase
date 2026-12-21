-- 0120_admin_previews_name_only_readable.sql
--
-- A delete, a restore or a left-out preview names a page or an item only for someone who can read it.
--
-- An administrator may still delete or restore a page by its id, and ask why the writer left parts of an item out; none of
-- that changes. What changes is the words: when the page is not readable by the administrator who asks (the same rule every
-- page read uses), the preview says whose page it is and that it is not shared with them. It carries no title and no key.
-- The same for a source item that is not the administrator's own: its owner, nothing else. The record kept for the action
-- carries the page id only in that case. Nobody gains access to anything.
--
-- Safe to run twice. Narrows only.

create or replace function workspace._admin_do_page_delete(
    p_who workspace.principals, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_page workspace.pages%rowtype := workspace._admin_page_row(p_args);
    v_read boolean;
    v_owner text;
begin
    if v_page.deleted_at is not null then
        raise exception 'that page is already deleted' using errcode = 'KB001';
    end if;
    v_read := workspace._page_readable(v_page, workspace._resolve_domains_for_principal(p_who), p_who.id);
    select q.display_name into v_owner from workspace.principals q where q.id = v_page.owner_principal_id;
    if p_apply then
        update workspace.pages p set deleted_at = now() where p.id = v_page.id;
    end if;
    return jsonb_build_object(
        'text', case when v_read
                     then format('Delete the page "%s" (%s). It is hidden from every read and search, and can be restored.',
                                 v_page.title, v_page.key)
                     else format('Delete a page of %s''s that is not shared with you. It is hidden from every read and search, and can be restored.',
                                 coalesce(v_owner, 'someone')) end,
        'audit', jsonb_build_object('page_id', v_page.id, 'key', case when v_read then v_page.key end,
                                    'caller_kind', p_args->>'caller_kind'));
end;
$$;

create or replace function workspace._admin_do_page_restore(
    p_who workspace.principals, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_page workspace.pages%rowtype := workspace._admin_page_row(p_args);
    v_read boolean;
    v_owner text;
begin
    if v_page.deleted_at is null then
        raise exception 'that page is not deleted' using errcode = 'KB001';
    end if;
    v_read := workspace._page_readable(v_page, workspace._resolve_domains_for_principal(p_who), p_who.id);
    select q.display_name into v_owner from workspace.principals q where q.id = v_page.owner_principal_id;
    if exists (select 1 from workspace.pages p
               where p.owner_principal_id = v_page.owner_principal_id
                 and p.key = v_page.key
                 and p.topics = v_page.topics
                 and p.deleted_at is null
                 and p.id <> v_page.id) then
        if v_read then
            raise exception 'another live page already holds the key %; delete or merge it first', v_page.key
                using errcode = 'KB001';
        end if;
        raise exception 'another live page of this owner already holds its key; delete or merge it first' using errcode = 'KB001';
    end if;
    if p_apply then
        update workspace.pages p set deleted_at = null where p.id = v_page.id;
    end if;
    return jsonb_build_object(
        'text', case when v_read
                     then format('Restore the page "%s" (%s), deleted %s.', v_page.title, v_page.key,
                                 to_char(v_page.deleted_at, 'YYYY-MM-DD HH24:MI'))
                     else format('Restore a page of %s''s that is not shared with you, deleted %s.',
                                 coalesce(v_owner, 'someone'), to_char(v_page.deleted_at, 'YYYY-MM-DD HH24:MI')) end,
        'audit', jsonb_build_object('page_id', v_page.id, 'key', case when v_read then v_page.key end,
                                    'caller_kind', p_args->>'caller_kind'));
end;
$$;

create or replace function workspace.admin_item_left_out(p_caller jsonb, p_item_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who  workspace.principals := workspace._caller_admin(p_caller);
    v_item workspace.source_items%rowtype;
    v_owner text;
begin
    select * into v_item from workspace.source_items s where s.id = p_item_id;
    if v_item.id is null then
        raise exception 'no item with that id' using errcode = '22023';
    end if;

    -- A source item is read by its owner only. For anyone else: whose it is, and nothing of it.
    if v_item.owner_principal_id is distinct from v_who.id then
        select q.display_name into v_owner from workspace.principals q where q.id = v_item.owner_principal_id;
        return jsonb_build_object(
            'item', jsonb_build_object('id', v_item.id, 'owner', coalesce(v_owner, 'someone'), 'readable', false),
            'text', format('A source item of %s''s that is not shared with you.', coalesce(v_owner, 'someone')),
            'left_out', '[]'::jsonb, 'repaired', '[]'::jsonb, 'uncertain', '[]'::jsonb);
    end if;

    return jsonb_build_object(
        'item', jsonb_build_object(
            'id', v_item.id, 'source', v_item.source, 'title', v_item.title,
            'version', v_item.version, 'outcome', v_item.curator_outcome,
            'reason', v_item.curator_error, 'curated_at', v_item.curated_at),
        'left_out', coalesce((
            select jsonb_agg(o.line order by o.position) from workspace.curator_left_out o
            where o.item_id = p_item_id and o.kind = 'left_out'), '[]'::jsonb),
        'repaired', coalesce((
            select jsonb_agg(o.line order by o.position) from workspace.curator_left_out o
            where o.item_id = p_item_id and o.kind = 'repaired'), '[]'::jsonb),
        'uncertain', coalesce((
            select jsonb_agg(jsonb_build_object('decision', u.decision, 'proposals', u.proposals,
                                                'at', u.created_at) order by u.created_at desc)
            from workspace.curator_uncertain u where u.item_id = p_item_id), '[]'::jsonb));
end;
$$;

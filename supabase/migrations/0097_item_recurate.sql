-- 0097_item_recurate.sql
--
-- Phase 0, slice 3: re-run the curator on one item, REPLACING what it wrote.
--
-- Before this, re-running an item (or re-fetching a meeting, which makes a
-- new version) stacked a second, overlapping bullet on pages the first run
-- had already written to, and the only fix was hand SQL.
--
--   curator_page_lines        the lines each item added to each page. Filled
--                             by a trigger: every curator write adds the item
--                             to the page's sources list, so the NEW entries
--                             in sources name the item(s) behind a change.
--   admin_item_recurate_*     preview/apply (0033 pattern, 0095 caller shape).
--                             For the item and every version of it:
--                               * a line it added that is still there word
--                                 for word comes off; a line edited or gone
--                                 since stays, and the preview names it;
--                               * a page it made that nothing else wrote to
--                                 and nobody edited is deleted (restorable);
--                               * its marks come off every page's sources;
--                               * the latest version goes back to the
--                                 curator (the others stay done).
--
-- An item curated before 0097 has no recorded lines: its lines stay, only its
-- source marks come off, and the preview says so.

create table if not exists workspace.curator_page_lines (
    id          uuid        primary key default gen_random_uuid(),
    item_id     uuid        not null references workspace.source_items(id) on delete cascade,
    page_id     uuid        not null references workspace.pages(id) on delete cascade,
    created     boolean     not null,
    position    integer     not null,
    line        text        not null,
    recorded_at timestamptz not null default now()
);

comment on table workspace.curator_page_lines is
    'The lines each source item added to each page (trigger pages_item_lines). '
    'Read only by the item re-run; reached only through SECURITY DEFINER functions.';

create index if not exists curator_page_lines_item on workspace.curator_page_lines (item_id, page_id, position);
create index if not exists curator_page_lines_page on workspace.curator_page_lines (page_id);

alter table workspace.curator_page_lines enable row level security;
revoke all on workspace.curator_page_lines from public;
revoke all on workspace.curator_page_lines from anon, authenticated;


-- ── Capture ─────────────────────────────────────────────────────────────────

-- The item ids in a sources list that name a real source item.
create or replace function workspace._source_item_ids(p_sources jsonb)
returns uuid[]
language sql
stable
set search_path = workspace, pg_temp
as $$
    select coalesce(array_agg(distinct s.id), array[]::uuid[])
    from jsonb_array_elements(case when jsonb_typeof(p_sources) = 'array' then p_sources else '[]'::jsonb end) e
    join workspace.source_items s
      on e.value ? 'item' and s.id::text = e.value->>'item';
$$;

create or replace function workspace._pages_item_lines()
returns trigger
language plpgsql
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_new   uuid[] := workspace._source_item_ids(new.sources);
    v_items uuid[];
begin
    if tg_op = 'INSERT' then
        v_items := v_new;
    else
        v_items := array(select unnest(v_new) except select unnest(workspace._source_item_ids(old.sources)));
    end if;
    if cardinality(v_items) = 0 then
        return null;
    end if;

    insert into workspace.curator_page_lines (item_id, page_id, created, position, line)
    select i.id, new.id, tg_op = 'INSERT', a.n, a.line
    from unnest(v_items) as i(id)
    cross join (
        -- The new body's lines, less as many copies of each as the old body
        -- had (one grouped count, so a long page stays cheap).
        select x.line, x.n
        from (select l.line, l.n,
                     row_number() over (partition by l.line order by l.n) as k
              from unnest(string_to_array(coalesce(new.body, ''), E'\n')) with ordinality as l(line, n)) x
        left join (select o.line, count(*) as c
                   from unnest(string_to_array(
                            case when tg_op = 'INSERT' then '' else coalesce(old.body, '') end, E'\n')) o(line)
                   group by o.line) oc on oc.line = x.line
        where length(btrim(x.line)) > 0
          and x.k > coalesce(oc.c, 0)
    ) a;
    return null;
end;
$$;

drop trigger if exists pages_item_lines on workspace.pages;
create trigger pages_item_lines
    after insert or update of body, sources on workspace.pages
    for each row execute function workspace._pages_item_lines();


-- ── The undo ────────────────────────────────────────────────────────────────

-- The item and every other version of it (same owner, source and source id),
-- and the latest of them.
create or replace function workspace._item_family(p_item_id uuid)
returns table (ids uuid[], latest uuid, title text)
language sql
stable
set search_path = workspace, pg_temp
as $$
    select array_agg(f.id order by f.version), (array_agg(f.id order by f.version desc))[1],
           (array_agg(f.title order by f.version desc))[1]
    from workspace.source_items i
    join workspace.source_items f
      on f.owner_principal_id = i.owner_principal_id and f.source = i.source
     and f.source_id = i.source_id and f.deleted_at is null
    where i.id = p_item_id
    having count(*) > 0;
$$;

-- A body with the given lines taken off (one copy each, first match), then
-- any heading among them whose section is now empty. Returns the new body
-- and the lines that were not there to take off.
create or replace function workspace._body_without(p_body text, p_lines text[])
returns table (body text, missing text[])
language plpgsql
immutable
set search_path = workspace, pg_temp
as $$
declare
    v_lines   text[] := string_to_array(coalesce(p_body, ''), E'\n');
    v_missing text[] := array[]::text[];
    v_heads   text[] := array[]::text[];
    v_line    text;
    v_at      integer;
    v_next    integer;
    v_empty   boolean;
begin
    foreach v_line in array coalesce(p_lines, array[]::text[]) loop
        if v_line ~ '^#{1,6}\s' then
            v_heads := v_heads || v_line;
            continue;
        end if;
        v_at := array_position(v_lines, v_line);
        if v_at is null then
            v_missing := v_missing || v_line;
        else
            v_lines := v_lines[1:v_at - 1] || v_lines[v_at + 1:];
        end if;
    end loop;

    foreach v_line in array v_heads loop
        v_at := array_position(v_lines, v_line);
        if v_at is null then
            continue;
        end if;
        v_next := v_at + 1;
        v_empty := true;
        while v_next <= coalesce(array_length(v_lines, 1), 0) and v_lines[v_next] !~ '^#{1,6}\s' loop
            if length(btrim(v_lines[v_next])) > 0 then
                v_empty := false;
            end if;
            v_next := v_next + 1;
        end loop;
        if v_empty then
            v_lines := v_lines[1:v_at - 1] || v_lines[v_next:];
        end if;
    end loop;

    return query select regexp_replace(array_to_string(v_lines, E'\n'), E'\n{3,}', E'\n\n', 'g'), v_missing;
end;
$$;

-- What undoing the items would do, one row per page touched.
--   action: 'delete' (made by the items, nothing else wrote, nobody edited),
--           'keep'   (made by the items but edited or shared since: left as is),
--           'lines'  (take the recorded lines off),
--           'marks'  (nothing recorded: only the source marks come off)
create or replace function workspace._item_undo_plan(p_items uuid[])
returns table (page_id uuid, key text, title text, action text, new_body text,
               removed integer, missing text[])
language plpgsql
stable
set search_path = workspace, pg_temp
as $$
declare
    r       record;
    v_lines text[];
    v_made  boolean;
    v_other boolean;
    v_cut   record;
begin
    for r in
        select p.* from workspace.pages p
        where p.deleted_at is null
          and (workspace._source_item_ids(p.sources) && p_items
               or exists (select 1 from workspace.curator_page_lines l
                          where l.page_id = p.id and l.item_id = any (p_items)))
        order by p.title, p.id
    loop
        select coalesce(array_agg(l.line order by l.recorded_at, l.position), array[]::text[]),
               coalesce(bool_or(l.created), false)
          into v_lines, v_made
        from workspace.curator_page_lines l
        where l.page_id = r.id and l.item_id = any (p_items);
        v_other := exists (select 1 from unnest(workspace._source_item_ids(r.sources)) s(id)
                           where not (s.id = any (p_items)));
        select * into v_cut from workspace._body_without(r.body, v_lines);

        if cardinality(v_lines) = 0 then
            return query select r.id, r.key, r.title, 'marks'::text, r.body, 0, array[]::text[];
        elsif v_made and not v_other and cardinality(v_cut.missing) = 0
              and length(btrim(v_cut.body)) = 0 then
            return query select r.id, r.key, r.title, 'delete'::text, r.body, cardinality(v_lines), array[]::text[];
        elsif v_made then
            return query select r.id, r.key, r.title, 'keep'::text, r.body, 0, v_cut.missing;
        else
            return query select r.id, r.key, r.title, 'lines'::text, v_cut.body,
                                cardinality(v_lines) - cardinality(v_cut.missing), v_cut.missing;
        end if;
    end loop;
end;
$$;

create or replace function workspace._admin_do_item_recurate(
    p_who workspace.principals, p_args jsonb, p_apply boolean
)
returns jsonb
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_fam   record;
    v_plan  record;
    v_text  text[] := array[]::text[];
    v_none  boolean := true;
    v_now   timestamptz := now();
    v_page  workspace.pages%rowtype;
begin
    select * into v_fam from workspace._item_family((p_args->>'item_id')::uuid);
    if v_fam.latest is null then
        raise exception 'no item with that id' using errcode = '22023';
    end if;

    for v_plan in select * from workspace._item_undo_plan(v_fam.ids) loop
        if v_plan.action <> 'marks' then
            v_none := false;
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
                                           where not (e.value->>'item' = any (v_fam.ids::text[]))), '[]'::jsonb),
                       updated_at = v_now,
                       summary_queued_at = v_now
                 where p.id = v_plan.page_id
                returning * into v_page;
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
        delete from workspace.curator_page_lines l where l.item_id = any (v_fam.ids);
        delete from workspace.curator_left_out o where o.item_id = any (v_fam.ids);
        update workspace.source_items s
           set curated_at = null, curator_outcome = null, curator_error = null,
               curator_attempts = 0, curator_claimed_until = null
         where s.id = v_fam.latest;
    end if;

    return jsonb_build_object(
        'text', format('Re-run the curator on "%s" (%s %s). ', coalesce(v_fam.title, 'untitled'),
                       cardinality(v_fam.ids), case when cardinality(v_fam.ids) = 1 then 'version' else 'versions' end)
            || case when cardinality(v_text) = 0 then 'It wrote to no page. '
                    else array_to_string(v_text, ' ') || ' ' end
            || case when v_none and cardinality(v_text) > 0
                    then 'There is no record of what this item wrote (it was curated before this update): '
                         || 'its lines stay, only its source marks come off. '
                    else '' end
            || 'Then hand the latest version back to the curator.',
        'audit', jsonb_build_object('item_id', v_fam.latest, 'versions', cardinality(v_fam.ids),
                                    'caller_kind', p_args->>'caller_kind'));
end;
$$;

-- _admin_run as in 0095, plus item_recurate.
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
        else raise exception 'unknown admin action' using errcode = '22023';
    end case;
end;
$$;


-- ── Public surface ──────────────────────────────────────────────────────────

create or replace function workspace.admin_item_recurate_preview(p_caller jsonb, p_item_id uuid)
returns jsonb language plpgsql security definer set search_path = workspace, pg_temp
as $$
begin
    return workspace._admin_preview((workspace._caller_admin(p_caller)).email, 'item_recurate',
        jsonb_build_object('item_id', p_item_id, 'caller_kind', p_caller->>'kind'));
end;
$$;

create or replace function workspace.admin_item_recurate_apply(p_caller jsonb, p_item_id uuid, p_code text)
returns jsonb language plpgsql security definer set search_path = workspace, pg_temp
as $$
begin
    return workspace._admin_apply((workspace._caller_admin(p_caller)).email, 'item_recurate',
        jsonb_build_object('item_id', p_item_id, 'caller_kind', p_caller->>'kind'), p_code);
end;
$$;


-- ── Grants ──────────────────────────────────────────────────────────────────

revoke all on function workspace._source_item_ids(jsonb) from public, anon, authenticated;
revoke all on function workspace._pages_item_lines() from public, anon, authenticated;
revoke all on function workspace._item_family(uuid) from public, anon, authenticated;
revoke all on function workspace._body_without(text, text[]) from public, anon, authenticated;
revoke all on function workspace._item_undo_plan(uuid[]) from public, anon, authenticated;
revoke all on function workspace._admin_do_item_recurate(workspace.principals, jsonb, boolean) from public, anon, authenticated;
revoke all on function workspace._admin_run(workspace.principals, text, jsonb, boolean) from public, anon, authenticated;

revoke all on function workspace.admin_item_recurate_preview(jsonb, uuid) from public, anon, authenticated;
grant execute on function workspace.admin_item_recurate_preview(jsonb, uuid) to kb_engine;
revoke all on function workspace.admin_item_recurate_apply(jsonb, uuid, text) from public, anon, authenticated;
grant execute on function workspace.admin_item_recurate_apply(jsonb, uuid, text) to kb_engine;

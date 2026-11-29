-- 0087_app_entity_rows.sql
--
-- Two readers for list views (engine/src/entities/views.ts):
--   app_entity_rows    the app (own pages, like the drawer screen)
--   entity_list_rows   list_entities over MCP (entity_rows' access), below
--
-- app_entity_rows: the signed-in person's own page headers (no body) in one
-- or more drawers, for the app's list views (Follow up, Recent contact,
-- Pipeline) and the Follow up card on To do. The app sorts, filters and
-- groups them by the template's list_views (engine/src/entities/views.ts).
--
-- Access is the drawer screen's (app_drawer_pages, 0058): the caller's own
-- pages only, through _app_person (an inactive account is refused, 42501).
-- p_has_field: only pages where that header field holds a value, oldest
-- value first (text order, which is date order for YYYY-MM-DD), so a cap
-- never drops the most overdue follow-ups. Without it: newest updated first.
-- At most 5000 rows; the app asks for 2000. The result is
-- {"rows": [...], "truncated": true|false}; truncated means more pages
-- matched than were returned.

create or replace function workspace.app_entity_rows(
    p_email     text,
    p_drawers   text[],
    p_has_field text    default null,
    p_limit     integer default 2000
)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who   workspace.principals%rowtype := workspace._app_person(p_email);
    v_limit integer := greatest(1, least(coalesce(p_limit, 2000), 5000));
    v_field text := nullif(btrim(coalesce(p_has_field, '')), '');
    v_rows  jsonb;
    v_count integer;
begin
    if p_drawers is null or cardinality(p_drawers) = 0 or cardinality(p_drawers) > 20
       or exists (select 1 from unnest(p_drawers) d where d is null or d !~ '^[a-z][a-z0-9-]{0,62}$') then
        raise exception 'unknown drawer' using errcode = '22023';
    end if;
    if v_field is not null and v_field !~ '^[a-z][a-z0-9_-]{0,63}$' then
        raise exception 'unknown field' using errcode = '22023';
    end if;

    select coalesce(jsonb_agg(jsonb_build_object(
               'id', r.id, 'drawer', r.drawer, 'key', r.key, 'title', r.title,
               'description', r.description, 'topics', to_jsonb(r.topics),
               'status', r.status, 'updated_at', r.updated_at, 'fields', r.fields)
             order by r.n), '[]'::jsonb),
           count(*)
      into v_rows, v_count
    from (select p.id, p.drawer, p.key, p.title, p.description, p.topics, p.status,
                 p.updated_at, p.fields,
                 row_number() over (order by
                     case when v_field is not null then p.fields ->> v_field end asc,
                     p.updated_at desc, p.id) as n
          from workspace.pages p
          where p.owner_principal_id = v_who.id
            and p.deleted_at is null
            and p.drawer = any(p_drawers)
            and (v_field is null
                 or coalesce(btrim(p.fields ->> v_field), '') <> '')
          order by n
          limit v_limit + 1) r
    where r.n <= v_limit + 1;

    if v_count > v_limit then
        v_rows := v_rows - v_limit;
    end if;
    return jsonb_build_object('rows', v_rows, 'truncated', v_count > v_limit);
end;
$$;

comment on function workspace.app_entity_rows(text, text[], text, integer) is
    'The caller''s own page headers in these drawers for the app''s list views: '
    '{rows, truncated}. With p_has_field only pages holding that field, oldest '
    'value first. Same access as app_drawer_pages.';

revoke all on function workspace.app_entity_rows(text, text[], text, integer) from public;
revoke all on function workspace.app_entity_rows(text, text[], text, integer) from anon, authenticated;
grant execute on function workspace.app_entity_rows(text, text[], text, integer) to kb_engine;

-- ── entity_list_rows (list_entities over MCP) ────────────────────────────────
--
-- The same pages as entity_rows (0050): every page in the drawer the caller
-- may see (their own and others' on topics they hold, _page_visible), with
-- the same columns. Adds what list views need: p_has_field (only pages
-- holding that field, oldest value first, so a cap keeps the most overdue;
-- p_desc true keeps the newest instead, for a range with only a lower
-- bound) and a truncated flag. Returns {"rows": [...], "truncated": bool}.
-- Known edge: with p_has_field, a key's other page that lacks the field is
-- not returned, so that entity's merged header shows only the page with it.

create or replace function workspace.entity_list_rows(
    p_oauth_subject text,
    p_drawer        text,
    p_has_field     text    default null,
    p_desc          boolean default false,
    p_limit         integer default 2000
)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, public, pg_temp
as $$
declare
    v_principal uuid := workspace._principal_id_for_oauth_subject(p_oauth_subject);
    v_granted   text[];
    v_limit     integer := greatest(1, least(coalesce(p_limit, 2000), 5000));
    v_field     text := nullif(btrim(coalesce(p_has_field, '')), '');
    v_rows      jsonb;
    v_count     integer;
begin
    if v_principal is null then
        return jsonb_build_object('rows', '[]'::jsonb, 'truncated', false);
    end if;
    if v_field is not null and v_field !~ '^[a-z][a-z0-9_-]{0,63}$' then
        raise exception 'unknown field' using errcode = '22023';
    end if;
    v_granted := coalesce(
        workspace.resolve_domains_for_oauth_subject(p_oauth_subject), array[]::text[]);

    select coalesce(jsonb_agg(jsonb_build_object(
               'id', r.id, 'owner_handle', r.handle, 'is_own', r.is_own, 'drawer', r.drawer,
               'key', r.key, 'title', r.title, 'description', r.description, 'fields', r.fields,
               'status', r.status, 'reviewed', r.reviewed, 'updated_at', r.updated_at)
             order by r.n), '[]'::jsonb),
           count(*)
      into v_rows, v_count
    from (select p.id, o.handle, p.owner_principal_id = v_principal as is_own, p.drawer, p.key,
                 p.title, p.description, p.fields, p.status, p.reviewed, p.updated_at,
                 row_number() over (order by
                     case when v_field is not null and not coalesce(p_desc, false) then p.fields ->> v_field end asc,
                     case when v_field is not null and coalesce(p_desc, false) then p.fields ->> v_field end desc,
                     p.key, (p.owner_principal_id = v_principal) desc, p.updated_at desc, p.id) as n
          from workspace.pages p
          join workspace.principals o on o.id = p.owner_principal_id
          where p.deleted_at is null
            and (p_drawer is null or p.drawer = p_drawer)
            and workspace._page_visible(p.owner_principal_id, p.topics, v_granted, v_principal)
            and (v_field is null
                 or coalesce(btrim(p.fields ->> v_field), '') <> '')
          order by n
          limit v_limit + 1) r;

    if v_count > v_limit then
        v_rows := v_rows - v_limit;
    end if;
    return jsonb_build_object('rows', v_rows, 'truncated', v_count > v_limit);
end;
$$;

comment on function workspace.entity_list_rows(text, text, text, boolean, integer) is
    'entity_rows (same pages, same access) for list_entities: {rows, truncated}. '
    'With p_has_field only pages holding that field, oldest value first.';

revoke all on function workspace.entity_list_rows(text, text, text, boolean, integer) from public;
revoke all on function workspace.entity_list_rows(text, text, text, boolean, integer) from anon, authenticated;
grant execute on function workspace.entity_list_rows(text, text, text, boolean, integer) to kb_engine;

-- VERIFY ------------------------------------------------------------------
-- select workspace.app_entity_rows('owner@example.com', array['people', 'deals'], 'next_date');
-- select workspace.entity_list_rows('<oauth subject>', 'people', 'next_date');
--
-- ROLLBACK ----------------------------------------------------------------
-- drop function workspace.app_entity_rows(text, text[], text, integer);
-- drop function workspace.entity_list_rows(text, text, text, boolean, integer);

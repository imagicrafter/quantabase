-- 0103_app_pages_search.sql
--
-- The search box on the Reading room front page finds words inside pages.
--
-- app_pages_list (0054) returned id, key, drawer, title, status, updated_at
-- and matched the title or the key only. It now also:
--   * returns the page's one-line description;
--   * matches title, key, other names (aliases), description and the page
--     text. The text is matched through the existing tsv column and its GIN
--     index (0046): title, other names and description weigh more, the body
--     less. No new index and no extension;
--   * orders the results: title, key or other-name matches first, then
--     description matches, then the rest (text), newest first inside each
--     group.
-- The parameters, the row limit (1 to 500), the access rule (the caller's own
-- pages only, through _app_person) and the grants are the same as 0054. The
-- search text is only ever a value: it is compared with strpos and turned into
-- a tsquery by websearch_to_tsquery, so %, _ and quotes are plain text.
--
-- The result gains a column, so the old function is dropped first.

drop function if exists workspace.app_pages_list(text, text, integer);

create or replace function workspace.app_pages_list(p_email text, p_query text default null, p_limit integer default 100)
returns table (
    id          uuid,
    key         text,
    drawer      text,
    title       text,
    description text,
    status      text,
    updated_at  timestamptz
)
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
#variable_conflict use_column
declare
    v_who workspace.principals%rowtype := workspace._app_person(p_email);
    v_q   text := nullif(lower(btrim(coalesce(p_query, ''))), '');
    v_tsq tsquery;
begin
    if v_q is not null then
        v_q := left(v_q, 100);
        v_tsq := websearch_to_tsquery('english', v_q);
    end if;
    return query
    with hits as (
        select p.id, p.key, p.drawer, p.title, p.description, p.status, p.updated_at,
               case
                   when v_q is null then 1
                   when strpos(lower(p.title), v_q) > 0 or strpos(p.key, v_q) > 0
                        or strpos(lower(coalesce(array_to_string(p.aliases, ' '), '')), v_q) > 0 then 1
                   when strpos(lower(coalesce(p.description, '')), v_q) > 0 then 2
                   else 3
               end as grp
        from workspace.pages p
        where p.owner_principal_id = v_who.id and p.deleted_at is null
          and (v_q is null
               or strpos(lower(p.title), v_q) > 0 or strpos(p.key, v_q) > 0
               or strpos(lower(coalesce(array_to_string(p.aliases, ' '), '')), v_q) > 0
               or strpos(lower(coalesce(p.description, '')), v_q) > 0
               or (v_tsq is not null and numnode(v_tsq) > 0 and p.tsv @@ v_tsq))
    )
    select h.id, h.key, h.drawer, h.title, h.description, h.status, h.updated_at
    from hits h
    order by h.grp, h.updated_at desc, h.id
    limit greatest(1, least(coalesce(p_limit, 100), 500));
end;
$$;

comment on function workspace.app_pages_list(text, text, integer) is
    'The caller''s own pages, newest first; with p_query only those matching it in title, key, other names, '
    'description or text (title/key/other names first, then description, then text).';

revoke all on function workspace.app_pages_list(text, text, integer) from public;
revoke all on function workspace.app_pages_list(text, text, integer) from anon, authenticated;
grant execute on function workspace.app_pages_list(text, text, integer) to kb_engine;

-- VERIFY ------------------------------------------------------------------
-- select title, description from workspace.app_pages_list('owner@example.com', 'harbour');
--
-- ROLLBACK ----------------------------------------------------------------
-- drop function workspace.app_pages_list(text, text, integer);
-- then create the function again from 0054.

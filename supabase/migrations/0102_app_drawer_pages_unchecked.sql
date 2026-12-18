-- 0102_app_drawer_pages_unchecked.sql
--
-- The shelf list can show only the pages nobody has checked yet.
--
-- app_drawer_pages (0058) gets one more optional parameter, p_unchecked
-- (default false: no filter). With it true the list, its total and its paging
-- hold only pages that are NOT checked: a page is checked when its status is
-- 'current', it has a reviewed time, and it was not changed after that time
-- (updated_at <= reviewed). Marking a page reviewed (app_page_mark_reviewed,
-- 0058) sets reviewed and status and does not touch updated_at, so a page
-- just checked is never counted as changed.
--
-- Every existing parameter, the result shape and the access rules are the
-- same as 0058. The old eight-argument function is dropped first: leaving it
-- beside the new one would make a call with defaults ambiguous.

drop function if exists workspace.app_drawer_pages(text, text, text, text, text, boolean, integer, integer);

create or replace function workspace.app_drawer_pages(
    p_email  text,
    p_drawer text,
    p_query  text    default null,
    p_topic  text    default null,
    p_sort   text    default 'updated',
    p_desc   boolean default true,
    p_offset integer default 0,
    p_limit  integer default 50,
    p_unchecked boolean default false
)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who    workspace.principals%rowtype := workspace._app_person(p_email);
    v_q      text := nullif(lower(btrim(coalesce(p_query, ''))), '');
    v_tsq    tsquery;
    v_topic  text := nullif(btrim(coalesce(p_topic, '')), '');
    v_limit  integer := greatest(1, least(coalesce(p_limit, 50), 200));
    v_offset integer := greatest(0, least(coalesce(p_offset, 0), 100000));
    v_sort   text := case when p_sort in ('title', 'key', 'updated') then p_sort else 'updated' end;
    v_total  bigint;
    v_rows   jsonb;
    v_topics jsonb;
begin
    if p_drawer is null or p_drawer !~ '^[a-z][a-z0-9-]{0,62}$' then
        raise exception 'unknown drawer' using errcode = '22023';
    end if;
    if v_q is not null then
        v_q := left(v_q, 100);
        v_tsq := websearch_to_tsquery('english', v_q);
    end if;

    with hits as (
        select p.id, p.key, p.title, p.description, p.topics, p.status, p.updated_at, p.fields,
               p.summary_queued_at
        from workspace.pages p
        where p.owner_principal_id = v_who.id and p.deleted_at is null and p.drawer = p_drawer
          and (v_topic is null or v_topic = any(p.topics))
          and (not coalesce(p_unchecked, false)
               or not (p.status = 'current' and p.reviewed is not null and p.updated_at <= p.reviewed))
          and (v_q is null
               or (v_tsq is not null and numnode(v_tsq) > 0 and p.tsv @@ v_tsq)
               or strpos(lower(p.title), v_q) > 0 or strpos(p.key, v_q) > 0)
    )
    select (select count(*) from hits),
           coalesce((
               select jsonb_agg(jsonb_build_object(
                   'id', h.id, 'key', h.key, 'title', h.title, 'description', h.description,
                   'topics', to_jsonb(h.topics), 'status', h.status, 'updated_at', h.updated_at,
                   'fields', h.fields,
                   'summary_pending', h.summary_queued_at is not null,
                   'stale', h.updated_at < now() - interval '90 days'))
               from (select * from hits
                     order by
                       case when v_sort = 'title' and not p_desc then lower(hits.title) end asc,
                       case when v_sort = 'title' and p_desc then lower(hits.title) end desc,
                       case when v_sort = 'key' and not p_desc then hits.key end asc,
                       case when v_sort = 'key' and p_desc then hits.key end desc,
                       case when v_sort = 'updated' and not p_desc then hits.updated_at end asc,
                       case when v_sort = 'updated' and p_desc then hits.updated_at end desc,
                       hits.id
                     offset v_offset limit v_limit) h), '[]'::jsonb)
      into v_total, v_rows
    from (select 1) one;

    select coalesce(jsonb_agg(t.topic order by t.topic), '[]'::jsonb) into v_topics
    from (select distinct unnest(p.topics) as topic from workspace.pages p
          where p.owner_principal_id = v_who.id and p.deleted_at is null and p.drawer = p_drawer) t;

    return jsonb_build_object('total', v_total, 'rows', v_rows, 'topics', v_topics,
                              'offset', v_offset, 'limit', v_limit);
end;
$$;

comment on function workspace.app_drawer_pages(text, text, text, text, text, boolean, integer, integer, boolean) is
    'One drawer of the caller''s own pages, a page at a time: {total, rows, topics, offset, limit}. '
    'p_unchecked: only pages not checked yet (not current, never reviewed, or changed since).';

revoke all on function workspace.app_drawer_pages(text, text, text, text, text, boolean, integer, integer, boolean) from public;
revoke all on function workspace.app_drawer_pages(text, text, text, text, text, boolean, integer, integer, boolean) from anon, authenticated;
grant execute on function workspace.app_drawer_pages(text, text, text, text, text, boolean, integer, integer, boolean) to kb_engine;

-- VERIFY ------------------------------------------------------------------
-- select workspace.app_drawer_pages('owner@example.com', 'people', null, null, 'updated', true, 0, 50, true);
--
-- ROLLBACK ----------------------------------------------------------------
-- drop function workspace.app_drawer_pages(text, text, text, text, text, boolean, integer, integer, boolean);
-- then create the eight-parameter function again from 0058.

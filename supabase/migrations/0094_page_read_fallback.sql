-- 0094_page_read_fallback.sql
--
-- get_document and get_wiki_page only read workspace.documents, so a curated
-- page that search returned (a row of workspace.pages) came back "not found"
-- or empty. Both now also read pages, by id and by title or key path, with the
-- same rule as entity_find: workspace._page_readable. Shape is unchanged: a
-- page is returned as a document row with source = 'page'.

create or replace function workspace.document_get(
    p_oauth_subject  text,
    p_id             uuid
)
returns table (
    id                uuid,
    source            text,
    external_id       text,
    title             text,
    body              text,
    distillation      text,
    url               text,
    author            text,
    tier              smallint,
    domains           text[],
    review_status     text,
    metadata          jsonb,
    source_created_at timestamptz,
    indexed_at        timestamptz
)
language plpgsql
stable
security definer
set search_path = workspace, public, pg_temp
as $$
declare
    v_domains   text[];
    v_principal uuid;
begin
    v_principal := workspace._principal_id_for_oauth_subject(p_oauth_subject);

    -- Unknown, inactive or absent caller: nothing (the tool reports not_found,
    -- the same as an id that does not exist).
    if v_principal is null then
        return;
    end if;

    v_domains := coalesce(
        workspace.resolve_domains_for_oauth_subject(p_oauth_subject), array[]::text[]);

    return query
    select d.id, d.source, d.external_id, d.title, d.body, d.distillation, d.url,
           d.author, d.tier, d.domains, d.review_status, d.metadata,
           d.source_created_at, d.indexed_at
    from workspace.documents d
    where d.id = p_id
      and d.deleted_at is null
      and d.review_status not in ('rejected', 'excluded')
      and workspace._document_visible(
              d.source, d.domains, d.owner_principal_id, d.review_status,
              v_domains, v_principal);
    if found then
        return;
    end if;

    -- Not a document: a curated page.
    return query
    select p.id, 'page'::text, p.key, p.title, p.body, p.distillation, null::text,
           o.display_name, 4::smallint,
           case when p.owner_principal_id = v_principal then p.topics
                else array(select t from unnest(p.topics) t
                           where t = any (p.share_topics) or t = any (v_domains)) end,
           p.status,
           jsonb_build_object('drawer', p.drawer, 'key', p.key, 'owner', o.handle),
           p.created_at, p.updated_at
    from workspace.pages p
    join workspace.principals o on o.id = p.owner_principal_id
    where p.id = p_id
      and p.deleted_at is null
      and workspace._page_readable(p, v_domains, v_principal);
end;
$$;

create or replace function workspace.wiki_page_get(
    p_oauth_subject  text,
    p_title_or_path  text
)
returns table (
    id                uuid,
    source            text,
    external_id       text,
    title             text,
    body              text,
    distillation      text,
    url               text,
    author            text,
    tier              smallint,
    domains           text[],
    review_status     text,
    metadata          jsonb,
    source_created_at timestamptz,
    indexed_at        timestamptz
)
language plpgsql
stable
security definer
set search_path = workspace, public, pg_temp
as $$
declare
    v_domains   text[];
    v_principal uuid;
    v_escaped   text;
    v_pattern   text;
begin
    if p_title_or_path is null or length(btrim(p_title_or_path)) = 0 then
        return;
    end if;

    v_principal := workspace._principal_id_for_oauth_subject(p_oauth_subject);
    if v_principal is null then
        return;
    end if;
    v_domains := coalesce(
        workspace.resolve_domains_for_oauth_subject(p_oauth_subject), array[]::text[]);

    -- Escape ILIKE metacharacters first: an unescaped % or _ would let a
    -- caller enumerate every page they can see.
    v_escaped := replace(replace(p_title_or_path, '\', '\\'), '%', '\%');
    v_escaped := replace(v_escaped, '_', '\_');
    v_pattern := '%' || v_escaped || '%';

    return query
    select m.id, m.source, m.external_id, m.title, m.body, m.distillation, m.url,
           m.author, m.tier, m.domains, m.review_status, m.metadata,
           m.source_created_at, m.indexed_at
    from (
        select d.id, d.source, d.external_id, d.title, d.body, d.distillation, d.url,
               d.author, d.tier, d.domains, d.review_status, d.metadata,
               d.source_created_at, d.indexed_at,
               case when lower(d.title) = lower(btrim(p_title_or_path)) then 0 else 1 end as rank_a,
               d.tier as rank_b
        from workspace.documents d
        where d.source = 'wiki'
          and d.deleted_at is null
          and d.review_status not in ('rejected', 'excluded')
          and d.domains && v_domains
          and (d.title ilike v_pattern or d.external_id ilike v_pattern)
        union all
        select p.id, 'page'::text, p.key, p.title, p.body, p.distillation, null::text,
               o.display_name, 4::smallint,
               case when p.owner_principal_id = v_principal then p.topics
                    else array(select t from unnest(p.topics) t
                               where t = any (p.share_topics) or t = any (v_domains)) end,
               p.status,
               jsonb_build_object('drawer', p.drawer, 'key', p.key, 'owner', o.handle),
               p.created_at, p.updated_at,
               case when lower(p.title) = lower(btrim(p_title_or_path))
                      or p.key = lower(btrim(p_title_or_path)) then 0 else 1 end,
               4::smallint
        from workspace.pages p
        join workspace.principals o on o.id = p.owner_principal_id
        where p.deleted_at is null
          and (p.title ilike v_pattern or p.key ilike v_pattern)
          and workspace._page_readable(p, v_domains, v_principal)
    ) m
    order by m.rank_a, m.rank_b, m.source_created_at desc nulls last
    limit 5;
end;
$$;

revoke all on function workspace.document_get(text, uuid) from public;
grant execute on function workspace.document_get(text, uuid) to kb_engine;
revoke all on function workspace.wiki_page_get(text, text) from public;
grant execute on function workspace.wiki_page_get(text, text) to kb_engine;

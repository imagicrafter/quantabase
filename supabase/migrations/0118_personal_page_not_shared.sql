-- 0118: a page filed under a Personal topic is read by its owner only.
--
-- A page built from source items shares by the topics its items carry. Filing the page under a Personal
-- topic did not change the items, so the page stayed readable by the holders of its other topics. Now the
-- one trigger that settles the share list (0117) gives a Personal page an EMPTY list, on every insert and
-- update. The list is recomputed on every write, so the page is shared again as soon as it is no longer
-- Personal. No access function changes. The page screen's "Who reads this" says so and offers no Share
-- via tag for such a page.

create or replace function workspace._pages_own_topic_fence()
returns trigger
language plpgsql
set search_path = workspace, pg_temp
as $$
declare
    v_drop text[];
begin
    if cardinality(new.share_topics) = 0 then
        return new;
    end if;
    -- A page filed under a Personal topic is read by its owner only: its share list is empty, whatever
    -- carried it before (a team topic, an own topic). Recomputed on every write, so it returns by itself
    -- when the page is no longer Personal.
    if workspace._topics_personal(new.topics) then
        new.share_topics := array[]::text[];
        return new;
    end if;
    v_drop := array(
        select t from unnest(new.share_topics) t
        where exists (select 1 from workspace.own_topics o where o.slug = t)
          and not workspace._own_topic_yes(new.hand_topics, new.id, t));
    if cardinality(v_drop) > 0 then
        new.share_topics := array(select t from unnest(new.share_topics) t where not (t = any (v_drop)) order by t);
        perform set_config('kbe.fence.p' || replace(new.id::text, '-', ''), array_to_string(v_drop, ','), true);
    end if;
    return new;
end;
$$;

create or replace function workspace.app_page_share_state(p_email text, p_page_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who  workspace.principals%rowtype := workspace._app_person(p_email);
    v_page workspace.pages%rowtype;
    v_ids  uuid[];
    v_live integer;
begin
    select * into v_page from workspace.pages p
    where p.id = p_page_id and p.owner_principal_id = v_who.id and p.deleted_at is null;
    if not found then
        return null;
    end if;
    v_ids := workspace._page_source_ids(v_page.sources);
    select count(*) into v_live from workspace.source_items i where i.id = any (v_ids) and i.deleted_at is null;
    return jsonb_build_object(
        'share_topics', to_jsonb(v_page.share_topics),
        'private', v_page.private,
        'personal', workspace._topics_personal(v_page.topics),
        'items', v_live,
        'via_tag', coalesce((
            select jsonb_agg(jsonb_build_object('topic', x.topic, 'at', x.at, 'by_owner', x.by_owner) order by x.topic)
            from (select a.topic, max(a.at) as at, bool_and(a.actor = v_page.owner_principal_id) as by_owner
                  from workspace.source_item_tag_audit a
                  where a.item_id = any (v_ids) and a.topic = any (v_page.share_topics)
                  group by a.topic) x), '[]'::jsonb),
        -- The page's sources, for "Remove source": live, gone, or someone else's.
        'sources', coalesce((
            select jsonb_agg(jsonb_build_object('item', e->>'item', 'source', coalesce(i.source, e->>'source'),
                       'source_id', coalesce(i.source_id, e->>'source_id'), 'topics', to_jsonb(coalesce(i.topics, array[]::text[])),
                       'state', case when i.id is null then 'gone' when i.owner_principal_id <> v_page.owner_principal_id then 'not yours'
                                     when i.deleted_at is not null then 'deleted' else 'live' end) order by n)
            from jsonb_array_elements(case when jsonb_typeof(v_page.sources) = 'array' then v_page.sources else '[]'::jsonb end)
                 with ordinality x(e, n)
            left join workspace.source_items i
              on i.id = case when e->>'item' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then (e->>'item')::uuid end
            where e ? 'item'), '[]'::jsonb),
        'only_you', to_jsonb(array(select t from unnest(v_page.topics) t
                                    where v_page.private or not (t = any (v_page.share_topics)) order by 1)),
        -- Only a topic tagging the page's items would really share: never
        -- for a page whose sources name an item that is gone.
        'can_share', to_jsonb(array(select t from unnest(v_page.topics) t
                                     where not v_page.private and not workspace._topics_personal(v_page.topics) and v_live > 0
                                       and not (t = any (v_page.share_topics))
                                       and t = any (workspace._page_share_topics_if(v_page.owner_principal_id, v_page.sources, false,
                                                                                     v_page.hand_topics, v_ids, t))
                                     order by 1)));
end;
$$;

-- Touch the Personal pages that still carry a share list once, so the trigger recomputes it.
do $$
declare
    v_n integer;
begin
    update workspace.pages p set share_topics = p.share_topics
    where p.deleted_at is null and cardinality(p.share_topics) > 0 and workspace._topics_personal(p.topics);
    get diagnostics v_n = row_count;
    raise notice '0118: % Personal page(s) no longer shared', v_n;
end $$;

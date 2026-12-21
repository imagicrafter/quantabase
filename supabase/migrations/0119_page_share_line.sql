-- 0119: what the page screen needs to say who reads a page in one true line, and a way to take a page out of an own topic.
--
--   app_page_share_state          also returns the owner's own topics the page is in (named, shared / waiting /
--                                 not shared, and the people each is shared with: the same people the owner
--                                 reads on Sharing), the own topics it may be put in, and whether the caller is
--                                 the Engine owner (the only one who moves a page out of a team topic). Team topics
--                                 carry no names. The "can share" list no longer holds own topics (they have a
--                                 yes, not a tag).
--   app_page_topic_out            the page's OWNER takes the page out of one of their own topics: its yes and its
--                                 membership go, the share stops by itself (the 0117 invariant), the sources keep
--                                 their tags, and the share log says page_out. No reading is widened.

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
        -- 0119: the owner's own topics this page is filed in, listed in or waiting in, with the people each is
        -- shared with (the people the owner already sees on Sharing). Team topics carry no names here.
        'own', coalesce((
            select jsonb_agg(jsonb_build_object(
                       'topic', o.slug, 'name', o.name,
                       'state', case when o.slug = any (v_page.share_topics) then 'shared'
                                     when exists (select 1 from workspace.own_topic_pages w
                                                  where w.page_id = v_page.id and w.topic = o.slug and w.how = 'waiting') then 'waiting'
                                     else 'not_shared' end,
                       'readers', coalesce((
                           select jsonb_agg(jsonb_build_object('id', q.id, 'name', q.display_name) order by lower(q.display_name), q.id)
                           from workspace.access_grants g join workspace.principals q on q.id = g.principal_id
                           where g.domain = o.slug and g.principal_id <> v_who.id), '[]'::jsonb))
                   order by lower(o.name), o.slug)
            from workspace.own_topics o
            where o.owner_principal_id = v_who.id
              and not exists (select 1 from workspace.topic_catalogue c where c.slug = o.slug and c.personal)
              and (o.slug = any (v_page.topics)
                   or exists (select 1 from workspace.own_topic_pages w where w.page_id = v_page.id and w.topic = o.slug))), '[]'::jsonb),
        -- The own topics the owner may put this page in: all of theirs that it is not in yet.
        'pick_own', case when v_page.private or workspace._topics_personal(v_page.topics) then '[]'::jsonb else coalesce((
            select jsonb_agg(jsonb_build_object('topic', o.slug, 'name', o.name) order by lower(o.name), o.slug)
            from workspace.own_topics o
            where o.owner_principal_id = v_who.id
              and not exists (select 1 from workspace.topic_catalogue c where c.slug = o.slug and c.personal)
              and not (o.slug = any (v_page.topics))
              and not exists (select 1 from workspace.own_topic_pages w where w.page_id = v_page.id and w.topic = o.slug)), '[]'::jsonb) end,
        -- Only the Engine owner moves a page out of a team topic (app_topic_page_move).
        'can_move_team', lower(btrim(coalesce(v_who.email, ''))) = workspace._engine_owner_email() and v_who.role = 'administrator',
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
                                       and not exists (select 1 from workspace.own_topics o where o.slug = t)
                                       and t = any (workspace._page_share_topics_if(v_page.owner_principal_id, v_page.sources, false,
                                                                                     v_page.hand_topics, v_ids, t))
                                     order by 1)));
end;
$$;

-- Take the page out of an own topic of the owner's.
create or replace function workspace.app_page_topic_out(p_email text, p_page_id uuid, p_topic text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who   workspace.principals%rowtype := workspace._own_person(p_email);
    v_t     workspace.own_topics%rowtype := workspace._own_topic_of(v_who.id, p_topic);
    v_page  workspace.pages%rowtype;
    v_was   boolean;
begin
    perform pg_advisory_xact_lock(hashtext('kbe_topic_create'));
    select * into v_page from workspace.pages p
    where p.id = p_page_id and p.owner_principal_id = v_who.id and p.deleted_at is null
    for update;
    if not found then
        raise exception 'you have no such page' using errcode = '22023';
    end if;
    v_was := v_t.slug = any (v_page.share_topics);
    delete from workspace.own_topic_pages w where w.topic = v_t.slug and w.page_id = v_page.id;
    if v_t.slug = any (v_page.topics) then
        perform set_config('kbe.hand_topics', 'on', true);
        perform workspace._topic_page_set(v_page.id, array_remove(v_page.topics, v_t.slug), v_who.id, true);
        perform set_config('kbe.hand_topics', '', true);
    end if;
    -- The list is settled again by the 0117 trigger: without the yes the topic is not on it.
    update workspace.pages p set share_topics = p.share_topics where p.id = v_page.id;
    if v_was then
        perform workspace._share_log_write('page_out', v_t.slug, null, v_page.id, v_who.id, null);
    end if;
    return jsonb_build_object('out', true, 'was_shared', v_was);
end;
$$;

revoke all on function workspace.app_page_topic_out(text, uuid, text) from public, anon, authenticated;
grant execute on function workspace.app_page_topic_out(text, uuid, text) to kb_engine;

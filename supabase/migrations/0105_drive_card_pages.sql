-- 0105_drive_card_pages.sql
--
-- A Drive FILE CARD (a file's name, folders, date and link, never its text)
-- is linked from the pages it belongs to. The curator matches the card to
-- pages by name, and a match must be unambiguous, so it needs the COMPLETE
-- list of the owner's pages on a few shelves: curator_candidates and
-- curator_page_index are ranked and capped, so a hidden second page would
-- turn a tie into a false "exactly one".
--
--   curator_drive_pages(item, emails, day)
--       the item OWNER's live pages on organisations, projects and deals; the
--       meetings dated on `day` or the day before; and the people pages that
--       hold one of `emails` (matching only; an address is never returned).
--       What matching needs, no page text:
--         id, key, drawer, title, aliases, organisation (the page's own
--         organisation field), topics, date (a meeting's day), is_person_org
--         and `reachable`: may this item write to the page? That is the
--         curator's own rule (_curator_reach: the page's topics are the
--         item's, or, for an automatically filed item, among them) and a
--         private file never reaches a page anyone else can read. A file's
--         name is therefore never written onto a page shared more widely
--         than the file. The page body is read afterwards, only for the
--         pages that matched, through curator_candidates.
--   Granted to kb_engine only, like curator_candidates.
--
-- An item the curator closed as "no change" while this function was missing
-- (curator_error 'needs database update 0105') goes back to the curator when
-- this migration is applied, so a Drive card never waits for a retry limit.

create or replace function workspace.curator_drive_pages(p_item_id uuid, p_emails text[], p_day date)
returns table (
    id           uuid,
    key          text,
    drawer       text,
    title        text,
    aliases      text[],
    organisation text,
    topics       text[],
    day          text,
    reachable    boolean
)
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
#variable_conflict use_column
declare
    v_owner   uuid;
    v_allowed text[];
    v_auto    boolean := workspace._curator_item_auto(p_item_id);
    v_private boolean := workspace._curator_item_private(p_item_id);
    v_emails  text[] := array(select distinct lower(btrim(e)) from unnest(coalesce(p_emails, array[]::text[])) e
                              where length(btrim(e)) > 0);
begin
    select sc.owner_id, sc.allowed into v_owner, v_allowed
    from workspace._curator_item_scope(p_item_id) sc;
    if v_owner is null then
        return;
    end if;

    return query
    select p.id, p.key, p.drawer, p.title, p.aliases,
           lower(nullif(btrim(p.fields->>'organisation'), '')) as organisation,
           p.topics,
           case when p.drawer = 'meetings' then left(p.fields->>'date', 10) end as day,
           workspace._curator_reach(p.topics, v_allowed, v_auto)
               and (not v_private or workspace._page_owner_only(p.share_topics, p.private)) as reachable
    from workspace.pages p
    where p.owner_principal_id = v_owner
      and p.deleted_at is null
      and (p.drawer in ('organisations', 'projects', 'deals')
           or (p.drawer = 'meetings' and p_day is not null
               and left(p.fields->>'date', 10) in (to_char(p_day, 'YYYY-MM-DD'), to_char(p_day - 1, 'YYYY-MM-DD')))
           or (p.drawer = 'people' and cardinality(v_emails) > 0 and workspace._page_identities(p.fields) && v_emails));
end;
$$;

revoke all on function workspace.curator_drive_pages(uuid, text[], date) from public;
revoke all on function workspace.curator_drive_pages(uuid, text[], date) from anon, authenticated;
grant execute on function workspace.curator_drive_pages(uuid, text[], date) to kb_engine;

-- Cards the curator set aside for want of this function go back in the queue.
update workspace.source_items s
   set curated_at = null, curator_outcome = null, curator_error = null,
       curator_attempts = 0, curator_claimed_until = null
 where s.source = 'drive'
   and s.curator_error = 'needs database update 0105'
   and s.deleted_at is null;

-- ROLLBACK
-- drop function if exists workspace.curator_drive_pages(uuid, text[], date);

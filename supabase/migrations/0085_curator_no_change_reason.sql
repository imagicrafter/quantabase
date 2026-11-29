-- 0085_curator_no_change_reason.sql
--
-- A "no change" item keeps its reason.
--
-- Before: curator_item_done (0053) stored p_error only for 'failed' and
-- cleared curator_error for every other outcome. When the curator's
-- narrative check leaves out everything an item would have written (a
-- dated heading, dated entries, the Engine's own updates list), the item
-- ends as 'no_change' and its reason was lost.
--
-- Now: p_error is stored (at most 500 characters) for 'no_change' as well
-- as 'failed'; it is cleared for 'applied', 'queued' and 'mixed' as before.
-- Owner discards (0054) already write a reason on a 'no_change' item.
--
-- Every reader of curator_error filters on curator_outcome = 'failed'
-- (the Indexing failed list and items_failed count, 0066; the items_failed
-- ticket, 0084), so a no_change reason never looks like a failure or
-- raises a ticket. Safe to apply twice.

create or replace function workspace.curator_item_done(
    p_item_id uuid,
    p_outcome text,
    p_pages   uuid[],
    p_error   text default null
)
returns void
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
begin
    if p_outcome not in ('applied', 'queued', 'mixed', 'no_change', 'failed') then
        raise exception 'unknown outcome' using errcode = '22023';
    end if;
    update workspace.source_items s
       set curated_at = case when p_outcome = 'failed' then s.curated_at else now() end,
           curator_outcome = p_outcome,
           curated_pages = array(select distinct u from unnest(
               s.curated_pages || coalesce(p_pages, array[]::uuid[])) u where u is not null),
           curator_error = case when p_outcome in ('failed', 'no_change') then left(p_error, 500) else null end,
           curator_claimed_until = null
     where s.id = p_item_id;
end;
$$;

revoke all on function workspace.curator_item_done(uuid, text, uuid[], text) from public;
revoke all on function workspace.curator_item_done(uuid, text, uuid[], text) from anon, authenticated;
grant execute on function workspace.curator_item_done(uuid, text, uuid[], text) to kb_engine;

-- ROLLBACK
-- create or replace function workspace.curator_item_done(
--     p_item_id uuid, p_outcome text, p_pages uuid[], p_error text default null)
-- returns void language plpgsql volatile security definer
-- set search_path = workspace, pg_temp
-- as $$
-- begin
--     if p_outcome not in ('applied', 'queued', 'mixed', 'no_change', 'failed') then
--         raise exception 'unknown outcome' using errcode = '22023';
--     end if;
--     update workspace.source_items s
--        set curated_at = case when p_outcome = 'failed' then s.curated_at else now() end,
--            curator_outcome = p_outcome,
--            curated_pages = array(select distinct u from unnest(
--                s.curated_pages || coalesce(p_pages, array[]::uuid[])) u where u is not null),
--            curator_error = case when p_outcome = 'failed' then left(p_error, 500) else null end,
--            curator_claimed_until = null
--      where s.id = p_item_id;
-- end;
-- $$;

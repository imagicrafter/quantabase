-- 0100_curator_item_rules.sql -- Phase 0, slice 6b: the curator reads page
-- rules by item.
--
-- The curator holds an item, not its owner's principal id. 0099 had it read
-- rules by owner id and use up a rule by rule id alone; both now take the
-- item, and the database finds the owner, so one owner's item can never
-- reach, or use up, another owner's rules.
--
--   curator_page_rules(item)            the item owner's rules
--   curator_rule_hold_once(item, rule)  true the first time only, and only
--                                       for a rule of the item's owner

drop function if exists workspace.curator_page_rules(uuid);
drop function if exists workspace.curator_rule_hold_once(uuid);

create or replace function workspace.curator_page_rules(p_item_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$
    select coalesce(jsonb_agg(jsonb_build_object(
               'id', r.id, 'drawer', r.drawer, 'rule', r.rule, 'held', r.held_at is not null)
           order by r.created_at, r.id), '[]'::jsonb)
    from workspace.owner_page_rules r
    join workspace.source_items s on s.owner_principal_id = r.owner_principal_id
    where s.id = p_item_id;
$$;

create or replace function workspace.curator_rule_hold_once(p_item_id uuid, p_rule_id uuid)
returns boolean
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
begin
    update workspace.owner_page_rules r set held_at = now()
      from workspace.source_items s
     where r.id = p_rule_id
       and r.held_at is null
       and s.id = p_item_id
       and s.owner_principal_id = r.owner_principal_id;
    return found;
end;
$$;

revoke all on function workspace.curator_page_rules(uuid) from public, anon, authenticated;
grant execute on function workspace.curator_page_rules(uuid) to kb_engine;
revoke all on function workspace.curator_rule_hold_once(uuid, uuid) from public, anon, authenticated;
grant execute on function workspace.curator_rule_hold_once(uuid, uuid) to kb_engine;

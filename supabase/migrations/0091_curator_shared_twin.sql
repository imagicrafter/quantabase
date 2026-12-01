-- 0091: a private item never makes a private twin of a shared page.
--
-- A private item (metadata.private: a private source rule kept it) cannot
-- see pages other people can read (0089: candidates, index and name match
-- leave them out). So when it is about an organisation, person or deal that
-- already has a shared page, the curator did not know the page existed and
-- proposed a new one with the same key or name: a private duplicate that
-- the owner then sees next to the shared page.
--
-- curator_shared_twin answers one question before the curator makes a new
-- page from such an item: does the owner already have a live page in this
-- drawer, that others can read, with this key or this name? It says only
-- which kind of match it found ('key', 'name' or null), never a page id,
-- key, title or text, so the private item still reaches nothing on that
-- page.
--   'key'   the same key, or the key among the page's known addresses or
--           domains: the curator writes nothing there and makes no twin
--   'name'  only the title or an alias matches: the curator does not drop
--           the page silently, it waits for the owner's yes
-- p_strong: the drawer is keyed by an email or a domain and the key is a
-- real one (not a fallback slug). Then only the key and the known
-- addresses count: "Sam Lee <sam@other.example>" is not "Sam Lee
-- <sam@acme.example>". For an item that is not private it is always null:
-- such an item sees the shared pages itself.
--
-- New function only; nothing earlier is redefined. A deleted or missing
-- item answers null.

drop function if exists workspace.curator_shared_twin(uuid, text, text, text);

create or replace function workspace.curator_shared_twin(
    p_item_id uuid,
    p_drawer  text,
    p_key     text,
    p_title   text,
    p_strong  boolean
)
returns text
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_owner uuid;
    v_key   text := lower(btrim(coalesce(p_key, '')));
    v_name  text := workspace._name_norm(p_title);
begin
    if not workspace._curator_item_private(p_item_id) then
        return null;
    end if;
    begin
        select sc.owner_id into v_owner from workspace._curator_item_scope(p_item_id) sc;
    exception
        when sqlstate '22023' or sqlstate '42501' then
            return null;
    end;
    if v_owner is null then
        return null;
    end if;
    if v_key <> '' and exists (
        select 1 from workspace.pages p
        where p.owner_principal_id = v_owner
          and p.deleted_at is null
          and p.drawer = p_drawer
          and not workspace._page_owner_only(p.topics, p.private)
          and (p.key = v_key or workspace._page_identities(p.fields) && array[v_key])) then
        return 'key';
    end if;
    if p_strong and v_key <> '' then
        return null;
    end if;
    if v_name <> '' and exists (
        select 1 from workspace.pages p
        where p.owner_principal_id = v_owner
          and p.deleted_at is null
          and p.drawer = p_drawer
          and not workspace._page_owner_only(p.topics, p.private)
          and workspace._page_names(p.title, p.aliases, p.key) && array[v_name]) then
        return 'name';
    end if;
    return null;
end;
$$;

comment on function workspace.curator_shared_twin(uuid, text, text, text, boolean) is
    'For a private item''s new page: ''key'' or ''name'' when a page others can read matches it (same drawer), else null. Never a page id or text (0091).';

revoke all on function workspace.curator_shared_twin(uuid, text, text, text, boolean) from public;
revoke all on function workspace.curator_shared_twin(uuid, text, text, text, boolean) from anon, authenticated;
grant execute on function workspace.curator_shared_twin(uuid, text, text, text, boolean) to kb_engine;

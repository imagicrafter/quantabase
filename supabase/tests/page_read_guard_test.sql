-- page_read_guard_test.sql -- a static check of the final schema (0089):
-- every page read for another person goes through _page_readable, which
-- applies the private flag and (0093) the share list. Fails when a function calls _page_visible
-- directly, or reads the pages table (qualified or not, quoted or not, in
-- FROM or JOIN) and tests topics (&& or = any on topics, a granted or held
-- list, resolve_domains) without calling _page_readable. A function that
-- reads only the caller's or the owner's OWN pages goes on the allowlist
-- below, by name, with the reason. Run by apply_local.sh as a superuser;
-- reads pg_proc only.

-- The functions the guard flags: the one place the rule is written.
create or replace function pg_temp.page_read_flags(p_allow text[])
returns text[]
language sql
stable
as $$
    select array(
        select p.proname::text from pg_proc p
        where p.pronamespace = 'workspace'::regnamespace
          and p.proname <> all (p_allow)
          and (
              -- 1. _page_visible is called only inside _page_readable.
              (p.prosrc ~ '_page_visible\s*\(' and p.proname not in ('_page_visible', '_page_readable'))
              -- 2. Reads pages and tests topics without _page_readable.
              or (p.prosrc ~* '(from|join)\s+("?[a-z_]+"?\.)?"?pages"?(\s|$|\))'
                  and p.prosrc ~* 'topics\s*&&|&&\s*[a-z_.]*topics|any\s*\(\s*[a-z_]+\.(share_)?topics|_page_visible\s*\(|_granted|_held|resolve_domains'
                  and p.prosrc !~ '_page_readable\s*\(')
          )
        order by 1);
$$;

-- The guard catches each way round it (made and rolled back here).
begin;
create function workspace.zz_a(p_principal uuid, p_granted text[]) returns setof uuid language sql stable as $f$
  select p.id from workspace.principals o join workspace.pages p on p.owner_principal_id = o.id where p.topics && p_granted; $f$;
create function workspace.zz_b(p_principal uuid, p_granted text[]) returns setof uuid language sql stable set search_path = workspace as $f$
  select p.id from pages p where p.topics && p_granted; $f$;
create function workspace.zz_c(p_principal uuid, v_held text[]) returns setof uuid language sql stable as $f$
  select p.id from workspace.pages p where p.topics && v_held; $f$;
create function workspace.zz_d(p_principal uuid, p_granted text[]) returns setof uuid language sql stable as $f$
  select p.id from workspace."pages" p where p.topics && p_granted; $f$;
create function workspace.zz_e(p_principal uuid, p_granted text[]) returns setof uuid language sql stable as $f$
  select p.id from workspace.pages p where workspace._page_visible(p.owner_principal_id, p.topics, p_granted, p_principal); $f$;
create function workspace.zz_f(p_principal uuid, p_topic text) returns setof uuid language sql stable as $f$
  select p.id from workspace.pages p where p_topic = any (p.topics); $f$;
create function workspace.zz_g(p_principal uuid, p_granted text[]) returns setof uuid language sql stable as $f$
  select p.id from workspace.pages p where p.share_topics && p_granted; $f$;
create function workspace.zz_ok(p_principal uuid, p_granted text[]) returns setof uuid language sql stable as $f$
  select p.id from workspace.pages p where workspace._page_readable(p, p_granted, p_principal); $f$;
do $$
declare
    v_flags text[] := pg_temp.page_read_flags(array[]::text[]);
begin
    assert array['zz_a', 'zz_b', 'zz_c', 'zz_d', 'zz_e', 'zz_f', 'zz_g'] <@ v_flags,
        format('the guard catches join, unqualified, held, quoted, direct, = any and share-list reads: %s', v_flags);
    assert not 'zz_ok' = any (v_flags), 'a reader through _page_readable passes';
end $$;
rollback;

do $$
declare
    v_bad text[] := pg_temp.page_read_flags(array[
        -- Own pages only (owner_principal_id = the signed-in person, or the Engine owner):
        'app_drawer_pages',         -- the caller's own pages in one drawer (0058)
        'app_page_restore',         -- restores one of the caller's own pages (0086)
        'app_source_rules_get',     -- the caller's own rules; counts the caller's own pages (0063)
        'app_topic_catalogue',      -- the Engine owner's own pages (0089)
        'app_topic_pages',          -- the Engine owner's own pages (0089)
        'curator_topic_catalogue',  -- the Engine owner's own pages, for the filing prompt (0089)
        'curator_topic_corpus',     -- the Engine owner's own business pages, for the taxonomy prompt (0090)
        'curator_topic_create',     -- files the Engine owner's own untopiced pages under a new topic (0090)
        '_topic_remove',            -- changes the Engine owner's own pages (0089)
        '_admin_do_topic_merge',    -- previews and moves the Engine owner's own pages (0089)
        'app_page_share_preview',   -- what tagging the caller's own page's items would share (0093)
        '_page_share_others',       -- the owner's own other pages a Share via tag would share (0093)
        'app_page_share_state',     -- the share list of the caller's own page (0093)
        'app_page_share_via_tag',   -- tags the sources of the caller's own page (0093)
        'app_my_topics',            -- counts the caller's own pages in the caller's own topics (0113)
        'app_my_topic_remove_preview', -- counts of what removing the caller's own topic would change (0113)
        'app_my_topic_remove_apply',   -- takes the caller's own topic off the pages that carry it (0113)
        '_find_pages',                 -- the owner's own pages a find may read for the owner's own topic (0117)
        '_own_pages_check',            -- the caller's own pages a bulk put-in-topic would share or refuse (0117)
        'app_my_topic_pages_apply',    -- puts the caller's own pages in the caller's own topic (0117)
        'app_page_topic_out',          -- takes the caller's own page out of the caller's own topic (0119)
        'app_my_topic_find_state',     -- the caller's own pages a find suggested for the caller's own topic (0117)
        -- No page is returned:
        '_tickets_sync'             -- counts reviews and items for ticket text (0084)
    ]);
begin
    assert cardinality(v_bad) = 0,
        format('read pages through _page_readable(page row, granted, principal), or allowlist an owner-only reader with its reason: %s', v_bad);
end $$;

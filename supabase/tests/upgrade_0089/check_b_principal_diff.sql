-- After 0089 (applied twice): for every principal, the topics they hold and
-- the pages they can read are exactly what they were. The page built from a
-- private item is now private. Then, with curator-made and personal topics
-- in use and the private page filed into a shared topic, nobody but the
-- owner gains any page.
insert into public.dz_snap
select 'after', p.handle, workspace._resolve_domains_for_principal(p),
  array(select pg.key from workspace.pages pg
        where workspace._page_visible(pg.owner_principal_id,
                  case when pg.private then array[]::text[] else pg.topics end,
                  workspace._resolve_domains_for_principal(p), p.id)
        order by 1)
from workspace.principals p where p.handle like 'dz-%';
do $$
declare r record;
begin
    for r in select a.who, a.domains as d0, b.domains as d1, a.pages as p0, b.pages as p1
             from public.dz_snap a join public.dz_snap b on a.who = b.who and a.phase = 'before' and b.phase = 'after'
    loop
        assert r.d0 = r.d1, format('%s: topics changed %s -> %s', r.who, r.d0, r.d1);
        assert r.p0 = r.p1, format('%s: pages changed %s -> %s', r.who, r.p0, r.p1);
    end loop;
    assert (select private from workspace.pages where key = 'dz-own-private'), 'page from a private item is private';
    -- Use the new topics: file the private page into a shared topic, make a curator topic and a personal page.
    perform workspace.curator_page_file((select id from workspace.pages where key = 'dz-own-private'), array['dz-biz'], 'none');
    insert into workspace.domains (domain, label, sensitive) values ('dz-curated', 'Curated', true);
    insert into workspace.topic_catalogue (slug, name, created_by) values ('dz-curated', 'Curated', 'curator');
    update workspace.pages set topics = array['dz-curated'] where key = 'dz-own-none';
    perform workspace._topic_personal_default();
    update workspace.pages set topics = array['personal'] where key = 'dz-adm-none';
end $$;
insert into public.dz_snap
select 'used', p.handle, workspace._resolve_domains_for_principal(p),
  array(select pg.key from workspace.pages pg
        where workspace._page_visible(pg.owner_principal_id,
                  case when pg.private then array[]::text[] else pg.topics end,
                  workspace._resolve_domains_for_principal(p), p.id)
        order by 1)
from workspace.principals p where p.handle like 'dz-%';
select a.who, b.domains as holds_now,
       array(select unnest(b.pages) except select unnest(a.pages) order by 1) as pages_gained,
       array(select unnest(a.pages) except select unnest(b.pages) order by 1) as pages_lost
from public.dz_snap a join public.dz_snap b on a.who = b.who and a.phase = 'before' and b.phase = 'used' order by 1;
do $$
declare r record;
begin
    for r in select a.who, array(select unnest(b.pages) except select unnest(a.pages)) as gained
             from public.dz_snap a join public.dz_snap b on a.who = b.who and a.phase = 'before' and b.phase = 'used'
    loop
        assert cardinality(r.gained) = 0, format('%s gained %s', r.who, r.gained);
    end loop;
end $$;
drop table public.dz_snap;

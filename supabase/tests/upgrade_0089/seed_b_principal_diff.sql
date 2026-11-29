-- The per-principal before/after diff (from the PR #84 review). Fiction only.
insert into workspace.domains (domain, label, sensitive) values
  ('dz-biz','Biz',false),('dz-money','Money',true),('dz-team','Team',true) on conflict do nothing;
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
  ('dz-own','Owner','administrator','own@dz.example',true,'sub-dz-own','tok-dz-own'),
  ('dz-adm','Admin2','administrator','adm@dz.example',true,'sub-dz-adm','tok-dz-adm'),
  ('dz-rg','ReaderG','reader','rg@dz.example',true,'sub-dz-rg','tok-dz-rg'),
  ('dz-rn','ReaderN','reader','rn@dz.example',true,'sub-dz-rn','tok-dz-rn'),
  ('dz-off','Inactive','administrator','off@dz.example',false,'sub-dz-off','tok-dz-off');
insert into workspace.access_grants (principal_id, domain) select id,'dz-team' from workspace.principals where handle in ('dz-rg','dz-adm');
insert into workspace.access_grants (principal_id, domain) select id,'dz-money' from workspace.principals where handle='dz-adm';
delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true,'{"engine":{"owner":{"email":"own@dz.example"}}}');
insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash)
select p.id, 'notes', p.handle||'-'||t.k, p.handle||' '||t.k, t.tp, 'b', 'h'
from workspace.principals p, (values ('none','{}'::text[]),('biz','{dz-biz}'),('money','{dz-money}'),('team','{dz-team}')) t(k,tp)
where p.handle in ('dz-own','dz-adm','dz-off');
-- A private item and a page built from it (owner-only, no topics yet).
insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash, metadata)
select id, 'gmail', 'dz-priv', 1, 'Private', 'x', '{}', 'h-dz-priv', '{"private": true}' from workspace.principals where handle = 'dz-own';
insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
select p.id, 'notes', 'dz-own-private', 'Private page', '{}', 'b', 'h',
       jsonb_build_array(jsonb_build_object('item', (select id::text from workspace.source_items where source_id = 'dz-priv')))
from workspace.principals p where p.handle = 'dz-own';
-- Who sees what before 0089.
create table public.dz_snap (phase text, who text, domains text[], pages text[]);
insert into public.dz_snap
select 'before', p.handle, workspace._resolve_domains_for_principal(p),
  array(select pg.key from workspace.pages pg
        where workspace._page_visible(pg.owner_principal_id, pg.topics, workspace._resolve_domains_for_principal(p), p.id)
        order by 1)
from workspace.principals p where p.handle like 'dz-%';

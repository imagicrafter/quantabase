-- Before 0093: pages as a live Engine has them. Ann owns them; Rita is
-- granted Team. Fiction only.
insert into workspace.domains (domain, label, sensitive) values ('ug-team', 'Team', true) on conflict (domain) do nothing;
insert into workspace.topic_catalogue (slug, name, description, created_by) values ('ug-team', 'Team', 'Team.', 'owner')
on conflict (slug) do nothing;
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('ug-ann',  'Ann',  'administrator', 'ann@ug.example',  true, 'sub-ug-ann',  'tok-ug-ann'),
    ('ug-rita', 'Rita', 'reader',        'rita@ug.example', true, 'sub-ug-rita', 'tok-ug-rita');
insert into workspace.access_grants (principal_id, domain)
select id, 'ug-team' from workspace.principals where handle in ('ug-ann', 'ug-rita');
delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"ann@ug.example"}}}');
insert into workspace.source_items (id, owner_principal_id, source, source_id, version, title, body, topics, content_hash, auto_topics, auto_personal, auto_filed_at)
select x.id::uuid, (select id from workspace.principals where handle = 'ug-ann'), 'gmail', x.sid, 1, x.sid, 'x', x.rule, 'h-' || x.sid,
       x.auto, x.mode, case when x.mode is null then null else now() end
from (values ('00000000-0000-4000-8000-0000000000c1', 'ug-rule', array['ug-team'], array[]::text[], null),
             ('00000000-0000-4000-8000-0000000000c2', 'ug-auto', array[]::text[], array['ug-team'], 'none')) x(id, sid, rule, auto, mode);
insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources)
select (select id from workspace.principals where handle = 'ug-ann'), 'organisations', x.k, x.k, array['ug-team'], '# ' || x.k, 'h-' || x.k, x.src::jsonb
from (values ('tagged.example', '[{"item": "00000000-0000-4000-8000-0000000000c1"}]'),
             ('auto.example',   '[{"item": "00000000-0000-4000-8000-0000000000c2"}]'),
             ('hand.example',   '[]'),
             -- restored from a backup without its items: the item is gone
             ('restored.example', '[{"item": "00000000-0000-4000-8000-0000000000c9"}]')) x(k, src);
-- A page with no sources that the filer already filed (an auto-filed hand note).
insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources, topics_filed_at)
values ((select id from workspace.principals where handle = 'ug-ann'), 'organisations', 'filed-hand.example', 'Filed hand',
        array['ug-team'], '# Filed hand', 'h-filed-hand', '[]'::jsonb, now());

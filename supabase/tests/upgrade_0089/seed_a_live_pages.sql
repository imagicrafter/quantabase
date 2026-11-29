-- An Engine before 0089: config topics, an owner and a reader, owner-only
-- pages ('{}') and one page in a shared topic. Fiction only.
insert into workspace.domains (domain, label, sensitive) values
    ('ug-clients', 'Clients', false), ('ug-money', 'Money', true);
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('ug-ann', 'Ann Quill', 'administrator', 'ann@quillhaven.example', true, 'sub-ug-ann', 'tok-ug-ann'),
    ('ug-rita', 'Rita Fenn', 'reader', 'rita@tallowmere.example', true, 'sub-ug-rita', 'tok-ug-rita');
insert into workspace.access_grants (principal_id, domain)
select id, 'ug-clients' from workspace.principals where handle = 'ug-rita';
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"ann@quillhaven.example"}}}')
on conflict (id) do update set config = excluded.config;
insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash, metadata)
select id, 'gmail', 'ug-1', 1, 'Hello', 'x', '{}', 'h-ug-1', '{}' from workspace.principals where handle = 'ug-ann';
do $$
declare v uuid := (select id from workspace.source_items where source_id = 'ug-1');
begin
    perform workspace.curator_page_save(v, jsonb_build_object('drawer', 'organisations', 'key', 'old.example',
        'title', 'Old Corp', 'topics', '[]'::jsonb, 'body', '# Old Corp'), null);
    perform workspace.curator_page_save(v, jsonb_build_object('drawer', 'organisations', 'key', 'fern.example',
        'title', 'Fern Ltd', 'topics', '[]'::jsonb, 'body', '# Fern Ltd'), null);
end $$;
update workspace.pages set summary_queued_at = null;
create table public.ug_before as select id, topics, body, content_hash, updated_at from workspace.pages;

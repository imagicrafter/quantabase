-- An Engine at 0089 where the rc.12 bug left pages filed with no topic: the
-- first two askers of a new topic, a page the model filed under nothing, a
-- page the owner moved out of a topic, a refused page (another page on its
-- key), another person's page and a deleted page. Fiction only.
insert into workspace.domains (domain, label, sensitive) values ('uf-clients', 'Clients', false);
insert into workspace.topic_catalogue (slug, name, created_by) values ('uf-clients', 'Clients', 'owner')
on conflict (slug) do nothing;
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('uf-ann', 'Ann Quill', 'administrator', 'ann@quillhaven.example', true, 'sub-uf-ann', 'tok-uf-ann'),
    ('uf-rita', 'Rita Fenn', 'reader', 'rita@tallowmere.example', true, 'sub-uf-rita', 'tok-uf-rita');
insert into workspace.access_grants (principal_id, domain)
select id, 'uf-clients' from workspace.principals where handle = 'uf-rita';
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"ann@quillhaven.example"}}}')
on conflict (id) do update set config = excluded.config;
insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash, metadata)
select id, 'gmail', 'uf-1', 1, 'Hello', 'x', '{}', 'h-uf-1', '{}' from workspace.principals where handle = 'uf-ann';
do $$
declare
    v uuid := (select id from workspace.source_items where source_id = 'uf-1');
    k text;
begin
    foreach k in array array['ask-one.example', 'ask-two.example', 'ask-three.example', 'none.example',
                             'moved.example', 'dup.example', 'gone.example'] loop
        perform workspace.curator_page_save(v, jsonb_build_object('drawer', 'organisations', 'key', k,
            'title', initcap(split_part(k, '.', 1)), 'topics', '[]'::jsonb, 'body', '# ' || k), null);
    end loop;
    -- The bug: three asks make the topic; the first two are filed with none.
    foreach k in array array['ask-one.example', 'ask-two.example', 'ask-three.example'] loop
        perform workspace.curator_page_file((select id from workspace.pages where key = k), array[]::text[], 'none',
                                            '{"name":"Kiln Repairs"}');
    end loop;
    perform workspace.curator_page_file((select id from workspace.pages where key = 'none.example'), array[]::text[], 'none');
    -- The owner moved a page out of its topic.
    perform workspace.curator_page_file((select id from workspace.pages where key = 'moved.example'), array['uf-clients'], 'none');
    perform workspace.app_topic_page_move('ann@quillhaven.example', (select id from workspace.pages where key = 'moved.example'),
                                          'uf-clients', null);
    -- A refusal: another page on the same key already in the topic.
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash)
    select owner_principal_id, drawer, key, title, array['uf-clients'], body, content_hash || '-2'
    from workspace.pages where key = 'dup.example';
    perform workspace.curator_page_file((select id from workspace.pages where key = 'dup.example' and topics = '{}'),
                                        array['uf-clients'], 'none');
    update workspace.pages set deleted_at = now(), topics_filed_at = now() where key = 'gone.example';
    -- A page whose topic the owner deleted, with its history since pruned
    -- (review N4): it must not look like a page that never had a topic.
    insert into workspace.domains (domain, label, sensitive) values ('uf-tmp', 'Temp', false);
    insert into workspace.topic_catalogue (slug, name, created_by) values ('uf-tmp', 'Temp', 'owner');
    perform workspace.curator_page_save(v, jsonb_build_object('drawer', 'organisations', 'key', 'emptied.example',
        'title', 'Emptied', 'topics', '[]'::jsonb, 'body', '# emptied'), null);
    perform workspace.curator_page_file((select id from workspace.pages where key = 'emptied.example'), array['uf-tmp'], 'none');
    perform workspace.app_topic_delete('ann@quillhaven.example', 'uf-tmp');
    delete from workspace.page_history where page_id = (select id from workspace.pages where key = 'emptied.example');
    -- (one transaction: the delete happened an hour after the other filings)
    update workspace.topic_corrections set made_at = now() + interval '1 hour' where kind = 'delete';
    update workspace.pages set topics_filed_at = now() + interval '1 hour' where key = 'emptied.example';
end $$;
-- Another person's page, filed with no topic.
insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, topics_filed_at)
select id, 'organisations', 'rita.example', 'Rita Page', '{}', '# Rita', 'h-rita', now()
from workspace.principals where handle = 'uf-rita';
update workspace.pages set summary_queued_at = null;
create table public.uf_before as select id, key, topics, body, content_hash, updated_at, private, topics_filed_at from workspace.pages;
create table public.uf_seen as
select p.handle, array(select pg.key from workspace.pages pg
        where workspace._page_visible(pg.owner_principal_id, case when pg.private then array[]::text[] else pg.topics end,
                                      workspace._resolve_domains_for_principal(p), p.id) order by 1) as pages
from workspace.principals p where p.handle like 'uf-%';
do $$
begin
    assert (select count(*) from workspace.pages where key in ('ask-one.example', 'ask-two.example')
            and topics = '{}' and topics_filed_at is not null) = 2, 'seed: the rc.12 bug left the first two askers filed with no topic';
end $$;

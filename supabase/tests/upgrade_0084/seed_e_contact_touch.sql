-- Scenario E (0086): a person page and a closed mail item made before 0086.
insert into workspace.principals
    (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('up-ct', 'Ann', 'reader', 'up-ct@quillhaven.example', true, 'sub-up-ct', 'tok-up-ct');
insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash,
                                    metadata, source_created_at)
values ((select id from workspace.principals where handle = 'up-ct'), 'gmail', 'up-ct-1', 1, 'Thanks', 'x', array[]::text[], 'up-ct-h1',
        jsonb_build_object('provider', jsonb_build_object('from', jsonb_build_array('ines@tallowmere.example'))),
        '2026-11-20T10:00:00Z');
select workspace.curator_page_save((select id from workspace.source_items where source_id = 'up-ct-1'), jsonb_build_object(
    'drawer', 'people', 'key', 'ines@tallowmere.example', 'title', 'Ines Calder', 'topics', '[]'::jsonb,
    'fields', jsonb_build_object('last_contact', '2026-09-01'), 'body', E'# Ines Calder\n'), null);
select workspace.curator_item_done((select id from workspace.source_items where source_id = 'up-ct-1'), 'no_change', array[]::uuid[]);
-- What 0086's one-time hash rewrite must leave alone (read back by the check).
create table public.up_ct_before as
select p.id, p.content_hash, p.updated_at, p.summary_queued_at,
       (select count(*) from workspace.page_history h where h.page_id = p.id) as versions
from workspace.pages p where p.key = 'ines@tallowmere.example';

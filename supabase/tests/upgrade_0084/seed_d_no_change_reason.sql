-- Scenario D (0085): before 0085 a no change item loses its reason.
insert into workspace.principals
    (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('up-nc', 'Ann', 'reader', 'up-nc@example.com', true, 'sub-up-nc', 'tok-up-nc');
insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash)
values ((select id from workspace.principals where handle = 'up-nc'), 'drive', 'up-nc-1', 1, 'Old', 'x', array[]::text[], 'up-nc-h1'),
       ((select id from workspace.principals where handle = 'up-nc'), 'drive', 'up-nc-2', 1, 'New', 'y', array[]::text[], 'up-nc-h2');
select workspace.curator_item_done((select id from workspace.source_items where source_id = 'up-nc-1'), 'no_change', array[]::uuid[], 'old reason');
do $$
begin
    assert (select curator_error is null from workspace.source_items where source_id = 'up-nc-1'), 'before 0085 the reason is dropped';
end $$;

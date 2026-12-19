-- engine_layout_test.sql -- checks for migration 0106 (the owner's layout).
-- Run by apply_local.sh as a superuser. One transaction, rolled back.
-- Fiction only: .example domains, invented names.

begin;

insert into workspace.domains (domain, label, sensitive) values ('el-clients', 'Clients', false)
on conflict (domain) do nothing;

insert into workspace.principals
    (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('el-own', 'Ona Owner',  'administrator', 'ona@quillhaven.example', true, 'sub-el-own', 'tok-el-own'),
    ('el-adm', 'Adi Admin',  'administrator', 'adi@quillhaven.example', true, 'sub-el-adm', 'tok-el-adm'),
    ('el-rdr', 'Rey Reader', 'reader',        'rey@quillhaven.example', true, 'sub-el-rdr', 'tok-el-rdr');

insert into workspace.access_grants (principal_id, domain)
select p.id, 'el-clients' from workspace.principals p where p.handle in ('el-own', 'el-adm');

-- 1. Before any save: version 0, an empty overlay, the chosen templates.
do $$
declare
    v_get jsonb := workspace.engine_layout_get();
begin
    assert workspace._engine_owner_email() is not null, 'there is an owner';
    assert (v_get->>'version')::integer = 0, 'no versions yet';
    assert v_get->'overlay' = '{}'::jsonb, 'empty overlay';
    assert v_get->'templates' = to_jsonb(workspace.engine_templates_get()), 'the same templates as engine_templates_get';
    assert v_get->>'house_style' = '', 'no house style';
end $$;

-- Who is the owner here: the principal whose email is the owner email.
create or replace function pg_temp.owner_email() returns text language sql as $$ select workspace._engine_owner_email() $$;

do $$
declare
    v_owner text := pg_temp.owner_email();
    v_other text := (select email from workspace.principals where role = 'administrator' and lower(email) <> lower(v_owner) order by email limit 1);
    v_a     jsonb := '{"shelves":[{"id":"risk","label":"Risks","fields":[{"name":"owner","kind":"text"}],"sections":["Summary"],"list_views":[]}]}';
    v_b     jsonb := '{"shelves":[{"id":"risk","label":"Risks","fields":[{"name":"owner","kind":"text"},{"name":"impact","kind":"text"}],"sections":["Summary"],"list_views":[]}]}';
    v_res   jsonb;
    v_err   text;
    v_seed  uuid;
    v_p     uuid;
begin
    assert v_other is not null, 'a second administrator exists';

    -- 2. Owner only: an administrator who is not the owner and a reader are refused.
    begin
        perform workspace.app_layout_apply(v_other, v_a, null, 0, 'x');
        assert false, 'a non-owner administrator must be refused';
    exception when others then
        assert sqlstate = '42501', format('non-owner: %s %s', sqlstate, sqlerrm);
    end;
    begin
        perform workspace.app_layout_apply('rey@quillhaven.example', v_a, null, 0, 'x');
        assert false, 'a reader must be refused';
    exception when others then
        assert sqlstate = '42501', format('reader: %s %s', sqlstate, sqlerrm);
    end;
    -- ...but an administrator can read it, a reader cannot.
    assert (workspace.app_layout_get(v_other)->>'version')::integer = 0, 'an administrator reads';
    assert (workspace.app_layout_get(v_other)->>'is_owner')::boolean = false, 'and is not the owner';
    begin
        perform workspace.app_layout_get('rey@quillhaven.example');
        assert false, 'a reader must not read';
    exception when others then
        assert sqlstate = '42501', format('reader read: %s', sqlstate);
    end;

    -- 3. The owner saves: version 1; the same layout again is no new version.
    v_res := workspace.app_layout_apply(v_owner, v_a, null, 0, 'first shelf');
    assert (v_res->>'version')::integer = 1 and (v_res->>'changed')::boolean, 'version 1';
    v_res := workspace.app_layout_apply(v_owner, v_a, null, 1, 'same');
    assert (v_res->>'version')::integer = 1 and not (v_res->>'changed')::boolean, 'no change, no new version';
    assert workspace.engine_layout_get()->'overlay' = v_a, 'engine_layout_get returns the overlay';

    -- 4. A stale version is refused and stores nothing.
    begin
        perform workspace.app_layout_apply(v_owner, v_b, null, 0, 'stale');
        assert false, 'stale must be refused';
    exception when others then
        assert sqlstate = '22023' and sqlerrm like '%changed since you opened%', format('stale: %s %s', sqlstate, sqlerrm);
    end;
    assert (workspace.engine_layout_get()->>'version')::integer = 1, 'nothing stored';

    -- 5. Refused whole: one good change and one bad shelf id store nothing; reasons come one per line.
    begin
        perform workspace.app_layout_apply(v_owner,
            '{"shelves":[{"id":"risk","label":"Risks","fields":[],"sections":["Summary"],"list_views":[]},{"id":"Bad Id","label":"x","fields":[],"sections":["S"],"list_views":[]},{"id":"risk","label":"y","fields":[],"sections":["S"],"list_views":[]}]}',
            null, 1, 'bad');
        assert false, 'a bad id must be refused';
    exception when others then
        assert sqlstate = '22023' and sqlerrm like E'%lower-case letters%' and sqlerrm like E'%\n%used twice%', format('reasons: %s', sqlerrm);
    end;
    assert (workspace.engine_layout_get()->>'version')::integer = 1, 'nothing half-saved';
    assert cardinality(workspace.app_layout_check(v_owner, '{"nope": 1}', null)) = 1, 'check names an unknown part';
    assert cardinality(workspace.app_layout_check(v_other, v_a, null)) = 0, 'check passes a good layout (an administrator may preview)';

    -- 6. Size and house style caps.
    assert cardinality(workspace.app_layout_check(v_owner, v_a, repeat('x', 601))) = 1, 'house style over 600';

    -- 7. A page on the owner's shelf: its field cannot be removed or change kind; the shelf cannot be removed.
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash)
    values ((select id from workspace.principals where lower(email) = lower(v_owner)), 'drive', 'EL0000000001', 1, 's', 'x', array['el-clients'], 'el-h1')
    returning id into v_seed;
    v_p := (select id from workspace.curator_page_save(v_seed, jsonb_build_object(
        'drawer', 'risk', 'key', 'risk:vendor-delay', 'title', 'Vendor delay', 'topics', jsonb_build_array('el-clients'),
        'fields', jsonb_build_object('owner', 'Sam'), 'body', E'# Vendor delay\n'), null));
    -- A page on the owner's shelf is found and opened like any other.
    assert exists (select 1 from workspace.entity_find((select oauth_subject from workspace.principals where lower(email) = lower(v_owner)), 'Vendor delay', 'risk', 5)),
        'the owner finds the page on the shelf';
    assert exists (select 1 from workspace.document_get((select oauth_subject from workspace.principals where lower(email) = lower(v_owner)), v_p)),
        'and opens it';
    assert (workspace.engine_layout_usage()->'drawers'->>'risk')::integer = 1, 'usage counts the page';
    assert workspace.engine_layout_usage()->'fields'->'risk' ? 'owner', 'usage lists the field in use';
    -- the kind cannot change
    assert (select array_to_string(workspace.app_layout_check(v_owner,
        '{"shelves":[{"id":"risk","label":"Risks","fields":[{"name":"owner","kind":"number"}],"sections":["Summary"],"list_views":[]}]}', null), '|')) like '%kind cannot change%', 'kind change refused';
    -- the field cannot be removed
    assert (select array_to_string(workspace.app_layout_check(v_owner,
        '{"shelves":[{"id":"risk","label":"Risks","fields":[],"sections":["Summary"],"list_views":[]}]}', null), '|')) like '%cannot be removed%', 'field removal refused';
    -- the shelf cannot be removed
    assert (select array_to_string(workspace.app_layout_check(v_owner, '{}', null), '|')) like '%holds 1 page and cannot be removed%', 'shelf removal refused';
    -- a field with no values can be added, and a new field can be removed again
    v_res := workspace.app_layout_apply(v_owner, v_b, null, 1, 'added impact');
    assert (v_res->>'version')::integer = 2, 'version 2';
    v_res := workspace.app_layout_apply(v_owner, v_a, null, 2, 'removed impact');
    assert (v_res->>'version')::integer = 3, 'an unused field can go';

    -- 8. Restore is a new version; the history keeps everything; "back to shipped" is an empty overlay.
    v_res := workspace.app_layout_restore(v_owner, 2, 3);
    assert (v_res->>'version')::integer = 4, 'restore makes version 4';
    assert workspace.engine_layout_get()->'overlay' = v_b, 'with version 2''s layout';
    assert (select count(*) from workspace.engine_layout_versions) = 4, 'every version is kept';
    assert (select note from workspace.engine_layout_versions where version = 4) = 'restored from version 2', 'the note says so';
    assert jsonb_array_length(workspace.app_layout_get(v_other)->'history') = 4, 'history lists four';
    assert workspace.app_layout_version_get(v_other, 1)->'overlay' = v_a, 'any version can be read';
    begin
        perform workspace.app_layout_restore(v_other, 1, 4);
        assert false, 'a non-owner cannot restore';
    exception when others then
        assert sqlstate = '42501', 'restore is owner only';
    end;
    -- back to the shipped layout is refused while the shelf holds a page, like any other save
    begin
        perform workspace.app_layout_apply(v_owner, '{}', null, 4, 'back to the shipped layout');
        assert false, 'back to shipped must be refused while a shelf holds pages';
    exception when others then
        assert sqlstate = '22023' and sqlerrm like '%cannot be removed%', format('back to shipped with pages: %s %s', sqlstate, sqlerrm);
    end;
    -- once the page is gone from the table, an empty overlay is saved as a new version
    delete from workspace.pages where id = v_p;
    v_res := workspace.app_layout_apply(v_owner, '{}', null, 4, 'back to the shipped layout');
    assert (v_res->>'version')::integer = 5, 'an empty overlay is version 5';
    assert workspace.engine_layout_get()->'overlay' = '{}'::jsonb, 'and the shipped layout is back';
end $$;

-- The history is append only.
do $$
begin
    begin
        update workspace.engine_layout_versions set note = 'x' where version = 1;
        assert false, 'update must be refused';
    exception when others then
        assert sqlstate = '42501', 'append only (update)';
    end;
    begin
        delete from workspace.engine_layout_versions where version = 1;
        assert false, 'delete must be refused';
    exception when others then
        assert sqlstate = '42501', 'append only (delete)';
    end;
end $$;

-- Grants: kb_engine only.
do $$
begin
    assert has_function_privilege('kb_engine', 'workspace.engine_layout_get()', 'execute'), 'kb_engine reads';
    assert has_function_privilege('kb_engine', 'workspace.app_layout_apply(text, jsonb, text, integer, text)', 'execute'), 'kb_engine applies';
    assert not has_function_privilege('anon', 'workspace.app_layout_apply(text, jsonb, text, integer, text)', 'execute'), 'anon may not';
    assert not has_function_privilege('authenticated', 'workspace.app_layout_apply(text, jsonb, text, integer, text)', 'execute'), 'authenticated may not';
    assert not has_function_privilege('authenticated', 'workspace.engine_layout_get()', 'execute'), 'authenticated may not read';
    assert not has_function_privilege('kb_engine', 'workspace._layout_store(workspace.principals, jsonb, text, integer, text)', 'execute'), 'helper has no grant';
end $$;

rollback;

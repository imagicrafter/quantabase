-- admin_layout_test.sql -- checks for migration 0107 (the layout, for the owner's Claude).
-- Run by apply_local.sh as a superuser. One transaction, rolled back.
-- Fiction only: .example domains, invented names.

begin;

insert into workspace.principals
    (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('al-own', 'Ona Owner',  'administrator', 'ona@quillhaven.example', true, 'sub-al-own', 'tok-al-own'),
    ('al-adm', 'Adi Admin',  'administrator', 'adi@quillhaven.example', true, 'sub-al-adm', 'tok-al-adm'),
    ('al-rdr', 'Rey Reader', 'reader',        'rey@quillhaven.example', true, 'sub-al-rdr', 'tok-al-rdr');

do $$
declare
    v_owner text := workspace._engine_owner_email();
    v_sub_owner text := (select oauth_subject from workspace.principals where lower(email) = lower(v_owner));
    v_sub_other text := (select oauth_subject from workspace.principals where role = 'administrator' and lower(email) <> lower(v_owner) order by email limit 1);
    v_layout jsonb := '{"shelves":[{"id":"risk","label":"Risks","fields":[],"sections":["Summary"],"list_views":[]}]}';
    v_res jsonb;
begin
    -- A caller who is not an administrator is refused, and so is no caller.
    begin
        perform workspace.admin_layout_get(jsonb_build_object('kind', 'mcp', 'principal', 'sub-al-rdr'));
        assert false, 'a reader must be refused';
    exception when others then
        assert sqlstate = '42501', format('reader: %s', sqlstate);
    end;
    begin
        perform workspace.admin_layout_get(null);
        assert false, 'no caller must be refused';
    exception when others then
        assert sqlstate = '22023', format('null caller: %s', sqlstate);
    end;

    -- Any administrator reads; only the owner changes.
    assert (workspace.admin_layout_get(jsonb_build_object('kind', 'mcp', 'principal', v_sub_other))->>'is_owner')::boolean = false, 'an administrator reads, not the owner';
    begin
        perform workspace.admin_layout_apply(jsonb_build_object('kind', 'mcp', 'principal', v_sub_other), v_layout, null, 0, 'x');
        assert false, 'a non-owner administrator must be refused';
    exception when others then
        assert sqlstate = '42501', format('non-owner apply: %s', sqlstate);
    end;

    v_res := workspace.admin_layout_apply(jsonb_build_object('kind', 'mcp', 'principal', v_sub_owner), v_layout, null, 0, 'first');
    assert (v_res->>'version')::integer = 1 and (v_res->>'changed')::boolean, 'the owner saves version 1';
    assert (workspace.admin_layout_get(jsonb_build_object('kind', 'mcp', 'principal', v_sub_owner))->>'version')::integer = 1, 'and reads it back';
    assert workspace.admin_layout_version_get(jsonb_build_object('kind', 'mcp', 'principal', v_sub_other), 1)->'overlay' = v_layout, 'any version can be read';

    -- A stale version is refused with the reload message (22023), and a restore makes a new version.
    begin
        perform workspace.admin_layout_apply(jsonb_build_object('kind', 'mcp', 'principal', v_sub_owner), '{}'::jsonb, null, 0, 'late');
        assert false, 'a stale version must be refused';
    exception when others then
        assert sqlstate = '22023' and sqlerrm like '%changed since you opened it%', format('stale: %s %s', sqlstate, sqlerrm);
    end;
    v_res := workspace.admin_layout_apply(jsonb_build_object('kind', 'mcp', 'principal', v_sub_owner), '{}'::jsonb, null, 1, 'back');
    assert (v_res->>'version')::integer = 2, 'version 2 is the empty layout';
    v_res := workspace.admin_layout_restore(jsonb_build_object('kind', 'mcp', 'principal', v_sub_owner), 1, 2);
    assert (v_res->>'version')::integer = 3, 'restoring version 1 is a new version';

    -- Nobody outside the Engine's own role may call these.
    assert not has_function_privilege('anon', 'workspace.admin_layout_apply(jsonb, jsonb, text, integer, text)', 'execute'), 'anon cannot apply';
    assert has_function_privilege('kb_engine', 'workspace.admin_layout_get(jsonb)', 'execute'), 'the Engine can read';
end $$;

rollback;

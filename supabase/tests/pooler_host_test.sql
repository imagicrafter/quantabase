-- pooler_host_test.sql -- checks for migration 0083.
-- Run by apply_local.sh as a superuser. One transaction, rolled back.
--
--   * engine_pooler_host: kb_engine only; null until stored; the stored host
--   * only a Supabase pooler host name can be stored

begin;

do $$
declare
    v_failed boolean := false;
begin
    assert has_function_privilege('kb_engine', 'workspace.engine_pooler_host()', 'execute'), 'kb_engine may read';
    assert not has_function_privilege('anon', 'workspace.engine_pooler_host()', 'execute'), 'anon may not';
    assert not has_function_privilege('authenticated', 'workspace.engine_pooler_host()', 'execute'), 'authenticated may not';

    insert into workspace.engine_settings (id) values (true) on conflict (id) do nothing;
    update workspace.engine_settings set pooler_host = null where id;
    assert workspace.engine_pooler_host() is null, 'null until stored';

    update workspace.engine_settings set pooler_host = 'aws-0-us-east-1.pooler.supabase.com' where id;
    assert workspace.engine_pooler_host() = 'aws-0-us-east-1.pooler.supabase.com', 'the stored host';

    begin
        update workspace.engine_settings set pooler_host = 'evil.example.com' where id;
    exception when check_violation then
        v_failed := true;
    end;
    assert v_failed, 'only a Supabase pooler host';
end;
$$;

rollback;

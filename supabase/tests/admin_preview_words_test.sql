-- admin_preview_words_test.sql -- checks for migration 0120:
-- a delete, restore or left-out preview names a page or an item only for someone who can read it. An administrator may still
-- delete and restore by id (the action is unchanged); only the words shrink. Fiction only. One transaction, rolled back.
begin;

insert into workspace.domains (domain, label, sensitive) values ('pw-team', 'Team', false) on conflict (domain) do nothing;
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('pw-ann', 'Ann Admin',   'administrator', 'ann@pw.example', true, 'sub-pw-ann', 'tok-pw-ann'),
    ('pw-ona', 'Ona Example', 'reader',        'ona@pw.example', true, 'sub-pw-ona', 'tok-pw-ona');
insert into workspace.access_grants (principal_id, domain) select id, 'pw-team' from workspace.principals where handle = 'pw-ann';

create or replace function pg_temp.ann() returns jsonb language sql as $$ select '{"kind":"app","principal":"ann@pw.example"}'::jsonb; $$;
create or replace function pg_temp.page(p_owner text, p_key text, p_topics text[], p_private boolean default false) returns uuid language plpgsql as $$
declare v uuid;
begin
    perform set_config('kbe.hand_topics', 'on', true);
    insert into workspace.pages (owner_principal_id, drawer, key, title, topics, body, content_hash, sources, private)
    values ((select id from workspace.principals where handle = p_owner), 'organisations', p_key, 'Title ' || p_key, p_topics, '# b', 'h-' || p_key, '[]'::jsonb, p_private)
    returning id into v;
    perform set_config('kbe.hand_topics', '', true);
    return v;
end $$;
create or replace function pg_temp.eng(p_sql text) returns jsonb language plpgsql as $$
declare r jsonb;
begin
    execute 'set local role kb_engine';
    execute p_sql into r;
    execute 'reset role';
    return r;
exception when others then
    execute 'reset role';
    raise;
end $$;

do $$
declare
    v_hidden uuid := pg_temp.page('pw-ona', 'hidden.example', array[]::text[]);
    v_shared uuid := pg_temp.page('pw-ona', 'shared.example', array['pw-team']);
    v_own    uuid := pg_temp.page('pw-ann', 'own.example', array[]::text[]);
    v jsonb; v_text text; v_item uuid; v_own_item uuid;
begin
    -- a page Ann cannot read: whose it is, and no title or key
    v := pg_temp.eng(format('select workspace.admin_page_delete_preview(%L::jsonb, %L)', pg_temp.ann(), v_hidden));
    v_text := v::text;
    assert v_text like '%Ona Example%' and v_text like '%not shared with you%', 'hidden: says whose and that it is not shared: ' || v_text;
    assert v_text not like '%hidden.example%' and v_text not ilike '%Title hidden%', 'hidden: no title or key: ' || v_text;
    -- the action is unchanged: Ann may still delete it, and restore it
    perform pg_temp.eng(format('select workspace.admin_page_delete_apply(%L::jsonb, %L, %L)', pg_temp.ann(), v_hidden, v->>'confirm_code'));
    assert (select deleted_at is not null from workspace.pages where id = v_hidden), 'hidden: the delete still works';
    v := pg_temp.eng(format('select workspace.admin_page_restore_preview(%L::jsonb, %L)', pg_temp.ann(), v_hidden));
    v_text := v::text;
    assert v_text like '%Ona Example%' and v_text not like '%hidden.example%' and v_text not ilike '%Title hidden%', 'hidden restore: words shrink: ' || v_text;
    perform pg_temp.eng(format('select workspace.admin_page_restore_apply(%L::jsonb, %L, %L)', pg_temp.ann(), v_hidden, v->>'confirm_code'));
    assert (select deleted_at is null from workspace.pages where id = v_hidden), 'hidden: the restore still works';

    -- a page shared with Ann, and her own page: named as before
    v_text := pg_temp.eng(format('select workspace.admin_page_delete_preview(%L::jsonb, %L)', pg_temp.ann(), v_shared))::text;
    assert v_text like '%shared.example%', 'shared with Ann: named: ' || v_text;
    v_text := pg_temp.eng(format('select workspace.admin_page_delete_preview(%L::jsonb, %L)', pg_temp.ann(), v_own))::text;
    assert v_text like '%own.example%', 'her own: named: ' || v_text;

    -- a source item: Ona's is not named to Ann, Ann's own is
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, content_hash, metadata)
    values ((select id from workspace.principals where handle = 'pw-ona'), 'drive', 'pw-i1', 1, 'Ona secret item title', 'b', 'h1', '{}'::jsonb) returning id into v_item;
    insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, content_hash, metadata)
    values ((select id from workspace.principals where handle = 'pw-ann'), 'drive', 'pw-i2', 1, 'Ann own item title', 'b', 'h2', '{}'::jsonb) returning id into v_own_item;
    v_text := pg_temp.eng(format('select workspace.admin_item_left_out(%L::jsonb, %L)', pg_temp.ann(), v_item))::text;
    assert v_text like '%Ona Example%' and v_text not ilike '%secret item title%', 'her item: not named: ' || v_text;
    v_text := pg_temp.eng(format('select workspace.admin_item_left_out(%L::jsonb, %L)', pg_temp.ann(), v_own_item))::text;
    assert v_text like '%Ann own item title%', 'own item: named: ' || v_text;
end $$;
rollback;

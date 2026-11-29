-- Scenario D (0085), after 0084.. applied twice: a no change item keeps its
-- reason; an item closed before keeps what it had (nothing is rewritten).
select workspace.curator_item_done((select id from workspace.source_items where source_id = 'up-nc-2'), 'no_change', array[]::uuid[], 'nothing kept: a date in its heading');
do $$
begin
    assert (select curator_error = 'nothing kept: a date in its heading' from workspace.source_items where source_id = 'up-nc-2'),
        'after 0085 (applied twice) no change keeps its reason';
    assert (select curator_error is null and curator_outcome = 'no_change' from workspace.source_items where source_id = 'up-nc-1'),
        'an item closed before 0085 is left as it was';
    assert (select count(*) from pg_proc where proname = 'curator_item_done'
              and pronamespace = 'workspace'::regnamespace) = 1, 'one curator_item_done';
    assert has_function_privilege('kb_engine', 'workspace.curator_item_done(uuid, text, uuid[], text)', 'execute'), 'kb_engine may call it';
    assert not has_function_privilege('anon', 'workspace.curator_item_done(uuid, text, uuid[], text)', 'execute'), 'anon may not';
end $$;

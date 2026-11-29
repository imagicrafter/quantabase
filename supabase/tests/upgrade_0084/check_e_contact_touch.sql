-- Scenario E (0086), after 0084.. applied twice: a page and an item from
-- before 0086 get their last contact; one function, kb_engine only.
do $$
declare
    v_item uuid := (select id from workspace.source_items where source_id = 'up-ct-1');
    v_hash text := (select content_hash from workspace.pages where key = 'ines@tallowmere.example');
begin
    -- 0086 gave the old page its new hash once: no version, no updated_at or summary change.
    assert (select p.content_hash <> b.content_hash and p.content_hash = workspace._page_content_hash(p)
                   and p.updated_at = b.updated_at and p.summary_queued_at is not distinct from b.summary_queued_at
                   and (select count(*) from workspace.page_history h where h.page_id = p.id) = b.versions
              from workspace.pages p join public.up_ct_before b on b.id = p.id), 'hash rewritten once, nothing else';
    -- So saving the same content again is no change (not an extra version).
    assert not (select changed from workspace.curator_page_save(v_item, jsonb_build_object(
        'drawer', 'people', 'key', 'ines@tallowmere.example', 'title', 'Ines Calder', 'topics', '[]'::jsonb,
        'fields', jsonb_build_object('last_contact', '2026-09-01'), 'body', E'# Ines Calder\n',
        'sources', (select sources from workspace.pages where key = 'ines@tallowmere.example'),
        'generated', (select generated from workspace.pages where key = 'ines@tallowmere.example')), v_hash)),
        'identical save after 0086 is no change';
    assert (select count(*) from pg_proc where proname = 'curator_contact_touch'
              and pronamespace = 'workspace'::regnamespace) = 1, 'one curator_contact_touch';
    assert has_function_privilege('kb_engine', 'workspace.curator_contact_touch(uuid, text[])', 'execute'), 'kb_engine may call it';
    assert not has_function_privilege('anon', 'workspace.curator_contact_touch(uuid, text[])', 'execute'), 'anon may not';
    assert workspace.curator_contact_touch(v_item, array['people', 'organisations']) = 1, 'old page touched';
    assert (select fields->>'last_contact' from workspace.pages where key = 'ines@tallowmere.example') = '2026-11-20', 'date set';
    assert workspace.curator_contact_touch(v_item, array['people', 'organisations']) = 0, 'second call changes nothing';
    assert (select content_hash from workspace.pages where key = 'ines@tallowmere.example') = v_hash, 'the old hash is kept';
    -- A save holding the hash read before 0086 and the touch still goes through, keeping the date.
    perform workspace.curator_page_save(v_item, jsonb_build_object(
        'drawer', 'people', 'key', 'ines@tallowmere.example', 'title', 'Ines Calder', 'topics', '[]'::jsonb,
        'fields', jsonb_build_object('last_contact', '2026-09-01'), 'body', E'# Ines Calder\n\nEdited.\n'), v_hash);
    assert (select fields->>'last_contact' = '2026-11-20' and body like '%Edited.%'
              from workspace.pages where key = 'ines@tallowmere.example'), 'save after the touch keeps the later date';
end $$;

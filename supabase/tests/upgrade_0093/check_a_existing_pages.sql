-- After 0093_share_list (applied twice): every existing page has its share
-- list from its sources; the auto-filed page Rita read before is Ann's
-- alone now, and so are a page whose source item is gone and a hand page
-- the filer filed; the tagged page and the never-filed hand page (empty
-- sources) are still Rita's to read.
do $$
declare
    v_sub text := 'sub-ug-rita';
begin
    assert (select share_topics from workspace.pages where key = 'tagged.example') = array['ug-team'], 'tagged: shared';
    assert (select share_topics from workspace.pages where key = 'auto.example') = array[]::text[], 'auto-filed: not shared';
    assert (select share_topics from workspace.pages where key = 'hand.example') = array['ug-team'], 'hand page: its own topics';
    assert exists (select 1 from workspace.entity_find(v_sub, 'tagged.example')), 'Rita still reads the tagged page';
    assert exists (select 1 from workspace.entity_find(v_sub, 'hand.example')), 'and the hand page';
    assert not exists (select 1 from workspace.entity_find(v_sub, 'auto.example')), 'but no longer the auto-filed one';
    assert exists (select 1 from workspace.entity_find('sub-ug-ann', 'auto.example')), 'Ann still reads it';
    assert (select share_topics from workspace.pages where key = 'restored.example') = array[]::text[],
        'sources naming a gone item: never its own topics';
    assert not exists (select 1 from workspace.entity_find(v_sub, 'restored.example')), 'Rita no longer reads it';
    assert (select hand_topics = array['ug-team'] from workspace.pages where key = 'hand.example'), 'never filed: hand topics = topics';
    assert (select hand_topics = array[]::text[] and share_topics = array[]::text[] from workspace.pages where key = 'filed-hand.example'),
        'already filed by the filer: no hand topics, not shared';
    assert not exists (select 1 from workspace.entity_find(v_sub, 'filed-hand.example')), 'Rita no longer reads the auto-filed hand page';
end $$;

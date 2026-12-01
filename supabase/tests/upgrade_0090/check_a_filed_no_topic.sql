-- After 0090_topics_redesign (applied twice): the pages filed with no topic by the
-- curator's filing get a second chance (topics_filed_at cleared); the
-- owner's move, a refusal, another person's page and a deleted page keep
-- theirs. Nothing else changed, and nobody sees anything new.
do $$
declare
    v_offered text[] := array(select x->>'title' from jsonb_array_elements(workspace.curator_backfill_pages(50)) x order by 1);
begin
    assert (select array_agg(key order by key) from workspace.pages where topics_filed_at is null and deleted_at is null and topics = '{}')
           = array['ask-one.example', 'ask-two.example', 'none.example'],
        format('second chance for exactly the curator''s no-topic pages: %s',
               (select array_agg(key order by key) from workspace.pages where topics_filed_at is null));
    assert v_offered = array['Ask-One', 'Ask-Two', 'None'], format('offered again: %s', v_offered);
    assert (select topics_filed_at is not null from workspace.pages where key = 'moved.example'), 'the owner''s move is kept';
    assert (select topics_filed_at is not null from workspace.pages where key = 'dup.example' and topics = '{}'), 'a refusal is kept';
    assert (select topics_filed_at is not null from workspace.pages where key = 'rita.example'), 'another person''s page untouched';
    assert (select topics_filed_at is not null from workspace.pages where key = 'gone.example'), 'a deleted page untouched';
    assert (select topics_filed_at is not null from workspace.pages where key = 'emptied.example'),
        'a page emptied by a topic delete keeps its mark, even with its history pruned';
    assert (select topics from workspace.pages where key = 'ask-three.example') = array['kiln-repairs'], 'the 3rd asker keeps its topic';
    assert (select count(*) from workspace.pages p join public.uf_before b using (id)
            where p.topics = b.topics and p.body = b.body and p.content_hash = b.content_hash
              and p.updated_at = b.updated_at and p.private = b.private) = (select count(*) from public.uf_before),
        'only topics_filed_at changed';
    assert not exists (select 1 from workspace.pages where summary_queued_at is not null), 'nothing re-queued';
    assert not exists (
        select 1 from public.uf_seen s join workspace.principals p on p.handle = s.handle
        where s.pages is distinct from array(select pg.key from workspace.pages pg
              where workspace._page_visible(pg.owner_principal_id, case when pg.private then array[]::text[] else pg.topics end,
                                            workspace._resolve_domains_for_principal(p), p.id) order by 1)),
        'every person sees exactly what they saw';
    -- The second chance files them under the topic made since.
    assert workspace.curator_page_file((select id from workspace.pages where key = 'ask-one.example'), array['kiln-repairs'], 'none'),
        'refiled';
    assert (select topics from workspace.pages where key = 'ask-one.example') = array['kiln-repairs'], 'now in the topic';
end $$;
drop table public.uf_before;
drop table public.uf_seen;

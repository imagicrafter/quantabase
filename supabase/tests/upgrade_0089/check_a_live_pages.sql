-- After 0089 (applied twice): config topics are in the catalogue, no page or
-- grant changed, nothing re-queued, and the owner (only) holds the catalogue.
do $$
declare
    v_ann  workspace.principals := (select p from workspace.principals p where handle = 'ug-ann');
    v_rita workspace.principals := (select p from workspace.principals p where handle = 'ug-rita');
begin
    assert (select array_agg(slug order by slug) from workspace.topic_catalogue) = array['ug-clients', 'ug-money'],
        'config topics seeded once, nothing else';
    assert not exists (select 1 from workspace.domains where domain = 'personal'), 'Personal is made only when needed';
    assert (select count(*) from workspace.pages p join public.ug_before b using (id)
            where p.topics = b.topics and p.body = b.body and p.content_hash = b.content_hash
              and p.updated_at = b.updated_at) = 2, 'pages untouched';
    assert not exists (select 1 from workspace.pages where summary_queued_at is not null), 'nothing re-queued';
    assert (select count(*) from workspace.pages where topics_filed_at is null) = 2, 'pages wait for filing';
    assert not 'ug-money' = any (workspace._resolve_domains_for_principal(v_ann)), 'a sensitive config topic still needs a grant, even for the owner';
    assert workspace._resolve_domains_for_principal(v_rita) = array['ug-clients'], 'reader unchanged';
    assert (select count(*) from workspace.access_grants) = 1, 'no grant added';
    assert (select count(*) from jsonb_array_elements(workspace.curator_backfill_pages(50))) = 2, 'both offered for filing';
end $$;
drop table public.ug_before;

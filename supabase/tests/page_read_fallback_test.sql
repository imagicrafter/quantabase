-- page_read_fallback_test.sql -- checks for migration 0094.
-- get_document and get_wiki_page also find curated pages (workspace.pages),
-- with the same visibility rule as entity_find: the owner, or a reader
-- holding a topic the page is shared on. Rolled back at the end.

begin;

insert into workspace.principals
    (handle, display_name, role, email, active, oauth_subject, token_hash) values
    ('olive', 'Olive Owner', 'administrator', 'olive@example.com', true, 'sub-olive', 'tok-olive'),
    ('gina', 'Gina Granted', 'reader', 'gina@example.com', true, 'sub-gina', 'tok-gina'),
    ('zed', 'Zed Zero', 'reader', 'zed@example.com', true, 'sub-zed', 'tok-zed');

insert into workspace.domains (domain, label, sensitive) values ('consulting', 'Consulting', false)
on conflict (domain) do nothing;

insert into workspace.access_grants (principal_id, domain)
select id, 'consulting' from workspace.principals where handle = 'gina';

-- The trigger derives share_topics from a page's sources; set it by hand here.
alter table workspace.pages disable trigger pages_share_topics;

insert into workspace.pages
    (id, owner_principal_id, drawer, key, title, body, content_hash, topics, share_topics)
select '00000000-0000-0000-0000-0000000000a1', p.id, 'concept', 'concept:acme-merge-rules',
       'Acme merge rules', 'Two approvals needed.', 'h1', array['consulting'], array['consulting']
from workspace.principals p where p.handle = 'olive';

insert into workspace.pages
    (id, owner_principal_id, drawer, key, title, body, content_hash, topics, share_topics, deleted_at)
select '00000000-0000-0000-0000-0000000000a2', p.id, 'concept', 'concept:acme-old-rules',
       'Acme old rules', 'Gone.', 'h2', array['consulting'], array['consulting'], now()
from workspace.principals p where p.handle = 'olive';

-- document_get: owner and granted reader find the page; stranger and deleted do not.
do $$
declare r record;
begin
    select * into r from workspace.document_get('sub-olive', '00000000-0000-0000-0000-0000000000a1');
    if r.id is null then raise exception 'owner could not read own page by id'; end if;
    if r.source <> 'page' or r.title <> 'Acme merge rules' or r.body <> 'Two approvals needed.'
       or r.external_id <> 'concept:acme-merge-rules' then
        raise exception 'page row has the wrong shape: %', r;
    end if;
    if not exists (select 1 from workspace.document_get('sub-gina', '00000000-0000-0000-0000-0000000000a1')) then
        raise exception 'granted reader could not read the shared page by id';
    end if;
    if exists (select 1 from workspace.document_get('sub-zed', '00000000-0000-0000-0000-0000000000a1')) then
        raise exception 'reader with no grant read the page';
    end if;
    if exists (select 1 from workspace.document_get('sub-olive', '00000000-0000-0000-0000-0000000000a2')) then
        raise exception 'a deleted page was returned';
    end if;
    if exists (select 1 from workspace.document_get('sub-nobody', '00000000-0000-0000-0000-0000000000a1')) then
        raise exception 'unknown caller read the page';
    end if;
end $$;

-- wiki_page_get: by title, by key path; % does not enumerate; access holds.
do $$
begin
    if not exists (select 1 from workspace.wiki_page_get('sub-olive', 'merge rules')) then
        raise exception 'title search did not find the page';
    end if;
    if not exists (select 1 from workspace.wiki_page_get('sub-gina', 'acme-merge-rules')) then
        raise exception 'key-path search did not find the page';
    end if;
    if exists (select 1 from workspace.wiki_page_get('sub-olive', '%')) then
        raise exception 'percent sign enumerated pages';
    end if;
    if exists (select 1 from workspace.wiki_page_get('sub-zed', 'merge rules')) then
        raise exception 'reader with no grant found the page';
    end if;
    if exists (select 1 from workspace.wiki_page_get('sub-olive', 'old rules')) then
        raise exception 'a deleted page was found by title';
    end if;
end $$;

rollback;

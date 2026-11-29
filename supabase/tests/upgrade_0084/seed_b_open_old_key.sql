-- At 0083: one OPEN 'curator_failed' ticket, opened for an earlier failed run
-- and seen again for the latest one. Nobody closed anything.
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash)
values ('up-boss', 'Upgrade Admin', 'administrator', 'up-boss@example.com', true, 'sub-up-boss', 'tok-up-boss');
insert into workspace.curator_runs (status, started_at, finished_at, stats) values
    ('failed', now() - interval '2 hours',    now() - interval '119 minutes', '{"tag": "r1"}'),
    ('failed', now() - interval '30 minutes', now() - interval '29 minutes',  '{"tag": "r2"}');
insert into workspace.pipeline_tickets
    (step, kind, dedupe_key, title, what_happened, what_to_do, status, opened_at, last_seen_at) values
    ('author', 'curator_failed', 'curator_failed', 'T1', 'x', 'y', 'open', now() - interval '118 minutes', now() - interval '1 minute');

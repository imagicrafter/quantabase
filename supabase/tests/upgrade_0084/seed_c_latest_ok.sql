-- At 0083: the latest run was ok but no sync ran since, so the open
-- 'curator_failed' ticket is not yet "looks fixed". An older closed one too.
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash)
values ('up-boss', 'Upgrade Admin', 'administrator', 'up-boss@example.com', true, 'sub-up-boss', 'tok-up-boss');
insert into workspace.curator_runs (status, started_at, finished_at, stats) values
    ('failed', now() - interval '2 hours',    now() - interval '119 minutes', '{"tag": "r1"}'),
    ('ok',     now() - interval '30 minutes', now() - interval '29 minutes',  '{"tag": "r2"}');
insert into workspace.pipeline_tickets
    (step, kind, dedupe_key, title, what_happened, what_to_do, status, opened_at, last_seen_at, closed_at, closed_by) values
    ('author', 'curator_failed', 'curator_failed', 'T0', 'x', 'y', 'closed', now() - interval '5 days', now() - interval '5 days', now() - interval '4 days', 'up-boss@example.com');
insert into workspace.pipeline_tickets
    (step, kind, dedupe_key, title, what_happened, what_to_do, status, opened_at, last_seen_at) values
    ('author', 'curator_failed', 'curator_failed', 'T1', 'x', 'y', 'open', now() - interval '118 minutes', now() - interval '35 minutes');

-- The live bug at 0083: the owner closed T1 for the latest failed run, and
-- the old sync opened T2, a copy, seconds later. Plus other kinds made under
-- the old code. Titles tag the rows for check_a_live_bug.sql.
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash)
values ('up-boss', 'Upgrade Admin', 'administrator', 'up-boss@example.com', true, 'sub-up-boss', 'tok-up-boss');

insert into workspace.curator_runs (status, started_at, finished_at, stats) values
    ('failed', now() - interval '2 hours',    now() - interval '119 minutes', '{"tag": "r1"}'),
    ('failed', now() - interval '30 minutes', now() - interval '29 minutes',  '{"tag": "r2", "error": "service restarted during the run"}');

insert into workspace.pipeline_tickets
    (step, kind, dedupe_key, title, what_happened, what_to_do, status, opened_at, last_seen_at, cleared_at, closed_at, closed_by) values
    ('author',   'curator_failed', 'curator_failed', 'T1', 'x', 'y', 'closed', now() - interval '28 minutes', now() - interval '11 minutes', null, now() - interval '10 minutes', 'up-boss@example.com'),
    ('mailroom', 'stuck_run', 'stuck_run', 'T3', 'x', 'y', 'closed', now() - interval '2 days', now() - interval '2 days', null, now() - interval '1 day', 'up-boss@example.com'),
    ('author',   'budget_warn', 'budget_warn:' || to_char(now() at time zone 'utc', 'YYYY-MM'), 'T4', 'x', 'y', 'closed', now() - interval '3 hours', now() - interval '2 hours', null, now() - interval '2 hours', 'up-boss@example.com'),
    ('publisher','reviews_waiting', 'reviews_waiting', 'T7', 'x', 'y', 'closed', now() - interval '3 days', now() - interval '3 days', now() - interval '2 days', now() - interval '2 days', 'the Engine');
insert into workspace.pipeline_tickets
    (step, kind, dedupe_key, title, what_happened, what_to_do, status, opened_at, last_seen_at) values
    ('author',   'curator_failed', 'curator_failed', 'T2', 'x', 'y', 'open', now() - interval '10 minutes' + interval '6 seconds', now()),
    ('author',   'budget_warn', 'budget_warn:' || to_char(now() at time zone 'utc', 'YYYY-MM'), 'T5', 'x', 'y', 'open', now() - interval '2 hours' + interval '6 seconds', now()),
    ('mailroom', 'held_mail', 'held_mail', 'T6', 'x', 'y', 'open', now() - interval '1 hour', now());

insert into workspace.source_items (owner_principal_id, source, source_id, version, title, body, topics, content_hash, flagged)
select p.id, 'gmail', 'up-held-1', 1, 'Held', 'x', array[]::text[], 'up-hh1', true
from workspace.principals p where p.handle = 'up-boss';

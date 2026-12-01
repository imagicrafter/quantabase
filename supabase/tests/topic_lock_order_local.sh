#!/usr/bin/env bash
# Lock order for topic filing (0090), on a throwaway local Postgres: one
# session holds the topic lock and makes a topic for three unfiled pages
# (curator_topic_create files them) while another files one of those pages
# (curator_page_file). In 0089 the page filing took the page's row lock
# first and the topic lock second, the opposite order, and the two could
# deadlock. Now both take the topic lock first.
#
#   supabase/tests/topic_lock_order_local.sh
#
# Needs Docker. Touches nothing but its own container.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
MIGRATIONS="$HERE/../migrations"
IMAGE="${KB_TEST_PG_IMAGE:-public.ecr.aws/supabase/postgres:15.8.1.085}"
NAME="${KB_TEST_PG_NAME:-kb-engine-topic-lock-test}"
LOCAL_PW="local-only-$(date +%s)"
OUT="$(mktemp -d)"

cleanup() {
  docker stop "$NAME" >/dev/null 2>&1 || true
  docker container rm "$NAME" >/dev/null 2>&1 || true
}
trap cleanup EXIT

run_sql_as() {
  local user="$1"
  shift
  docker exec -i -e PGPASSWORD="$LOCAL_PW" -e PGOPTIONS="-c client_min_messages=warning" "$NAME" \
    psql --quiet --no-psqlrc -v ON_ERROR_STOP=1 -h 127.0.0.1 -U "$user" -d postgres "$@"
}

cleanup
docker run --detach --name "$NAME" -e POSTGRES_PASSWORD="$LOCAL_PW" "$IMAGE" >/dev/null
for _ in $(seq 1 60); do
  if run_sql_as postgres -c "select 1 from pg_roles where rolname = 'authenticator'" 2>/dev/null | grep -q 1; then
    break
  fi
  sleep 1
done
for file in "$MIGRATIONS"/[0-9][0-9][0-9][0-9]_*.sql; do
  run_sql_as postgres < "$file" >/dev/null
done

# Three unfiled pages of the owner's.
run_sql_as supabase_admin >/dev/null <<'SQL'
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
  ('zd-own', 'Own', 'administrator', 'own@zd.example', true, 'sub-zd-own', 'tok-zd-own');
delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"own@zd.example"}}}');
insert into workspace.pages (id, owner_principal_id, drawer, key, title, topics, body, content_hash)
select x.id::uuid, (select id from workspace.principals where handle = 'zd-own'), 'concepts', x.k, x.k, '{}', '# ' || x.k, 'h-' || x.k
from (values ('00000000-0000-4000-8000-0000000000f1', 'zd-1'), ('00000000-0000-4000-8000-0000000000f2', 'zd-2'),
             ('00000000-0000-4000-8000-0000000000f3', 'zd-3')) x(id, k);
SQL

# Session A: the topic lock, a pause, then a new topic for the three pages (files them).
( echo "begin; select pg_advisory_xact_lock(hashtext('kbe_topic_create')); select pg_sleep(2);
        select workspace.curator_topic_create('Zd Theme', '', array['00000000-0000-4000-8000-0000000000f1',
          '00000000-0000-4000-8000-0000000000f2', '00000000-0000-4000-8000-0000000000f3']::uuid[]); commit;" \
  | run_sql_as supabase_admin > "$OUT/a.log" 2>&1; echo "rc=$?" >> "$OUT/a.log" ) &
sleep 0.7
# Session B: files one of the same pages meanwhile.
( echo "begin; select workspace.curator_page_file('00000000-0000-4000-8000-0000000000f1', '{}', 'none'); commit;" \
  | run_sql_as supabase_admin > "$OUT/b.log" 2>&1; echo "rc=$?" >> "$OUT/b.log" ) &
wait

if grep -qi "deadlock" "$OUT/a.log" "$OUT/b.log" || ! grep -q "rc=0" "$OUT/a.log" || ! grep -q "rc=0" "$OUT/b.log"; then
  echo "session A:"; cat "$OUT/a.log"; echo "session B:"; cat "$OUT/b.log"
  echo "topic filing deadlocked or failed" >&2
  exit 1
fi
topics="$(run_sql_as supabase_admin -tA -c "select array_to_string(topics, ',') from workspace.pages where key = 'zd-1'")"
[ "$topics" = "zd-theme" ] || { echo "the page should be in zd-theme, got '$topics'" >&2; exit 1; }
echo "topic lock order ok"

# An owner's move during a topic create (review B2): the move wins. Session
# B moves q1 under Personal and holds its transaction open; session A then
# makes a topic for q1..q4. q1 must stay under Personal, never the new topic.
run_sql_as supabase_admin >/dev/null <<'SQL'
select workspace._topic_personal_default();
insert into workspace.pages (id, owner_principal_id, drawer, key, title, topics, body, content_hash)
select x.id::uuid, (select id from workspace.principals where handle = 'zd-own'), 'concepts', x.k, x.k, '{}', '# ' || x.k, 'h-' || x.k
from (values ('00000000-0000-4000-8000-0000000000e1', 'q-1'), ('00000000-0000-4000-8000-0000000000e2', 'q-2'),
             ('00000000-0000-4000-8000-0000000000e3', 'q-3'), ('00000000-0000-4000-8000-0000000000e4', 'q-4')) x(id, k);
SQL
( echo "begin; select workspace.app_topic_page_move('own@zd.example', '00000000-0000-4000-8000-0000000000e1', null, 'personal');
        select pg_sleep(2); commit;" \
  | run_sql_as supabase_admin > "$OUT/c.log" 2>&1; echo "rc=$?" >> "$OUT/c.log" ) &
sleep 0.7
( echo "begin; select workspace.curator_topic_create('Qx Theme', '', array['00000000-0000-4000-8000-0000000000e1',
          '00000000-0000-4000-8000-0000000000e2', '00000000-0000-4000-8000-0000000000e3',
          '00000000-0000-4000-8000-0000000000e4']::uuid[]); commit;" \
  | run_sql_as supabase_admin > "$OUT/d.log" 2>&1; echo "rc=$?" >> "$OUT/d.log" ) &
wait
if ! grep -q "rc=0" "$OUT/c.log" || ! grep -q "rc=0" "$OUT/d.log"; then
  echo "session C:"; cat "$OUT/c.log"; echo "session D:"; cat "$OUT/d.log"
  echo "the move or the create failed" >&2
  exit 1
fi
q1="$(run_sql_as supabase_admin -tA -c "select array_to_string(topics, ',') from workspace.pages where key = 'q-1'")"
q2="$(run_sql_as supabase_admin -tA -c "select array_to_string(topics, ',') from workspace.pages where key = 'q-2'")"
[ "$q1" = "personal" ] || { echo "q-1 was moved under Personal; the create overwrote it: '$q1'" >&2; exit 1; }
[ "$q2" = "qx-theme" ] || { echo "q-2 should be in qx-theme, got '$q2'" >&2; exit 1; }
echo "a move during a create wins"

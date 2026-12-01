#!/usr/bin/env bash
# Two creates of one key in different topics at the same time (0092), on a
# throwaway local Postgres. Session A makes the key's page under Personal
# and holds its transaction open; session B, meanwhile, makes the same key
# from an auto-filed business item (a page that would wait untopiced). B
# must wait for A (the topic lock is taken before the twin check and the
# insert), then see A's page and be refused (KBT01: update that page), so
# only ONE page is made. Without the lock B saw nothing and made a twin.
#
#   supabase/tests/topic_twin_race_local.sh
#
# Needs Docker. Touches nothing but its own container.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
MIGRATIONS="$HERE/../migrations"
IMAGE="${KB_TEST_PG_IMAGE:-public.ecr.aws/supabase/postgres:15.8.1.085}"
NAME="${KB_TEST_PG_NAME:-kb-engine-topic-twin-race-test}"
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

# The owner, Personal, and two items: A personal, B an auto-filed business item.
run_sql_as supabase_admin >/dev/null <<'SQL'
insert into workspace.principals (handle, display_name, role, email, active, oauth_subject, token_hash) values
  ('tw-own', 'Own', 'administrator', 'own@tw.example', true, 'sub-tw-own', 'tok-tw-own');
delete from workspace.engine_settings where id;
insert into workspace.engine_settings (id, config) values (true, '{"engine":{"owner":{"email":"own@tw.example"}}}');
select workspace._topic_personal_default();
insert into workspace.source_items (id, owner_principal_id, source, source_id, version, title, body, topics,
                                    content_hash, metadata, auto_topics, auto_personal, auto_filed_at)
select x.id::uuid, (select id from workspace.principals where handle = 'tw-own'), 'claude-code', x.sid, 1, x.sid, 'x', '{}',
       'h-' || x.sid, '{}'::jsonb, x.auto, x.mode, now()
from (values ('00000000-0000-4000-8000-0000000000a1', 'tw-a', array['personal'], 'whole'),
             ('00000000-0000-4000-8000-0000000000b1', 'tw-b', array[]::text[], 'none')) x(id, sid, auto, mode);
SQL

# Session A: makes the page under Personal, holds the transaction 2 seconds.
( echo "begin; select id from workspace.curator_page_save('00000000-0000-4000-8000-0000000000a1',
          '{\"drawer\":\"decisions\",\"key\":\"decision:race\",\"title\":\"Race\",\"topics\":[\"personal\"],\"body\":\"# A\",
          \"sources\":[{\"item\":\"00000000-0000-4000-8000-0000000000a1\"}]}', null);
        select pg_sleep(2); commit;" \
  | run_sql_as supabase_admin > "$OUT/a.log" 2>&1; echo "rc=$?" >> "$OUT/a.log" ) &
sleep 0.7
# Session B: the same key, untopiced (waiting), meanwhile.
( echo "begin; select id from workspace.curator_page_save('00000000-0000-4000-8000-0000000000b1',
          '{\"drawer\":\"decisions\",\"key\":\"decision:race\",\"title\":\"Race\",\"topics\":[],\"topics_pending\":true,\"body\":\"# B\",
          \"sources\":[{\"item\":\"00000000-0000-4000-8000-0000000000b1\"}]}', null);
        commit;" \
  | run_sql_as supabase_admin > "$OUT/b.log" 2>&1; echo "rc=$?" >> "$OUT/b.log" ) &
wait

pages="$(run_sql_as supabase_admin -tA -c "select count(*) from workspace.pages where key = 'decision:race' and deleted_at is null")"
if [ "$pages" != "1" ] || ! grep -q "rc=0" "$OUT/a.log" || ! grep -q "update that page" "$OUT/b.log"; then
  echo "session A:"; cat "$OUT/a.log"; echo "session B:"; cat "$OUT/b.log"
  echo "expected one page (A made it, B refused with KBT01), got $pages live pages" >&2
  exit 1
fi
echo "two creates of one key at once: one page"

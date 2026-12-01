#!/usr/bin/env bash
# The upgrade path for 0093 (the share list: backfilled from the sources of existing pages), on a throwaway local
# Postgres: apply 0000..0092, seed pages, items, topics and grants, apply 0093, then
# check. Each scenario in upgrade_0093/ (seed_<name>.sql + check_<name>.sql)
# gets its own fresh container.
#
#   supabase/tests/upgrade_0093_local.sh
#
# Needs Docker. Touches nothing but its own container.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
MIGRATIONS="$HERE/../migrations"
IMAGE="${KB_TEST_PG_IMAGE:-public.ecr.aws/supabase/postgres:15.8.1.085}"
NAME="${KB_TEST_PG_NAME:-kb-engine-upgrade-0093-test}"
LOCAL_PW="local-only-$(date +%s)"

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

for seed in "$HERE"/upgrade_0093/seed_*.sql; do
  scenario="$(basename "$seed" .sql)"
  scenario="${scenario#seed_}"
  echo "scenario $scenario"
  cleanup
  docker run --detach --name "$NAME" -e POSTGRES_PASSWORD="$LOCAL_PW" "$IMAGE" >/dev/null
  for _ in $(seq 1 60); do
    if run_sql_as postgres -c "select 1 from pg_roles where rolname = 'authenticator'" 2>/dev/null | grep -q 1; then
      break
    fi
    sleep 1
  done
  for file in "$MIGRATIONS"/[0-9][0-9][0-9][0-9]_*.sql; do
    [ "$(basename "$file")" \< "0093" ] || continue
    run_sql_as postgres < "$file" >/dev/null
  done
  echo "  at 0092; seed"
  run_sql_as supabase_admin < "$seed"
  for file in "$MIGRATIONS"/[0-9][0-9][0-9][0-9]_*.sql; do
    [ "$(basename "$file")" \< "0093" ] && continue
    echo "  apply $(basename "$file") (twice: it must be safe to run again)"
    run_sql_as postgres < "$file" >/dev/null
    run_sql_as postgres < "$file" >/dev/null
  done
  echo "  check"
  run_sql_as supabase_admin < "$HERE/upgrade_0093/check_$scenario.sql"
done
echo "all upgrade checks passed"

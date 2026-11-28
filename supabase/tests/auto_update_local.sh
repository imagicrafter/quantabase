#!/usr/bin/env bash
# The pre-deploy database update job (engine/src/app/db-auto-update.ts)
# against a throwaway local Postgres that has the Supabase roles:
#
#   - a database that was never set up is left alone
#   - an Engine set up by an older app gets only its pending files, recorded
#     exactly as the Database screen records them
#   - a second run is "up to date"; a run while the lock is held stops
#   - a failing file stops the run, keeps nothing from that file, and is named
#
#   supabase/tests/auto_update_local.sh
#   KEEP=1 supabase/tests/auto_update_local.sh     # leave the container running
#
# Needs Docker and `npm ci` in engine/. Touches nothing but its own container,
# which listens on 127.0.0.1 only.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
IMAGE="${KB_TEST_PG_IMAGE:-public.ecr.aws/supabase/postgres:15.8.1.085}"
NAME="${KB_TEST_PG_NAME:-kb-engine-auto-update-test}"
PORT="${KB_TEST_PG_PORT:-55439}"
LOCAL_PW="local-only-$(date +%s)"

cleanup() {
  if [ "${KEEP:-0}" != "1" ]; then
    docker stop "$NAME" >/dev/null 2>&1 || true
    docker container rm "$NAME" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

docker container rm --force "$NAME" >/dev/null 2>&1 || true
docker run --detach --name "$NAME" -p "127.0.0.1:$PORT:5432" -e POSTGRES_PASSWORD="$LOCAL_PW" "$IMAGE" >/dev/null

ready=0
for _ in $(seq 1 90); do
  if docker exec -e PGPASSWORD="$LOCAL_PW" "$NAME" \
      psql --quiet --no-psqlrc -h 127.0.0.1 -U postgres -d postgres -tAc \
      "select 1 from pg_roles where rolname = 'authenticator'" 2>/dev/null | grep -q 1; then
    ready=1
    break
  fi
  sleep 1
done
[ "$ready" = "1" ] || { echo "local Postgres did not start" >&2; exit 1; }

cd "$ROOT/engine"
KB_TEST_DATABASE_URL="postgresql://postgres:$LOCAL_PW@127.0.0.1:$PORT/postgres?sslmode=disable" \
  npx vitest run tests/app/db-auto-update.pg.test.ts
echo "auto-update job checks passed"

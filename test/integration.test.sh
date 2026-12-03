#!/usr/bin/env bash
# The whole lifecycle against a real local Postgres. Skipped unless DB_URL is set:
#   DB_URL=postgresql://user:password@localhost:5432/postgres test/run.sh
# The role needs CREATEDB. Every database it makes carries a name unique to this run
# and is dropped at the end; it never names any other.
# shellcheck disable=SC2016,SC2329 # commands expand later; functions run through check and trap
ADMIN="${DB_URL:-}"
# shellcheck source=test/lib.sh
. "$(dirname "$0")/lib.sh"
if [ -z "$ADMIN" ]; then echo "integration.test.sh: skipped (set DB_URL to run it)"; exit 0; fi
command -v psql >/dev/null 2>&1 || { echo "integration.test.sh: skipped, no psql on PATH"; exit 0; }

ID="wtdbtest$$"
make_repo one two three
printf 'DATABASE_URL="%s"\n' "$ADMIN" > "$MAIN/.env"
printf 'users :: = 2 :: SELECT count(*) FROM users\n' > "$MAIN/wt-db.checks"
g -C "$MAIN" add wt-db.checks
g -C "$MAIN" commit -qm checks
g clone -q --bare "$MAIN" "$TMP/origin.git"
g -C "$MAIN" remote add origin "$TMP/origin.git"
export WT_DB_ADMIN_URL="$ADMIN" WT_DB_PREFIX="${ID}_wt_" WT_DB_TEMPLATE="${ID}_tpl" WT_DB_MAIN="${ID}_main" WT_DISK_FLOOR_GIB=0
export WT_TEMPLATE_MIGRATE_CMD='psql -qX "$DATABASE_URL" -c "CREATE TABLE users (id int)"'
export WT_TEMPLATE_SEED_CMD='psql -qX "$DATABASE_URL" -c "INSERT INTO users VALUES (1), (2)"'
export WT_TEMPLATE_CHECKS=wt-db.checks
admin() { psql -qXtA "$ADMIN" -c "$1"; }
on() { psql -qXtA "${ADMIN%/*}/$1" -c "$2"; }
exists() { [ "$(admin "SELECT count(*) FROM pg_database WHERE datname = '$1'")" = 1 ]; }
absent() { ! exists "$1"; }
teardown() {
  local n
  for n in one two three; do psql -qX "$ADMIN" -c "DROP DATABASE IF EXISTS ${ID}_wt_$n" >/dev/null 2>&1; done
  for n in tpl tpl_next tpl_prev; do
    psql -qX "$ADMIN" -c "ALTER DATABASE ${ID}_$n IS_TEMPLATE false" >/dev/null 2>&1
    psql -qX "$ADMIN" -c "DROP DATABASE IF EXISTS ${ID}_$n" >/dev/null 2>&1
  done
  rm -rf "$TMP"
}
trap teardown EXIT

echo "no golden yet"
cd "$TMP/trees/one" || exit 1
run "$BIN/wt-db-init"
code_is "refused" 1

echo "refresh"
cd "$MAIN" || exit 1
run "$BIN/wt-db-template-refresh"
code_is "first build" 0
check "the golden is there" exists "${ID}_tpl"
run "$BIN/wt-db-template-refresh"
code_is "second build swaps" 0
check "the previous golden is kept" exists "${ID}_tpl_prev"
WT_TEMPLATE_SEED_CMD=true run "$BIN/wt-db-template-refresh"
code_is "a seed that wrote nothing" 1
check "the golden still holds its rows" test "$(on "${ID}_tpl" 'SELECT count(*) FROM users')" = 2

echo "two trees, two databases"
for n in one two; do
  cd "$TMP/trees/$n" || exit 1
  run "$BIN/wt-db-init"
  code_is "init $n" 0
done
on "${ID}_wt_one" 'DROP TABLE users'
check "a reset in one leaves the other" test "$(on "${ID}_wt_two" 'SELECT count(*) FROM users')" = 2
check "the env file connects to the clone" test "$(psql -qXtA "$(sed -n 's/^DATABASE_URL="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' .env)" -c 'SELECT current_database()')" = "${ID}_wt_two"
run "$BIN/wt-db-init"
has "again: skipped" "clone skipped"

echo "a reused name is refused"
g -C "$MAIN" worktree remove --force "$TMP/trees/one"
g -C "$MAIN" worktree add -q "$TMP/trees/one" b-one
cd "$TMP/trees/one" || exit 1
run "$BIN/wt-db-init"
code_is "FOREIGN" 1

echo "the sweep"
g -C "$MAIN" worktree remove --force "$TMP/trees/one"
cd "$MAIN" || exit 1
psql -qX "${ADMIN%/*}/${ID}_wt_one" -c 'SELECT pg_sleep(60)' >/dev/null 2>&1 &
HOLDER=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ "$(admin "SELECT count(*) FROM pg_stat_activity WHERE datname = '${ID}_wt_one'")" = 0 ] || break
  sleep 0.5
done
run "$BIN/wt-db-cleanup" --orphans --yes
has "an open connection keeps it" "${ID}_wt_one: KEPT, 1 open connection"
kill "$HOLDER"
wait "$HOLDER" 2>/dev/null
admin "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '${ID}_wt_one'" >/dev/null
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ "$(admin "SELECT count(*) FROM pg_stat_activity WHERE datname = '${ID}_wt_one'")" != 0 ] || break
  sleep 0.5
done
run "$BIN/wt-db-cleanup" --orphans
check "dry run drops nothing" exists "${ID}_wt_one"
run "$BIN/wt-db-cleanup" --orphans --yes
check "the orphan is gone" absent "${ID}_wt_one"
check "a live tree's clone remains" exists "${ID}_wt_two"
cd "$TMP/trees/two" || exit 1
run "$BIN/wt-db-cleanup" --yes
check "own teardown" absent "${ID}_wt_two"
check "the golden remains" exists "${ID}_tpl"
finish

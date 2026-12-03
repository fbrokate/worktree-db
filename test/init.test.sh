#!/usr/bin/env bash
# wt-db-init: the owner verdict decides the existing-clone path; dry run touches nothing.
# shellcheck source=test/lib.sh
. "$(dirname "$0")/lib.sh"
make_repo tree-a "it's"
use_fake_psql
export WT_DISK_FLOOR_GIB=0
cd "$TMP/trees/tree-a" || exit 1
GOLDEN='app_template|true|0|wt-db-golden:complete head=abc'

echo "dry run"
run "$BIN/wt-db-init" --dry-run
code_is "dry run" 0
has "the plan" "clone  app_template → app_wt_tree_a"
check "no statement was sent" no_sql
check "no file was written" test ! -e .env

echo "only a completed golden is cloned"
for row in '' 'app_template|true|0|' 'app_template|false|0|wt-db-golden:complete head=abc' 'app_template|true|0|wt-db-golden:retired by x'; do
  printf '%s\n' "$row" | sed '/^$/d' > "$FAKE_DBS"
  run "$BIN/wt-db-init"
  code_is "golden '$row'" 1
  check "no clone, no .env" test ! -e .env
done
check "no CREATE was sent" file_lacks "$FAKE_SQL_LOG" "CREATE"
FAKE_DOWN=1 run "$BIN/wt-db-init"
code_is "server down" 1

echo "the disk floor comes first"
echo "$GOLDEN" > "$FAKE_DBS"
: > "$FAKE_SQL_LOG"
WT_DISK_FLOOR_GIB=99999999 run "$BIN/wt-db-init"
code_is "floor" 1
check "no statement was sent" no_sql

echo "a fresh clone is stamped, and the env file points at it"
run "$BIN/wt-db-init"
code_is "init" 0
check "cloned" db_there app_wt_tree_a
TOKEN="$(cat "$MAIN/.git/worktrees/tree-a/wt-db-owner")"
check "stamped with this tree's token" file_has "$FAKE_DBS" "token=$TOKEN path=$TMP/trees/tree-a"
check "128 bits of hex" test "${#TOKEN}" -eq 32
check "the env file names the clone" file_has .env 'DATABASE_URL="postgresql://dev:pa%40ss@localhost:5999/app_wt_tree_a?schema=public"'

echo "the same tree again: the idempotent skip"
: > "$FAKE_SQL_LOG"
run "$BIN/wt-db-init"
code_is "again" 0
has "skips" "clone skipped"
check "no CREATE was sent" file_lacks "$FAKE_SQL_LOG" "CREATE"

echo "a clone of a retired tree with the same name is refused"
rm .env "$MAIN/.git/worktrees/tree-a/wt-db-owner"
cp "$FAKE_DBS" "$TMP/before"
run "$BIN/wt-db-init"
code_is "FOREIGN" 1
has "says whose" "(FOREIGN)"
run "$BIN/wt-db-init" --adopt
code_is "FOREIGN with --adopt" 1
check "nothing was stamped" cmp -s "$FAKE_DBS" "$TMP/before"
check "no .env" test ! -e .env

echo "a different token is not this tree's either"
echo 0123456789abcdef0123456789abcdef > "$MAIN/.git/worktrees/tree-a/wt-db-owner"
run "$BIN/wt-db-init"
code_is "FOREIGN with a token of its own" 1
rm "$MAIN/.git/worktrees/tree-a/wt-db-owner"

echo "an unmarked clone is refused, or adopted on purpose"
printf 'app_wt_tree_a|false|0|\n' > "$FAKE_DBS"
run "$BIN/wt-db-init"
code_is "UNMARKED" 1
has "offers --adopt" "--adopt"
run "$BIN/wt-db-init" --adopt
code_is "UNMARKED with --adopt" 0
check "stamped" file_has "$FAKE_DBS" "token=$(cat "$MAIN/.git/worktrees/tree-a/wt-db-owner")"

echo "a quote in the path does not break the marker"
cd "$TMP/trees/it's" || exit 1
echo "$GOLDEN" >> "$FAKE_DBS"
run "$BIN/wt-db-init"
code_is "init" 0
check "the marker carries the path" file_has "$FAKE_DBS" "path=$TMP/trees/it's"

echo "wt-db-template-refresh"
cd "$TMP/trees/tree-a" || exit 1
: > "$FAKE_SQL_LOG"
run "$BIN/wt-db-template-refresh" --dry-run
code_is "no migrate command" 2
export WT_TEMPLATE_MIGRATE_CMD='echo migrate' WT_TEMPLATE_CHECKS=missing.checks
run "$BIN/wt-db-template-refresh" --dry-run
code_is "dry run" 0
has "the swap" "app_template → app_template_prev, app_template_next → app_template"
run "$BIN/wt-db-template-refresh" --scratch app_template --dry-run
code_is "--scratch on the golden's name" 3
run "$BIN/wt-db-template-refresh" --scratch app_dev
code_is "--scratch on the main database" 3
run "$BIN/wt-db-template-refresh" --scratch app_wt_tree_a
code_is "--scratch on a live tree's clone" 3
run "$BIN/wt-db-template-refresh"
code_is "no remote to prove HEAD is the base" 1
WT_ENV_PIN="CLOCK=2026-01-01" CLOCK=other run "$BIN/wt-db-template-refresh" --scratch app_wt_scratch
code_is "a conflicting pin" 1
run "$BIN/wt-db-template-refresh" --scratch app_wt_scratch
code_is "an unreadable checks file" 2
check "no statement was sent" no_sql

g clone -q --bare "$MAIN" "$TMP/origin.git"
g -C "$MAIN" remote add origin "$TMP/origin.git"
echo work > "$TMP/trees/tree-a/new.txt"
run "$BIN/wt-db-template-refresh"
code_is "a dirty tree" 1
has "named" "the tree is not clean"
rm new.txt
g commit -q --allow-empty -m ahead
run "$BIN/wt-db-template-refresh"
has "an unmerged HEAD" "is not origin/main"
check "no statement was sent" no_sql

echo "the seed's counts"
# shellcheck source=lib/common.sh
. "$BIN/../lib/common.sh"
# shellcheck source=lib/gates.sh
. "$BIN/../lib/gates.sh"
# shellcheck disable=SC2329 # called by wt_checks_gate
wt_sql() { case "$2" in *users*) echo 10 ;; *broken*) return 1 ;; *) echo 0 ;; esac; }
gate() { printf '%s\n' "$@" > "$TMP/checks"; run wt_checks_gate db "$TMP/checks"; }
gate '# comment' 'users :: = 10 :: SELECT count(*) FROM users' 'more :: > 9 :: SELECT users'
code_is "they hold" 0
gate 'users :: = 9 :: SELECT users'
code_is "a different count" 1
gate 'goals :: > 0 :: SELECT goals'
code_is "nothing written" 1
gate 'x :: > 0 :: SELECT broken'
code_is "a query that fails" 1
gate 'x = 1'
code_is "a malformed line" 1
gate 'x :: 10 :: SELECT users'
code_is "no operator" 1
gate '# only a comment'
code_is "no check at all" 1
finish

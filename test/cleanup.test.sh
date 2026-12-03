#!/usr/bin/env bash
# wt-db-cleanup: the live set, the orphans, and the gates on every drop.
# shellcheck source=test/lib.sh
. "$(dirname "$0")/lib.sh"
make_repo tree-a
use_fake_psql
export PATH="$TEST_DIR/fakes:$PATH"
cd "$TMP/trees/tree-a" || exit 1

# A fake `git worktree list`: the main checkout and three trees, one detached,
# one nested, one locked and prunable.
cat > "$TMP/list" <<LIST
worktree $MAIN
HEAD 1111111111111111111111111111111111111111
branch refs/heads/main

worktree $TMP/trees/tree-a
HEAD 1111111111111111111111111111111111111111
branch refs/heads/b-tree-a

worktree /elsewhere/Sleepy Owl.2
HEAD 1111111111111111111111111111111111111111
detached

worktree /gone/pruned-tree
HEAD 1111111111111111111111111111111111111111
branch refs/heads/p
locked
prunable gitdir file points to non-existent location

LIST
export FAKE_WT_LIST="$TMP/list"
mkdir "$TMP/another-clone"
seed() {
  cat > "$FAKE_DBS" <<DBS
app_dev|false|3|
app_template|true|0|wt-db-golden:complete head=abc
app_wt_another|false|0|wt-db-owner v1 token=ffff path=$TMP/another-clone
app_wt_another_shadow|false|0|
app_wt_busy|false|2|
app_wt_gone|false|0|wt-db-owner v1 token=aaaa path=/no/such/tree
app_wt_gone_shadow|false|0|
app_wt_lone_shadow|false|0|
app_wt_old|false|0|
app_wt_pruned_tree|false|0|
app_wt_sleepy_owl_2|false|0|
app_wt_sleepy_owl_2_shadow|false|0|
app_wt_tree_a|false|0|
other_db|false|0|
DBS
  : > "$FAKE_SQL_LOG"
}

echo "--orphans without --yes: the plan, and nothing else"
seed
cp "$FAKE_DBS" "$TMP/before"
run "$BIN/wt-db-cleanup" --orphans
code_is "dry run" 0
has "says so" "DRY RUN"
has "the count" "4 orphan"
for d in app_wt_gone app_wt_gone_shadow app_wt_old app_wt_lone_shadow; do has "plans $d" "• $d: would drop"; done
for d in app_wt_tree_a app_wt_sleepy_owl_2 app_wt_sleepy_owl_2_shadow app_wt_pruned_tree; do
  has "keeps $d, its worktree is listed" "✓ $d: kept, its worktree is live"
done
has "keeps a clone whose owner path exists" "✓ app_wt_another: kept, its owner path still exists"
has "and that clone's shadow" "✓ app_wt_another_shadow: kept with app_wt_another"
has "keeps a database with open connections" "• app_wt_busy: KEPT, 2 open connection(s)"
hasnt "never mentions a database outside the prefix" "other_db"
check "no DROP was sent" file_lacks "$FAKE_SQL_LOG" "DROP"
check "no database changed" cmp -s "$FAKE_DBS" "$TMP/before"
run "$BIN/wt-db-cleanup" --orphans --dry-run
check "--dry-run is the same" cmp -s "$FAKE_DBS" "$TMP/before"

echo "--orphans --yes: exactly the plan"
seed
run "$BIN/wt-db-cleanup" --orphans --yes
code_is "execute" 0
for d in app_wt_gone app_wt_gone_shadow app_wt_old app_wt_lone_shadow; do check "dropped $d" db_gone "$d"; done
for d in app_dev app_template other_db app_wt_tree_a app_wt_sleepy_owl_2 app_wt_sleepy_owl_2_shadow app_wt_pruned_tree \
  app_wt_another app_wt_another_shadow app_wt_busy; do check "kept $d" db_there "$d"; done
has "tally" "dropped 4 · kept in use 1"
check "never FORCE" file_lacks "$FAKE_SQL_LOG" "FORCE"
check "never terminates a backend" file_lacks "$FAKE_SQL_LOG" "pg_terminate_backend"

echo "an unreadable or empty worktree list is not an empty live set"
seed
FAKE_WT_LIST=FAIL run "$BIN/wt-db-cleanup" --orphans --yes
code_is "git failed" 1
check "no statement was sent" no_sql
: > "$TMP/empty"
FAKE_WT_LIST="$TMP/empty" run "$BIN/wt-db-cleanup" --orphans --yes
code_is "git listed nothing" 1
check "no statement was sent" no_sql

echo "a server that cannot answer drops nothing and exits 1"
FAKE_DOWN=1 run "$BIN/wt-db-cleanup" --orphans --yes
code_is "orphans" 1
FAKE_DOWN=1 run "$BIN/wt-db-cleanup" --yes
code_is "own tree" 1
hasnt "never reported as already gone" "not there"
FAKE_DROP_FAILS=app_wt_old run "$BIN/wt-db-cleanup" --db app_wt_old --yes
code_is "a connection opened after the check" 1
has "a refused drop is reported as failed" "app_wt_old: FAILED to drop"

echo "own tree"
seed
run "$BIN/wt-db-cleanup"
has "dry run by default" "• app_wt_tree_a: would drop"
check "still there" db_there app_wt_tree_a
run "$BIN/wt-db-cleanup" --yes
code_is "--yes" 0
check "dropped" db_gone app_wt_tree_a
run "$BIN/wt-db-cleanup" --yes
code_is "again: idempotent" 0
has "again: reported" "app_wt_tree_a: not there"
check "nothing else was dropped" db_there app_wt_old

seed
mkdir .build-out
WT_BUILD_DIRS=".build-out" run "$BIN/wt-db-cleanup" --yes
code_is "build output present" 4
check "nothing was dropped" db_there app_wt_tree_a
check "and the build output is still there" test -d .build-out
WT_BUILD_DIRS=".build-out" run "$BIN/wt-db-cleanup" --orphans
code_is "--orphans is not gated by this tree's build output" 0
rmdir .build-out

printf 'worktree %s\n\nworktree /x/tree-a\n\nworktree /y/Tree_A\n' "$MAIN" > "$TMP/twins"
FAKE_WT_LIST="$TMP/twins" run "$BIN/wt-db-cleanup" --yes
code_is "two live trees derive one name" 3
check "nothing was dropped" db_there app_wt_tree_a

echo "a companion name that is a live tree's own database is that tree's"
printf 'worktree %s\n\nworktree /x/old-shadow\n' "$MAIN" > "$TMP/shadow"
printf 'app_wt_old|false|0|\napp_wt_old_shadow|false|0|\n' > "$FAKE_DBS"
FAKE_WT_LIST="$TMP/shadow" run "$BIN/wt-db-cleanup" --db app_wt_old --yes
check "base dropped" db_gone app_wt_old
check "companion kept" db_there app_wt_old_shadow
finish

#!/usr/bin/env bash
# Names, configuration and flag parsing: everything refused before a server is asked.
# shellcheck source=test/lib.sh
. "$(dirname "$0")/lib.sh"
make_repo tree-a 'Feature.One--X' x-shadow
use_fake_psql
cd "$TMP/trees/tree-a" || exit 1

echo "protected names are refused by every spelling, with --yes, and no SQL is sent"
for n in postgres template0 template1 app_dev app_dev_shadow app_template app_template_next app_template_prev \
  other app_wt_ APP_WT_X 'app_wt_x;DROP' 'app_wt_x y' xapp_wt_a ''; do
  run "$BIN/wt-db-cleanup" --db "$n" --yes
  if [ -z "$n" ]; then continue; fi
  code_is "refuses '$n'" 3
done
check "no statement reached the server" no_sql
run "$BIN/wt-db-cleanup" --db app_dev_shadow --yes
has "the shadow of the main database is refused through its base" "REFUSED: 'app_dev'"
WT_DB_PROTECTED="keep_me" run "$BIN/wt-db-cleanup" --db keep_me --yes
has "WT_DB_PROTECTED is protected by name" "'keep_me' is a protected database"

echo "a good name beside a refused one is still processed, and the exit says so"
printf 'app_wt_old|false|0|\n' > "$FAKE_DBS"
run "$BIN/wt-db-cleanup" --db app_dev --db app_wt_old --yes
code_is "mixed list" 3
check "the good one was dropped" db_gone app_wt_old

echo "an unsafe configuration is refused before anything else"
: > "$FAKE_SQL_LOG"
for pair in WT_DB_PREFIX= WT_DB_PREFIX=a_ WT_DB_PREFIX=app WT_DB_PREFIX=1ab_ 'WT_DB_PREFIX=ab%_' WT_DB_PREFIX=app_ \
  WT_DB_TEMPLATE=app_wt_t 'WT_DB_TEMPLATE=a;b' WT_DB_MAIN=app_wt_main WT_DB_MAIN= WT_DB_MAINT= WT_DB_PROTECTED=app_wt_z \
  WT_DB_MAIN=app_template_prev WT_DB_MAIN=app_template WT_DB_SHADOW_SUFFIX= WT_DISK_FLOOR_GIB=x; do
  run env "$pair" "$BIN/wt-db-cleanup" --orphans --yes
  code_is "refuses $pair" 2
done
check "no statement reached the server" no_sql

echo "the config file is parsed, never executed; the environment wins"
# shellcheck disable=SC2016 # the substitution is the payload
printf '# comment\n  WT_DB_PREFIX="file_wt_"\nWT_DB_TEMPLATE=file_tpl\nWT_TEMPLATE_MIGRATE_CMD="echo $(touch %s/pwned)"\n' "$TMP" > "$TMP/trees/tree-a/wt-db.config"
run "$BIN/wt-db-init" --dry-run
has "the file sets the prefix" "file_wt_tree_a"
has "the file sets the template" "clone  file_tpl"
check "a command substitution in the file did not run" test ! -e "$TMP/pwned"
WT_DB_PREFIX=env_wt_ run "$BIN/wt-db-init" --dry-run
has "the environment wins" "env_wt_tree_a"
echo 'WT_DB_PREFIXX=oops_' > "$TMP/trees/tree-a/wt-db.config"
run "$BIN/wt-db-cleanup"
code_is "a misspelled key is an error" 2
echo 'rm -rf /' > "$TMP/trees/tree-a/wt-db.config"
run "$BIN/wt-db-cleanup"
code_is "a line that is not KEY=VALUE is an error" 2
rm "$TMP/trees/tree-a/wt-db.config"
echo 'WT_DB_PREFIX=main_wt_' > "$MAIN/wt-db.config"
run "$BIN/wt-db-init" --dry-run
has "the main checkout's file is the fallback" "main_wt_tree_a"
rm "$MAIN/wt-db.config"

echo "the connection is local or it is refused"
for url in postgresql://u:p@db.example.com/x postgres://u:p@10.0.0.5:5432/x 'postgresql://u:p@localhost,db.example.com/x' \
  'postgresql://u:p@ss@localhost/x' 'mysql://localhost/x' 'postgresql://u:p/w@localhost/x'; do
  WT_DB_ADMIN_URL="$url" run "$BIN/wt-db-cleanup" --db app_wt_old --yes
  code_is "refuses $url" 2
  hasnt "the refusal prints no password" "p@ss"
done
check "no statement reached the server" no_sql
for url in postgresql://u@localhost/x 'postgresql://u:p@[::1]:5999/x' postgresql://127.0.0.1:5999/x; do
  WT_DB_ADMIN_URL="$url" run "$BIN/wt-db-cleanup" --db app_wt_none
  code_is "accepts $url" 0
done
WT_DB_ADMIN_URL=postgresql://u:topsecret@localhost/x run "$BIN/wt-db-cleanup" --db app_wt_none
check "the password never reaches psql's arguments" file_lacks "$FAKE_SQL_LOG" topsecret

echo "slugs"
run "$BIN/wt-db-init" --dry-run
has "tree-a" "→ app_wt_tree_a"
cd "$TMP/trees/Feature.One--X" || exit 1
run "$BIN/wt-db-init" --dry-run
has "mixed case and punctuation" "→ app_wt_feature_one_x"
cd "$TMP/trees/x-shadow" || exit 1
run "$BIN/wt-db-init" --dry-run
code_is "a tree whose name reads as a shadow companion is refused" 2
long="l$(printf '%070d' 0)"
g -C "$MAIN" worktree add -q -b long "$TMP/trees/$long" main
cd "$TMP/trees/$long" || exit 1
run "$BIN/wt-db-init" --dry-run
code_is "a name Postgres would truncate is refused" 2

echo "flags"
cd "$TMP/trees/tree-a" || exit 1
: > "$FAKE_SQL_LOG"
for c in wt-db-init wt-db-cleanup wt-db-env wt-db-template-refresh wt-reap; do
  run "$BIN/$c" --help
  code_is "$c --help" 0
  has "$c --help names itself" "$c"
  run "$BIN/$c" --nope
  code_is "$c --nope" 2
done
run "$BIN/wt-db-init" --port 80
code_is "--port without --preview" 2
run "$BIN/wt-db-init" --preview --port
code_is "--port with no value" 2
for p in 0 65536 80x -1; do
  run "$BIN/wt-db-env" --preview "--port=$p" --dry-run
  code_is "--port=$p" 2
done
run "$BIN/wt-db-cleanup" --db
code_is "--db with no value" 2
run "$BIN/wt-db-cleanup" --orphans --db app_wt_x
code_is "--orphans with --db" 2
run "$BIN/wt-db-cleanup" --yes --dry-run
code_is "--yes with --dry-run" 2
run "$BIN/wt-db-cleanup" --ye
code_is "only the literal --yes" 2
cd "$MAIN" || exit 1
run "$BIN/wt-db-init" --dry-run
code_is "init in the main checkout is refused" 2
run "$BIN/wt-db-env"
code_is "env in the main checkout is refused" 2
check "its .env is untouched" file_has "$MAIN/.env" DB_POOL_MAX=20
cd "$TMP" || exit 1
run "$BIN/wt-db-cleanup" --orphans --yes
code_is "outside a repository" 1
check "no statement reached the server" no_sql

echo "a command linked onto PATH finds its library"
mkdir "$TMP/path"
ln -s "$BIN/wt-db-cleanup" "$TMP/path/wt-db-cleanup"
run "$TMP/path/wt-db-cleanup" --help
code_is "through a symlink" 0
finish

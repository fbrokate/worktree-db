#!/usr/bin/env bash
# wt-db-env: the per-worktree env file. No database anywhere in this file.
# shellcheck source=test/lib.sh
. "$(dirname "$0")/lib.sh"
make_repo tree-a
use_fake_psql
cd "$TMP/trees/tree-a" || exit 1
URL='DATABASE_URL="postgresql://dev:pa%40ss@localhost:5999/app_wt_tree_a?schema=public"'

run "$BIN/wt-db-env" --dry-run
code_is "dry run" 0
check "writes nothing" test ! -e .env
hasnt "prints no value" "s3cret"
has "prints the keys" "API_KEY"

run "$BIN/wt-db-env"
code_is "write" 0
check "this tree's own database, once" line_count .env '^DATABASE_URL=' 1
check "the url" file_has .env "$URL"
check "the pool cap is forced over the main file's" line_count .env '^DB_POOL_MAX=5$' 1
check "and only once" line_count .env '^DB_POOL_MAX' 1
check "a shadow url is never inherited" file_lacks .env SHADOW_DATABASE_URL
check "every other line passes through" file_has .env 'API_KEY="s3cret=value"'
check "comments too" file_has .env '# shared secrets'
check "readable by its owner only" test "$(find .env -perm 600)" = .env
check "the main file is untouched" file_has "$MAIN/.env" app_dev_shadow

echo "pool"
run "$BIN/wt-db-env" --prod-server
check "--prod-server" line_count .env '^DB_POOL_MAX=20$' 1
WT_POOL_KEY='' run "$BIN/wt-db-env"
check "an empty WT_POOL_KEY leaves the main file's cap" line_count .env '^DB_POOL_MAX=20$' 1

echo "pins, forced pairs, defaults and derived urls"
export WT_ENV_PIN='CLOCK=2026-01-02T03:04:05Z; TZ=UTC' WT_ENV_FORCE='GREETING=hello world' \
  WT_ENV_DEFAULTS='LOCAL_KEY=abc;API_KEY=nope' WT_ENV_DERIVED_URLS='APP_DATABASE_URL=app:app_pw'
printf 'CLOCK=stale\nexport TZ=America/New_York\nAPP_DATABASE_URL="postgresql://x:y@localhost/app_dev"\nPUBLIC_URL=http://main\n' >> "$MAIN/.env"
run "$BIN/wt-db-env"
check "the pin" line_count .env '^CLOCK=2026-01-02T03:04:05Z$' 1
check "the pin replaces an inherited one" line_count .env 'CLOCK' 1
check "an exported line counts as the key" line_count .env 'TZ=' 1
check "the second pin" line_count .env '^TZ=UTC$' 1
check "a value that needs quotes has them" line_count .env '^GREETING="hello world"$' 1
check "a default is appended when absent" line_count .env '^LOCAL_KEY=abc$' 1
check "and never replaces" line_count .env '^API_KEY=' 1
check "a derived url: same database, other credentials" file_has .env 'APP_DATABASE_URL="postgresql://app:app_pw@localhost:5999/app_wt_tree_a?schema=public"'
check "never the copied one" file_lacks .env 'x:y@'
check "the main file's PUBLIC_URL passes through" line_count .env '^PUBLIC_URL=http://main$' 1

echo "preview"
run "$BIN/wt-db-env" --preview --port 7795
check "the pins are removed" file_lacks .env CLOCK
check "its own origin" line_count .env '^PUBLIC_URL=http://localhost:7795$' 1
check "once" line_count .env '^PUBLIC_URL=' 1
check "the pool cap still holds" line_count .env '^DB_POOL_MAX=5$' 1
run "$BIN/wt-db-env" --preview
check "the default port" line_count .env '^PUBLIC_URL=http://localhost:3000$' 1

echo "a re-run keeps this worktree's own lines, and only those"
printf 'MY_OWN="kept"\nMY_OWN=twice\nAPI_KEY=mine\nSHADOW_DATABASE_URL=old\nCLOCK=old\n' >> .env
run "$BIN/wt-db-env"
check "kept once" line_count .env '^MY_OWN=' 1
check "a key the main file carries is the main file's" line_count .env '^API_KEY="s3cret=value"$' 1
check "a dropped key never comes back" file_lacks .env SHADOW_DATABASE_URL
check "an owned key is the writer's" line_count .env '^CLOCK=2026-01-02T03:04:05Z$' 1
cp .env "$TMP/once"
run "$BIN/wt-db-env"
check "a third run changes nothing" cmp -s .env "$TMP/once"

echo "refusals"
WT_ENV_PIN='not a pair' run "$BIN/wt-db-env"
code_is "a malformed pair" 2
run "$BIN/wt-db-env" --out "$MAIN/.env"
code_is "--out on the main file" 2
ln -s "$MAIN/.env" "$TMP/link"
run "$BIN/wt-db-env" --out "$TMP/link"
code_is "--out on a link to the main file" 2
run "$BIN/wt-db-env" --out "$TMP/other.env"
check "--out elsewhere" file_has "$TMP/other.env" "$URL"
: > "$MAIN/empty.env"
WT_ENV_FILE=empty.env run "$BIN/wt-db-env"
code_is "no url anywhere" 2
rm "$MAIN/.env"
WT_DB_ADMIN_URL=postgresql://u@localhost/x run "$BIN/wt-db-env"
code_is "no main file" 1
check "no statement was sent" no_sql
finish

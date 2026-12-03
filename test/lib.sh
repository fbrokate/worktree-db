# shellcheck shell=bash
# lib.sh — the harness. Every case runs the REAL commands against throwaway git
# repositories in a temp directory. `git worktree list` and `psql` are fakes
# (test/fakes/); no database is contacted, and a run never looks outside $TMP.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck disable=SC2034 # used by the test files
BIN="$TEST_DIR/../bin"
REAL_GIT="$(command -v git)"
export REAL_GIT

# A clean room: no ambient configuration, git identity or connection variables.
for v in $(env | sed -nE 's/^(WT_[A-Z0-9_]*|PG[A-Z]*|GIT_[A-Z_]*|FAKE_[A-Z]*|DATABASE_URL|INIT_CWD)=.*/\1/p'); do unset "$v"; done
export REAL_GIT GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

TMP="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/wtdb.XXXXXX")" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
OUT=""
CODE=0

run() { # run a command; OUT = stdout+stderr, CODE = exit status
  OUT="$("$@" 2>&1)"
  CODE=$?
}
ok() { PASS=$((PASS + 1)); echo "  ok    $1"; }
bad() {
  FAIL=$((FAIL + 1))
  echo "  FAIL  $1"
  printf '%s\n' "$OUT" | sed 's/^/        | /'
}
check() { # <name> <command…>
  local name="$1"
  shift
  if "$@"; then ok "$name"; else bad "$name"; fi
}
code_is() { # <name> <expected>
  if [ "$CODE" -eq "$2" ]; then ok "$1 (exit $2)"; else bad "$1 (exit $CODE, want $2)"; fi
}
has() { # <name> <substring of OUT>
  case "$OUT" in *"$2"*) ok "$1" ;; *) bad "$1 [missing: $2]" ;; esac
}
hasnt() { # <name> <substring of OUT>
  case "$OUT" in *"$2"*) bad "$1 [present: $2]" ;; *) ok "$1" ;; esac
}
finish() {
  echo "$(basename "$0"): $PASS passed, $FAIL failed"
  [ "$FAIL" -eq 0 ]
  exit
}

g() { "$REAL_GIT" "$@"; }

# A main checkout with a .env, and linked worktrees under $TMP/trees.
make_repo() { # <worktree name…>
  local n
  MAIN="$TMP/main-checkout"
  g init -q -b main "$MAIN"
  printf '.env\nwt-db.config\n*.ignored\n' > "$MAIN/.gitignore"
  g -C "$MAIN" add .gitignore
  g -C "$MAIN" commit -qm init
  cat > "$MAIN/.env" <<'ENV'
# shared secrets
API_KEY="s3cret=value"
DATABASE_URL="postgresql://dev:pa%40ss@localhost:5999/app_dev?schema=public"
SHADOW_DATABASE_URL="postgresql://dev:pw@localhost:5999/app_dev_shadow"
DB_POOL_MAX=20
ENV
  for n in "$@"; do g -C "$MAIN" worktree add -q -b "b-$n" "$TMP/trees/$n" main; done
}

# The fake psql: a state file `name|is_template|connections|comment`, and a log
# of every statement it was sent.
use_fake_psql() {
  export WT_PSQL="$TEST_DIR/fakes/psql" FAKE_DBS="$TMP/dbs" FAKE_SQL_LOG="$TMP/sql.log"
  : > "$FAKE_DBS"
  : > "$FAKE_SQL_LOG"
}
sql_log_has() { grep -qF -- "$1" "$FAKE_SQL_LOG"; }
no_sql() { [ ! -s "$FAKE_SQL_LOG" ]; }
db_there() { grep -q "^$1|" "$FAKE_DBS"; }
db_gone() { ! db_there "$1"; }
file_has() { grep -qF -- "$2" "$1"; }
file_lacks() { ! grep -qF -- "$2" "$1"; }
line_count() { [ "$(grep -cE -- "$2" "$1")" -eq "$3" ]; } # <file> <regex> <count>

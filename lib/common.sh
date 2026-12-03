# shellcheck shell=bash
# common.sh — configuration, naming, name gates and the psql runner.
# Sourced by every command in bin/. Bash 3.2 compatible (the one macOS ships):
# no associative arrays, and lists are newline-delimited strings because
# "${ARR[@]}" on an EMPTY array aborts under `set -u` there.

WT_NL='
'

wt_die() { # <message> [exit code]
  printf 'ERROR: %s\n' "$1" >&2
  exit "${2:-1}"
}

# Print a command's header comment as its help text.
wt_usage() { # <script path>
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$1"
}

# ── Repository roots ─────────────────────────────────────────────────────────
# WT_ROOT    this worktree.
# MAIN_ROOT  the main checkout: the parent of the common git directory. Its env
#            file is the source of truth for everything a clone does not own.
wt_locate_roots() {
  local common
  WT_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || return 1
  common="$(git rev-parse --git-common-dir 2>/dev/null)" || return 1
  MAIN_ROOT="${WT_MAIN_ROOT:-$(cd "$(dirname "$common")" && pwd -P)}"
  WT_ROOT="$(cd "$WT_ROOT" && pwd -P)"
}

# ── Configuration ────────────────────────────────────────────────────────────
# Every key the tool reads. An unknown key in a config file is an error: a typo
# in a file that decides what may be dropped must not pass silently.
WT_CONFIG_KEYS="
WT_DB_PREFIX WT_DB_TEMPLATE WT_DB_MAIN WT_DB_MAINT WT_DB_PROTECTED WT_DB_SHADOW_SUFFIX
WT_DB_ADMIN_URL WT_DB_ALLOWED_HOSTS WT_DB_URL_KEY WT_PSQL WT_PG_CONTAINER WT_DISK_FLOOR_GIB
WT_ENV_FILE WT_ENV_FORCE WT_ENV_PIN WT_ENV_DROP WT_ENV_DEFAULTS WT_ENV_DERIVED_URLS
WT_POOL_KEY WT_POOL_MAX WT_POOL_MAX_PROD WT_PREVIEW_URL_KEY WT_PREVIEW_PORT
WT_BUILD_DIRS WT_INIT_PRE_CMD
WT_BASE_REMOTE WT_BASE_BRANCH
WT_TEMPLATE_PRE_CMD WT_TEMPLATE_MIGRATE_CMD WT_TEMPLATE_SEED_CMD WT_TEMPLATE_POST_CMD
WT_TEMPLATE_SQL WT_TEMPLATE_CHECKS WT_TEMPLATE_STATUS_CMD
WT_REAP_MIN_AGE_HOURS WT_REAP_ARCHIVE_PREFIX WT_REAP_LOGS_GLOB WT_REAP_GENERATED_DIRS
WT_REAP_REPORT_GLOBS WT_REAP_ENV_BACKUP_SUFFIXES WT_REAP_AGENTS_BEGIN WT_REAP_AGENTS_END
WT_REAP_LAUNCH_JSON WT_REAP_RECORDS_DIR WT_REAP_RECORDS_GLOBS WT_REAP_RECORDS_ARCHIVE
"

wt_is_config_key() {
  case " $(printf '%s' "$WT_CONFIG_KEYS" | tr '\n' ' ') " in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

# The file is PARSED, never sourced: KEY=VALUE lines, `#` comments, one optional
# pair of surrounding quotes. A variable already in the environment wins.
wt_read_config_file() { # <path>
  local line key val n=0
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in
      WT_*=*) ;;
      *) wt_die "$1:$n: expected WT_KEY=VALUE, got: $line" 2 ;;
    esac
    key="${line%%=*}"
    val="${line#*=}"
    wt_is_config_key "$key" || wt_die "$1:$n: unknown key '$key' (see wt-db.config.example)." 2
    case "$val" in
      \"*\") val="${val#\"}"; val="${val%\"}" ;;
      \'*\') val="${val#\'}"; val="${val%\'}" ;;
    esac
    if [ -z "${!key+set}" ]; then
      export "$key=$val"
    fi
  done < "$1"
}

wt_load_config() {
  WT_CONFIG_PATH=""
  if [ -n "${WT_DB_CONFIG:-}" ]; then
    [ -r "$WT_DB_CONFIG" ] || wt_die "WT_DB_CONFIG names '$WT_DB_CONFIG', which cannot be read." 2
    WT_CONFIG_PATH="$WT_DB_CONFIG"
  elif [ -r "${WT_ROOT:-}/wt-db.config" ]; then
    WT_CONFIG_PATH="$WT_ROOT/wt-db.config"
  elif [ -r "${MAIN_ROOT:-}/wt-db.config" ]; then
    WT_CONFIG_PATH="$MAIN_ROOT/wt-db.config"
  fi
  [ -n "$WT_CONFIG_PATH" ] && wt_read_config_file "$WT_CONFIG_PATH"

  export WT_DB_PREFIX="${WT_DB_PREFIX-app_wt_}"
  export WT_DB_TEMPLATE="${WT_DB_TEMPLATE-app_template}"
  export WT_DB_MAIN="${WT_DB_MAIN-app_dev}"
  export WT_DB_MAINT="${WT_DB_MAINT-postgres}"
  export WT_DB_PROTECTED="${WT_DB_PROTECTED-}"
  export WT_DB_SHADOW_SUFFIX="${WT_DB_SHADOW_SUFFIX-_shadow}"
  export WT_DB_ADMIN_URL="${WT_DB_ADMIN_URL-}"
  export WT_DB_ALLOWED_HOSTS="${WT_DB_ALLOWED_HOSTS-localhost 127.0.0.1 ::1}"
  export WT_DB_URL_KEY="${WT_DB_URL_KEY-DATABASE_URL}"
  export WT_PSQL="${WT_PSQL-}"
  export WT_PG_CONTAINER="${WT_PG_CONTAINER-}"
  export WT_DISK_FLOOR_GIB="${WT_DISK_FLOOR_GIB-10}"
  export WT_ENV_FILE="${WT_ENV_FILE-.env}"
  export WT_ENV_FORCE="${WT_ENV_FORCE-}"
  export WT_ENV_PIN="${WT_ENV_PIN-}"
  export WT_ENV_DROP="${WT_ENV_DROP-SHADOW_DATABASE_URL}"
  export WT_ENV_DEFAULTS="${WT_ENV_DEFAULTS-}"
  export WT_ENV_DERIVED_URLS="${WT_ENV_DERIVED_URLS-}"
  export WT_POOL_KEY="${WT_POOL_KEY-DB_POOL_MAX}"
  export WT_POOL_MAX="${WT_POOL_MAX-5}"
  export WT_POOL_MAX_PROD="${WT_POOL_MAX_PROD-20}"
  export WT_PREVIEW_URL_KEY="${WT_PREVIEW_URL_KEY-PUBLIC_URL}"
  export WT_PREVIEW_PORT="${WT_PREVIEW_PORT-3000}"
  export WT_BUILD_DIRS="${WT_BUILD_DIRS-}"
  export WT_INIT_PRE_CMD="${WT_INIT_PRE_CMD-}"
  export WT_BASE_REMOTE="${WT_BASE_REMOTE-origin}"
  export WT_BASE_BRANCH="${WT_BASE_BRANCH-main}"
  export WT_TEMPLATE_PRE_CMD="${WT_TEMPLATE_PRE_CMD-}"
  export WT_TEMPLATE_MIGRATE_CMD="${WT_TEMPLATE_MIGRATE_CMD-}"
  export WT_TEMPLATE_SEED_CMD="${WT_TEMPLATE_SEED_CMD-}"
  export WT_TEMPLATE_POST_CMD="${WT_TEMPLATE_POST_CMD-}"
  export WT_TEMPLATE_SQL="${WT_TEMPLATE_SQL-}"
  export WT_TEMPLATE_CHECKS="${WT_TEMPLATE_CHECKS-}"
  export WT_TEMPLATE_STATUS_CMD="${WT_TEMPLATE_STATUS_CMD-}"
  wt_validate_config
}

# The config decides what may be dropped, so an unsafe one is refused before
# anything else happens. Exit 2, naming the key.
wt_validate_config() {
  local LC_ALL=C name
  if ! [[ "$WT_DB_PREFIX" =~ ^[a-z][a-z0-9_]{2,30}_$ ]]; then
    wt_die "WT_DB_PREFIX '$WT_DB_PREFIX' must be 4-32 characters of [a-z0-9_], start with a letter and end with '_'." 2
  fi
  if ! [[ "$WT_DB_TEMPLATE" =~ ^[a-z][a-z0-9_]{0,57}$ ]]; then
    wt_die "WT_DB_TEMPLATE '$WT_DB_TEMPLATE' must be 1-58 characters of [a-z0-9_] and start with a letter." 2
  fi
  if ! [[ "$WT_DB_SHADOW_SUFFIX" =~ ^_[a-z0-9_]{1,12}$ ]]; then
    wt_die "WT_DB_SHADOW_SUFFIX '$WT_DB_SHADOW_SUFFIX' must be '_' and 1-12 characters of [a-z0-9_]." 2
  fi
  [ -n "$WT_DB_MAIN" ] || wt_die "WT_DB_MAIN is empty: name the shared dev database, so it can be protected." 2
  [ -n "$WT_DB_MAINT" ] || wt_die "WT_DB_MAINT is empty: name the database administrative SQL connects to." 2
  for name in $WT_DB_TEMPLATE $WT_DB_MAIN $WT_DB_MAINT $WT_DB_PROTECTED; do
    case "$name" in
      "$WT_DB_PREFIX"*) wt_die "'$name' is protected but starts with WT_DB_PREFIX '$WT_DB_PREFIX'. Choose a prefix only clones carry." 2 ;;
    esac
  done
  for name in $WT_DB_MAIN $WT_DB_MAINT $WT_DB_PROTECTED; do
    case "$name" in
      "$WT_DB_TEMPLATE"|"${WT_DB_TEMPLATE}_next"|"${WT_DB_TEMPLATE}_prev")
        wt_die "'$name' is protected but is a name wt-db-template-refresh drops or renames (WT_DB_TEMPLATE '$WT_DB_TEMPLATE')." 2 ;;
    esac
  done
  for name in WT_DISK_FLOOR_GIB WT_POOL_MAX WT_POOL_MAX_PROD; do
    [[ "${!name}" =~ ^[0-9]+$ ]] || wt_die "$name '${!name}' must be a whole number." 2
  done
}

# ── Names ────────────────────────────────────────────────────────────────────
# The ONE derivation: basename → lowercase → every non-[a-z0-9] run becomes `_`
# → trim edge `_`. init, cleanup and the reaper must agree byte for byte.
wt_slugify() {
  printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C sed -E 's/[^a-z0-9]+/_/g; s/^_+//; s/_+$//'
}

# Cut at 63 bytes as Postgres would, so a live tree is recognised whatever its name.
wt_db_for_path() {
  local slug
  slug="$(wt_slugify "$(basename "$1")")"
  [ -n "$slug" ] || return 1
  printf '%s%s' "$WT_DB_PREFIX" "$slug" | cut -c1-63
}

# Names init would refuse: too long for the shadow companion to stay distinct, or
# ending in the shadow suffix (it would be another tree's companion).
wt_check_db_name() { # <database> <worktree basename>
  local max=$((63 - ${#WT_DB_SHADOW_SUFFIX}))
  [ "${#1}" -le "$max" ] || wt_die "worktree '$2' derives '$1' (${#1}+ characters); the limit is $max. Rename the worktree directory." 2
  case "$1" in
    *"$WT_DB_SHADOW_SUFFIX") wt_die "worktree '$2' derives '$1', which reads as another worktree's '$WT_DB_SHADOW_SUFFIX' companion. Rename the worktree directory." 2 ;;
  esac
}

wt_protected_names() {
  printf '%s\n' postgres template0 template1 \
    "$WT_DB_MAIN" "${WT_DB_MAIN}${WT_DB_SHADOW_SUFFIX}" "$WT_DB_MAINT" \
    "$WT_DB_TEMPLATE" "${WT_DB_TEMPLATE}_next" "${WT_DB_TEMPLATE}_prev"
  local n
  for n in $WT_DB_PROTECTED; do printf '%s\n' "$n"; done
}

# GATE 1. Nothing outside the prefix is droppable, and the shared and system
# databases are denied by name as well: the price of a regex someone loosens
# later is the shared dev database.
wt_is_droppable_name() {
  local LC_ALL=C name="$1" rest
  case "$WT_NL$(wt_protected_names)$WT_NL" in
    *"$WT_NL$name$WT_NL"*)
      echo "REFUSED: '$name' is a protected database; this tool never drops it." >&2
      return 1 ;;
  esac
  rest="${name#"$WT_DB_PREFIX"}"
  if [ "$rest" = "$name" ] || ! [[ "$rest" =~ ^[a-z0-9_]+$ ]]; then
    echo "REFUSED: '$name' is not a per-worktree database (must match ^${WT_DB_PREFIX}[a-z0-9_]+\$)." >&2
    return 1
  fi
}

# ── The live set ─────────────────────────────────────────────────────────────
# `git worktree list` is the authority on which worktrees exist. A failed or
# empty read is an error, never "nothing is live": an empty live set would make
# every clone an orphan.
wt_live_paths() {
  local out
  out="$(git worktree list --porcelain)" || return 1
  out="$(printf '%s\n' "$out" | sed -n 's/^worktree //p')"
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

wt_live_dbs() {
  local paths path
  paths="$(wt_live_paths)" || return 1
  while IFS= read -r path; do
    wt_db_for_path "$path" || continue
    printf '\n'
  done <<PATHS
$paths
PATHS
}

# ── The connection ───────────────────────────────────────────────────────────
wt_env_value() { # <key> <env file> — the last value wins, quotes stripped
  local v
  [ -f "$2" ] || return 0
  v="$(sed -nE "s/^[[:space:]]*(export[[:space:]]+)?$1[[:space:]]*=[[:space:]]*//p" "$2" | tail -1)"
  v="${v%$'\r'}"
  case "$v" in
    \"*\") v="${v#\"}"; v="${v%\"}" ;;
    \'*\') v="${v#\'}"; v="${v%\'}" ;;
  esac
  printf '%s' "$v"
}

wt_url_decode() { printf '%b' "${1//%/\\x}"; }

# Split the admin URL (WT_DB_ADMIN_URL, else the main checkout's WT_DB_URL_KEY).
# Only hosts in WT_DB_ALLOWED_HOSTS are accepted: these commands create and drop
# databases, so a URL pointing at a remote server is refused.
wt_connection() {
  local url host re allowed ok=0
  url="$WT_DB_ADMIN_URL"
  [ -n "$url" ] || url="$(wt_env_value "$WT_DB_URL_KEY" "$MAIN_ROOT/$WT_ENV_FILE")"
  [ -n "$url" ] || wt_die "no admin URL: set WT_DB_ADMIN_URL, or put $WT_DB_URL_KEY in $MAIN_ROOT/$WT_ENV_FILE." 2
  re='^(postgres(ql)?)://(([^@/?]*)@)?([^/?]*)(/[^?]*)?(\?.*)?$'
  [[ "$url" =~ $re ]] || wt_die "the admin URL is not a postgresql:// URL." 2
  PG_SCHEME="${BASH_REMATCH[1]}"
  PG_USERINFO="${BASH_REMATCH[4]}"
  PG_HOSTPORT="${BASH_REMATCH[5]}"
  PG_QUERY="${BASH_REMATCH[7]}"
  PG_PORT=5432
  case "$PG_HOSTPORT" in
    \[*\]:*) host="${PG_HOSTPORT%%]*}"; host="${host#\[}"; PG_PORT="${PG_HOSTPORT##*:}" ;;
    \[*\])   host="${PG_HOSTPORT%]}"; host="${host#\[}" ;;
    *:*)     host="${PG_HOSTPORT%%:*}"; PG_PORT="${PG_HOSTPORT##*:}" ;;
    *)       host="$PG_HOSTPORT" ;;
  esac
  for allowed in $WT_DB_ALLOWED_HOSTS; do
    [ "$host" = "$allowed" ] && ok=1
  done
  [ -z "$PG_HOSTPORT" ] && ok=1 # a unix socket
  if [ "$ok" -ne 1 ]; then
    case "$host" in *[!A-Za-z0-9._:-]*) host="(unreadable; percent-encode '@' and '/' in the password)" ;; esac
    wt_die "REFUSED: the admin URL's host '$host' is not in WT_DB_ALLOWED_HOSTS ($WT_DB_ALLOWED_HOSTS)." 2
  fi
  PG_USER_ENC="${PG_USERINFO%%:*}"
  PG_PASSWORD=""
  case "$PG_USERINFO" in *:*) PG_PASSWORD="$(wt_url_decode "${PG_USERINFO#*:}")" ;; esac
}

# The application's URL for a database: same credentials and query as the admin URL.
wt_url_for_db() {
  printf '%s://%s%s/%s%s' "$PG_SCHEME" "${PG_USERINFO:+$PG_USERINFO@}" "$PG_HOSTPORT" "$1" "$PG_QUERY"
}

# Host psql if present, else psql inside the container that publishes the port.
WT_PSQL_BIN=""
WT_CONTAINER=""
wt_find_psql() {
  if [ -n "$WT_PSQL_BIN$WT_CONTAINER" ]; then return 0; fi
  if [ -n "$WT_PSQL" ]; then
    command -v "$WT_PSQL" >/dev/null 2>&1 || wt_die "WT_PSQL '$WT_PSQL' is not executable." 2
    WT_PSQL_BIN="$WT_PSQL"
  elif command -v psql >/dev/null 2>&1; then
    WT_PSQL_BIN="$(command -v psql)"
  elif [ -x /opt/homebrew/opt/libpq/bin/psql ]; then
    WT_PSQL_BIN=/opt/homebrew/opt/libpq/bin/psql
  elif [ -x /usr/local/opt/libpq/bin/psql ]; then
    WT_PSQL_BIN=/usr/local/opt/libpq/bin/psql
  elif [ -n "$WT_PG_CONTAINER" ]; then
    WT_CONTAINER="$WT_PG_CONTAINER"
  elif command -v docker >/dev/null 2>&1; then
    WT_CONTAINER="$(docker ps --filter "publish=$PG_PORT" --format '{{.Names}}' 2>/dev/null | head -1 || true)"
  fi
  [ -n "$WT_PSQL_BIN$WT_CONTAINER" ] || wt_die "no psql on this machine and no Postgres container publishing port $PG_PORT."
}

# wt_psql <database> <psql args…>. The password travels in the environment, never
# in argv; ambient PGHOST-style variables cannot redirect the connection.
wt_psql() {
  local db="$1"
  shift
  (
    unset PGHOST PGHOSTADDR PGPORT PGSERVICE PGDATABASE PGUSER
    if [ -n "$PG_PASSWORD" ]; then export PGPASSWORD="$PG_PASSWORD"; fi
    if [ -n "$WT_PSQL_BIN" ]; then
      exec "$WT_PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
        -d "$PG_SCHEME://${PG_USER_ENC:+$PG_USER_ENC@}$PG_HOSTPORT/$db" "$@"
    fi
    exec docker exec -i -e PGPASSWORD "$WT_CONTAINER" \
      psql -X -q -v ON_ERROR_STOP=1 -U "$(wt_url_decode "${PG_USER_ENC:-postgres}")" -d "$db" "$@"
  )
}

wt_sql() { wt_psql "$1" -tAc "$2" </dev/null; }           # <database> <sql>
wt_sql_file() { wt_psql "$1" -f - < "$2"; }                # <database> <path>
wt_sql_quote() { local q="'"; printf "'%s'" "${1//$q/$q$q}"; } # a SQL string literal

# 0 exists · 1 absent · 2 could not tell
wt_db_exists() {
  local out
  out="$(wt_sql "$WT_DB_MAINT" "SELECT count(*) FROM pg_database WHERE datname = $(wt_sql_quote "$1");")" || return 2
  case "$out" in 1) return 0 ;; 0) return 1 ;; *) return 2 ;; esac
}

wt_db_comment() {
  wt_sql "$WT_DB_MAINT" "SELECT coalesce(shobj_description(oid, 'pg_database'), '') FROM pg_database WHERE datname = $(wt_sql_quote "$1");"
}

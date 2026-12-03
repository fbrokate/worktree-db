# shellcheck shell=bash
# env.sh — the per-worktree env file writer. Needs no database.
#
# The file is the main checkout's env file with this worktree's own values on
# top. A rule that lives in a README is skipped by the first session in a hurry,
# so what every clone must carry (its own URL, the pool cap, the pins) is written
# here, by the writer, every time:
#   SET     forced over whatever the main file says: the database URL, the pool
#           cap, WT_ENV_FORCE, WT_ENV_DERIVED_URLS; WT_ENV_PIN (default mode);
#           the preview URL (--preview mode).
#   DROP    never inherited: WT_ENV_DROP; in --preview mode the WT_ENV_PIN keys.
#   KEEP    on a re-run, every line of the existing worktree file whose key the
#           main file does not carry and the writer does not own.
#   DEFAULT appended only when still absent: WT_ENV_DEFAULTS.
# Every other line of the main file passes through untouched.

# "A=1;B=2" → one KEY=VALUE per line.
wt_pairs() { printf '%s\n' "$1" | tr ';' '\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e '/^$/d'; }

wt_check_pairs() { # <config key>
  local LC_ALL=C pair
  while IFS= read -r pair; do
    [ -n "$pair" ] || continue
    [[ "$pair" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || wt_die "$1: '$pair' is not KEY=VALUE (pairs are separated by ';')." 2
  done <<PAIRS
$(wt_pairs "${!1}")
PAIRS
}

wt_check_port() {
  [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$1" -le 65535 ] || wt_die "the preview port must be a number from 1 to 65535, got '$1'." 2
}

wt_env_line() { # <key> <value> — quoted only when the value needs it
  case "$2" in
    *[!A-Za-z0-9_./:@%+,-]*) printf '%s="%s"\n' "$1" "$2" ;;
    *) printf '%s=%s\n' "$1" "$2" ;;
  esac
}

# The lines this writer owns, for one database.
wt_env_set_lines() { # <database url> <mode> <pool> <preview port>
  local pair rest
  wt_env_line "$WT_DB_URL_KEY" "$1"
  if [ -n "$WT_POOL_KEY" ]; then
    case "$3" in
      prod) wt_env_line "$WT_POOL_KEY" "$WT_POOL_MAX_PROD" ;;
      *) wt_env_line "$WT_POOL_KEY" "$WT_POOL_MAX" ;;
    esac
  fi
  # Same server and database, another role's credentials. They are derived, so
  # they are forced: a copied one would point at the main database.
  while IFS= read -r pair; do
    [ -n "$pair" ] || continue
    rest="${1#*://}"
    case "$rest" in *@*) rest="${rest#*@}" ;; esac
    wt_env_line "${pair%%=*}" "${1%%://*}://${pair#*=}@$rest"
  done <<PAIRS
$(wt_pairs "$WT_ENV_DERIVED_URLS")
PAIRS
  while IFS= read -r pair; do
    [ -n "$pair" ] || continue
    wt_env_line "${pair%%=*}" "${pair#*=}"
  done <<PAIRS
$(wt_pairs "$WT_ENV_FORCE"; [ "$2" = preview ] || wt_pairs "$WT_ENV_PIN")
PAIRS
  if [ "$2" = preview ] && [ -n "$WT_PREVIEW_URL_KEY" ]; then
    wt_env_line "$WT_PREVIEW_URL_KEY" "http://localhost:$4"
  fi
}

wt_write_env() { # <main env> <out> <database url> <mode: default|preview> <pool: dev|prod> <preview port>
  local main_env="$1" out="$2" dir rc=0
  [ -f "$main_env" ] || wt_die "the main env file '$main_env' does not exist; every clone's file starts from it."
  if [ "$main_env" = "$out" ] || { [ -e "$out" ] && [ "$main_env" -ef "$out" ]; }; then
    wt_die "REFUSED: '$out' is the main checkout's own env file." 2
  fi
  dir="$(umask 077; mktemp -d)"
  wt_env_set_lines "$3" "$4" "$5" "$6" > "$dir/set"
  {
    printf '%s\n' "$WT_ENV_DROP" | tr ' ' '\n'
    if [ "$4" = preview ]; then wt_pairs "$WT_ENV_PIN" | sed 's/=.*//'; fi
  } > "$dir/drop"
  wt_pairs "$WT_ENV_DEFAULTS" > "$dir/default"
  : > "$dir/prev"
  if [ -f "$out" ]; then cp "$out" "$dir/prev"; fi

  (
    umask 077
    awk '
      function keyof(line,   k) {
        if (!match(line, /^[ \t]*(export[ \t]+)?[A-Za-z_][A-Za-z0-9_]*[ \t]*=/)) return ""
        k = substr(line, 1, RLENGTH - 1)
        sub(/^[ \t]*(export[ \t]+)?/, "", k); sub(/[ \t]+$/, "", k)
        return k
      }
      function flush_set(   i) {
        for (i = 1; i <= ns; i++) if (!(order[i] in done)) { print set[order[i]]; done[order[i]] = 1 }
      }
      phase == "set"  { k = keyof($0); if (!(k in set)) order[++ns] = k; set[k] = $0; next }
      phase == "drop" { if ($0 != "" && !($0 in set)) drop[$0] = 1; next }
      phase == "main" {
        k = keyof($0)
        if (k != "" && k in set)  { if (!(k in done)) { print set[k]; done[k] = 1 }; next }
        if (k != "" && k in drop) next
        if (k != "") done[k] = 1
        print; next
      }
      phase == "prev" {
        if (!flushed) { flush_set(); flushed = 1 }
        k = keyof($0)
        if (k == "" || k in done || k in set || k in drop) next
        done[k] = 1; print; next
      }
      phase == "default" {
        if (!flushed) { flush_set(); flushed = 1 }
        k = keyof($0)
        if (k != "" && !(k in done)) { done[k] = 1; print }
        next
      }
      END { flush_set() }
    ' phase=set "$dir/set" phase=drop "$dir/drop" phase=main "$main_env" \
      phase=prev "$dir/prev" phase=default "$dir/default" > "$dir/new"
  ) || rc=1
  if [ "$rc" -eq 0 ]; then mv "$dir/new" "$out" || rc=1; fi
  rm -rf "$dir"
  return "$rc"
}

# The key names of an env file, never its values.
wt_env_keys() {
  sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=.*/\2/p' "$1"
}

wt_check_env_config() {
  wt_check_pairs WT_ENV_FORCE
  wt_check_pairs WT_ENV_PIN
  wt_check_pairs WT_ENV_DEFAULTS
  wt_check_pairs WT_ENV_DERIVED_URLS
}

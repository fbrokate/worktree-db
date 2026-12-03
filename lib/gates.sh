# shellcheck shell=bash
# gates.sh — what must hold before a command acts. Each gate is one function that
# prints one refusal and returns non-zero; the caller exits.

# The completion marker wt-db-template-refresh writes on a database it built,
# after the checks pass and before the swap. A database comment travels with the
# database through a rename.
WT_GOLDEN_MARKER="wt-db-golden:complete"

# Refuse when the volume holding <path> is under the floor. POSIX `df -Pk` reads
# the same on macOS and Linux; an unreadable answer is refused, never waved through.
wt_disk_gate() {
  local path="$1" kib free=""
  kib="$(df -Pk "$path" 2>/dev/null | awk 'NR==2 {print $4}')" || true
  case "$kib" in ''|*[!0-9]*) ;; *) free=$((kib / 1048576)) ;; esac
  if [ -n "$free" ] && [ "$free" -ge "$WT_DISK_FLOOR_GIB" ]; then
    echo "  ✓ disk: $free GiB free (floor $WT_DISK_FLOOR_GIB GiB)."
    return 0
  fi
  {
    echo "REFUSED: ${free:-an unreadable amount of} GiB free on the volume holding $path; the floor is $WT_DISK_FLOOR_GIB GiB."
    echo "  Nothing was created. Free space first:"
    echo "    wt-reap                     # dry run: which finished worktrees can go"
    echo "    wt-db-cleanup --orphans     # dry run: which databases have no worktree"
  } >&2
  return 1
}

# The golden is shared by every worktree: one built from an unmerged branch hands
# every tree cut from the base branch migrations it does not have. So HEAD must
# equal the freshly fetched base and the tree must be clean.
wt_preflight_gate() { # <repo root>
  local failed="" head base dirty ref="refs/remotes/$WT_BASE_REMOTE/$WT_BASE_BRANCH"
  if ! git -C "$1" fetch --quiet "$WT_BASE_REMOTE" "$WT_BASE_BRANCH" 2>/dev/null; then
    failed="$failed    ✗ git fetch $WT_BASE_REMOTE $WT_BASE_BRANCH failed: cannot prove HEAD is $WT_BASE_BRANCH$WT_NL"
  else
    head="$(git -C "$1" rev-parse HEAD 2>/dev/null || true)"
    base="$(git -C "$1" rev-parse "$ref" 2>/dev/null || true)"
    if [ -z "$head" ] || [ "$head" != "$base" ]; then
      failed="$failed    ✗ HEAD ${head:-?} is not $WT_BASE_REMOTE/$WT_BASE_BRANCH ${base:-?}$WT_NL"
    fi
  fi
  dirty="$(git -C "$1" status --porcelain 2>/dev/null)" || dirty="(git status failed)"
  [ -z "$dirty" ] || failed="$failed    ✗ the tree is not clean: $(printf '%s' "$dirty" | head -5 | tr '\n' ' ')$WT_NL"
  if [ -z "$failed" ]; then
    echo "  ✓ preflight: HEAD is $WT_BASE_REMOTE/$WT_BASE_BRANCH and the tree is clean."
    return 0
  fi
  {
    echo "REFUSED: the golden is shared; it is built only from a clean checkout of $WT_BASE_REMOTE/$WT_BASE_BRANCH."
    printf '%s' "$failed"
    echo "  Nothing was created or dropped. To try a build from a branch: --scratch ${WT_DB_PREFIX}<name>"
  } >&2
  return 1
}

# A pinned variable the caller's shell sets to something else would silently win
# over the pin in the seed.
wt_pin_gate() {
  local pair key failed=0
  while IFS= read -r pair; do
    [ -n "$pair" ] || continue
    key="${pair%%=*}"
    if [ -n "${!key+set}" ] && [ "${!key}" != "${pair#*=}" ]; then
      echo "REFUSED: $key is '${!key}' in this shell, not the pinned '${pair#*=}' (WT_ENV_PIN). Unset it." >&2
      failed=1
    fi
  done <<PAIRS
$(wt_pairs "$WT_ENV_PIN")
PAIRS
  return "$failed"
}

# The seed's own counts, read from the database being BUILT. A seed can exit 0
# having written almost nothing (a stale generated client, a half-finished run).
# File format, one check per line:   label :: = value :: SQL     (or  :: > N ::)
wt_checks_gate() { # <database> <checks file>
  local line label expect sql got want n=0 failed=0
  if [ ! -r "$2" ]; then
    echo "REFUSED: the checks file '$2' (WT_TEMPLATE_CHECKS) cannot be read." >&2
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in
      *" :: "*" :: "*) ;;
      *) echo "REFUSED: malformed check (want 'label :: = value :: SQL'): $line" >&2; return 1 ;;
    esac
    label="${line%% :: *}"
    sql="${line#* :: }"
    expect="${sql%% :: *}"
    sql="${sql#* :: }"
    n=$((n + 1))
    got="$(wt_sql "$1" "$sql")" || got="(query failed)"
    want="${expect#[=>]}"
    want="${want# }"
    case "$expect" in
      '='*) if [ "$got" = "$want" ]; then echo "  ✓ $label: $got"; else echo "  ✗ $label: got '$got', want = $want" >&2; failed=1; fi ;;
      '>'*)
        if [[ "$got" =~ ^[0-9]+$ ]] && [[ "$want" =~ ^[0-9]+$ ]] && [ "$got" -gt "$want" ]; then
          echo "  ✓ $label: $got"
        else
          echo "  ✗ $label: got '$got', want > $want" >&2
          failed=1
        fi ;;
      *) echo "REFUSED: check '$label' must start with '=' or '>', got '$expect'." >&2; return 1 ;;
    esac
  done < "$2"
  if [ "$n" -eq 0 ]; then
    echo "REFUSED: the checks file '$2' holds no check." >&2
    return 1
  fi
  if [ "$failed" -ne 0 ]; then
    echo "REFUSED: $1 was seeded but its checks failed. The current golden is untouched; $1 is left unmarked for inspection." >&2
  fi
  return "$failed"
}

# Before a clone: the golden must exist, be IS_TEMPLATE and carry the marker.
wt_clonable_gate() { # <template>
  local row
  row="$(wt_sql "$WT_DB_MAINT" "SELECT datistemplate::text || '|' || coalesce(shobj_description(oid, 'pg_database'), '') FROM pg_database WHERE datname = $(wt_sql_quote "$1");")" || row=""
  case "$row" in
    "true|$WT_GOLDEN_MARKER"*)
      echo "  ✓ golden: $1 is a completed build (${row#true|})."
      return 0 ;;
  esac
  {
    if [ -z "$row" ]; then
      echo "REFUSED: the golden '$1' does not exist (or could not be read). Nothing was cloned."
    else
      echo "REFUSED: the golden '$1' is not a completed build (is_template|comment = '$row'). Nothing was cloned."
    fi
    echo "  From a clean checkout of $WT_BASE_REMOTE/$WT_BASE_BRANCH:  wt-db-template-refresh"
  } >&2
  return 1
}

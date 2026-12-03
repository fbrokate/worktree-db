# shellcheck shell=bash
# owner.sh — whose clone is it?
#
# A clone's name comes from its worktree's directory name, and directory names
# are reused: a NEW worktree with a retired one's name finds `<prefix><slug>`
# already there. "Already exists, skipping" is right for the same tree running
# init twice and wrong for a different tree, which would inherit another tree's
# data and migrations. The path cannot tell them apart.
#
# So every clone carries an OWNER TOKEN: a random value written at clone time to
# the tree's own git admin directory (never committed, and deleted with the tree
# by `git worktree remove`) and stamped on the database (COMMENT ON DATABASE).
#   SAME      the tree's token is the database's    → the idempotent skip
#   UNMARKED  the database carries no owner marker  → REFUSED; --adopt stamps it
#   FOREIGN   the database carries ANOTHER token    → REFUSED, --adopt or not
# Nothing here drops anything: the refusal prints the cure.

WT_OWNER_PREFIX="wt-db-owner v1"

# A fresh 128-bit token, hex.
wt_new_token() { od -An -N16 -tx1 /dev/urandom | tr -d ' \n'; }

# The path is for a person, and for the orphan sweep's owner gate; only the
# token decides ownership.
wt_owner_marker() { printf '%s token=%s path=%s' "$WT_OWNER_PREFIX" "$1" "$2"; }

wt_marker_token() {
  case "$1" in
    "$WT_OWNER_PREFIX token="*)
      local rest="${1#"$WT_OWNER_PREFIX token="}"
      printf '%s' "${rest%% *}" ;;
  esac
}

wt_marker_path() {
  case "$1" in
    "$WT_OWNER_PREFIX token="*" path="*) printf '%s' "${1#* path=}" ;;
  esac
}

wt_owner_verdict() { # <database comment> <this tree's token> → SAME | UNMARKED | FOREIGN
  local token
  token="$(wt_marker_token "$1")"
  if [ -z "$token" ]; then
    printf 'UNMARKED'
  elif [ -n "$2" ] && [ "$token" = "$2" ]; then
    printf 'SAME'
  else
    printf 'FOREIGN'
  fi
}

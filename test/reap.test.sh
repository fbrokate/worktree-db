#!/usr/bin/env bash
# wt-reap against a throwaway origin, checkout and worktrees. The cost of a wrong
# REAP is uncommitted work deleted from under someone, so the real script decides
# and the assertions read what it decided and what it did.
# shellcheck source=test/lib.sh
. "$(dirname "$0")/lib.sh"
command -v lsof >/dev/null 2>&1 || { echo "reap.test.sh: skipped, no lsof"; exit 0; }

# shellcheck disable=SC2119 # no worktrees yet
make_repo
g clone -q --bare "$MAIN" "$TMP/origin.git"
g -C "$MAIN" remote add origin "$TMP/origin.git"
g -C "$MAIN" fetch -q origin
mkdir -p "$MAIN/.claude"
printf '{"version":1,"configurations":[{"name":"dev"}]}\n' > "$MAIN/.claude/launch.json"
mkdir "$MAIN/archive" "$MAIN/src"
echo code > "$MAIN/src/code"
echo "a record" > "$MAIN/archive/r.md"
printf 'notes/\n.build-out/\ninner-wt/\n' >> "$MAIN/.gitignore"
g -C "$MAIN" add .gitignore .claude/launch.json archive/r.md src/code
g -C "$MAIN" commit -qm base
g -C "$MAIN" push -q origin main

T="$TMP/trees"
add() { g -C "$MAIN" worktree add -q -b "f-$1" "${2:-$T}/$1" main; }
ahead() { echo x > "$T/$1/$1.txt"; g -C "$T/$1" add "$1.txt"; g -C "$T/$1" commit -qm "$1"; }
for n in merged hold closed open dirty young outer locked kept build agents agentshand launch launchedit env envreal \
  logs logsmod scratch listed twoclass unlanded fresh recs recsmissing busy; do add "$n"; done
for n in hold closed open unlanded; do ahead "$n"; done
g -C "$MAIN" worktree add -q -b f-inner "$T/outer/inner-wt" main
g -C "$MAIN" worktree add -q --detach "$T/detached" main
echo edit >> "$T/dirty/.gitignore"
g -C "$MAIN" worktree lock "$T/locked"
mkdir "$T/build/.build-out"
BLOCK='<!-- BEGIN:nextjs-agent-rules -->
generated
<!-- END:nextjs-agent-rules -->'
echo "$BLOCK" > "$T/agents/AGENTS.md"
printf 'mine\n%s\n' "$BLOCK" > "$T/agentshand/AGENTS.md"
printf '{"version":1,"configurations":[{"name":"dev"},{"name":"extra"}]}\n' > "$T/launch/.claude/launch.json"
printf '{"version":1,"configurations":[{"name":"changed"}]}\n' > "$T/launchedit/.claude/launch.json"
echo k > "$T/env/.env.bak.1"
echo k > "$T/envreal/.env.production"
mkdir "$T/logs/a-logs" "$T/logsmod/a-logs"
echo n > "$T/logs/a-logs/n.md"
echo n > "$T/logsmod/a-logs/n.md"
echo edit >> "$T/logsmod/.gitignore"
echo l > "$T/scratch/run.log"
mkdir "$T/scratch/test-results-1" "$TMP/outside"
echo r > "$T/scratch/test-results-1/r"
echo precious > "$TMP/outside/precious.txt"
ln -s "$TMP/outside" "$T/scratch/src/generated"
echo odd > "$T/listed/odd.bin"
echo "$BLOCK" > "$T/twoclass/AGENTS.md"
echo k > "$T/twoclass/.env.bak"
echo l > "$T/unlanded/run.log"
echo l > "$T/fresh/run.log"
mkdir "$T/recs/notes" "$T/recsmissing/notes"
echo "a record" > "$T/recs/notes/same-bytes.md"
echo "never archived" > "$T/recsmissing/notes/r.md"
echo "a log nobody archives" > "$T/recs/notes/x.log"

# Make every tree but `young` look 100 hours old. The reaper reads activity from
# the .git file, the gitdir HEAD and the timestamps INSIDE the reflog.
python3 - "$T" <<'PY'
import os, re, sys, time
t = time.time() - 100 * 3600
root = sys.argv[1]
for wt in [os.path.join(root, d) for d in os.listdir(root)] + [os.path.join(root, "outer", "inner-wt")]:
    if os.path.basename(wt) == "young":
        continue
    gitdir = open(os.path.join(wt, ".git")).read().split(":", 1)[1].strip()
    log = os.path.join(gitdir, "logs", "HEAD")
    if os.path.exists(log):
        text = re.sub(r"> \d{9,11} ", "> %d " % t, open(log).read())
        open(log, "w").write(text)
    os.utime(os.path.join(gitdir, "HEAD"), (t, t))
    for base, dirs, files in os.walk(wt):
        for e in dirs + files:
            os.utime(os.path.join(base, e), (t, t), follow_symlinks=False)
    os.utime(wt, (t, t))
PY
touch "$T/fresh/run.log"

mkdir "$TMP/gh"
cat > "$TMP/gh/gh" <<'GH'
#!/bin/sh
case "$*" in
  *"--head f-closed "*) echo '[{"number":7,"state":"CLOSED"}]' ;;
  *"--head f-open "*) echo '[{"number":8,"state":"OPEN"}]' ;;
  *) echo '[]' ;;
esac
GH
chmod +x "$TMP/gh/gh"
export PATH="$TMP/gh:$PATH" WT_BUILD_DIRS=.build-out WT_REAP_RECORDS_DIR=notes WT_REAP_RECORDS_ARCHIVE=archive
echo 'listed odd.bin misc  # looked at' > "$TMP/scratch-file"
# A process of our own, standing in `busy`; stopped by its PID below.
(cd "$T/busy" && exec sleep 600) &
BUSY=$!
trap 'kill "$BUSY" 2>/dev/null; rm -rf "$TMP"' EXIT
cd "$MAIN" || exit 1

plan() { run "$BIN/wt-reap" --json --keep kept "$@"; }
verdict() { # <tree> <VERDICT> [substring of the rule]
  printf '%s' "$OUT" | python3 -c '
import json, os, sys
rep = json.load(sys.stdin)
row = [r for r in rep["rows"] if os.path.basename(r["path"]) == sys.argv[1]][0]
ok = row["verdict"] == sys.argv[2] and sys.argv[3] in row["rule"]
sys.exit(0 if ok else "%s: %s (%s)" % (sys.argv[1], row["verdict"], row["rule"]))' "$1" "$2" "${3:-}"
}
is() { local o="$OUT"; if verdict "$@" 2>"$TMP/why"; then ok "$1 is $2${3:+: $3}"; else OUT="$(cat "$TMP/why")"; bad "$1 is $2${3:+: $3}"; OUT="$o"; fi; }

echo "the plan, with no flag"
plan
code_is "dry run" 0
is main-checkout KEEP "main checkout"
is merged REAP "HEAD is an ancestor"
is closed REAP "PR #7 is CLOSED"
is detached REAP "detached at an ancestor"
is outer REAP
is inner-wt REAP
is recs REAP
is open KEEP "PR #8 is OPEN"
is hold HOLD "no PR"
is young KEEP "younger than"
is locked KEEP locked
is kept KEEP "--keep kept"
is busy KEEP "running process"
is build KEEP "build output present"
is recsmissing KEEP "records not archived"
for n in dirty agents agentshand launch launchedit env envreal logs logsmod scratch listed twoclass unlanded fresh; do is "$n" DIRTY; done
check "the nested tree is removed before the one around it" python3 -c '
import json, sys
o = [p.rsplit("/", 1)[1] for p in json.loads(sys.argv[1])["removal_order"]]
sys.exit(0 if o.index("inner-wt") < o.index("outer") else 1)' "$OUT"
has "the projected database uses the prefix" '"app_wt_merged"'
check "nothing was removed" test -d "$T/merged"

echo "each harmless-dirt flag covers its own class, on landed trees only"
plan --agents-md-is-clean
is agents REAP
is agentshand DIRTY
is twoclass DIRTY
plan --launch-json-is-clean
is launch REAP
is launchedit DIRTY
plan --env-backups-are-clean
is env REAP
is envreal DIRTY
plan --logs-only-is-clean
is logs REAP
is logsmod DIRTY
plan --scratch-is-clean
is scratch REAP
is listed DIRTY
is unlanded DIRTY "not landed"
is fresh DIRTY
plan --scratch-is-clean --scratch-file "$TMP/scratch-file"
is listed REAP
plan --agents-md-is-clean --env-backups-are-clean
is twoclass REAP
plan --archive-holds
is hold REAP "refs/archive/worktrees/hold"
is unlanded DIRTY
check "a plan writes no archive ref" test -z "$(g for-each-ref refs/archive)"
check "a plan discards nothing" test -f "$T/agents/AGENTS.md"

echo "flags"
for a in --yess -y "--limit x" "--limit -1" "--min-age-hours x" "--yes --dry-run" "--scratch-file $TMP/scratch-file" --keep; do
  # shellcheck disable=SC2086 # the pair is two arguments
  run "$BIN/wt-reap" $a
  code_is "refuses $a" 2
done
cd "$T/merged" || exit 1
run "$BIN/wt-reap" --yes --keep kept
code_is "--yes from inside a tree it would reap" 1
check "nothing was removed" test -d "$T/detached"
cd "$MAIN" || exit 1
run "$BIN/wt-reap" --yes --limit 0
check "--limit 0 removes nothing" test -d "$T/merged"
g -C "$MAIN" remote set-url origin "$TMP/nowhere.git"
run "$BIN/wt-reap" --yes
code_is "a base that cannot be fetched" 1
g -C "$MAIN" remote set-url origin "$TMP/origin.git"

echo "--yes removes what the plan said, and only that"
run "$BIN/wt-reap" --yes --keep kept --agents-md-is-clean --launch-json-is-clean --env-backups-are-clean \
  --logs-only-is-clean --scratch-is-clean --scratch-file "$TMP/scratch-file" --archive-holds
code_is "execute" 0
for n in merged closed detached outer recs agents launch env logs scratch listed twoclass hold; do check "$n is gone" test ! -e "$T/$n"; done
for n in dirty young open locked kept busy build recsmissing agentshand launchedit envreal logsmod unlanded fresh; do check "$n remains" test -d "$T/$n"; done
check "a symlink's target is untouched" file_has "$TMP/outside/precious.txt" precious
check "the HOLD's commit is kept as a ref" g rev-parse -q --verify refs/archive/worktrees/hold
check "a merged branch is deleted" test -z "$(g branch --list f-merged)"
check "an unmerged branch is kept" test -n "$(g branch --list f-closed)"
check "dirty work is untouched" file_has "$T/dirty/.gitignore" edit
kill "$BUSY"
wait "$BUSY" 2>/dev/null
plan
is busy REAP
finish

#!/usr/bin/env python3
"""wt-reap: retire the git worktrees whose work is already on the base branch.

Launched through bin/wt-reap, which loads the configuration. The rules and the
options are in HELP below; the safety posture, in one place:

  - Dry run by default; only the literal --yes removes anything.
  - --yes fetches the base, then re-checks HEAD, dirt, processes and build output
    immediately before EACH removal, not once at planning time.
  - `git worktree remove` runs WITHOUT --force; a refusal is listed, never forced.
  - A branch is deleted with -d, never -D, and only when it is an ancestor of the
    base. Every other branch is kept, so no commit becomes unreachable.
  - It refuses to run --yes from inside a worktree it would reap.
  - It never touches a database: the follow-up is `wt-db-cleanup --orphans`.
"""

import fnmatch
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor



def conf(key, default):
    """bin/wt-reap exports the WT_* configuration (wt-db.config.example)."""
    return os.environ.get(key, default)


REMOTE = conf("WT_BASE_REMOTE", "origin")
BASE_BRANCH = conf("WT_BASE_BRANCH", "main")
BASE_REF = "%s/%s" % (REMOTE, BASE_BRANCH)
ARCHIVE_PREFIX = conf("WT_REAP_ARCHIVE_PREFIX", "refs/archive/worktrees/")
DB_PREFIX = conf("WT_DB_PREFIX", "app_wt_")
BUILD_DIRS = conf("WT_BUILD_DIRS", "").split()
VERDICT_ORDER = ["REAP", "DIRTY", "HOLD", "KEEP"]

# Harmless-dirt classes: the flag that enables each, in the order they print.
CLASS_FLAGS = {
    "logs": "--logs-only-is-clean",
    "agents-md": "--agents-md-is-clean",
    "launch-json": "--launch-json-is-clean",
    "env-backup": "--env-backups-are-clean",
    "scratch": "--scratch-is-clean",
}
FLAG_CLASS = {v: k for k, v in CLASS_FLAGS.items()}

HELP = """wt-reap [options]   DRY RUN by default; only the literal --yes removes anything.
REAP  LANDED: HEAD is an ancestor of the base (WT_BASE_REMOTE/WT_BASE_BRANCH), or the branch's PR is
      MERGED/CLOSED (needs gh), or detached at an ancestor; and no KEEP rule applies.
KEEP  main checkout, --keep GLOB / --keep-file, locked, a process with its cwd inside, younger than
      --min-age-hours (24), not an ancestor with an OPEN PR, or holding a nested worktree not reaped;
      or still holding build output (WT_BUILD_DIRS): it is ignored, so no dirt check sees it;
      or holding records (WT_REAP_RECORDS_DIR) whose bytes are not in WT_REAP_RECORDS_ARCHIVE on the base:
      `git worktree remove` deletes ignored files.
DIRTY uncommitted or untracked files: listed, never reaped.  HOLD: no rule decides.
Harmless-dirt flags. Each applies ONLY to a LANDED tree, only when EVERY dirty path is in an enabled
class, only when nothing under the path was touched within --min-age-hours; --yes re-checks, then
discards exactly those paths (never a symlink followed, never outside the tree) and removes the tree:
  --logs-only-is-clean     untracked top-level log dirs (WT_REAP_LOGS_GLOB, default *-logs)
  --agents-md-is-clean     an untracked root AGENTS.md that is exactly one generated block
                           (WT_REAP_AGENTS_BEGIN / _END; default: the one `next dev` writes)
  --launch-json-is-clean   a modified WT_REAP_LAUNCH_JSON (default .claude/launch.json) that only ADDS
                           configurations (restored from HEAD)
  --env-backups-are-clean  untracked root .env.<suffix> copies (WT_REAP_ENV_BACKUP_SUFFIXES, default
                           "bak golden copied pinned"); never a name a framework loads
  --scratch-is-clean       untracked scratch: root *.log/*.out, WT_REAP_GENERATED_DIRS, root
                           WT_REAP_REPORT_GLOBS dirs, and exact lines of --scratch-file PATH
                           ("<tree name> <path as git status prints it> <class>  # note")
--archive-holds  a CLEAN HOLD tree shows REAP (archive); --yes writes the local ref
      refs/archive/worktrees/<name> at its HEAD first (never pushed), then removes the tree.
--yes fetches the base, re-checks HEAD + dirt + process right before EACH removal, runs `git worktree
      remove` WITHOUT --force (refusals listed, never forced), nested worktrees before parents,
      `git branch -d` only for a branch already merged into the base (never -D), then prunes.
It refuses to run from inside a worktree it would reap, and never touches a database: the follow-up is
`wt-db-cleanup --orphans`.   Exit 1 if any removal was refused.
Options: --min-age-hours N  --keep GLOB (repeatable)  --keep-file PATH  --limit N  --json  --dry-run  --yes
         --logs-only-is-clean  --agents-md-is-clean  --launch-json-is-clean  --env-backups-are-clean
         --scratch-is-clean  --scratch-file PATH (repeatable)  --archive-holds  -h  --help"""


def die(msg, code=2):
    sys.stderr.write("ERROR: %s\n" % msg)
    sys.exit(code)


# ── arguments ────────────────────────────────────────────────────────────────
def parse_args(argv):
    opts = {
        "yes": False,
        "dry_run": False,
        "min_age_hours": None,
        "keep": [],
        "keep_file": [],
        "limit": None,
        "json": False,
        "clean": set(),
        "scratch_file": [],
        "archive_holds": False,
    }
    i = 0

    def value(flag):
        nonlocal i
        i += 1
        if i >= len(argv):
            die("%s needs a value." % flag)
        return argv[i]

    while i < len(argv):
        a = argv[i]
        if a in ("-h", "--help"):
            print(HELP)
            sys.exit(0)
        elif a == "--yes":
            opts["yes"] = True
        elif a == "--dry-run":
            opts["dry_run"] = True
        elif a == "--json":
            opts["json"] = True
        elif a in FLAG_CLASS:
            opts["clean"].add(FLAG_CLASS[a])
        elif a == "--scratch-file":
            opts["scratch_file"].append(value(a))
        elif a == "--archive-holds":
            opts["archive_holds"] = True
        elif a == "--min-age-hours":
            try:
                opts["min_age_hours"] = float(value(a))
            except ValueError:
                die("--min-age-hours needs a number.")
        elif a == "--keep":
            opts["keep"].append(value(a))
        elif a == "--keep-file":
            opts["keep_file"].append(value(a))
        elif a == "--limit":
            try:
                opts["limit"] = int(value(a))
            except ValueError:
                die("--limit needs an integer.")
            if opts["limit"] < 0:
                die("--limit must be >= 0.")
        else:
            die("unknown argument '%s' (see --help). Only the literal --yes executes." % a)
        i += 1
    if opts["min_age_hours"] is None:
        try:
            opts["min_age_hours"] = float(conf("WT_REAP_MIN_AGE_HOURS", "24"))
        except ValueError:
            die("WT_REAP_MIN_AGE_HOURS must be a number.")
    if opts["yes"] and opts["dry_run"]:
        die("--yes and --dry-run contradict each other.")
    if opts["scratch_file"] and "scratch" not in opts["clean"]:
        die("--scratch-file names scratch for --scratch-is-clean; pass that flag too.")
    return opts


# ── git / process plumbing ───────────────────────────────────────────────────
def git(args, cwd):
    env = dict(os.environ)
    env["GIT_OPTIONAL_LOCKS"] = "0"  # a status read must not bump index mtimes
    env["LC_ALL"] = "C"
    try:
        return subprocess.run(
            ["git"] + args, cwd=cwd, capture_output=True, text=True, env=env
        )
    except (FileNotFoundError, NotADirectoryError):
        # The tree vanished between listing and reading (another hand removed it):
        # a failed read, which every caller already treats as "not proven".
        return subprocess.CompletedProcess(["git"] + args, 128, "", "fatal: cannot enter %s" % cwd)


def list_worktrees(cwd):
    p = git(["worktree", "list", "--porcelain"], cwd)
    if p.returncode != 0:
        die("git worktree list failed: %s" % p.stderr.strip(), 1)
    out, cur = [], None
    for line in p.stdout.splitlines() + [""]:
        if not line:
            if cur:
                out.append(cur)
            cur = None
            continue
        key, _, val = line.partition(" ")
        if key == "worktree":
            cur = {"path": val, "head": "", "branch": None, "detached": False,
                   "bare": False, "locked": None, "prunable": None}
        elif cur is None:
            continue
        elif key == "HEAD":
            cur["head"] = val
        elif key == "branch":
            cur["branch"] = val[len("refs/heads/"):] if val.startswith("refs/heads/") else val
        elif key == "detached":
            cur["detached"] = True
        elif key == "bare":
            cur["bare"] = True
        elif key == "locked":
            cur["locked"] = val or "(no reason given)"
        elif key == "prunable":
            cur["prunable"] = val or "(no reason given)"
    return out


def ancestor_pids():
    pids, pid = {os.getpid()}, os.getpid()
    for _ in range(64):
        p = subprocess.run(["ps", "-o", "ppid=", "-p", str(pid)],
                           capture_output=True, text=True, cwd="/")
        try:
            pid = int(p.stdout.strip())
        except ValueError:
            break
        if pid <= 1 or pid in pids:
            break
        pids.add(pid)
    return pids


def scan_processes(exclude):
    """One lsof call for every process's cwd. Returns (ok, [(pid, cmd, cwd)])."""
    if not shutil.which("lsof"):
        return False, []
    p = subprocess.run(["lsof", "-w", "-d", "cwd", "-Fpcn"], cwd="/",
                       capture_output=True, text=True)
    if not p.stdout.strip():
        return False, []
    procs, pid, cmd = [], None, ""
    for line in p.stdout.splitlines():
        tag, val = line[:1], line[1:]
        if tag == "p":
            pid = int(val) if val.isdigit() else None
            cmd = ""
        elif tag == "c":
            cmd = val
        elif tag == "n" and pid is not None and pid not in exclude:
            procs.append((pid, cmd, val))
    return True, procs


def procs_in(real, scan):
    pre = real.rstrip("/") + "/"
    return [(pid, cmd) for pid, cmd, cwd in scan if cwd == real or (cwd + "/").startswith(pre)]


def real(path):
    return os.path.realpath(path)


def inside(child, parent):
    return child == parent or child.startswith(parent.rstrip("/") + "/")


# ── facts about one worktree ─────────────────────────────────────────────────
def gitdir_of(path):
    dotgit = os.path.join(path, ".git")
    if os.path.isfile(dotgit):
        try:
            with open(dotgit) as f:
                m = re.match(r"gitdir:\s*(.+)", f.read().strip())
            if m:
                g = m.group(1)
                return g if os.path.isabs(g) else os.path.join(path, g)
        except OSError:
            pass
    return None


def last_activity(path):
    """Newest of: mtime of the worktree's .git file (creation) and of its gitdir
    HEAD (checkout), and the TIMESTAMP INSIDE the last reflog entry (commit /
    checkout). The reflog's mtime is deliberately not used -- `git gc` rewrites
    reflogs in every worktree at once (measured: it made 259 old trees look 0.1h
    old) -- and neither is the index, which git refreshes itself."""
    cands = [os.path.join(path, ".git")]
    g = gitdir_of(path)
    times = []
    if g:
        cands.append(os.path.join(g, "HEAD"))
        try:
            with open(os.path.join(g, "logs", "HEAD"), "rb") as f:
                f.seek(max(0, os.fstat(f.fileno()).st_size - 4096))
                last = f.read().decode("utf-8", "replace").strip().splitlines()
            m = re.search(r"> (\d{9,11}) [+-]\d{4}\t", last[-1]) if last else None
            if m:
                times.append(float(m.group(1)))
        except OSError:
            pass
    for c in cands:
        try:
            times.append(os.stat(c).st_mtime)
        except OSError:
            pass
    return max(times) if times else None


LOGS_GLOB = conf("WT_REAP_LOGS_GLOB", "*-logs")


def logs_dir(line):
    """The directory a `?? <dir>/` status line names, when it is a top-level log dir."""
    m = re.match(r"^\?\? ([A-Za-z0-9._-]+)/$", line)
    return m.group(1) if m and LOGS_GLOB and fnmatch.fnmatchcase(m.group(1), LOGS_GLOB) else None


def dirty_status(path):
    """-> {mod, untracked, logs, sample, entries}. `logs` are untracked top-level
    log directories, counted apart from `untracked` so the dry run can say how many
    DIRTY rows are only that. `entries` is every status line as (XY, path) for the
    classifier. Unreadable status counts as dirty, never as clean."""
    p = git(["status", "--porcelain", "--untracked-files=normal"], path)
    if p.returncode != 0:
        return {"mod": 1, "untracked": 0, "logs": [], "sample": ["(git status failed)"],
                "entries": [("!!", "(git status failed)")]}
    lines = [ln for ln in p.stdout.splitlines() if ln]
    logs = [d for d in (logs_dir(ln) for ln in lines) if d]
    untracked = sum(1 for ln in lines if ln.startswith("??")) - len(logs)
    return {"mod": len(lines) - untracked - len(logs), "untracked": untracked,
            "logs": logs, "sample": [ln[3:] for ln in lines[:3]],
            "entries": [(ln[:2], ln[3:]) for ln in lines]}


# ── harmless-dirt classifier ─────────────────────────────────────────────────
# Each rule recognises ONE class by status code, path shape AND content; a path
# no rule recognises is real dirt. The classifier never consults the flags: it
# says what a path IS, and `blocking` decides what the enabled flags let pass.
AGENTS_BLOCK = re.compile(r"\A\s*%s.*%s\s*\Z" % (
    re.escape(conf("WT_REAP_AGENTS_BEGIN", "<!-- BEGIN:nextjs-agent-rules -->")),
    re.escape(conf("WT_REAP_AGENTS_END", "<!-- END:nextjs-agent-rules -->"))), re.S)
ENV_BACKUP = re.compile(r"^\.env\.(%s)([._-][A-Za-z0-9._-]*)?$" % "|".join(
    re.escape(x) for x in conf("WT_REAP_ENV_BACKUP_SUFFIXES", "bak golden copied pinned").split()))
# The names a framework loads: they can hold the only copy of someone's keys, so
# no flag ever discards one, whatever the suffix list says.
LOADED_ENV_NAMES = {".env"} | {".env" + mode + local for mode in ("", ".development", ".production", ".test", ".staging")
                               for local in ("", ".local")}
LOG_FILE = re.compile(r"^[A-Za-z0-9._-]+\.(log|out)$")
GENERATED_DIRS = conf("WT_REAP_GENERATED_DIRS", "src/generated").split()
REPORT_GLOBS = conf("WT_REAP_REPORT_GLOBS", "test-results* playwright-report* .playwright-state*").split()
LAUNCH_JSON = conf("WT_REAP_LAUNCH_JSON", ".claude/launch.json")
AGE_WALK_CAP = 50000  # a path with more entries than this is not proven old


def newest_mtime(target):
    """Newest lstat mtime at or under `target`, never following a symlink.
    None when the walk exceeds AGE_WALK_CAP (unproven, so never harmless)."""
    try:
        newest = os.lstat(target).st_mtime
    except OSError:
        return None
    if os.path.isdir(target) and not os.path.islink(target):
        n = 0
        for base, dirs, files in os.walk(target, followlinks=False):
            for e in dirs + files:
                n += 1
                if n > AGE_WALK_CAP:
                    return None
                try:
                    newest = max(newest, os.lstat(os.path.join(base, e)).st_mtime)
                except OSError:
                    return None
    return newest


def launch_json_additions(tree, xy):
    """Names of the configurations a modified .claude/launch.json ADDS, or None
    when the edit does anything else (changes or drops an entry at HEAD, touches
    another key, is not JSON). A staged copy must pass the same test."""
    if xy[0] not in " M" or xy[1] not in " M":
        return None
    head = git(["show", "HEAD:" + LAUNCH_JSON], tree)
    if head.returncode != 0:
        return None
    versions = []
    try:
        with open(os.path.join(tree, LAUNCH_JSON)) as f:
            versions.append(f.read())
    except OSError:
        return None
    if xy[0] == "M":
        staged = git(["show", ":" + LAUNCH_JSON], tree)
        if staged.returncode != 0:
            return None
        versions.append(staged.stdout)
    try:
        base = json.loads(head.stdout)
        added = None
        for text in versions:
            cur = json.loads(text)
            if not isinstance(cur, dict) or set(cur) != set(base):
                return None
            if any(cur[k] != base[k] for k in base if k != "configurations"):
                return None
            was, now = base.get("configurations"), cur.get("configurations")
            if not isinstance(was, list) or not isinstance(now, list):
                return None
            rest = list(now)
            for c in was:
                if c not in rest:
                    return None
                rest.remove(c)
            if not rest or not all(isinstance(c, dict) for c in rest):
                return None
            names = [str(c.get("name", "?")) for c in rest]
            added = names if added is None else added
    except ValueError:
        return None
    return added


def classify_entry(tree, tree_real, xy, path, listed):
    """-> (class, detail) or (None, why-not)."""
    if xy == "??":
        bare = path.rstrip("/")
        target = os.path.join(tree, bare)
        # Never classify anything whose parent resolves outside the tree.
        if real(os.path.dirname(target)) != os.path.dirname(os.path.join(tree_real, bare)):
            return None, "parent resolves outside the tree"
        link, isdir, isfile = os.path.islink(target), os.path.isdir(target), os.path.isfile(target)
        if path in listed:
            return "scratch", "listed:%s" % listed[path]
        if logs_dir("?? " + path) and isdir and not link:
            return "logs", "logs"
        if path == "AGENTS.md" and isfile and not link:
            try:
                if os.lstat(target).st_size <= 65536:
                    with open(target, encoding="utf-8", errors="strict") as f:
                        if AGENTS_BLOCK.match(f.read()):
                            return "agents-md", "generated block"
            except (OSError, UnicodeDecodeError):
                pass
            return None, "AGENTS.md is not the generated block"
        if path in LOADED_ENV_NAMES:
            return None, "an env file a framework loads"
        if ENV_BACKUP.match(path) and isfile and not link:
            return "env-backup", "env copy"
        if bare in GENERATED_DIRS and (link or isdir):
            return "scratch", "generated" + (" (symlink)" if link else "")
        if LOG_FILE.match(path) and isfile and not link:
            return "scratch", "log"
        if path.endswith("/") and "/" not in bare and isdir and not link and any(
                fnmatch.fnmatchcase(bare, g) for g in REPORT_GLOBS):
            return "scratch", "report"
        return None, "untracked"
    if path == LAUNCH_JSON:
        added = launch_json_additions(tree, xy)
        if added:
            return "launch-json", "+%d preview config(s): %s" % (len(added), ", ".join(added))
        return None, "launch.json edit is not additions only"
    return None, "tracked change"


def classify(tree, tree_real, entries, listed, min_age_hours, now=None):
    """-> [{xy, path, cls, detail}]. `cls` None = real dirt. A harmless path
    touched within min_age_hours is real dirt too: a session that just stopped
    may not have copied its logs yet."""
    now = time.time() if now is None else now
    out = []
    for xy, path in entries:
        cls, detail = classify_entry(tree, tree_real, xy, path, listed)
        if cls:
            t = newest_mtime(os.path.join(tree, path.rstrip("/")))
            if t is None:
                cls, detail = None, "%s, age unproven" % cls
            elif (now - t) / 3600.0 < min_age_hours:
                cls, detail = None, "%s, touched %.1fh ago" % (cls, (now - t) / 3600.0)
        out.append({"xy": xy, "path": path, "cls": cls, "detail": detail})
    return out


# ── ignored files worth keeping ──────────────────────────────────────────────
# `git worktree remove` deletes IGNORED files too. A project that keeps working
# records in an ignored top-level directory (WT_REAP_RECORDS_DIR) and archives
# them somewhere on the base branch (WT_REAP_RECORDS_ARCHIVE) can require that
# every record's bytes be in the archive before its tree may go. Off by default.
RECORDS_DIR = conf("WT_REAP_RECORDS_DIR", "")
RECORDS_GLOBS = conf("WT_REAP_RECORDS_GLOBS", "*.md *.txt").split()
RECORDS_ARCHIVE = conf("WT_REAP_RECORDS_ARCHIVE", "")


def archived_blobs(main_root):
    """The blob ids under the archive on the base. None when it cannot be read or
    holds nothing: then no tree with records is reaped (fail closed)."""
    if not RECORDS_DIR or not RECORDS_ARCHIVE:
        return None
    ls = git(["ls-tree", "-r", BASE_REF, "--", RECORDS_ARCHIVE], main_root)
    if ls.returncode != 0 or not ls.stdout.strip():
        return None
    return {ln.split()[2] for ln in ls.stdout.splitlines() if ln.split()[1:2] == ["blob"]}


def blob_ids(data):
    head = b"blob %d\0" % len(data)
    return {hashlib.sha1(head + data).hexdigest(), hashlib.sha256(head + data).hexdigest()}


def unarchived_records(tree, blobs):
    """Relative paths of the records in `tree` whose bytes the archive lacks."""
    if not RECORDS_DIR:
        return []
    top = os.path.join(tree, RECORDS_DIR)
    if not os.path.isdir(top) or os.path.islink(top):
        return []
    missing = []
    for base, _dirs, files in os.walk(top, followlinks=False):
        for f in files:
            p = os.path.join(base, f)
            if os.path.islink(p) or not any(fnmatch.fnmatchcase(f, g) for g in RECORDS_GLOBS):
                continue
            try:
                with open(p, "rb") as fh:
                    if blobs is not None and blob_ids(fh.read()) & blobs:
                        continue
            except OSError:
                pass  # unreadable: not proven archived
            missing.append(os.path.relpath(p, tree))
    return sorted(missing)


def build_output(tree):
    """The first of WT_BUILD_DIRS the tree still holds (a dir or a link), or None."""
    for d in BUILD_DIRS:
        if os.path.lexists(os.path.join(tree, d)):
            return d
    return None


def blocking(dirt, enabled, landed):
    """The dirty entries that stop a removal. Harmless classes pass only when
    their flag is enabled AND the tree is landed -- `git worktree remove` without
    --force refuses anything else, and an unlanded tree's dirt is nobody's to
    discard."""
    return [e for e in dirt if not (landed and e["cls"] and e["cls"] in enabled)]


def is_ancestor(sha, main_root):
    if not sha:
        return None
    rc = git(["merge-base", "--is-ancestor", sha, BASE_REF], main_root).returncode
    return True if rc == 0 else False if rc == 1 else None


def pr_lookup(branch, main_root, gh):
    """-> (number, state) | (None, None) when no PR | "ERR" when gh failed."""
    if not gh or not branch:
        return None, None
    p = subprocess.run(
        [gh, "pr", "list", "--head", branch, "--state", "all",
         "--json", "number,state", "--limit", "1"],
        cwd=main_root, capture_output=True, text=True)
    if p.returncode != 0:
        return "ERR", None
    try:
        data = json.loads(p.stdout or "[]")
    except ValueError:
        return "ERR", None
    return (data[0]["number"], data[0]["state"]) if data else (None, None)


def matches_keep(row, globs):
    for g in globs:
        for cand in (row["name"], row["rel"], row["path"]):
            if fnmatch.fnmatch(cand, g):
                return g
    return None


def read_keep_file(path):
    names = []
    try:
        with open(path) as f:
            for ln in f:
                ln = ln.split("#", 1)[0].strip()
                if ln:
                    names.append(ln)
    except OSError as e:
        die("cannot read --keep-file %s: %s" % (path, e))
    return names


def read_scratch_files(paths):
    """-> {tree name: {path: class}} from `<tree> <path> <class>  # note` lines."""
    listed = {}
    for p in paths:
        try:
            with open(p) as f:
                for n, ln in enumerate(f, 1):
                    ln = ln.split("#", 1)[0].strip()
                    if not ln:
                        continue
                    parts = ln.split()
                    if len(parts) != 3:
                        die("--scratch-file %s:%d: want '<tree> <path> <class>', got '%s'" % (p, n, ln))
                    listed.setdefault(parts[0], {})[parts[1]] = parts[2]
        except OSError as e:
            die("cannot read --scratch-file %s: %s" % (p, e))
    return listed


def is_landed(row):
    return bool(row["anc"]) or row["pr_state"] in ("MERGED", "CLOSED")


def fmt_dirt(entries):
    return ", ".join("%s [%s]" % (e["path"], e["cls"]) if e["cls"] else e["path"] for e in entries)


def verdict_for(row, opts, keep_globs):
    """-> (verdict, rule). Order matters: the first rule that fires decides."""
    if row["is_main"]:
        return "KEEP", "main checkout"
    g = matches_keep(row, keep_globs)
    if g:
        return "KEEP", "--keep %s" % g
    if row["locked"]:
        return "KEEP", "locked: %s" % row["locked"]
    if row["missing"]:
        return "REAP", "directory missing (git worktree prune)"
    block = blocking(row["dirt"], opts["clean"], row["landed"])
    if block:
        rule = "%d modified, %d untracked, %d logs dir(s): %s" % (
            row["mod"], row["untracked"], len(row["logs"]), ", ".join(row["dirty_sample"]))
        if all(e["cls"] for e in block):
            if not row["landed"]:
                rule += "; only harmless dirt (%s), but not landed: dirt flags apply to landed trees only" % (
                    ", ".join(sorted({e["cls"] for e in block})))
            else:
                rule += "; only harmless dirt: pass %s" % " ".join(
                    CLASS_FLAGS[c] for c in CLASS_FLAGS if any(e["cls"] == c for e in block))
        return "DIRTY", rule
    if row["procs"]:
        pid, cmd = row["procs"][0]
        return "KEEP", "running process: %s (pid %d)%s" % (
            cmd, pid, " +%d more" % (len(row["procs"]) - 1) if len(row["procs"]) > 1 else "")
    if row["age_h"] is not None and row["age_h"] < opts["min_age_hours"]:
        return "KEEP", "younger than %gh (%.1fh)" % (opts["min_age_hours"], row["age_h"])
    if row["build"]:
        # Build output is ignored, so the dirty check never sees it, and `git worktree
        # remove` deletes it with the tree. A tree that skipped its teardown must be
        # seen, not silently reaped with its build output.
        return "KEEP", "build output present: %s/%s is ignored, so no dirt check sees it; remove it first" % (
            row["shown"], row["build"])
    if row["records"]:
        return "KEEP", "records not archived: %d file(s) in %s/ are not in %s on %s (e.g. %s); archive them first" % (
            len(row["records"]), RECORDS_DIR, RECORDS_ARCHIVE or "(WT_REAP_RECORDS_ARCHIVE unset)", BASE_REF, ", ".join(row["records"][:2]))
    anc = row["anc"]
    if row["detached"] or not row["branch"]:
        if anc:
            return "REAP", "detached at an ancestor of %s" % BASE_REF
        hold = "detached, not an ancestor of %s" % BASE_REF
    elif anc:
        return "REAP", "HEAD is an ancestor of %s" % BASE_REF
    elif row["pr_state"] in ("MERGED", "CLOSED"):
        return "REAP", "PR #%s is %s" % (row["pr_num"], row["pr_state"])
    elif row["pr_state"] == "OPEN":
        return "KEEP", "not an ancestor; PR #%s is OPEN" % row["pr_num"]
    else:
        hold = "not an ancestor of %s and no PR" % BASE_REF
    if opts["archive_holds"] and not row["dirt"]:
        return "REAP", "%s; archived as %s%s at --yes, before removal" % (hold, ARCHIVE_PREFIX, row["name"])
    return "HOLD", hold


def slug(name):
    return re.sub(r"^_+|_+$", "", re.sub(r"[^a-z0-9]+", "_", name.lower()))


# ── planning ─────────────────────────────────────────────────────────────────
def build_plan(opts, main_root, entries, gh, scan_ok, scan, keep_globs, listed=None):
    listed = listed or {}
    blobs = archived_blobs(main_root)
    main_real = real(main_root)
    rows = []
    for idx, e in enumerate(entries):
        path = e["path"]
        r = real(path)
        rel = os.path.relpath(r, main_real) if inside(r, main_real) else path
        name = os.path.basename(path.rstrip("/"))
        rows.append({
            "path": path, "real": r, "name": name, "rel": rel, "shown": rel,
            "branch": e["branch"], "head": e["head"], "detached": e["detached"] or not e["branch"],
            "is_main": idx == 0 or e["bare"], "locked": e["locked"],
            "missing": not os.path.isdir(path),
            "age_h": None, "anc": None, "pr_num": None, "pr_state": None,
            "mod": 0, "untracked": 0, "logs": [], "dirty_sample": [], "procs": [],
            "dirt": [], "landed": False, "discard": [], "archive_ref": None, "records": [],
            "build": None,
        })

    def gather(row):
        if row["is_main"]:
            return
        if not row["missing"]:
            ts = last_activity(row["path"])
            row["age_h"] = (time.time() - ts) / 3600.0 if ts else None
            d = dirty_status(row["path"])
            row["mod"], row["untracked"] = d["mod"], d["untracked"]
            row["logs"], row["dirty_sample"] = d["logs"], d["sample"]
            row["dirt"] = classify(row["path"], row["real"], d["entries"],
                                   listed.get(row["name"], {}), opts["min_age_hours"])
            row["procs"] = procs_in(row["real"], scan)
            row["records"] = unarchived_records(row["path"], blobs)
            row["build"] = build_output(row["path"])
        row["anc"] = is_ancestor(row["head"], main_root)
        if row["branch"]:
            num, state = pr_lookup(row["branch"], main_root, gh)
            if num == "ERR":
                row["pr_num"], row["pr_state"] = None, "ERR"
            else:
                row["pr_num"], row["pr_state"] = num, state

    with ThreadPoolExecutor(max_workers=8) as ex:
        list(ex.map(gather, rows))

    names_seen = {}
    for row in rows:
        names_seen[row["name"]] = names_seen.get(row["name"], 0) + 1
    for row in rows:
        row["landed"] = not row["is_main"] and is_landed(row)
        row["verdict"], row["rule"] = verdict_for(row, opts, keep_globs)
        if row["verdict"] == "REAP" and not row["landed"] and not row["missing"]:
            # The archive path: the ref must be a valid, unambiguous name.
            ref = ARCHIVE_PREFIX + row["name"]
            ok = git(["check-ref-format", ref], main_root).returncode == 0
            if not ok or names_seen[row["name"]] > 1:
                row["verdict"], row["rule"] = "HOLD", "%s; cannot archive: %s" % (
                    row["rule"].split(";")[0],
                    "'%s' is not a valid ref name" % ref if not ok else "two worktrees are named %s" % row["name"])
            else:
                row["archive_ref"] = ref
        if row["verdict"] == "REAP" and row["landed"]:
            row["discard"] = [e for e in row["dirt"] if e["cls"] in opts["clean"]]
        row["logs_only"] = bool(row["discard"]) and all(e["cls"] == "logs" for e in row["discard"])
        if row["logs_only"]:
            row["rule"] += "; logs-only dirt, to be discarded: " + ", ".join(d + "/" for d in row["logs"])
        elif row["discard"]:
            row["rule"] += "; harmless dirt, to be discarded: " + "; ".join(
                "%s [%s: %s]" % (e["path"], e["cls"], e["detail"]) for e in row["discard"])
        if row["pr_state"] == "ERR":
            row["pr_state"] = None
            row["pr_err"] = True

    # A parent may not be reaped while a nested worktree under it survives.
    changed = True
    while changed:
        changed = False
        for p in rows:
            if p["verdict"] != "REAP" or p["is_main"]:
                continue
            for c in rows:
                if c is p or c["is_main"]:
                    continue
                if c["real"] != p["real"] and inside(c["real"], p["real"]) and c["verdict"] != "REAP":
                    p["verdict"], p["rule"] = "KEEP", "contains nested worktree %s (%s, not reaped)" % (
                        c["shown"], c["verdict"])
                    p["discard"], p["logs_only"], p["archive_ref"] = [], False, None
                    changed = True
                    break
    return rows


def removal_order(rows):
    reap = [r for r in rows if r["verdict"] == "REAP"]
    # Deepest path first => a nested worktree always precedes the one around it.
    return sorted(reap, key=lambda r: (-r["real"].count("/"), r["real"]))


# ── output ───────────────────────────────────────────────────────────────────
def fmt_pr(r):
    if r["pr_state"]:
        return "#%s %s" % (r["pr_num"], r["pr_state"])
    return "-"


def verdict_label(r):
    if r.get("logs_only"):
        return r["verdict"] + " (logs-only)"
    if r.get("discard"):
        return r["verdict"] + " (discard)"
    if r.get("archive_ref"):
        return r["verdict"] + " (archive)"
    return r["verdict"]


def fmt_row(r):
    ref = r["branch"] if r["branch"] and not r["detached"] else "(detached %s)" % (r["head"][:9] or "?")
    anc = {True: "yes", False: "no", None: "?"}[r["anc"]] if not r["is_main"] else "-"
    age = "%.0f" % r["age_h"] if r["age_h"] is not None else "-"
    dirty = "%d+%d" % (r["mod"], r["untracked"]) if (r["mod"] or r["untracked"]) else "0"
    proc = ("%s:%d" % (r["procs"][0][1], r["procs"][0][0])) if r["procs"] else "-"
    return [r["shown"], ref, age, anc, fmt_pr(r), dirty, proc, verdict_label(r) + "  " + r["rule"]]


def print_table(rows):
    head = ["PATH", "BRANCH / HEAD", "AGE_H", "ANC", "PR", "DIRTY", "PROC", "VERDICT  RULE"]
    order = {v: i for i, v in enumerate(VERDICT_ORDER)}
    body_rows = sorted(rows, key=lambda r: (order[r["verdict"]], -r["real"].count("/") if r["verdict"] == "REAP" else 0, r["real"]))
    body = [fmt_row(r) for r in body_rows]
    widths = [max(len(head[i]), *(len(b[i]) for b in body)) if body else len(head[i]) for i in range(len(head))]
    widths = [min(w, 46) if i in (0, 1) else w for i, w in enumerate(widths)]

    def line(cells):
        # A long path keeps its END: that is where the worktree's name is.
        cut = [c[-widths[i]:] if i == 0 else c[:widths[i]] for i, c in enumerate(cells[:-1])]
        return "  ".join([c.ljust(widths[i]) for i, c in enumerate(cut)] + [cells[-1]])

    print(line(head))
    print(line(["-" * w for w in widths[:-1]] + ["-" * 20]))
    for b in body:
        print(line(b))


def counts_of(rows):
    c = {v: 0 for v in VERDICT_ORDER}
    for r in rows:
        c[r["verdict"]] += 1
    c["total"] = len(rows)
    return c


# ── execution ────────────────────────────────────────────────────────────────
def check_discard(r, e, live_wts):
    """None when `e` is safe to discard from tree `r`, else why not."""
    if e["cls"] == "launch-json":
        return None
    bare = e["path"].rstrip("/")
    target = os.path.join(r["path"], bare)
    expect = os.path.join(r["real"], bare)
    if not os.path.lexists(target):
        return "%s is gone" % e["path"]
    if real(os.path.dirname(target)) != os.path.dirname(expect):
        return "%s: parent resolves outside the tree" % e["path"]
    if os.path.islink(target):
        # Only a symlink the classifier named as one is ever unlinked, never followed.
        return None if e["detail"].endswith("(symlink)") or e["detail"].startswith("listed:") else \
            "%s is a symlink" % e["path"]
    if real(target) != expect:
        return "%s resolves outside the tree" % e["path"]
    if os.path.isdir(target) and any(inside(w, real(target)) for w in live_wts):
        return "%s holds a live worktree" % e["path"]
    return None


def discard(r, e, main_root):
    if e["cls"] == "launch-json":
        p = git(["restore", "--source=HEAD", "--staged", "--worktree", "--", LAUNCH_JSON], r["path"])
        if p.returncode != 0:
            return (p.stderr.strip().splitlines() or ["git restore failed"])[-1]
        return None
    target = os.path.join(r["path"], e["path"].rstrip("/"))
    if os.path.islink(target) or not os.path.isdir(target):
        os.unlink(target)
    else:
        shutil.rmtree(target)
    return None


def write_archive_ref(r, main_root):
    """-> None when refs/archive/worktrees/<name> holds HEAD, else why not."""
    ref = r["archive_ref"]
    have = git(["rev-parse", "--verify", "-q", ref], main_root)
    if have.returncode == 0:
        if have.stdout.strip() == r["head"]:
            return None
        return "%s already exists at %s, not HEAD %s" % (ref, have.stdout.strip()[:9], r["head"][:9])
    # The empty old value means: create only, never overwrite.
    p = git(["update-ref", "-m", "wt-reap --archive-holds %s" % r["shown"], ref, r["head"], ""], main_root)
    if p.returncode != 0:
        return (p.stderr.strip().splitlines() or ["git update-ref failed"])[-1]
    if git(["rev-parse", "--verify", "-q", ref], main_root).stdout.strip() != r["head"]:
        return "%s does not read back as HEAD" % ref
    return None


def execute(rows, order, opts, main_root, exclude, listed=None):
    listed = listed or {}
    results = []
    limit = opts["limit"]
    blobs = archived_blobs(main_root)
    for n, r in enumerate(order):
        res = {"path": r["path"], "shown": r["shown"], "branch": r["branch"]}
        if limit is not None and n >= limit:
            res.update(status="deferred", reason="beyond --limit %d" % limit)
            results.append(res)
            continue
        if r["missing"]:
            res.update(status="pruned", reason="directory already missing; git worktree prune handles it")
            results.append(res)
            continue
        # The gate is checked at the moment of the act.
        head_now = git(["rev-parse", "HEAD"], r["path"]).stdout.strip()
        if head_now != r["head"]:
            res.update(status="skipped", reason="HEAD moved since the plan (%s -> %s)" % (r["head"][:9], head_now[:9]))
            results.append(res)
            continue
        d = dirty_status(r["path"])
        dirt = classify(r["path"], r["real"], d["entries"], listed.get(r["name"], {}), opts["min_age_hours"])
        block = blocking(dirt, opts["clean"], r["landed"])
        if block or (r["archive_ref"] and dirt):
            res.update(status="skipped", reason="now dirty (%d modified, %d untracked, %d logs dir(s)): %s"
                       % (d["mod"], d["untracked"], len(d["logs"]), fmt_dirt(block or dirt)[:200]))
            results.append(res)
            continue
        recs = unarchived_records(r["path"], blobs)
        if recs:
            res.update(status="skipped", reason="records not archived: %d file(s) in %s/ (e.g. %s)"
                       % (len(recs), RECORDS_DIR, ", ".join(recs[:2])))
            results.append(res)
            continue
        ok, scan = scan_processes(exclude)
        if not ok:
            res.update(status="skipped", reason="process scan unavailable at the moment of removal")
            results.append(res)
            continue
        live = procs_in(r["real"], scan)
        if live:
            res.update(status="skipped", reason="now has a running process: %s (pid %d)" % (live[0][1], live[0][0]))
            results.append(res)
            continue
        # The act-time half: the last check before anything is discarded or removed.
        build = build_output(r["path"])
        if build:
            res.update(status="skipped", reason="build output present: %s appeared since the plan" % build)
            results.append(res)
            continue
        if dirt:
            # Scoped to exactly the paths the status just reported and the
            # classifier just named (the check above proved there is nothing
            # else). Every path is checked before ANY is deleted.
            live_wts = [real(w["path"]) for w in list_worktrees(main_root)]
            bad = [why for why in (check_discard(r, e, live_wts) for e in dirt) if why]
            if bad:
                res.update(status="skipped", reason="harmless dirt not safe to discard: %s" % "; ".join(bad))
                results.append(res)
                continue
            failed = None
            for e in dirt:
                failed = discard(r, e, main_root)
                if failed:
                    break
            if failed:
                res.update(status="refused", reason="discard failed: %s" % failed)
                results.append(res)
                continue
            res["discarded"] = [{"path": e["path"], "cls": e["cls"]} for e in dirt]
            logs = [e["path"].rstrip("/") for e in dirt if e["cls"] == "logs"]
            if logs:
                res["logs_discarded"] = logs
        if r["archive_ref"]:
            why = write_archive_ref(r, main_root)
            if why:
                res.update(status="skipped", reason="archive ref not written: %s" % why)
                results.append(res)
                continue
            res["archived_as"] = r["archive_ref"]
        p = git(["worktree", "remove", r["path"]], main_root)  # never --force
        if p.returncode != 0:
            msg = (p.stderr.strip().splitlines() or ["git worktree remove failed"])[-1]
            res.update(status="refused", reason=msg)
            results.append(res)
            continue
        res.update(status="removed", reason=r["rule"])
        # Branch: only when already merged into the base; -d, never -D.
        if r["branch"] and r["anc"] and r["branch"] not in (BASE_BRANCH, "main", "master"):
            b = git(["branch", "-d", r["branch"]], main_root)
            if b.returncode == 0:
                res["branch_deleted"] = True
            else:
                res["branch_deleted"] = False
                res["branch_note"] = (b.stderr.strip().splitlines() or ["git branch -d refused"])[-1]
        elif r["branch"]:
            res["branch_deleted"] = False
            res["branch_note"] = "kept: not an ancestor of %s (git branch -d would refuse)" % BASE_REF
        results.append(res)
    return results


# ── main ─────────────────────────────────────────────────────────────────────
def main():
    opts = parse_args(sys.argv[1:])
    quiet = opts["json"]

    def say(*a):
        if not quiet:
            print(*a)

    cwd = os.getcwd()
    top = git(["rev-parse", "--show-toplevel"], cwd)
    if top.returncode != 0:
        die("not inside a git repository.", 1)
    entries = list_worktrees(cwd)
    if not entries:
        die("git reports no worktrees.", 1)
    main_root = entries[0]["path"]

    # Gate: the base must be fetchable, or the ancestor rule means nothing.
    f = git(["fetch", REMOTE, BASE_BRANCH], main_root)
    if f.returncode != 0:
        die("cannot fetch %s (%s) -- refusing: the ancestor rule needs a current %s."
            % (BASE_REF, (f.stderr.strip().splitlines() or ["no output"])[-1], BASE_REF), 1)
    if git(["rev-parse", "--verify", "-q", BASE_REF], main_root).returncode != 0:
        die("%s does not resolve after fetch." % BASE_REF, 1)
    base_sha = git(["rev-parse", BASE_REF], main_root).stdout.strip()
    entries = list_worktrees(cwd)  # re-read after the fetch

    keep_globs = list(opts["keep"])
    for kf in opts["keep_file"]:
        keep_globs += read_keep_file(kf)
    listed = read_scratch_files(opts["scratch_file"])

    gh = shutil.which("gh")
    exclude = ancestor_pids()
    scan_ok, scan = scan_processes(exclude)

    rows = build_plan(opts, main_root, entries, gh, scan_ok, scan, keep_globs, listed)
    order = removal_order(rows)
    counts = counts_of(rows)
    warnings = []
    if not gh:
        warnings.append("gh not found: PR rules not applied (branches that are not ancestors fall to HOLD).")
    elif any(r.get("pr_err") for r in rows):
        warnings.append("gh failed for %d branch(es): their PR state is unknown, treated as no PR."
                        % sum(1 for r in rows if r.get("pr_err")))
    if not scan_ok:
        warnings.append("process scan (lsof) unavailable: the running-process rule is NOT applied; --yes will refuse.")

    here = {real(cwd)}
    if os.environ.get("INIT_CWD"):  # npm run: where the person actually stood
        here.add(real(os.environ["INIT_CWD"]))
    standing_in = [r for r in order if any(inside(h, r["real"]) for h in here)]
    if standing_in:
        warnings.append("you are inside a worktree this plan would reap (%s): --yes refuses until you run from elsewhere, e.g. the main checkout."
                        % standing_in[0]["shown"])

    orphan_dbs, seen = [], set()
    for r in order:
        s = slug(r["name"])
        if s and s not in seen:
            seen.add(s)
            orphan_dbs.append((DB_PREFIX + s)[:63])

    mode = "execute" if opts["yes"] else "dry-run"
    say("wt-reap  mode=%s  base=%s @ %s  min-age=%gh  keep-patterns=%d  harmless=%s%s"
        % (mode, BASE_REF, base_sha[:9], opts["min_age_hours"], len(keep_globs),
           ",".join(c for c in CLASS_FLAGS if c in opts["clean"]) or "none",
           "  archive-holds" if opts["archive_holds"] else ""))
    for w in warnings:
        say("  ! " + w)
    say("")
    say("COUNTS  total %d  .  REAP %d  .  KEEP %d  .  DIRTY %d  .  HOLD %d"
        % (counts["total"], counts["REAP"], counts["KEEP"], counts["DIRTY"], counts["HOLD"]))
    logs_only = [r for r in rows if r["verdict"] == "DIRTY" and not r["mod"] and not r["untracked"]]
    if logs_only:
        counts["dirty_logs_only"] = len(logs_only)
        say("        of those DIRTY, %d hold nothing but untracked log dirs (%s). They stay DIRTY without"
            " --logs-only-is-clean, which discards exactly those dirs at --yes." % (len(logs_only), LOGS_GLOB))
    # DIRTY rows a flag would turn into REAP: landed, every path in a class.
    could = {}
    for r in rows:
        if r["verdict"] == "DIRTY" and r["landed"] and r["dirt"] and all(e["cls"] for e in r["dirt"]):
            for c in sorted({e["cls"] for e in r["dirt"]} - opts["clean"]):
                could[c] = could.get(c, 0) + 1
    if could:
        counts["dirty_harmless_landed"] = sum(
            1 for r in rows if r["verdict"] == "DIRTY" and r["landed"] and r["dirt"] and all(e["cls"] for e in r["dirt"]))
        say("        of those DIRTY, %d are LANDED and hold only harmless dirt; the flags that would reap them: %s"
            % (counts["dirty_harmless_landed"], "  ".join("%s (%d)" % (CLASS_FLAGS[c], n) for c, n in could.items())))
    discard_rows = [r for r in rows if r.get("discard")]
    if discard_rows:
        say("        %d REAP row(s) carry harmless dirt: with --yes exactly the paths their rule names are discarded"
            " (rm -rf a dir, unlink a file, restore the launch file from HEAD) before the worktree is removed."
            % len(discard_rows))
    archive_rows = [r for r in rows if r.get("archive_ref")]
    if archive_rows:
        say("        %d REAP row(s) are archived HOLDs: with --yes each HEAD is kept as %s<name> (local, never"
            " pushed) before the worktree is removed." % (len(archive_rows), ARCHIVE_PREFIX))
    say("")
    if not quiet:
        print_table(rows)
        print("")
        print("PROJECTED ORPHAN DATABASE PAIRS if every REAP row is removed: %d  (each + any shadow companion)" % len(orphan_dbs))
        for d in orphan_dbs:
            print("  " + d)
        print("  (names only; whether they exist is `wt-db-cleanup --orphans`'s dry run to say)")

    results, after = None, None
    exit_code = 0
    if opts["yes"]:
        if standing_in:
            die("refusing to run --yes from inside a worktree it would reap: %s" % standing_in[0]["path"], 1)
        if not scan_ok:
            die("refusing --yes: the process scan (lsof) is unavailable, so the running-process rule cannot be checked.", 1)
        say("")
        say("EXECUTING %d removal(s) (limit: %s) ..." % (len(order), opts["limit"] if opts["limit"] is not None else "none"))
        results = execute(rows, order, opts, main_root, exclude, listed)
        git(["worktree", "prune"], main_root)
        after = len(list_worktrees(main_root))
        tally = {}
        for res in results:
            tally[res["status"]] = tally.get(res["status"], 0) + 1
        if not quiet:
            for res in results:
                extra = ""
                if res["status"] == "removed":
                    extra = "  branch %s" % ("deleted" if res.get("branch_deleted") else "kept (%s)" % res.get("branch_note", "no branch"))
                    if res.get("archived_as"):
                        extra += "  archived as %s" % res["archived_as"]
                print("  %-9s %s  %s%s" % (res["status"].upper(), res["shown"], res.get("reason", ""), extra))
            print("")
            print("DONE  worktrees before %d  after %d   %s" % (
                counts["total"], after, "  ".join("%s %d" % (k, v) for k, v in sorted(tally.items()))))
            print("FOLLOW-UP  databases were not touched. Next: wt-db-cleanup --orphans")
        if tally.get("refused", 0):
            exit_code = 1
    else:
        say("")
        say("DRY RUN -- nothing was removed. To execute this plan: re-run with --yes (from outside any worktree listed REAP).")

    if quiet:
        print(json.dumps({
            "mode": mode, "base": base_sha, "min_age_hours": opts["min_age_hours"],
            "harmless": [c for c in CLASS_FLAGS if c in opts["clean"]], "archive_holds": opts["archive_holds"],
            "counts": counts, "warnings": warnings,
            "rows": [{k: r[k] for k in ("path", "branch", "head", "detached", "age_h", "anc",
                                       "pr_num", "pr_state", "mod", "untracked", "logs", "logs_only", "landed",
                                       "archive_ref", "records", "build", "verdict", "rule")}
                     | {"procs": [{"pid": p, "cmd": c} for p, c in r["procs"]],
                        "dirt": [{k: e[k] for k in ("xy", "path", "cls", "detail")} for e in r["dirt"]],
                        "discard": [{"path": e["path"], "cls": e["cls"]} for e in r["discard"]]} for r in rows],
            "removal_order": [r["path"] for r in order],
            "orphan_dbs": orphan_dbs, "results": results, "after": after,
        }, indent=2))
    sys.exit(exit_code)


if __name__ == "__main__":
    main()

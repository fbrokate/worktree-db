> i built this for mambo a personal passion project that went a lot further than planned. the project is complete and these pieces deserve to live on. take it use it make it yours.
>
> federico

# worktree-db

A Postgres database for every git worktree, cloned from one golden template, and the tools to take both down again without taking anything else with them.

## The problem

Git worktrees let several people, or several agents, work on one repository at once. The dev database does not follow. Every worktree inherits the same `DATABASE_URL`, so every branch's migrations land in one schema, and the first migration tool that decides the schema has drifted and offers a reset wipes the data under everyone else.

Giving each worktree its own database fixes that and creates the next problem: the databases outlive the worktrees, nothing lists them, and a cleanup script written in a hurry is the fastest way to drop the one database everyone shares.

## The model

- **One golden template.** A database that is migrated, seeded, checked and marked complete. It is built beside the current one and swapped in with one transaction, so a failed build never leaves a half-built golden.
- **One clone per worktree.** `CREATE DATABASE … TEMPLATE` copies the golden in a moment. The clone's name is derived from the worktree's directory, and it carries an owner token, so a new worktree that reuses an old name is never handed the old one's data.
- **One env file per worktree.** The main checkout's env file, with this worktree's own URL, connection cap and pins forced on top.
- **A cleanup that derives what is live.** `git worktree list` is the authority. A database whose worktree is listed is kept; one with an open connection is kept; a name outside the prefix, or on the protected list, is refused whatever the flags say.
- **A reaper for the worktrees themselves.** It retires only trees whose work is already on the base branch, or whose pull request is merged or closed.

Everything that destroys is a dry run until you pass the literal `--yes`.

## Requirements

Bash 3.2 or newer (the one macOS ships is fine), git, and `psql`, or a Docker container that publishes Postgres on the URL's port. Tested on Postgres 16. The admin role needs `CREATEDB`; the golden swap also disconnects sessions from the databases it renames, which needs a superuser or the role those sessions use.

`wt-reap` also needs `python3` and `lsof`, and uses `gh` for the pull-request rules when it is there.

## Quickstart

```bash
git clone https://github.com/<you>/worktree-db ~/worktree-db
export PATH="$HOME/worktree-db/bin:$PATH"

# In your repository's main checkout, whose .env holds DATABASE_URL:
cp ~/worktree-db/wt-db.config.example wt-db.config
```

Set the names and the two commands that build your schema, then commit the file:

```ini
WT_DB_PREFIX=shop_wt_
WT_DB_TEMPLATE=shop_template
WT_DB_MAIN=shop_dev
WT_TEMPLATE_MIGRATE_CMD="npx prisma migrate deploy"
WT_TEMPLATE_SEED_CMD="npm run db:seed"
```

```bash
wt-db-template-refresh          # build the golden, from an up-to-date main

git worktree add ../shop-feature -b feature
cd ../shop-feature
wt-db-init                      # this worktree now has shop_wt_shop_feature

# … work; a migration reset here wipes this clone and nothing else …

wt-db-cleanup                   # what would be dropped
wt-db-cleanup --yes             # drop it
```

Run `wt-db-template-refresh` again after each migration lands on the base branch. Add `wt-db-init` to whatever starts a new worktree: until it has run, the tree is still on the shared database.

## Commands

Every command takes `--help`. Configuration is in [`wt-db.config.example`](wt-db.config.example): every key, its default and what it does. The file is parsed, never executed, and an environment variable of the same name wins.

### `wt-db-init`

Gives this worktree its own database and env file. Safe to run twice.

| Flag | |
| --- | --- |
| `--preview` | a worktree whose server a person looks at: the pinned keys are removed and its own local origin is written |
| `--port N` | the preview's port; needs `--preview` |
| `--prod-server` | write the larger connection cap |
| `--adopt` | stamp an existing clone that has no owner marker as this tree's. A clone stamped by another tree is never adopted |
| `--dry-run` | print the plan; contact no database, write no file |

It refuses: below the disk floor, in the main checkout, an existing clone that is not this tree's, a golden that is not a completed build, and a directory name whose database name Postgres would truncate.

### `wt-db-env`

Rewrites this worktree's env file. No database is contacted.

| Flag | |
| --- | --- |
| `--preview`, `--port N`, `--prod-server` | as in `wt-db-init` |
| `--out FILE` | write there instead |
| `--dry-run` | print the resulting key names, never a value |

Forced every time: the database URL, the connection cap, `WT_ENV_FORCE`, `WT_ENV_DERIVED_URLS`, and (outside `--preview`) `WT_ENV_PIN`. Never inherited: `WT_ENV_DROP`. On a re-run, a line you added to this worktree's file survives unless the main file carries that key.

### `wt-db-cleanup`

Drops databases. A dry run unless `--yes`.

| Flag | |
| --- | --- |
| (none) | this worktree's database and its shadow companion |
| `--db NAME` | one named pair; repeatable |
| `--orphans` | every database under the prefix with no worktree in `git worktree list` |
| `--yes`, `-y` | execute |
| `--dry-run` | the default, spelled out |

The gates on every drop:

- **Name.** It must match the prefix, and `postgres`, `template0`, `template1`, the main database and its shadow, the maintenance database, the golden with its `_next` and `_prev`, and everything in `WT_DB_PROTECTED` are refused by name as well. Two locks, because the cost of a pattern someone loosens later is the shared database. A configuration whose prefix would cover a protected name is refused outright.
- **Live.** `--orphans` keeps any database whose worktree is listed. If the list cannot be read, the run is refused: an empty list would make every clone an orphan.
- **Owner.** `--orphans` keeps a clone whose owner's directory still exists, so another checkout of the same repository is safe.
- **Connection.** A database with an open connection is kept and reported. Connections are never terminated, and `FORCE` is never used.
- **Build output.** With `WT_BUILD_DIRS` set, a worktree's own teardown is refused while it still holds one.

Exit codes: `0` done, `1` a drop failed or the server could not be asked, `2` usage or configuration, `3` a name was refused, `4` build output present.

### `wt-db-template-refresh`

Builds the golden and swaps it in.

| Flag | |
| --- | --- |
| `--scratch NAME` | build a scratch database under the prefix from any branch, leaving the golden alone |
| `--dry-run` | print the plan; contact no database and no remote |

The golden is shared, and one built from an unmerged branch hands every worktree migrations the base branch does not have. So a build requires a clean tree whose `HEAD` is the freshly fetched base. Every URL the seed could read is pointed at the build, and `WT_TEMPLATE_CHECKS` counts what the seed wrote: a seed can exit `0` having written almost nothing.

This is the one command that is not a dry run by default. It never touches a clone, and the golden it replaces is kept as `<template>_prev` until the next build.

### `wt-reap`

Retires finished worktrees. A dry run unless `--yes`.

| Verdict | |
| --- | --- |
| `REAP` | `HEAD` is on the base branch, or the branch's pull request is merged or closed, and nothing below applies |
| `KEEP` | the main checkout, locked, matched by `--keep`, a process is running in it, touched within the age limit, an open pull request, a nested worktree that stays, build output, or unarchived records |
| `DIRTY` | uncommitted or untracked files |
| `HOLD` | no rule decides |

| Flag | |
| --- | --- |
| `--yes` | execute |
| `--keep GLOB`, `--keep-file PATH` | protect by name or path; repeatable |
| `--min-age-hours N` | leave younger trees alone (24) |
| `--limit N` | remove at most N |
| `--json` | the plan as JSON |
| `--archive-holds` | keep a clean `HOLD` tree's commit as a local ref, then remove the tree |
| `--logs-only-is-clean` | untracked top-level log directories |
| `--agents-md-is-clean` | an untracked `AGENTS.md` that is only a generated block |
| `--launch-json-is-clean` | a launch file whose edit only adds configurations |
| `--env-backups-are-clean` | untracked `.env.bak`-style copies, never a name a framework loads |
| `--scratch-is-clean`, `--scratch-file PATH` | root logs, generated directories, test reports, and exact paths you list |

The harmless-dirt flags each cover one class, apply only to trees that have landed, and only when every dirty path is in an enabled class and none was touched recently. `--yes` fetches the base and re-checks `HEAD`, dirt and processes immediately before each removal. It removes without `--force`, deletes a branch only with `-d` and only when it is merged, refuses to run from inside a tree it would remove, and never touches a database: run `wt-db-cleanup --orphans` afterwards.

A pull request is matched by branch name, so a branch reused after its pull request closed counts as landed. Its tree goes; the branch and its commits stay.

## Tests

```bash
test/run.sh
```

Plain bash, no database: `git worktree list` and `psql` are fakes, and the fake `psql` rejects any statement it does not know. With a local Postgres, the same command also runs the whole lifecycle against it, in databases named for that run and dropped at the end:

```bash
DB_URL=postgresql://postgres:postgres@localhost:5432/postgres test/run.sh
```

## How it ran at Mambo

Dozens of worktrees were open at once, most of them driven by coding agents, all on one laptop's Postgres. Before this, a migration reset in one of them wiped the shared database under all the others, three times in one day. After it, each tree started by cloning the golden, which was rebuilt from the main branch after each migration merged, and a reset became a private matter. The cleanup came later than it should have: the day it was written it swept 79 orphaned databases. Most of the refusals here were added after the failure they prevent: the owner token after a reused directory name handed a new tree an old tree's data, the completed-build marker after a half-built golden, the seed counts after a seed that wrote one user and exited `0`, the connection cap after a dozen trees exhausted the server.

## Licence

MIT. Copyright (c) 2026 Mambo Money, Inc.

# Runbook: agent box disk pressure (`/paperclip`, `/dev/vda1`)

The Paperclip agent box runs on a single 77G `/dev/vda1` volume. `/` and
`/paperclip` are the *same* device, so `df -h /` is the number that matters.
At 100% the Paperclip server stops writing backups and origin logging freezes
(the GOL-1631 P0).

## Triage order

Run `df -h /` first, then attack in this order — cheapest and safest first.

| # | Target | Typical size | Risk |
|---|---|---|---|
| 1 | Abandoned agent worktrees `.wt-*` | 1GB each | none if clean |
| 2 | Workspaces of terminated agents | 2–5GB | low, archive first |
| 3 | `data/backups` orphaned partial `.sql` | GBs | none (pruned by nothing) |
| 4 | Agent scratch in the container's `/tmp` | GBs | none via the script; **never `rm -rf` by hand** |
| 5 | `data/run-logs` | GBs | **platform audit trail — escalate** |

Note only part of the volume is visible from inside an agent container.
`du -sh /paperclip` will under-report versus `df`; the remainder is host-side
(containerd snapshots, the DB volume, server backups).

## 1. Abandoned agent worktrees — the usual culprit

Agents create per-issue worktrees (`.wt-<issue>-<repo>`) inside the shared
project checkouts. Each gets its own `node_modules`, so one costs ~1GB. On
2026-09-30, 31 of them held 3.4GB.

```bash
scripts/ops/reap-stale-worktrees.sh            # dry run, prints what it would free
scripts/ops/reap-stale-worktrees.sh --apply    # actually reclaim
```

**Why this is safe:** removing a *clean* worktree loses nothing permanent. The
branch ref and every commit live in the parent repository's object store. The
work comes back with `git worktree add <path> <branch>`; the only cost to a
resuming agent is a re-run of `pnpm install`, which hardlinks from the shared
store. The reaper refuses to touch a worktree that is dirty, that a live
process is sitting in, that is on a detached HEAD, whose branch is missing from
the parent repo, or that was modified in the last 24h (tunable with
`--min-age-hours=`). It is idempotent and dry-run by default.

Verify afterwards that the branches survived:

```bash
git -C <parent-repo> rev-parse --verify refs/heads/<branch>
```

### This now runs nightly — you should rarely need the manual command

`agenticos-worktree-reaper.timer` fires at **03:40 local** and drives
`infra/scripts/worktree-reaper.sh`, which logs a dry-run pass and then an
`--apply` pass to `/var/log/agenticos/worktree-reaper.log` (rotated weekly by
the existing `/var/log/agenticos/*.log` rule). The unattended run uses
`MIN_AGE_HOURS=48` rather than the script's own 24h default, to give an
idle-but-not-dead agent a second full day. The same run also drives the
GOL-3255 janitors (finished `gol<N>-wt` worktrees, run-log gzip/delete) and,
host-side, the GOL-3321 on-box Paperclip dump cap (keep newest 6, delete only
what the run itself verified off-box — see
`docs/runbooks/backup-and-recovery.md` → "On-box retention").

```bash
systemctl list-timers agenticos-worktree-reaper.timer --no-pager   # next fire
journalctl -u agenticos-worktree-reaper.service -n 50 --no-pager   # last run
tail -40 /var/log/agenticos/worktree-reaper.log                    # what it freed
systemctl start agenticos-worktree-reaper.service                  # run it now
DRY_RUN=1 /opt/agenticos/repo/infra/scripts/worktree-reaper.sh     # list only
```

**The reaper must run inside the `paperclip-server` container, and the wrapper
is what guarantees that.** Its live-process guard compares each worktree path
against `/proc/<pid>/{cwd,fd}`. Agent processes live in the container's PID and
mount namespaces, so from the host their `cwd` symlinks resolve to *container*
paths (`/paperclip/instances/...`), while the worktrees would have to be
addressed by their *host* path (`/var/lib/docker/volumes/*paperclip-data/_data/...`).
Those never compare equal — a host-side run would find no live process for any
worktree and the guard would silently no-op. The wrapper also execs as
`-u node`: a root exec trips git's dubious-ownership check on the uid-1000
worktrees, every candidate SKIPs, and the run reports success while doing
nothing. If you ever run the reaper by hand, run it in the container as `node`.

**If the nightly run stops reclaiming,** check in this order: the timer is
enabled; `paperclip-server` was running at 03:40 (the wrapper skips, by design,
when it is not); the clone at `/opt/agenticos/repo` is current (`agenticos-host-clone-drift`
pages on drift); and the log's dry-run pass — a run where everything SKIPs with
"live process holds a path inside it" or "uncommitted change(s)" is the guard
working, not a failure.

**Scope:** the reaper only matches `.wt-*` directories. Ad-hoc worktrees under
other names (`/paperclip/work/gol<N>-wt`, `<project>/_default/gol<N>-wt`) are
deliberately out of scope and still need manual reclamation — widening the glob
would put hand-made scratch checkouts inside an unattended delete path.

### Agent scratch in `/tmp`

`/tmp` in `paperclip-server` is the container's writable layer, not the
`paperclip-data` volume, so neither `du /paperclip` nor `docker system prune`
accounts for it. `docker ps --size` on the host does.

`scripts/ops/reap-agent-tmp.sh` runs in the same nightly pass. It removes entries
idle for 72h, and keeps anything a live process uses and any git checkout with
edits, a stash, or commits that the remote does not list. Skips are logged with
the reason. `/tmp/pnpm-store` is kept because pnpm's `store-dir` points there.

Recreating the container also empties `/tmp`, **including unpushed commits in
those checkouts**, so check the skip list first:

```bash
docker exec -i -u node paperclip-server bash -s -- < /opt/agenticos/repo/scripts/ops/reap-agent-tmp.sh
```

## 2. Workspace of a terminated agent

Check the agent really is terminated and nothing live references the path:

```sql
select id, name, status from agents where id::text like '<prefix>%';
```

```bash
for p in /proc/[0-9]*; do readlink $p/cwd; done | grep <workspace-id>
```

Open issues still assigned to a terminated agent are an orphan-assignment bug,
not a reason to keep the workspace — a reassigned issue gets a fresh workspace.
Archive real content before deleting; `node_modules` is usually >90% of the size,
so excluding it makes the safety net cheap:

```bash
tar --exclude='node_modules' --exclude='.next' --exclude='.turbo' \
    -czf /paperclip/work/archives/<agent>-workspace-$(date +%F).tar.gz <workspace-dir>
```

Then prove the archive is restorable *before* deleting: extract the `.git`
directories to a scratch dir and confirm the unpushed commits resolve with
`git cat-file -t <sha>`. A tarball you have not read back is not a backup.

## 3. Backups

`data/backups` retention **is** enforced (GFS policy in
`instance_settings.general.backupRetention`), but two gaps make it grow:

- `dailyDays` keeps *every* dump inside the window, not one per day.
- The pruner globs `*.sql.gz`, so a dump killed before gzip finishes leaves an
  orphaned `.sql` partial that **nothing ever prunes**.

A good dump ends with `COMMIT;`. Verify the keep-set before deleting anything:

```bash
gzip -t <dump>.sql.gz && zcat <dump>.sql.gz | tail -c 200
```

Deleting backups is board-gated — get CEO/Josh approval first.

## 4. What not to touch

- `agenticos-db-data` — the live database volume.
- The newest backup.
- `data/run-logs` — this is the platform's run history / audit trail. Retention
  here needs board approval, not a unilateral delete.

## Known gap

There is **no off-box copy of the backups**. Everything above is local-only
reclamation; a volume loss still loses the dumps. Off-siting to Spaces is the
outstanding priority item.

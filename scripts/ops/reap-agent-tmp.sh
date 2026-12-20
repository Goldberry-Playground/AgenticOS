#!/usr/bin/env bash
# Reap idle agent scratch from /tmp inside paperclip-server.
#
# Why: agents clone repos and install packages under /tmp. That is the
# container's writable layer, not the paperclip-data volume, so the worktree
# reapers, backup retention and `docker system prune` all miss it. It grew from
# 1.85 GB (2026-12-13) to 5.33 GB (2026-12-19) and kept the disk alert flapping.
#
# A top-level entry of /tmp is removed only when ALL of these hold:
#   1. it is owned by the user running this script, and is not in KEEP
#   2. nothing in it changed for MIN_AGE_HOURS. Judged by ctime: cp -p and tar
#      give new files old mtimes, but cannot backdate ctime.
#   3. no live process has its cwd, executable, an open fd or an argument in it
#   4. every git repo in it, at any depth, is LOSSLESS: no uncommitted or
#      untracked files, no stash, no worktree outside it, and every local commit
#      tip is on a remote-tracking ref or is a ref the remote lists right now.
#      Agent clones are shallow and single-branch, so their own refs cannot show
#      a pushed branch; `git ls-remote` can, and refs/pull/N/head outlives the
#      branch. Anything git cannot answer is a SKIP.
# Git-ignored files inside a lossless checkout are dropped with it, as in
# reap-finished-worktrees.sh. /tmp is already wiped by every container recreate.
#
# KEEP holds the pnpm store: pnpm's global store-dir points at /tmp/pnpm-store.
#
# Must run INSIDE paperclip-server as `node`, from the nightly host wrapper
# infra/scripts/worktree-reaper.sh. Idempotent. Dry-run by default.
#
# Knobs: --apply, --min-age-hours=N (72), KEEP (space-separated names),
# --root=<dir> (tests only: needs TMP_ROOT_OVERRIDE=1).
set -euo pipefail

ROOT=/tmp
MIN_AGE_HOURS="${MIN_AGE_HOURS:-72}"
KEEP="${KEEP:-pnpm-store}"
APPLY=0
for arg in "$@"; do
  case "$arg" in
    --apply) APPLY=1 ;;
    --root=*) ROOT="${arg#*=}" ;;
    --min-age-hours=*) MIN_AGE_HOURS="${arg#*=}" ;;
    -h|--help) sed -n '2,34p' "$0"; exit 0 ;;
    *) echo "unknown arg: $arg" >&2; exit 2 ;;
  esac
done
case "$MIN_AGE_HOURS" in ''|*[!0-9]*) echo "--min-age-hours must be a whole number" >&2; exit 2 ;; esac
if [ "$ROOT" != /tmp ] && [ "${TMP_ROOT_OVERRIDE:-0}" != 1 ]; then
  echo "refusing --root=$ROOT: this script only cleans /tmp" >&2; exit 2
fi
[ -d "$ROOT" ] || { echo "reap-agent-tmp: $ROOT does not exist"; exit 0; }

log() { printf '%s\n' "$*"; }
export GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0
CUTOFF="@$(( $(date +%s) - MIN_AGE_HOURS * 3600 ))"

live_paths() {
  local p f
  for p in /proc/[0-9]*; do
    for f in "$p/cwd" "$p/exe" "$p"/fd/*; do readlink "$f" 2>/dev/null || true; done
    { tr '\0' '\n' <"$p/cmdline"; } 2>/dev/null || true  # the process may be gone
  done
}
is_live() { # $1 = entry, $2 = live paths. Arguments may embed it (--dir=/tmp/x).
  printf '%s\n' "$2" | awk -v e="$1" '
    { s = $0
      while ((i = index(s, e)) > 0) {
        c = substr(s, i + length(e), 1)
        if (c == "" || c !~ /[A-Za-z0-9._-]/) { hit = 1; exit }
        s = substr(s, i + length(e)) } }
    END { exit !hit }'
}

declare -A REMOTE=()
on_remote() { # $1 = repo, $2 = sha. 0 listed, 1 not listed, 2 remote unreadable
  local url; url=$(git -C "$1" remote get-url origin 2>/dev/null) || return 2
  if [ -z "${REMOTE[$url]+x}" ]; then
    REMOTE[$url]=$(timeout 60 git -C "$1" ls-remote origin 2>/dev/null | cut -f1) || REMOTE[$url]=""
  fi
  [ -n "${REMOTE[$url]}" ] || return 2
  grep -qxF -- "$2" <<<"${REMOTE[$url]}"
}

# Prints the reason a repo must be kept; prints nothing when it is lossless.
repo_blocker() { # $1 = repo dir, $2 = /tmp entry that holds it
  local d="$1" entry="$2" gd common st tips sha rc lost=0 wt
  gd=$(git -C "$d" rev-parse --absolute-git-dir 2>/dev/null) || { echo "git cannot read $d"; return; }
  common=$(git -C "$d" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || { echo "git cannot read $d"; return; }
  [ -e "$gd/locked" ] && { echo "worktree is locked"; return; }
  if [ "$(git -C "$d" rev-parse --is-bare-repository)" != true ]; then
    st=$(git -C "$d" status --porcelain 2>/dev/null) || { echo "git status failed in $d"; return; }
    [ -z "$st" ] || { echo "$(wc -l <<<"$st" | tr -d ' ') uncommitted or untracked file(s) in $d"; return; }
  fi
  case "$common/" in
    "$entry"/*)
      # The whole repository goes, so every local ref and the stash count.
      if git -C "$d" rev-parse -q --verify refs/stash >/dev/null 2>&1; then echo "stash in $d"; return; fi
      while IFS= read -r wt; do
        case "$wt/" in "$entry"/*) ;; *) echo "worktree outside /tmp entry: $wt"; return ;; esac
      done < <(git -C "$d" worktree list --porcelain | sed -n 's/^worktree //p')
      tips=$(git -C "$d" for-each-ref --format='%(objectname) %(*objectname) %(refname)' refs \
        | awk '$NF !~ "^refs/remotes/" { print (NF == 3 ? $2 : $1) }') || { echo "cannot list refs in $d"; return; } ;;
    *) tips="" ;;  # linked worktree: branches live in the parent, only HEAD is at stake
  esac
  # HEAD may be detached. An unborn HEAD (no commits yet) has nothing to lose.
  if sha=$(git -C "$d" rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null); then tips="$tips"$'\n'"$sha"; fi
  while IFS= read -r sha; do
    [ -n "$sha" ] || continue
    [ -n "$(git -C "$d" for-each-ref --count=1 --contains "$sha" refs/remotes 2>/dev/null)" ] && continue
    rc=0; on_remote "$d" "$sha" || rc=$?
    [ "$rc" -eq 2 ] && { echo "cannot read remote of $d"; return; }
    [ "$rc" -eq 0 ] || lost=$((lost + 1))
  done < <(sort -u <<<"$tips")
  [ "$lost" -eq 0 ] || echo "$lost commit(s) not on the remote in $d"
}

# Work trees (.git dir or file) plus bare repos (HEAD + objects + refs).
repos_in() {
  find "$1" -xdev -name node_modules -prune -o -name .git -prune -print \
    -o -type d -name objects -print 2>/dev/null | while IFS= read -r p; do
    case "$p" in
      */.git) printf '%s\n' "${p%/.git}" ;;
      *) p="${p%/objects}"; [ -f "$p/HEAD" ] && [ -d "$p/refs" ] && printf '%s\n' "$p" || true ;;
    esac
  done
}

skipped=0; reaped=0; freed_kb=0; files=0
skip() { log "SKIP  $1 (${2}MB): $3"; skipped=$((skipped + 1)); }
LIVE=$(live_paths | grep -F -- "$ROOT/" | sort -u || true)

while IFS= read -r -d '' e; do
  name=$(basename "$e")
  case " $KEEP " in *" $name "*) continue ;; esac

  if [ -L "$e" ] || [ ! -d "$e" ]; then
    # Loose files, sockets and symlinks (the link only, never its target).
    [ -n "$(find "$e" -maxdepth 0 ! -newerct "$CUTOFF" -print)" ] || continue
    is_live "$e" "$LIVE" && continue
    kb=$(du -k "$e" 2>/dev/null | cut -f1 || echo 0)
    if [ "$APPLY" -eq 1 ]; then rm -f -- "$e" || continue; fi
    files=$((files + 1)); reaped=$((reaped + 1)); freed_kb=$((freed_kb + ${kb:-0}))
    continue
  fi

  [ -z "$(find "$e" -xdev -newerct "$CUTOFF" -print -quit 2>/dev/null)" ] || continue
  kb=$(du -skx "$e" 2>/dev/null | cut -f1 || true); kb="${kb:-0}"; mb=$((kb / 1024))
  if is_live "$e" "$LIVE"; then skip "$e" "$mb" "live process is using it"; continue; fi

  why=""; parents=()
  while IFS= read -r d; do
    why=$(repo_blocker "$d" "$e"); [ -z "$why" ] || break
    common=$(git -C "$d" rev-parse --path-format=absolute --git-common-dir)
    case "$common/" in "$e"/*) ;; *) parents+=("$common") ;; esac
  done < <(repos_in "$e")
  if [ -n "$why" ]; then skip "$e" "$mb" "$why"; continue; fi

  if [ "$APPLY" -eq 1 ]; then
    # The checks above can take a while; look again right before deleting.
    now=$(live_paths | grep -F -- "$ROOT/" || true)
    if is_live "$e" "$now"; then skip "$e" "$mb" "live process is using it"; continue; fi
    if [ -n "$(find "$e" -xdev -newerct "$CUTOFF" -print -quit 2>/dev/null)" ]; then
      skip "$e" "$mb" "changed while being checked"; continue
    fi
    # Read-only dirs (Go module cache) need +w before rm can empty them.
    rm -rf --one-file-system -- "$e" 2>/dev/null || {
      find "$e" -xdev -type d -exec chmod u+w {} + 2>/dev/null || true
      rm -rf --one-file-system -- "$e" 2>/dev/null || { skip "$e" "$mb" "rm failed"; continue; }
    }
    for p in ${parents[@]+"${parents[@]}"}; do git --git-dir="$p" worktree prune 2>/dev/null || true; done
    log "REAP  $e (${mb}MB)"
  else
    log "WOULD REAP  $e (${mb}MB)"
  fi
  reaped=$((reaped + 1)); freed_kb=$((freed_kb + kb))
done < <(find "$ROOT" -mindepth 1 -maxdepth 1 -user "$(id -u)" -print0)

log "---"
log "reaped=$reaped (loose files: $files) skipped=$skipped freed=$((freed_kb / 1024))MB apply=$APPLY"

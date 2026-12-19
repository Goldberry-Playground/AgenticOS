#!/usr/bin/env bash
# Offline self-test for scripts/ops/reap-agent-tmp.sh: every guard must fire,
# and only idle scratch or checkouts whose commits are on the remote may go.
# ctime cannot be faked, so "old" is --min-age-hours=0 and "recent" is 72.
set -euo pipefail
SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../ops" && pwd)/reap-agent-tmp.sh"
TMP=$(mktemp -d); trap 'kill "${livepid:-}" 2>/dev/null || true; rm -rf "$TMP"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export GIT_CONFIG_GLOBAL=/dev/null
fail=0
pass() { echo "  PASS  $1"; }
bad() { echo "  FAIL  $1"; fail=1; }
has() { if printf '%s' "$3" | grep -qF -- "$2"; then pass "$1"; else bad "$1 (missing: $2)"; fi; }
gone() { if [ -e "$R/$1" ] || [ -L "$R/$1" ]; then bad "removed: $1"; else pass "removed: $1"; fi; }
kept() { if [ -e "$R/$1" ]; then pass "kept: $1"; else bad "kept: $1"; fi; }

R="$TMP/t"; mkdir -p "$R"
O="$TMP/origin.git"; git init -q --bare "$O"
git clone -q "$O" "$TMP/seed" 2>/dev/null
( cd "$TMP/seed" && echo x >f && git add . && git commit -qm init && git push -q origin HEAD:main )
git -C "$O" symbolic-ref HEAD refs/heads/main

clone() { git clone -q --depth 1 "file://$O" "$R/$1"; }
commit() { ( cd "$R/$1" && echo "$1" >"c-$1" && git add . && git commit -qm "$1" ); }

mkdir -p "$R/scratch/ro"; echo a >"$R/scratch/ro/a"; chmod 555 "$R/scratch/ro"   # Go-module-cache style
echo log >"$R/loose.log"
mkdir -p "$TMP/outside"; echo keep >"$TMP/outside/keep"; ln -s "$TMP/outside" "$R/link"
mkdir -p "$R/pnpm-store/v3"; echo p >"$R/pnpm-store/v3/p"
clone clean
clone prref;     commit prref;   git -C "$R/prref" push -q origin HEAD:refs/pull/7/head  # branch deleted, PR ref stays
clone unpushed;  commit unpushed
clone sidework;  git -C "$R/sidework" checkout -q -b side; commit sidework; git -C "$R/sidework" checkout -q main
clone edited;    echo e >>"$R/edited/f"
clone untracked; echo n >"$R/untracked/notes.md"
clone stashed;   echo s >>"$R/stashed/f"; git -C "$R/stashed" stash -q
mkdir -p "$R/nested/a/b/c/d"; git clone -q "file://$O" "$R/nested/a/b/c/d/repo"; ( cd "$R/nested/a/b/c/d/repo" && git commit -q --allow-empty -m deep )
git clone -q --bare "file://$O" "$R/bare.git"
git -C "$R/bare.git" update-ref refs/heads/local "$(git -C "$R/bare.git" commit-tree -m local 'main^{tree}')"
mkdir -p "$R/broken/.git"
git -C "$TMP/seed" worktree add -q -b wt-pushed "$R/wt-pushed" >/dev/null 2>&1
git -C "$TMP/seed" worktree add -q -b wt-local "$R/wt-local" >/dev/null 2>&1; commit wt-local
git -C "$TMP/seed" worktree add -q -b wt-locked "$R/wt-locked" >/dev/null 2>&1; git -C "$TMP/seed" worktree lock "$R/wt-locked"
git clone -q "file://$O" "$R/hub"; git -C "$R/hub" worktree add -q -b out "$TMP/out-wt" >/dev/null 2>&1
mkdir "$R/live"; ( cd "$R/live" && exec sleep 300 ) & livepid=$!
sleep 1.1   # so --min-age-hours=0 ("older than now") sees every fixture as old

run() { TMP_ROOT_OVERRIDE=1 bash "$SCRIPT" --root="$R" "$@" 2>&1; }

out=$(run --min-age-hours=72 --apply)
has "everything younger than the window is kept" "reaped=0" "$out"; kept scratch

out=$(run --min-age-hours=0)
echo "$out" | sed 's/^/    /'
has "dry run names scratch"            "WOULD REAP  $R/scratch"  "$out"
has "dry run says why unpushed stays"  "commit(s) not on the remote" "$out"
has "dry run says why edits stay"      "uncommitted"             "$out"
has "live process is named"            "live process"            "$out"
for e in scratch loose.log clean prref; do kept "$e"; done

# The remote cannot be read: nothing that depends on it may be deleted.
mv "$O" "$O.away"; out=$(run --min-age-hours=0 --apply); mv "$O.away" "$O"
kept prref; has "unreadable remote is a skip" "cannot read remote" "$out"
gone scratch; gone loose.log; gone link
if [ -f "$TMP/outside/keep" ]; then pass "symlink target untouched"; else bad "symlink target deleted"; fi

out=$(run --min-age-hours=0 --apply)
for e in clean prref wt-pushed; do gone "$e"; done
for e in unpushed sidework edited untracked stashed nested bare.git broken wt-local wt-locked hub live pnpm-store; do kept "$e"; done
if git -C "$TMP/seed" worktree list --porcelain | grep -qF "$R/wt-pushed"; then bad "worktree entry pruned"; else pass "worktree entry pruned"; fi
out=$(run --min-age-hours=0 --apply); has "second apply is a no-op" "reaped=0" "$out"

if bash "$SCRIPT" --root=/paperclip --min-age-hours=0 >/dev/null 2>&1; then bad "refuses a root other than /tmp"; else pass "refuses a root other than /tmp"; fi
if bash "$SCRIPT" --min-age-hours=abc >/dev/null 2>&1; then bad "rejects a bad age"; else pass "rejects a bad age"; fi

[ "$fail" -eq 0 ] && echo "reap-agent-tmp: all checks passed" || { echo "reap-agent-tmp: FAILURES"; exit 1; }

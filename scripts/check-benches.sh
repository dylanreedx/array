#!/usr/bin/env bash
# Witness for scripts/benches.sh: a bench that is IN USE is never offered for
# removal or stripping. Runs offline against throwaway fixtures in a temp dir.
#
#   scripts/check-benches.sh [path/to/benches.sh]
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SUBJECT=${1:-$SCRIPT_DIR/benches.sh}
[[ -f "$SUBJECT" ]] || { echo "FAIL: no such script: $SUBJECT" >&2; exit 1; }
SUBJECT=$(cd "$(dirname "$SUBJECT")" && pwd)/$(basename "$SUBJECT")

TMP=$(mktemp -d "${TMPDIR:-/tmp}/array-benches-check.XXXXXX")
TMP=$(cd "$TMP" && pwd -P)
PIDS=()
cleanup() {
  local pid
  for pid in ${PIDS[@]+"${PIDS[@]}"}; do kill "$pid" 2>/dev/null || true; done
  rm -rf "$TMP"
}
trap cleanup EXIT

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@invalid
export GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@invalid
export BENCHES_BUILD_LOCK="$TMP/build.lock" ARRAY_MATRIX_LOCK="$TMP/matrix.lock"

REPO="$TMP/repo"
git init -q -b array/integration "$REPO"
mkdir -p "$REPO/scripts" "$REPO/website/public"
cp "$SUBJECT" "$REPO/scripts/benches.sh"
printf '.worktrees/\n.build/\nqa-runs/\nreleases/\n' >"$REPO/.gitignore"
appcast() {
  local version
  for version in "$@"; do
    printf '<item><sparkle:shortVersionString>%s</sparkle:shortVersionString></item>\n' "$version"
  done >"$REPO/website/public/appcast.xml"
}
appcast 1.0.0
git -C "$REPO" add -A
git -C "$REPO" commit -qm 'chore: publish 1.0.0'
git -C "$REPO" update-ref refs/remotes/origin/main HEAD
# The checked-out feed already lists 1.1.0; origin/main does not. Only the
# latter counts as published.
appcast 1.1.0 1.0.0
git -C "$REPO" commit -qam 'chore: stage 1.1.0'
git -C "$REPO" update-ref refs/remotes/origin/array/integration HEAD

bench() { # slug -> a landed, clean worktree with build output
  git -C "$REPO" worktree add -q -b "bench/$1" "$REPO/.worktrees/$1"
  mkdir -p "$REPO/.worktrees/$1/.build"
  echo object >"$REPO/.worktrees/$1/.build/object.o"
}
dmg() { # slug relative-dir name
  mkdir -p "$REPO/.worktrees/$1/$2"
  echo dmg >"$REPO/.worktrees/$1/$2/$3"
}

for slug in idle live-cwd open-file unpublished published candidate unnamed \
  recent build-lock matrix-lock dirty locked locked-bare; do
  bench "$slug"
done
dmg unpublished qa-runs/run/release Array-1.1.0.dmg
dmg unpublished qa-runs/run/release Array.dmg
dmg published qa-runs/run/release Array-1.0.0.dmg
dmg published qa-runs/run/release Array.dmg
dmg candidate releases/candidate Array-1.1.0.dmg
dmg unnamed qa-runs/run/release Array.dmg
echo scratch >"$REPO/.worktrees/dirty/untracked.txt"

find "$REPO/.worktrees" -exec touch -h -t 202001010000 {} +
echo fresh >"$REPO/.worktrees/recent/.build/object.o"

git -C "$REPO" worktree lock --reason 'baseline for the gate | keep' "$REPO/.worktrees/locked"
git -C "$REPO" worktree lock "$REPO/.worktrees/locked-bare"

wait_for() { # pid lsof-selector expected-path
  local attempt out
  for attempt in $(seq 1 100); do
    out=$(lsof -n -P -w -a -p "$1" -d "$2" -Fn 2>/dev/null || true)
    grep -Fqx -- "n$3" <<<"$out" && return 0
    sleep 0.1
  done
  echo "FAIL: fixture process $1 never reached $3" >&2
  exit 1
}

# 1a. cwd inside the bench.
(cd "$REPO/.worktrees/live-cwd/.build" && exec sleep 300) &
LIVE=$!; PIDS+=("$LIVE")
wait_for "$LIVE" cwd "$REPO/.worktrees/live-cwd/.build"
# 1b. a file held open by a process whose cwd is elsewhere.
(cd "$TMP" && exec sleep 300 <"$REPO/.worktrees/open-file/.build/object.o") &
OPEN=$!; PIDS+=("$OPEN")
wait_for "$OPEN" 0 "$REPO/.worktrees/open-file/.build/object.o"
# 2. the build lock and the matrix lock, held from inside a bench.
for lock in build matrix; do
  (cd "$REPO/.worktrees/$lock-lock" && exec sleep 300 9>"$TMP/$lock.lock") &
  HOLDER=$!; PIDS+=("$HOLDER")
  wait_for "$HOLDER" 9 "$TMP/$lock.lock"
done

failures=0
SAFE='' STRIP='' REPORT=''
run_subject() {
  SAFE=$(cd "$TMP" && bash "$REPO/scripts/benches.sh" --safe 2>&1) || SAFE="exit $?: $SAFE"
  STRIP=$(cd "$TMP" && bash "$REPO/scripts/benches.sh" --strippable 2>&1) || STRIP="exit $?: $STRIP"
  REPORT=$(cd "$TMP" && bash "$REPO/scripts/benches.sh" 2>&1) || REPORT="exit $?: $REPORT"
}
verdict() { # ok? description
  if [[ "$1" == 0 ]]; then
    printf 'ok    %s\n' "$2"
  else
    printf 'FAIL  %s\n' "$2"
    failures=$((failures + 1))
  fi
}
listed() { grep -Fqx -- "$REPO/.worktrees/$2" <<<"$1"; }
expect_listed() { # output mode slug
  local status=0; listed "$1" "$3" || status=1
  verdict "$status" "$3 is listed by $2"
}
expect_absent() { # output mode slug
  local status=0; listed "$1" "$3" && status=1
  verdict "$status" "$3 is not listed by $2"
}
expect_free() { expect_listed "$SAFE" --safe "$1"; expect_listed "$STRIP" --strippable "$1"; }
expect_in_use() { # slug reason-regex
  expect_absent "$SAFE" --safe "$1"
  expect_absent "$STRIP" --strippable "$1"
  local group status=0
  group=$(awk '/^=== /{ on = /^=== IN USE/ } on' <<<"$REPORT")
  grep -Eq -- "^  $1 +.*$2" <<<"$group" || status=1
  verdict "$status" "$1 is reported IN USE: $2"
}

run_subject
expect_free idle
expect_free published
expect_in_use live-cwd 'live process: sleep'
expect_in_use open-file 'live process: sleep'
expect_in_use unpublished 'unpublished release: Array-1\.1\.0\.dmg'
expect_in_use candidate 'unpublished release: Array-1\.1\.0\.dmg'
expect_in_use unnamed 'unpublished release: Array\.dmg'
expect_in_use recent 'modified in the last 48h'
expect_in_use build-lock 'holds build\.lock'
expect_in_use matrix-lock 'holds matrix\.lock'
expect_in_use locked 'git-locked: baseline for the gate / keep'
expect_in_use locked-bare 'git-locked: \(no reason given\)'
# Uncommitted work blocks removal, not deleting regenerable build output.
expect_absent "$SAFE" --safe dirty
expect_listed "$STRIP" --strippable dirty
status=0; grep -Fqx -- "$REPO" <<<"$STRIP" && status=1
verdict "$status" 'the main checkout is not listed by --strippable'

# Once the processes are gone the same benches are free again.
for pid in "${PIDS[@]}"; do kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; done
PIDS=()
run_subject
for slug in live-cwd open-file build-lock matrix-lock; do expect_free "$slug"; done

# With no readable published feed, no release can be assumed published.
git -C "$REPO" update-ref -d refs/remotes/origin/main
run_subject
expect_in_use published 'unpublished release: Array-1\.0\.0\.dmg'
expect_free idle

# A process scan that returns nothing must refuse, not report every bench free.
mkdir -p "$TMP/bin"
printf '#!/bin/sh\nexit 1\n' >"$TMP/bin/lsof"
chmod +x "$TMP/bin/lsof"
for mode in --safe --strippable; do
  status=0
  out=$(PATH="$TMP/bin:$PATH" bash "$REPO/scripts/benches.sh" "$mode" 2>/dev/null) && status=1
  [[ -z "$out" ]] || status=1
  verdict "$status" "$mode lists nothing and fails when lsof is unusable"
done

if (( failures > 0 )); then
  printf '\nbenches check FAILED: %d assertion(s)\n' "$failures"
  printf -- '--- last report ---\n%s\n' "$REPORT"
  exit 1
fi
printf '\nbenches check passed\n'

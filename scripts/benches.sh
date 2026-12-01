#!/usr/bin/env bash
# Report every bench (worktree) and whether it is safe to return.
#
# WHY THIS EXISTS. Parallel tickets are the point of this repo, and each one
# leaves a bench behind: a worktree, its .build, its qa-runs. Nothing reclaims
# them, so on 2026-09-13 there were 55 worktrees across seven roots holding
# ~185GB, and reconstructing which were safe to delete took twelve agents an
# hour. This is that hour, as one command.
#
# WHY SUBJECT MATCHING, NOT `git cherry`. `git cherry` and `branch --no-merged`
# compare patch-ids. Work that lands via cherry-pick, squash or an adapted
# rebase gets a different patch-id, so both report it unmerged forever: all
# eight commits on array/transcript-renovation read as orphaned for three weeks
# after every one of them had shipped. A commit whose SUBJECT appears in the
# upstream log landed under a new sha. Subjects are how the work is actually
# traced here, so that is what this checks.
#
# WHY IN USE. On 2026-11-26 a cleanup stripped a release bench ~80s after its
# build finished, with the release still unpublished: "no live process right now"
# was the only test. A bench is IN USE, and neither mode below offers it, when
# git has it locked, a process has its cwd or an open file inside it, the build
# or matrix lock is held from inside it, it holds a release DMG whose version is
# not in the appcast on origin/main (as last fetched), or a file in it changed in
# the last 48h.
#
#   scripts/benches.sh               # report
#   scripts/benches.sh --safe        # print only the paths safe to remove
#   scripts/benches.sh --strippable  # print paths whose build output may be deleted
#
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT_DIR"

UPSTREAM=origin/array/integration
git rev-parse --verify --quiet "$UPSTREAM" >/dev/null || UPSTREAM=array/integration

MODE=report
case "${1:-}" in
  "") ;;
  --safe) MODE=safe ;;
  --strippable) MODE=strippable ;;
  *) echo "benches: unknown argument: $1" >&2; exit 2 ;;
esac

HOME_DIR="$ROOT_DIR/.worktrees"
BUILD_LOCK=${BENCHES_BUILD_LOCK:-$HOME/array-scratch/build.lock}
MATRIX_LOCK=${ARRAY_MATRIX_LOCK:-/tmp/array-matrix.lock}

# `git status` must not rewrite a clone's index: that would be a fresh mtime.
export GIT_OPTIONAL_LOCKS=0

# Did every commit unique to $ref reach $UPSTREAM, by sha or by subject?
landed() {
  local ref="$1" sha subject
  git merge-base --is-ancestor "$ref" "$UPSTREAM" 2>/dev/null && return 0
  local unique
  unique=$(git rev-list "$UPSTREAM..$ref" 2>/dev/null) || return 1
  [[ -z "$unique" ]] && return 0
  while read -r sha; do
    [[ -z "$sha" ]] && continue
    subject=$(git log -1 --format=%s "$sha")
    git log "$UPSTREAM" --format=%s --fixed-strings --grep="$subject" \
      | grep -Fqx -- "$subject" || return 1
  done <<<"$unique"
  return 0
}

# Empty when the feed cannot be read, so every release then counts as unpublished.
PUBLISHED=$(git show origin/main:website/public/appcast.xml 2>/dev/null \
  | sed -n 's|.*<sparkle:shortVersionString>\(.*\)</sparkle:shortVersionString>.*|\1|p') || PUBLISHED=""

# Why the files in a bench say it is still in use; empty if they do not.
file_use() {
  local path="$1" dir dmg name found recent
  local reasons="" outputs=()
  for dir in qa-runs releases release dist; do
    [[ -d "$path/$dir" ]] && outputs+=("$path/$dir/")
  done
  if (( ${#outputs[@]} )); then
    found=$(find "${outputs[@]}" -name '*.dmg' 2>/dev/null) || reasons="cannot scan release output"
    while IFS= read -r dmg; do
      [[ -z "$dmg" ]] && continue
      name=$(basename "$dmg")
      if [[ "$name" =~ ^Array-([0-9]+\.[0-9]+\.[0-9]+)\.dmg$ ]]; then
        grep -Fxq -- "${BASH_REMATCH[1]}" <<<"$PUBLISHED" && continue
      elif [[ "$name" == Array.dmg ]]; then
        # The constant-name copy is judged by its versioned sibling.
        compgen -G "$(dirname "$dmg")/Array-*.dmg" >/dev/null && continue
      fi
      reasons="unpublished release: $name"
      break
    done <<<"$found"
  fi
  # -quit stops at the first hit; a scan error with no hit proves nothing.
  if ! recent=$(find "$path" ! -type d -mmin -2880 -print -quit 2>/dev/null) && [[ -z "$recent" ]]; then
    reasons="${reasons:+$reasons; }cannot scan files"
  elif [[ -n "$recent" ]]; then
    reasons="${reasons:+$reasons; }modified in the last 48h"
  fi
  printf '%s' "$reasons"
}

lock_realpath() {
  [[ -e "$1" ]] || return 0
  printf '%s/%s' "$(cd "$(dirname "$1")" && pwd -P)" "$(basename "$1")"
}

# One pass over every open file and cwd, as pid / command / fd / path.
OPEN_FILES=$(mktemp "${TMPDIR:-/tmp}/array-benches.XXXXXX")
trap 'rm -f "$OPEN_FILES"' EXIT
scan_processes() {
  { lsof -n -P -w +c 0 -Fpcfn 2>/dev/null || true; } | awk '
    /^p/ { pid = substr($0, 2) }
    /^c/ { cmd = substr($0, 2) }
    /^f/ { fd = substr($0, 2) }
    /^n\// { printf "%s\t%s\t%s\t%s\n", pid, cmd, fd, substr($0, 2) }
  ' >"$OPEN_FILES"
  # A scan that cannot even see this shell proves nothing about any bench.
  if ! awk -F'\t' -v self="$$" '$1 == self && $3 == "cwd" { seen = 1 } END { exit !seen }' "$OPEN_FILES"; then
    echo "benches: lsof cannot list processes; refusing to call any bench free" >&2
    exit 2
  fi
}

# Why running processes say a bench is in use; empty if they do not.
process_use() {
  BENCH="$1" BUILD="$(lock_realpath "$BUILD_LOCK")" MATRIX="$(lock_realpath "$MATRIX_LOCK")" \
    awk -F'\t' '
    function inside(name) { return name == ENVIRON["BENCH"] || index(name, ENVIRON["BENCH"] "/") == 1 }
    function add(text) { out = out (out == "" ? "" : "; ") text }
    $4 == ENVIRON["BUILD"] { build[$1] = 1 }
    $4 == ENVIRON["MATRIX"] { matrix[$1] = 1 }
    inside($4) {
      if (!($1 in user)) { users++; if (first == "") first = $2 "(" $1 ") " ($3 == "cwd" ? "cwd" : "open file") }
      user[$1] = 1
      if ($3 == "cwd") here[$1] = $2 "(" $1 ")"
    }
    END {
      if (users) add("live process: " first (users > 1 ? " +" users - 1 " more" : ""))
      for (p in build) if (p in here) { add("holds build.lock: " here[p]); break }
      for (p in matrix) if (p in here) { add("holds matrix.lock: " here[p]); break }
      printf "%s", out
    }' "$OPEN_FILES"
}

WORKTREES=$(git worktree list --porcelain)

# `git worktree lock` marks a bench as deliberately kept; empty if unlocked.
lock_use() {
  BENCH="$1" awk '
    /^worktree / { here = substr($0, 10) == ENVIRON["BENCH"] }
    here && /^locked( |$)/ {
      why = substr($0, 8)
      gsub(/\|/, "/", why)  # "|" separates the fields of a bench record
      if (why == "") why = "(no reason given)"
      printf "git-locked: %s", why
    }' <<<"$WORKTREES"
}

benches=() safe=() review=() busy=() strippable=()

# The first entry is the main checkout, which is never strippable.
MAIN_DIR=""
while IFS= read -r path; do
  [[ -z "$MAIN_DIR" ]] && MAIN_DIR=$path
  [[ "$path" == "$ROOT_DIR" ]] && continue
  slug=$(basename "$path")

  if [[ ! -d "$path" ]]; then
    review+=("$slug|missing directory (git worktree prune)|$path")
    continue
  fi

  # An independent clone keeps its own object store, so its commits exist
  # nowhere else. Never a candidate for removal from this script.
  if [[ -d "$path/.git" ]]; then
    benches+=("$slug|CLONE — isolated history, not a worktree|$(file_use "$path")|$path")
    continue
  fi

  files=$(file_use "$path")
  locked=$(lock_use "$path")
  [[ -n "$locked" ]] && files="$locked${files:+; $files}"
  dirty=$(git -C "$path" status --porcelain 2>/dev/null | wc -l | tr -d ' ')
  ref=$(git -C "$path" rev-parse HEAD 2>/dev/null || echo "")
  branch=$(git -C "$path" symbolic-ref --quiet --short HEAD 2>/dev/null || echo "detached")

  reason=""
  [[ "$dirty" != "0" ]] && reason="$dirty uncommitted"
  if ! landed "$ref"; then
    ahead=$(git rev-list --count "$UPSTREAM..$ref" 2>/dev/null || echo "?")
    reason="${reason:+$reason; }$ahead commits not upstream"
  fi
  [[ "$path" != "$HOME_DIR"/* ]] && reason="${reason:+$reason; }off-home"

  benches+=("$slug|$reason|$files|$path|$branch")
done < <(sed -n 's/^worktree //p' <<<"$WORKTREES")

# A clone under .worktrees/ never appears in `git worktree list`, which is
# precisely why six of them sat there unnoticed until a full-disk audit. Scan
# the directory itself so they cannot hide behind git's own inventory.
if [[ -d "$HOME_DIR" ]]; then
  for path in "$HOME_DIR"/*/; do
    path=${path%/}
    [[ -d "$path/.git" ]] || continue
    slug=$(basename "$path")
    files=$(file_use "$path")
    head=$(git -C "$path" rev-parse HEAD 2>/dev/null || echo "")
    if [[ -n "$head" ]] && git cat-file -e "$head^{commit}" 2>/dev/null; then
      benches+=("$slug|CLONE — history also in canonical repo|$files|$path")
    else
      benches+=("$slug|CLONE — history EXISTS NOWHERE ELSE|$files|$path")
    fi
  done
fi

# Processes are read last, after the slow file scans, so the answer is fresh.
scan_processes
for e in ${benches[@]+"${benches[@]}"}; do
  IFS='|' read -r slug reason files path branch <<<"$e"
  use=$(process_use "$(cd "$path" && pwd -P)")
  [[ -n "$files" ]] && use="${use:+$use; }$files"
  if [[ -n "$use" ]]; then
    busy+=("$slug|$use${reason:+ [$reason]}|$path")
    continue
  fi
  [[ "$path" != "$MAIN_DIR" ]] && strippable+=("$path")
  if [[ -z "$reason" ]]; then
    safe+=("$slug|$branch|$path")
  else
    review+=("$slug|$reason|$path")
  fi
done

if [[ "$MODE" == safe ]]; then
  for e in ${safe[@]+"${safe[@]}"}; do
    IFS='|' read -r slug branch path <<<"$e"
    printf '%s\n' "$path"
  done
  exit 0
fi
if [[ "$MODE" == strippable ]]; then
  for path in ${strippable[@]+"${strippable[@]}"}; do
    printf '%s\n' "$path"
  done
  exit 0
fi

printf '\n=== IN USE (%d) — do not remove or strip ===\n' "${#busy[@]}"
for e in ${busy[@]+"${busy[@]}"}; do
  IFS='|' read -r slug reason path <<<"$e"
  printf '  %-32s %s\n' "$slug" "$reason"
done

printf '\n=== SAFE TO RETURN (%d) — landed upstream, clean, idle ===\n' "${#safe[@]}"
for e in ${safe[@]+"${safe[@]}"}; do
  IFS='|' read -r slug branch path <<<"$e"
  printf '  %-32s %s\n' "$slug" "$branch"
done
[[ ${#safe[@]} -gt 0 ]] && printf '\n  git worktree remove <path>   # refuses if dirty; trust the refusal\n'

printf '\n=== NEEDS A LOOK (%d) ===\n' "${#review[@]}"
for e in ${review[@]+"${review[@]}"}; do
  IFS='|' read -r slug reason path <<<"$e"
  printf '  %-32s %s\n' "$slug" "$reason"
done

if [[ -d qa-runs ]]; then
  runs=$(find qa-runs -maxdepth 1 -mindepth 1 | wc -l | tr -d ' ')
  printf '\n=== qa-runs: %s runs, %s ===\n' "$runs" "$(du -sh qa-runs | cut -f1)"
  printf '  find qa-runs -maxdepth 1 -mindepth 1 -mtime +7 -exec rm -rf {} +\n'
fi
printf '\n'

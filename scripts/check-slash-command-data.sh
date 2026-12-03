#!/usr/bin/env bash
set -euo pipefail

# Isolate resource discovery from installed personal commands. HOME does not
# isolate cfprefsd preferences; app state still relies on Array's dev channel
# and the explicit app-support directory, not on HOME.
slash_check_binary=${1:-}
case "${slash_check_binary##*/}:${2:-}" in
  ContinuumRevivedCoreChecks:--slash-command-data-check|Array:--slash-command-supervisor-check|Array:--command-resource-watch-check) ;;
  *) echo 'usage: check-slash-command-data.sh <binary> <slash command check flag>' >&2; exit 64 ;;
esac
slash_check_home=$(mktemp -d /tmp/array-slash-command-check.XXXXXX)
trap 'rm -rf -- "$slash_check_home"' EXIT
mkdir -p "$slash_check_home/tmux" "$slash_check_home/project"
unset TMUX TMUX_PANE
env HOME="$slash_check_home" CFFIXED_USER_HOME="$slash_check_home" \
  TMUX_TMPDIR="$slash_check_home/tmux" \
  CONTINUUM_APP_SUPPORT="${CONTINUUM_APP_SUPPORT:-$slash_check_home/support}" \
  CONTINUUM_PROJECT_ROOT="${CONTINUUM_PROJECT_ROOT:-$slash_check_home/project}" \
  "$@"

#!/usr/bin/env bash
set -euo pipefail

# Pin the selected Xcode SDK before the Python lock shim can inject a CLT SDK.
# Preserve an explicit caller override across the lock re-exec.
if [[ -z "${SDKROOT+x}" ]]; then
  export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
fi

# Share the release-build guard's regular-file flock for the entire process
# lifetime. macOS has no system flock command; Python's flock uses the same
# kernel lock. Exec preserves both the PID and the inheritable descriptor.
if [[ "${ARRAY_MATRIX_LOCK_OWNER:-}" != "$$" ]]; then
  exec python3 - "$0" "$@" <<'MATRIX_LOCK_PY'
import fcntl
import os
import stat
import sys

path = os.environ.get("ARRAY_MATRIX_LOCK", "/tmp/array-matrix.lock")
try:
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        raise OSError("lock path must be a regular file")
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(f"Refusing matrix: another matrix or release build holds {path}")
except OSError as error:
    sys.exit(f"Refusing matrix: cannot lock {path}: {error}")
os.set_inheritable(fd, True)
env = dict(os.environ, ARRAY_MATRIX_LOCK_OWNER=str(os.getpid()))
os.execvpe("bash", ["bash", sys.argv[1], *sys.argv[2:]], env)
MATRIX_LOCK_PY
fi

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT_DIR"

# `exec`-style automation can inherit TERM=dumb even though `/usr/bin/script`
# gives the tmux integration legs a real private pty. tmux then exits before it
# creates the session ("terminal does not support clear"), producing false I2
# and live-integration reds. Preserve a real caller's terminal, but give
# headless runners the same capable terminal type used by the release shell.
if [[ -z "${TERM:-}" || "${TERM}" == "dumb" ]]; then
  export TERM=xterm-256color
fi

# AGENTS.md, "Never touch the live tmux server from automated checks": several
# legs drive a REAL tmux server. On the DEFAULT socket that is the one hosting a
# running Array's terminal tiles, and pulling its sessions kills those tiles,
# which closes the last window, which quits the app — a clean exit with no crash
# report, indistinguishable from a crash. That happened twice on 2026-08-12.
#
# Give the whole matrix a disposable socket namespace of its own, exported before
# any leg runs so every child inherits it, and drop an inherited client env so a
# run started from inside tmux cannot be mistaken for the isolated server. The
# CoreChecks section fails closed without this, so it also keeps that coverage.
MATRIX_TMUX_TMPDIR=$(mktemp -d /tmp/array-matrix-tmux.XXXXXX)
export TMUX_TMPDIR="$MATRIX_TMUX_TMPDIR"
unset TMUX TMUX_PANE
MATRIX_TMUX_VERIFIED=0
matrix_cleanup_tmux() {
  if [[ "$MATRIX_TMUX_VERIFIED" == 1 && -n "${MATRIX_TMUX_BIN:-}" ]]; then
    env -u TMUX -u TMUX_PANE TMUX_TMPDIR="$MATRIX_TMUX_TMPDIR" "$MATRIX_TMUX_BIN" kill-server >/dev/null 2>&1 || true
  fi
  rm -rf "$MATRIX_TMUX_TMPDIR"
}
trap matrix_cleanup_tmux EXIT

# Verify the server tmux actually selected before any matrix leg can drive it.
# Canonicalize /tmp on macOS, where tmux can report /private/tmp.
MATRIX_TMUX_BIN=$(command -v tmux || true)
if [[ -n "$MATRIX_TMUX_BIN" ]]; then
  MATRIX_TMUX_SOCKET=$("$MATRIX_TMUX_BIN" start-server \; display-message -p '#{socket_path}')
  MATRIX_TMUX_ROOT=$(cd "$MATRIX_TMUX_TMPDIR" && pwd -P)
  MATRIX_TMUX_SOCKET_DIR=$(cd "$(dirname "$MATRIX_TMUX_SOCKET")" && pwd -P)
  case "$MATRIX_TMUX_SOCKET_DIR/" in
    "$MATRIX_TMUX_ROOT"/*) MATRIX_TMUX_VERIFIED=1 ;;
    *) printf 'Refusing matrix: tmux socket is outside the disposable namespace.\n' >&2; exit 1 ;;
  esac
fi

STICKY_HEAD_ONLY=0
RESTORE_SCALING_ONLY=0
STARTUP_SPIKE_ONLY=0
COMPOSER_SEND_ONLY=0
COMPOSER_COMPLETIONS_ONLY=0
EFFORT_CATALOG_ONLY=0
CROSS_HARNESS_DELEGATION_ONLY=0
SIDEBAR_REFINEMENTS_ONLY=0
SIDEBAR_FOLD_BAND_ONLY=0
SIDEBAR_TRUTHFUL_ROWS_ONLY=0
SIDEBAR_STREAMING_BUDGET_ONLY=0
FAST=0
CODEX_PERMISSIONS_ONLY=0
TILE_SELECTION_ONLY=0
AGENT_REFERENCE_ONLY=0
BOARDS_ONLY=0
BOARD_COMMENTS_ONLY=0
WORKSPACE_SELECTOR_ONLY=0
AGENT_TILE_MENU_ONLY=0
AGENT_ICONS_ONLY=0
TRANSCRIPT_VIEWPORT_ONLY=0
IOS_PREVIEW_PROOF_ONLY=0
IOS_PREVIEW_LIVE_ONLY=0
IOS_PREVIEW_TILE_ONLY=0
COLLABORATION_ONLY=0
SHARE_COPY_LATENCY_ONLY=0
SHARE_REVOCATION_ONLY=0
COMPACTION_REPLAY_ONLY=0
AGENT_SCHEDULES_ONLY=0
COMPANION_TASKS_ONLY=0
NOTIFICATIONS_ONLY=0
NOTIFICATIONS_LINUX_ONLY=0
TOOL_CONTEXT_ONLY=0
HELPER_ISOLATION_ONLY=0
MANAGED_MODE_ONLY=0
HELPER_CONTEXT_DIET_ONLY=0
PERMISSION_UX_ONLY=0
MATRIX_MODE=full
FOCUS_SAFE_INPUT_ONLY=0
BROWSER_SCHEDULING_ONLY=0
HOOK_BRIDGE_ONLY=0
if [[ $# -gt 0 ]]; then
  case "$1" in
    --sticky-head) STICKY_HEAD_ONLY=1; shift ;;
    --effort-catalog) EFFORT_CATALOG_ONLY=1; shift ;;
    --restore-scaling) RESTORE_SCALING_ONLY=1; shift ;;
    --startup-spike) STARTUP_SPIKE_ONLY=1; shift ;;
    --awake-only) MATRIX_MODE=awake-only; shift ;;
    --skip-awake) MATRIX_MODE=skip-awake; shift ;;
    --browser-scheduling) BROWSER_SCHEDULING_ONLY=1; shift ;;
    --focus-safe-input) FOCUS_SAFE_INPUT_ONLY=1; shift ;;
    --permission-ux)
      PERMISSION_UX_ONLY=1
      shift
      ;;
    --compaction-replay)
      COMPACTION_REPLAY_ONLY=1
      shift
      ;;
    --agent-schedules)
      AGENT_SCHEDULES_ONLY=1
      shift
      ;;
    --share-copy-latency)
      SHARE_COPY_LATENCY_ONLY=1
      shift
      ;;
    --share-revocation)
      SHARE_REVOCATION_ONLY=1
      shift
      ;;
    --composer-completions) COMPOSER_COMPLETIONS_ONLY=1; shift ;;
    --composer-send)
      COMPOSER_SEND_ONLY=1
      shift
      ;;
    --collaboration)
      COLLABORATION_ONLY=1
      shift
      ;;
    --cross-harness-delegation)
      CROSS_HARNESS_DELEGATION_ONLY=1
      shift
      ;;
    --sidebar-refinements)
      SIDEBAR_REFINEMENTS_ONLY=1
      shift
      ;;
    --sidebar-fold-band) SIDEBAR_FOLD_BAND_ONLY=1; shift ;;
    --sidebar-truthful-rows) SIDEBAR_TRUTHFUL_ROWS_ONLY=1; shift ;;
    --sidebar-streaming-budget) SIDEBAR_STREAMING_BUDGET_ONLY=1; shift ;;
    --workspace-selector)
      WORKSPACE_SELECTOR_ONLY=1
      shift
      ;;
    --codex-permissions)
      CODEX_PERMISSIONS_ONLY=1
      shift
      ;;
    --fast)
      FAST=1
      shift
      ;;
    --tile-selection)
      TILE_SELECTION_ONLY=1
      shift
      ;;
    --board-comments)
      BOARD_COMMENTS_ONLY=1
      shift
      ;;
    --boards)
      BOARDS_ONLY=1
      shift
      ;;
    --agent-reference)
      AGENT_REFERENCE_ONLY=1
      shift
      ;;
    --agent-icons) AGENT_ICONS_ONLY=1; shift ;;
    --agent-tile-menu)
      AGENT_TILE_MENU_ONLY=1
      shift
      ;;
    --transcript-viewport)
      TRANSCRIPT_VIEWPORT_ONLY=1
      shift
      ;;
    --ios-preview-proof)
      IOS_PREVIEW_PROOF_ONLY=1
      shift
      ;;
    --ios-preview-live)
      IOS_PREVIEW_LIVE_ONLY=1
      shift
      ;;
    --ios-preview-tile)
      IOS_PREVIEW_TILE_ONLY=1
      shift
      ;;
    --companion-tasks)
      COMPANION_TASKS_ONLY=1
      shift
      ;;
    --notifications)
      NOTIFICATIONS_ONLY=1
      shift
      ;;
    --notifications-linux)
      NOTIFICATIONS_LINUX_ONLY=1
      shift
      ;;
    --tool-context)
      TOOL_CONTEXT_ONLY=1
      shift
      ;;
    --helper-isolation)
      HELPER_ISOLATION_ONLY=1
      shift
      ;;
    --helper-context-diet)
      HELPER_CONTEXT_DIET_ONLY=1
      shift
      ;;
    --managed-mode)
      MANAGED_MODE_ONLY=1
      shift
      ;;
    --hook-bridge)
      HOOK_BRIDGE_ONLY=1
      shift
      ;;
    -h|--help)
      cat <<'USAGE'
Usage: scripts/run-matrix.sh [--sticky-head | --startup-spike | --browser-scheduling | --focus-safe-input | --awake-only | --skip-awake | --permission-ux | --agent-schedules | --share-revocation | --composer-send | --composer-completions | --collaboration | --boards | --fast | --tile-selection | --agent-reference | --transcript-viewport | --sidebar-refinements | --sidebar-fold-band | --workspace-selector | --agent-tile-menu | --agent-icons | --codex-permissions | --ios-preview-proof | --ios-preview-live | --ios-preview-tile | --companion-tasks | --notifications | --notifications-linux | --hook-bridge | --managed-mode | --helper-isolation | --tool-context | --helper-context-diet]


--sticky-head rebuilds Array with -j 2, then runs sticky head, icon, jump, and camera neighbors serially.

--focus-safe-input runs only the browser input witnesses and their contract/catalog neighbors.
--permission-ux rebuilds the app and MCP helper, then reports permission scope, browser, simulator, grants and session witnesses. This is a targeted development gate.

--agent-schedules rebuilds the app and reports native cron lifetime and durable schedule queue/restart witnesses.

--share-revocation rebuilds app/relay and reports the real-relay share and revocation witness.

--composer-send rebuilds the app and reports native composer acceptance, refusal and in-flight edit checks.

--composer-completions rebuilds the app and CoreChecks and reports the slash
catalogue, completion menus, and nearby composer behavior offscreen.

--boards rebuilds app/CoreChecks and reports the board library, lifecycle, API and reference witnesses.

--awake-only runs only serial display/focus/perf/terminal legs.
--skip-awake runs the independent group unattended.
ARRAY_MATRIX_JOBS sets parallel workers (default: core count clamped to 4–6).
ARRAY_MATRIX_RESULTS sets the results directory (logs plus results.json).

Runs the project verification matrix. --fast skips the slower packaging bundle
probe and keeps the build/check/app-flag/git hygiene gates used by the opt-in
pre-commit hook.
--tile-selection rebuilds the app and CoreChecks, then runs the two group
selection witnesses with the normal matrix accounting and isolation. It is a
targeted development gate, not the full release matrix.
--agent-reference rebuilds app/CoreChecks and reports reference transport,
draft/transcript contracts and group-selection coexistence. It is also a
targeted development gate; full release verification remains required.
--transcript-viewport rebuilds the app and reports transcript containment,
consolidated chrome, turn presence, page zoom, and resting/live chrome parity. It is a targeted
development gate; full release verification remains required.
--sidebar-refinements rebuilds the app and reports sidebar rendering, alignment,
filter recovery and row-action checks. Full release verification remains required.
--sidebar-truthful-rows rebuilds the app and reports the sidebar state truth table and managed attention badge.
--sidebar-streaming-budget runs the streaming row budget and its sidebar cost neighbors serially against the existing Debug app executable.
--workspace-selector rebuilds the app and reports dropdown, titlebar, workspace
management, shared choice geometry and appearance gates. Full release verification
remains required.
--agent-tile-menu rebuilds the app and reports native agent menus, chrome
scaling, page zoom, face switching, identity color, tile rename and location actions.
It is a targeted development gate, not the full release matrix.
--agent-icons runs the offline icon pack, Settings and shared choice checks.
--managed-mode runs the hook-bridge legs plus managed lead argv, hooks, persistence
and exposure checks.

--hook-bridge rebuilds the app, CoreChecks and array-workspace-mcp, then reports
the Claude observation-hook argv and the hook command against the production
listener (.plans/102 P1), plus array_report/array_status, wait_agents' report
and the opt-in report push-back (P2a), and the sidebar row's status line
(P2b). A targeted development gate, not the full matrix.
--codex-permissions rebuilds CoreChecks and verifies Full Access launch arguments
for fresh/resumed exec and production app-server runs using an offline stand-in.
--ios-preview-proof builds the standalone native fixture harness and reports
rendering/input/teardown assertions. It does not verify a live simulator.
--ios-preview-live runs the opt-in real simulator witness, with the pinned backend
and installed runtime configured via IOS_PREVIEW_LIVE_* environment variables.
--ios-preview-tile rebuilds the app/CoreChecks and exercises production tile
mount/spawn/restore with an offline transport, plus API exposure and palette checks.
--companion-tasks rebuilds Mac/Core/Sync/relay checks and reports authoritative
task membership, publication and exclusive notification ownership offline.
--notifications rebuilds relay checks and reports notification classification,
delivery traces, revocation and sender-map coverage offline. No APNs sends.
--notifications-linux builds and runs both relay suites in Linux/amd64 Swift 6.1
release mode using Docker. No Fly connection, credentials or real APNs sends.
USAGE
      exit 0
      ;;
    *)
      echo "run-matrix: unknown argument: $1" >&2
      exit 2
      ;;
  esac
fi
if [[ $# -gt 0 ]]; then
  echo "run-matrix: unexpected extra arguments: $*" >&2
  exit 2
fi

MATRIX_RESULTS=${ARRAY_MATRIX_RESULTS:-"$ROOT_DIR/qa-runs/matrix-$(date -u +%Y%m%dT%H%M%SZ)-$$"}
mkdir -p "$MATRIX_RESULTS"
MATRIX_RESULTS=$(cd "$MATRIX_RESULTS" && pwd)
: > "$MATRIX_RESULTS/results.tsv"
: > "$MATRIX_RESULTS/awake.sh"

export ARRAY_CHECK_RUN_ID="$(uuidgen)"

# Foundation chooses its own Darwin temp directory, ignoring TMPDIR. Attribute
# only QA executable paths whose process environment carries this run's UUID.
# The marker survives bench-directory deletion and excludes concurrent runs.
python3 scripts/check-fake-cli-leaks.py snapshot "$MATRIX_RESULTS/fake-cli-before.json" "$ARRAY_CHECK_RUN_ID"

run() {
  local log status=0
  log=$(mktemp "$MATRIX_RESULTS/build.XXXXXX")
  printf '\n==> %s (log: %s)\n' "$*" "$log"
  "$@" >"$log" 2>&1 || status=$?
  if [[ "$status" != 0 ]]; then tail -40 "$log"; fi
  return "$status"
}

# A non-app leg (checks executable or hygiene script) that must NOT abort the run.
# Builds keep using `run`, because a failed build makes every later result
# meaningless — but one red checks executable must not hide the other seventeen.
matrix_run_leg_now() {
  local status started=$SECONDS
  printf '\n==> %s\n' "$*"
  matrix_focus_watch_start
  set +e
  "$@"
  status=$?
  set -e
  if ! matrix_focus_watch_stop && [[ $status -eq 0 ]]; then
    status=1
  fi
  MATRIX_LEG_SECONDS=$((SECONDS - started))
  matrix_classify "$(matrix_leg_name "$@")" "$status"
}

# Legs documented as KNOWN-RED in docs/38-tickets/95-go-live.md and the dogfood
# playbook. They are EXPECTED to fail; anything else failing is a regression.
#
# Why this list exists: the app legs used to be bare calls under `set -e`, so the
# FIRST known-red aborted the run. On 2026-08-12 that meant a real
# `scripts/run-matrix.sh` reached 4 of 135 app legs — everything past
# `--palette-first-responder-restore-check` was dead code, which is how
# `--composer-image-components-check` sat in this file failing from the day it was
# written without anyone noticing. Two documented reds must cost two results, not
# a hundred and thirty.
#
# The list lives in scripts/matrix-known-failures.json so a gate can classify
# pre-existing reds without a person: every entry carries a reason, evidence and
# an expiry at most 30 days after it was added. An expired entry stops applying,
# and its leg is a real failure again until someone fixes or renews it. Kinds:
# known-red (always red; a pass means the entry is stale) and flaky (may pass).
MATRIX_KNOWN_RED=()
MATRIX_KNOWN_FLAKY=()
MATRIX_KNOWN_EXPIRED=()
MATRIX_KNOWN_FAILURES_FILE=${ARRAY_MATRIX_KNOWN_FAILURES:-"$ROOT_DIR/scripts/matrix-known-failures.json"}
MATRIX_KNOWN_FAILURES_ERRORS=()
while IFS=$'\t' read -r kind leg detail; do
  case "$kind" in
    known-red) MATRIX_KNOWN_RED+=("$leg") ;;
    flaky) MATRIX_KNOWN_FLAKY+=("$leg") ;;
    expired) MATRIX_KNOWN_EXPIRED+=("$leg (expired $detail)") ;;
    *) MATRIX_KNOWN_FAILURES_ERRORS+=("$leg") ;;
  esac
done < <(python3 - "$MATRIX_KNOWN_FAILURES_FILE" <<'KNOWN_FAILURES_PY'
import datetime, json, sys
def bad(message):
    print('error\t' + message.replace('\t', ' '))
try:
    entries = json.load(open(sys.argv[1]))['failures']
except (OSError, ValueError, KeyError, TypeError) as error:
    bad(f'{sys.argv[1]}: {error}'); sys.exit(0)
today = datetime.date.today()
for entry in entries:
    try:
        leg, kind = entry['leg'], entry['kind']
        added = datetime.date.fromisoformat(entry['added'])
        expires = datetime.date.fromisoformat(entry['expires'])
        if kind not in ('known-red', 'flaky'): raise ValueError(f'kind {kind!r}')
        if not entry['reason'].strip() or not entry['evidence'].strip(): raise ValueError('empty reason or evidence')
        if added > today: raise ValueError('added is in the future')
        if not 0 <= (expires - added).days <= 30: raise ValueError('expires must be 0-30 days after added')
    except (KeyError, TypeError, AttributeError, ValueError) as error:
        bad(f'entry {entry!r}: {error}'); continue
    print(f'{kind}\t{leg}' if today <= expires else f'expired\t{leg}\t{expires}')
KNOWN_FAILURES_PY
)
# Advisory legs whose status the caller captures itself (`|| var=$?`); these must
# keep returning their real status or that handling silently stops working.
MATRIX_ADVISORY=(
  --ui-tour-check
)
MATRIX_UNEXPECTED_FAILURES=()
MATRIX_KNOWN_RED_OBSERVED=()
MATRIX_KNOWN_RED_UNEXPECTED_PASS=()
MATRIX_KNOWN_FLAKY_OBSERVED=()
MATRIX_RETRY_PASSED=()
MATRIX_LEGS_RUN=0
MATRIX_NOTES=()

# One serial retry for a leg that failed in the parallel group, the way load
# flakes were classified by hand before every release. A pass is reported as
# retry-passed, never as a plain pass. ARRAY_MATRIX_RETRY=0 turns it off.
MATRIX_RETRY=${ARRAY_MATRIX_RETRY:-1}
MATRIX_PARALLEL_PHASE=1
MATRIX_RETRYING=0
MATRIX_RETRY_IDS=()

# ARRAY_MATRIX_LEGS (comma or newline separated leg names) runs only those legs,
# through the same builds, scheduler and classification. It is a targeted run,
# never a gate: a name that matches no leg is a failure, not a silent green.
MATRIX_SELECTED=()
MATRIX_SELECTED_SEEN=()
if [[ -n "${ARRAY_MATRIX_LEGS:-}" ]]; then
  while IFS= read -r leg; do
    leg=$(printf '%s' "$leg" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')
    [[ -n "$leg" ]] && MATRIX_SELECTED+=("$leg")
  done < <(printf '%s\n' "$ARRAY_MATRIX_LEGS" | tr ',' '\n')
fi
matrix_selected() {
  [[ ${#MATRIX_SELECTED[@]} -eq 0 ]] && return 0
  local leg
  leg=$(matrix_leg_name "$@")
  matrix_list_contains "$leg" "${MATRIX_SELECTED[@]}" || return 1
  MATRIX_SELECTED_SEEN+=("$leg")
}

matrix_leg_name() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --*-check) printf '%s' "$arg"; return 0 ;;
    esac
  done
  printf '%s' "$*"
}

matrix_list_contains() {
  local needle=$1; shift
  local item
  for item in "$@"; do
    [[ "$item" == "$needle" ]] && return 0
  done
  return 1
}

# Records one leg's outcome and returns 0 so the run continues. The ONLY exception
# is an advisory leg, whose real status its caller captures itself.
matrix_classify() {
  local leg=$1 status=$2
  if [[ -n "${MATRIX_JOB_STATUS_FILE:-}" ]]; then
    printf '%s\n' "$status" > "$MATRIX_JOB_STATUS_FILE"
    return 0
  fi
  local classification=pass known_red=0 flaky=0
  matrix_list_contains "$leg" ${MATRIX_KNOWN_RED[@]+"${MATRIX_KNOWN_RED[@]}"} && known_red=1
  matrix_list_contains "$leg" ${MATRIX_KNOWN_FLAKY[@]+"${MATRIX_KNOWN_FLAKY[@]}"} && flaky=1
  if [[ "$status" != 0 ]]; then classification=fail; fi
  if [[ "$known_red" == 1 ]]; then
    if [[ "$status" != 0 ]]; then classification=known-red; else classification=known-red-passed; fi
  elif [[ "$flaky" == 1 && "$status" != 0 ]]; then
    classification=known-flaky
  elif [[ "$MATRIX_RETRYING" == 1 && "$status" == 0 ]]; then
    classification=retry-passed
  elif matrix_list_contains "$leg" "${MATRIX_ADVISORY[@]}"; then
    classification=advisory
  fi
  printf '%s\t%s\t%s\n' "$leg" "$classification" "${MATRIX_LEG_SECONDS:-0}" >> "$MATRIX_RESULTS/results.tsv"
  MATRIX_LEGS_RUN=$((MATRIX_LEGS_RUN + 1))

  if matrix_list_contains "$leg" "${MATRIX_ADVISORY[@]}"; then
    return "$status"
  fi

  if [[ "$classification" == known-flaky ]]; then
    MATRIX_KNOWN_FLAKY_OBSERVED+=("$leg")
    printf 'KNOWN-FLAKY (listed, expected): %s exited %d — continuing.\n' "$leg" "$status"
    return 0
  fi
  if [[ "$classification" == retry-passed ]]; then
    MATRIX_RETRY_PASSED+=("$leg")
    printf 'PASSED ON SERIAL RETRY: %s failed in the parallel group, passed alone.\n' "$leg"
    return 0
  fi

  if [[ "$known_red" == 1 ]]; then
    if [[ $status -ne 0 ]]; then
      MATRIX_KNOWN_RED_OBSERVED+=("$leg")
      printf 'KNOWN-RED (documented, expected): %s exited %d — continuing.\n' "$leg" "$status"
    else
      MATRIX_KNOWN_RED_UNEXPECTED_PASS+=("$leg")
      printf 'KNOWN-RED PASSED: %s — its entry in scripts/matrix-known-failures.json is stale.\n' "$leg"
    fi
    return 0
  fi

  if [[ $status -ne 0 ]]; then
    MATRIX_UNEXPECTED_FAILURES+=("$leg")
    printf 'FAILED: %s exited %d — recorded; the matrix continues so one regression cannot hide the rest.\n' \
      "$leg" "$status"
  fi
  return 0
}

# A malformed known-failure list must not classify anything quietly.
if [[ ${#MATRIX_KNOWN_FAILURES_ERRORS[@]} -gt 0 ]]; then
  printf 'Known-failure list rejected: %s\n' "${MATRIX_KNOWN_FAILURES_ERRORS[@]}"
  MATRIX_LEG_SECONDS=0 matrix_classify matrix-known-failures 1
fi

# A leg that passes with a caveat prints `MATRIX-NOTE: <text>` on stdout, and the
# report lists it, so a pass that excludes something cannot read as a clean one.
matrix_collect_notes() {
  local leg=$1 log=$2 line
  while IFS= read -r line; do
    MATRIX_NOTES+=("$leg: ${line#MATRIX-NOTE: }")
  done < <(grep -E '^MATRIX-NOTE: ' "$log" || true)
}

# Prints the verdict and decides the exit code. Known-reds are reported apart from
# regressions, and a known-red that PASSES is called out too — a stale allowlist
# silently re-hides whatever it still covers.
matrix_check_selection() {
  [[ ${#MATRIX_SELECTED[@]} -gt 0 && "${MATRIX_SELECTION_CHECKED:-0}" == 0 ]] || return 0
  MATRIX_SELECTION_CHECKED=1
  local leg
  for leg in "${MATRIX_SELECTED[@]}"; do
    if ! matrix_list_contains "$leg" ${MATRIX_SELECTED_SEEN[@]+"${MATRIX_SELECTED_SEEN[@]}"}; then
      printf 'SELECTED LEG NOT FOUND in this matrix mode: %s\n' "$leg"
      MATRIX_LEG_SECONDS=0 matrix_classify "matrix-selection: $leg" 1
    fi
  done
}

matrix_report() {
  local label=$1
  matrix_check_selection
  if [[ ${#MATRIX_SELECTED[@]} -gt 0 ]]; then
    label="$label (ARRAY_MATRIX_LEGS selected ${#MATRIX_SELECTED[@]} leg(s); not a full gate)"
  fi
  printf '\n---- %s: %d leg(s) run ----\n' "$label" "$MATRIX_LEGS_RUN"

  if [[ ${#MATRIX_NOTES[@]} -gt 0 ]]; then
    printf 'NOTES (%d):\n' "${#MATRIX_NOTES[@]}"
    local note
    for note in "${MATRIX_NOTES[@]}"; do
      printf '  - %s\n' "$note"
    done
  fi

  if [[ ${#MATRIX_KNOWN_RED_OBSERVED[@]} -gt 0 ]]; then
    printf 'KNOWN-RED, expected (%d): %s\n' \
      "${#MATRIX_KNOWN_RED_OBSERVED[@]}" "${MATRIX_KNOWN_RED_OBSERVED[*]}"
  fi

  if [[ ${#MATRIX_KNOWN_RED_UNEXPECTED_PASS[@]} -gt 0 ]]; then
    printf 'KNOWN-RED that PASSED — remove its entry from scripts/matrix-known-failures.json (%d): %s\n' \
      "${#MATRIX_KNOWN_RED_UNEXPECTED_PASS[@]}" "${MATRIX_KNOWN_RED_UNEXPECTED_PASS[*]}"
  fi

  if [[ ${#MATRIX_KNOWN_FLAKY_OBSERVED[@]} -gt 0 ]]; then
    printf 'KNOWN-FLAKY, failed as listed (%d): %s\n' \
      "${#MATRIX_KNOWN_FLAKY_OBSERVED[@]}" "${MATRIX_KNOWN_FLAKY_OBSERVED[*]}"
  fi

  if [[ ${#MATRIX_RETRY_PASSED[@]} -gt 0 ]]; then
    printf 'PASSED ON SERIAL RETRY — red under parallel load, green alone (%d): %s\n' \
      "${#MATRIX_RETRY_PASSED[@]}" "${MATRIX_RETRY_PASSED[*]}"
  fi

  if [[ ${#MATRIX_KNOWN_EXPIRED[@]} -gt 0 ]]; then
    printf 'EXPIRED known failures, now counted as real failures — fix or renew (%d): %s\n' \
      "${#MATRIX_KNOWN_EXPIRED[@]}" "${MATRIX_KNOWN_EXPIRED[*]}"
  fi

  if [[ ${#MATRIX_UNEXPECTED_FAILURES[@]} -gt 0 ]]; then
    printf 'FAILED (%d):\n' "${#MATRIX_UNEXPECTED_FAILURES[@]}"
    local leg
    for leg in "${MATRIX_UNEXPECTED_FAILURES[@]}"; do
      printf '  - %s\n' "$leg"
    done
    printf '\n%s FAILED: %d leg(s) regressed. Their output is above, in order.\n' \
      "$label" "${#MATRIX_UNEXPECTED_FAILURES[@]}"
    return 1
  fi

  printf '\n%s passed.\n' "$label"
  return 0
}

# A check must never take the user's focus (CheckFocusGuard in the app, witnessed
# by --checks-never-take-focus-check). Every leg also runs under this
# frontmost-app sampler, which sees what the in-process guard cannot (a launch
# through LaunchServices, a simulator, a helper): a leg fails, whatever it exited
# with, if a descendant of this matrix, anything run from this checkout, or
# Simulator became the frontmost app. Other agents' processes are not blamed.
matrix_focus_watch_start() {
  MATRIX_FOCUS_LOG=$(mktemp "${TMPDIR:-/tmp}/continuum-matrix-focus.XXXXXX")
  MATRIX_FOCUS_WATCH_PID=""
  command -v lsappinfo >/dev/null || return 0
  local matrix_pid=$$
  (
    last=""
    while :; do
      pid=$(lsappinfo info -only pid "$(lsappinfo front 2>/dev/null)" 2>/dev/null \
        | sed -n 's/.*pid"* = \([0-9][0-9]*\).*/\1/p' | head -1)
      if [[ -n "$pid" && "$pid" != "$last" ]]; then
        last=$pid
        ours=0
        ancestor=$pid
        while [[ -n "$ancestor" && "$ancestor" -gt 1 ]]; do
          if [[ "$ancestor" == "$matrix_pid" ]]; then ours=1; break; fi
          ancestor=$(ps -o ppid= -p "$ancestor" 2>/dev/null | tr -d ' ')
        done
        printf '%s %s %s\n' "$ours" "$pid" "$(ps -o comm= -p "$pid" 2>/dev/null)" >>"$MATRIX_FOCUS_LOG"
      fi
      sleep 0.1
    done
  ) &
  MATRIX_FOCUS_WATCH_PID=$!
}

matrix_focus_watch_stop() {
  local stolen
  if [[ -n "$MATRIX_FOCUS_WATCH_PID" ]]; then
    kill "$MATRIX_FOCUS_WATCH_PID" 2>/dev/null || true
    wait "$MATRIX_FOCUS_WATCH_PID" 2>/dev/null || true
  fi
  stolen=$(grep -E "^1 |^0 [0-9]+ ($ROOT_DIR/|.*/Simulator\.app/)" "$MATRIX_FOCUS_LOG" | cut -d' ' -f2- || true)
  rm -f "$MATRIX_FOCUS_LOG"
  if [[ -n "$stolen" ]]; then
    printf 'FOCUS STOLEN: this leg made the frontmost app: %s\nA check must never take the user'"'"'s focus (CheckFocusGuard).\n' "$stolen"
    return 1
  fi
  return 0
}

matrix_run_app_now() {
  local project_root app_support status stdout_log started=$SECONDS
  local tmux_args=()
  project_root=$(mktemp -d "${TMPDIR:-/tmp}/continuum-matrix-project.XXXXXX")
  app_support=$(mktemp -d "${TMPDIR:-/tmp}/continuum-matrix-appsupport.XXXXXX")

  case " $* " in
    *" --terminal-tmux-"*|*" --terminal-theme-fidelity-check"*|*" --terminal-default-readability-check"*|*" --shell-open-as-agent-check"*) ;;
    *) tmux_args=(-continuum.terminal.tmux.enabled NO -continuum.terminal.tmux.path "") ;;
  esac

  printf '\n==> CONTINUUM_PROJECT_ROOT=%s CONTINUUM_APP_SUPPORT=%s %s' \
    "$project_root" \
    "$app_support" \
    "$*"
  if [[ ${#tmux_args[@]} -gt 0 ]]; then
    printf ' %q' "${tmux_args[@]}"
  fi
  printf '\n'

  # stdout is teed so a leg can surface a MATRIX-NOTE line in the final report;
  # the leg's own exit status is still the verdict.
  stdout_log=$(mktemp "${TMPDIR:-/tmp}/continuum-matrix-stdout.XXXXXX")
  matrix_focus_watch_start
  set +e
  if [[ ${#tmux_args[@]} -gt 0 ]]; then
    CONTINUUM_PROJECT_ROOT="$project_root" \
      CONTINUUM_APP_SUPPORT="$app_support" \
      "$@" "${tmux_args[@]}" | tee "$stdout_log"
  else
    CONTINUUM_PROJECT_ROOT="$project_root" \
      CONTINUUM_APP_SUPPORT="$app_support" \
      "$@" | tee "$stdout_log"
  fi
  status=${PIPESTATUS[0]}
  set -e
  if ! matrix_focus_watch_stop && [[ $status -eq 0 ]]; then
    status=1
  fi

  matrix_collect_notes "$(matrix_leg_name "$@")" "$stdout_log"
  rm -rf "$project_root" "$app_support" "$stdout_log"

  MATRIX_LEG_SECONDS=$((SECONDS - started))
  matrix_classify "$(matrix_leg_name "$@")" "$status"
}

# Full runs queue independent legs; display and shared terminal legs are replayed
# serially after all workers finish. Targeted modes retain their direct runner.
MATRIX_SCHEDULING=0
MATRIX_JOB_PIDS=()
MATRIX_JOB_IDS=()
MATRIX_JOB_NEXT=0
MATRIX_QUEUED_LEGS=0
MATRIX_JOB_JOIN=0
matrix_awake_leg() {
  case "$*" in
    *check-ios-preview-proof*|*CoreChecks*|*PaletteChecks*|*PerfChecks*|*check-app-bundle*|*multiplayer-journey*|*collaboration-pair*|*--ui-tour-check*|*--nav-mode-check*|*--agent-face-switch-check*|*--tile-surface-residency-check*|*--inbox-parent-fold-check*|*--share-agent-relay-check*|*--check-boot-probe-check*|*--shell-open-as-agent-check*|*--hitch-log-check*|*--idle-frames-check*|*--transcript-dormancy-check*|*--sidebar-row-grammar-check*|*--far-park-backing-check*|*terminal*|*tmux*|*session-resume*|*focus*|*perf*|*gesture*|*pointer*|*browser*|*magnify*|*snapshot*|*appearance*|*pixel*|*geometry*|*outline*|*residency*) return 0 ;;
    *) return 1 ;;
  esac
}

matrix_join_one() {
  local id=${MATRIX_JOB_IDS[$MATRIX_JOB_JOIN]} pid=${MATRIX_JOB_PIDS[$MATRIX_JOB_JOIN]}
  local status=0 leg seconds
  wait "$pid" || status=$?
  leg=$(cat "$MATRIX_RESULTS/$id.leg")
  seconds=$(cat "$MATRIX_RESULTS/$id.seconds" 2>/dev/null || printf 0)
  if [[ -f "$MATRIX_RESULTS/$id.status" ]]; then
    status=$(cat "$MATRIX_RESULTS/$id.status")
  elif [[ "$status" == 0 ]]; then
    status=1 # A worker that never classified its outcome is not green.
  fi
  MATRIX_LEG_SECONDS=$seconds
  matrix_collect_notes "$leg" "$MATRIX_RESULTS/$id.log"
  if [[ "$status" != 0 && "$MATRIX_RETRY" == 1 && "$MATRIX_PARALLEL_PHASE" == 1 ]] &&
    ! matrix_list_contains "$leg" ${MATRIX_KNOWN_RED[@]+"${MATRIX_KNOWN_RED[@]}"} \
      ${MATRIX_KNOWN_FLAKY[@]+"${MATRIX_KNOWN_FLAKY[@]}"} "${MATRIX_ADVISORY[@]}"; then
    printf '  %5ss  RED (retrying alone after the parallel group)  %s\n' "$seconds" "$leg"
    tail -25 "$MATRIX_RESULTS/$id.log"
    MATRIX_RETRY_IDS+=("$id")
    MATRIX_JOB_JOIN=$((MATRIX_JOB_JOIN + 1))
    return 0
  fi
  matrix_classify "$leg" "$status" || true
  printf '  %5ss  %s  %s\n' "$seconds" "$([[ $status == 0 ]] && printf PASS || printf RED)" "$leg"
  if [[ "$status" != 0 ]]; then tail -25 "$MATRIX_RESULTS/$id.log"; fi
  MATRIX_JOB_JOIN=$((MATRIX_JOB_JOIN + 1))
}
matrix_drain() {
  while (( MATRIX_JOB_JOIN < ${#MATRIX_JOB_PIDS[@]} )); do matrix_join_one; done
}

matrix_launch() {
  local runner=$1; shift
  local id=$MATRIX_JOB_NEXT
  MATRIX_JOB_NEXT=$((MATRIX_JOB_NEXT + 1))
  matrix_leg_name "$@" > "$MATRIX_RESULTS/$id.leg"
  printf '%q ' "$runner" "$@" > "$MATRIX_RESULTS/$id.cmd"
  (
    trap - EXIT
    MATRIX_JOB_STATUS_FILE="$MATRIX_RESULTS/$id.status"
    started=$SECONDS
    "$runner" "$@"
    printf '%s\n' "$((SECONDS - started))" > "$MATRIX_RESULTS/$id.seconds"
  ) </dev/null > "$MATRIX_RESULTS/$id.log" 2>&1 &
  MATRIX_JOB_PIDS+=("$!")
  MATRIX_JOB_IDS+=("$id")
}

matrix_queue() {
  local runner=$1; shift
  if matrix_awake_leg "$@"; then
    if [[ "$MATRIX_MODE" == skip-awake ]]; then
      printf 'SKIPPED awake: %s\n' "$(matrix_leg_name "$@")"
      return 0
    fi
    MATRIX_QUEUED_LEGS=$((MATRIX_QUEUED_LEGS + 1))
    printf '%q ' "$runner" "$@" >> "$MATRIX_RESULTS/awake.sh"
    printf '\n' >> "$MATRIX_RESULTS/awake.sh"
  elif [[ "$MATRIX_MODE" != awake-only ]]; then
    MATRIX_QUEUED_LEGS=$((MATRIX_QUEUED_LEGS + 1))
    if (( ${#MATRIX_JOB_PIDS[@]} - MATRIX_JOB_JOIN >= MATRIX_JOBS )); then matrix_join_one; fi
    matrix_launch "$runner" "$@"
  fi
}
run_leg() {
  matrix_selected "$@" || return 0
  if [[ "$MATRIX_SCHEDULING" == 1 ]]; then matrix_queue matrix_run_leg_now "$@"
  else matrix_run_leg_now "$@"; fi
}
run_app_check() {
  matrix_selected "$@" || return 0
  if [[ "$MATRIX_SCHEDULING" == 1 ]]; then matrix_queue matrix_run_app_now "$@"
  else matrix_run_app_now "$@"; fi
}
matrix_require_awake() {
  python3 - <<'AWAKE_PY'
import ctypes, os, plistlib, subprocess, sys
try:
    session = plistlib.loads(subprocess.check_output(['/usr/sbin/ioreg', '-n', 'Root', '-d', '1', '-a']))
    if isinstance(session, list): session = session[0]
    if session.get('IOConsoleLocked'):
        sys.exit('Refusing awake group: the console is locked. Unlock the Mac or use --skip-awake.')
    if not any(u.get('kCGSSessionOnConsoleKey') and u.get('kCGSSessionUserIDKey') == os.getuid()
               for u in session.get('IOConsoleUsers', [])):
        sys.exit('Refusing awake group: this user has no active console session. Use --skip-awake.')
    cg = ctypes.CDLL('/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics')
    cg.CGMainDisplayID.restype = ctypes.c_uint32
    cg.CGDisplayIsAsleep.argtypes = [ctypes.c_uint32]
    display = cg.CGMainDisplayID()
    if not display or cg.CGDisplayIsAsleep(display):
        sys.exit('Refusing awake group: the main display is asleep or unavailable. Wake it or use --skip-awake.')
except (OSError, ValueError, subprocess.SubprocessError) as error:
    sys.exit(f'Refusing awake group: cannot verify display state: {error}')
print('Awake preflight: console unlocked, main display awake.')
AWAKE_PY
}

matrix_finish_jobs() {
  matrix_drain
  MATRIX_PARALLEL_PHASE=0
  if [[ ${#MATRIX_RETRY_IDS[@]} -gt 0 ]]; then
    printf '\n==> Serial retry of %d leg(s) that failed in the parallel group\n' "${#MATRIX_RETRY_IDS[@]}"
    MATRIX_RETRYING=1
    local retry
    for retry in "${MATRIX_RETRY_IDS[@]}"; do
      # Only the shell-escaped invocation matrix_launch wrote is evaluated.
      eval "matrix_launch $(cat "$MATRIX_RESULTS/$retry.cmd")"
      matrix_drain
    done
    MATRIX_RETRYING=0
  fi
  if [[ -s "$MATRIX_RESULTS/awake.sh" ]]; then
    matrix_require_awake
    printf '\n==> Serial awake group\n'
    # Only shell-escaped invocations written by matrix_queue are evaluated.
    while IFS= read -r command; do
      eval "matrix_launch $command"
      matrix_drain
    done < "$MATRIX_RESULTS/awake.sh"
  fi
  matrix_check_selection
  if [[ "$MATRIX_JOB_NEXT" != "$((MATRIX_QUEUED_LEGS + ${#MATRIX_RETRY_IDS[@]}))" ]]; then
    printf 'RUNNER FAILURE: queued %s legs but launched %s\n' "$MATRIX_QUEUED_LEGS" "$MATRIX_JOB_NEXT"
    MATRIX_LEG_SECONDS=0 matrix_classify matrix-runner-completeness 1
  fi
  # Run after every queued/awake app leg, and include the verdict in the report.
  MATRIX_SCHEDULING=0
  run_leg python3 scripts/check-fake-cli-leaks.py check "$MATRIX_RESULTS/fake-cli-before.json"
  python3 - "$MATRIX_RESULTS" <<'RESULTS_PY'
import csv, json, pathlib, sys
root = pathlib.Path(sys.argv[1])
rows = []
for leg, status, seconds in csv.reader((root / 'results.tsv').open(), delimiter='\t'):
    rows.append(dict(leg=leg, status=status, seconds=int(seconds)))
(root / 'results.json').write_text(json.dumps(rows, indent=2) + '\n')
print('\nPer-leg wall times:')
for row in rows:
    print(f"  {row['seconds']:5}s  {row['status']:4}  {row['leg']}")
print(f"JSON results: {root / 'results.json'}")
RESULTS_PY
  printf 'Full run wall time: %ss\n' "$SECONDS"
  MATRIX_SCHEDULING=0
}

# Ticket P0.1: compile the iOS app, not just the macOS package. Core is shared
# with the phone, so an iOS-only break (e.g. `Process`, which does not exist on
# iOS) has to turn the matrix red here instead of reaching the owner. xcodebuild
# is chatty, so capture the log and print it only when the build fails — the
# same shape as every other leg's failure output. Skips loudly (never silently)
# on a machine with no Xcode; that is the only condition it is gated on.
run_ios_build() {
  local log status
  local cmd=(
    xcodebuild
    -project ios/Continuum.xcodeproj
    -scheme Continuum
    -sdk iphonesimulator
    -destination 'generic/platform=iOS Simulator'
    ARCHS=arm64
    ONLY_ACTIVE_ARCH=YES
    # Keep Xcode's build cache inside this checkout's .build, so it goes when
    # the bench goes; the default DerivedData path leaked ~2GB per worktree.
    -derivedDataPath .build/ios-derived-data
    build
  )

  if ! command -v xcodebuild >/dev/null 2>&1; then
    printf '\n==> SKIPPED (no xcodebuild on PATH): iOS app build — install Xcode to cover the shared-Core-on-iOS gate.\n'
    return 0
  fi

  # Print the exact argv that runs, so the log can never drift from the command.
  printf '\n==>'
  printf ' %q' "${cmd[@]}"
  printf '\n'
  log=$(mktemp "${TMPDIR:-/tmp}/continuum-matrix-ios.XXXXXX")

  set +e
  "${cmd[@]}" >"$log" 2>&1
  status=$?
  set -e

  if [[ "$status" -ne 0 ]]; then
    printf 'iOS build FAILED (exit %d). Full log: %s\n' "$status" "$log"
    cat "$log"
    return "$status"
  fi

  printf 'iOS build succeeded.\n'
  rm -f "$log"
  return 0
}

# The positive-control driver reaps only the PID/group this real bench hands off.
if [[ "${CONTINUUM_FAKE_CLI_LEAK_PROBE_ONLY:-0}" == "1" ]]; then
  export ARRAY_FAKE_CLI_CONTROL_PATH="$MATRIX_RESULTS/fake-cli-control.json"
  run_app_check .build/debug/Array --fake-cli-leak-probe-check
  matrix_finish_jobs
  matrix_report "Fake CLI real bench leak probe (targeted; already built)"
  exit $?
fi

# Already-built fixture lifecycle gate; builds are admitted by the caller.
if [[ "${CONTINUUM_FAKE_CLI_LIFECYCLE_ONLY:-0}" == "1" ]]; then
  run_leg python3 scripts/check-fake-cli-leaks-test.py
  run_leg python3 scripts/check-fake-cli-leaks-test.py --real-bench .build/debug/Array
  run_app_check .build/debug/Array --fake-cli-lifecycle-check
  run_app_check .build/debug/Array --helper-retry-check
  matrix_finish_jobs
  matrix_report "Fake CLI lifecycle matrix (targeted; already built)"
  exit $?
fi

# Already-built character surfaces gate. Build separately under the shared lock.
if [[ "${CONTINUUM_AGENT_CHARACTER_SURFACES_ONLY:-0}" == "1" ]]; then
  run_leg scripts/check-matrix-inventory.sh
  run_app_check .build/debug/Array --lead-character-check
  run_app_check .build/debug/Array --character-settings-check
  run_app_check .build/debug/Array --sidebar-character-check
  run_app_check .build/debug/Array --tile-character-check
  run_app_check .build/debug/Array --transcript-character-check
  matrix_finish_jobs
  matrix_report "Agent character surfaces matrix (targeted; already built)"
  exit $?
fi

# Offline supervisor lifecycle gate for hosts that admit builds separately.
if [[ "${CONTINUUM_AGENT_IDLE_LIFECYCLE_ONLY:-0}" == "1" ]]; then
  run_leg scripts/check-matrix-inventory.sh
  run_app_check .build/debug/Array --claude-idle-session-check
  run_app_check .build/debug/Array --claude-light-helper-check
  run_app_check .build/debug/Array --subagent-sidebar-open-check
  run_app_check .build/debug/Array --codex-process-isolation-check
  run_app_check .build/debug/Array --managed-codex-launch-check
  run_app_check .build/debug/Array --agent-presence-check
  run_app_check .build/debug/Array --agent-steering-recovery-check
  run_app_check .build/debug/Array --agent-queue-drain-check
  run_app_check .build/debug/Array --agent-compaction-ui-check
  run_app_check .build/debug/Array --compaction-stall-check
  run_app_check .build/debug/Array --helper-completion-check
  run_app_check .build/debug/Array --fake-cli-lifecycle-check
  matrix_finish_jobs
  matrix_report "Agent idle lifecycle matrix (targeted; already built)"
  exit $?
fi

# Already-built zone hydration gate. Build separately under the shared lock.
if [[ "${CONTINUUM_ZONE_HYDRATION_ONLY:-0}" == "1" ]]; then
  run_app_check .build/debug/Array --sidebar-row-reveal-check
  run_app_check .build/debug/Array --zone-hydration-stall-check
  run_app_check .build/debug/Array --unloaded-zone-paths-check
  run_app_check .build/debug/Array --agent-jump-composer-check
  run_app_check .build/debug/Array --workspace-api-open-check
  run_app_check .build/debug/Array --workspace-api-grants-check
  run_app_check .build/debug/Array --zone-hydration-lifecycle-check
  run_app_check .build/debug/Array --zone-tile-hydration-check
  run_app_check .build/debug/Array --workspace-api-agent-camera-check
  matrix_finish_jobs
  matrix_report "Zone hydration matrix (targeted; already built)"
  exit $?
fi

# Already-built host instruction gate; caller admits each build separately.
if [[ "${CONTINUUM_PI_ROLE_CONTEXT_ONLY:-0}" == "1" ]]; then
  run_leg scripts/check-matrix-inventory.sh
  run_app_check .build/debug/Array --reply-rules-launch-check
  matrix_finish_jobs
  matrix_report "Pi role host context matrix (targeted; already built)"
  exit $?
fi

run_agent_title_checks() {
  # A rename reaches the agent as one line on its next turn and leaves a
  # transcript row that survives a reload.
  run_app_check .build/debug/Array --agent-title-ack-check
  # Two CLI exits without a result must leave transcript saving intact.
  run_app_check .build/debug/Array --agent-no-result-transcript-check
  run_app_check .build/debug/Array --agent-first-automatic-title-check
  run_app_check .build/debug/Array --agent-title-change-replay-check
  run_app_check .build/debug/Array --agent-child-transcript-check
}

# The caller supplies the build for this targeted transcript verification.
if [[ "${CONTINUUM_AGENT_TITLE_CHECKS_ONLY:-0}" == "1" ]]; then
  run_leg scripts/check-matrix-inventory.sh
  run_agent_title_checks
  matrix_finish_jobs
  matrix_report "Agent title and transcript matrix (targeted; already built)"
  exit $?
fi

# Already-built targeted gate: production app plus packaged-resource witness.
# Builds are deliberately external so callers can enforce resource admission.
if [[ "${CONTINUUM_PREPASS_ONLY:-0}" == "1" ]]; then
  run_leg scripts/check-candidate-prepass.sh
  run_leg python3 scripts/check-prepass-process-bounds.py
  run_leg python3 scripts/check-prepass-source-patterns.py
  run_leg python3 scripts/check-prepass-source-patterns.py Sources/ContinuumRevived/Resources/GatePrepass/evaluator.py
  run_leg python3 scripts/check-prepass-signature-safety.py
  run_leg python3 scripts/check-prepass-signature-safety.py Sources/ContinuumRevived/Resources/GatePrepass/evaluator.py
  run_app_check .build/debug/Array --candidate-prepass-check
  run_leg python3 scripts/check-candidate-prepass-bundle.py
  matrix_finish_jobs
  matrix_report "Candidate pre-pass matrix (targeted; already built)"
  exit $?
fi

if [[ "$SIDEBAR_TRUTHFUL_ROWS_ONLY" -eq 1 ]]; then
  run swift build --product Array -j 2
  run_app_check .build/debug/Array --sidebar-truthful-rows-check
  run_app_check .build/debug/Array --agent-inventory-wiring-check
  matrix_report 'Truthful sidebar rows matrix (targeted)'
  exit $?
fi

if [[ "$SIDEBAR_STREAMING_BUDGET_ONLY" -eq 1 ]]; then
  run_app_check .build/debug/Array --sidebar-streaming-budget-check
  run_app_check .build/debug/Array --sidebar-event-cost-check
  run_app_check .build/debug/Array --sidebar-stream-cost-check
  run_app_check .build/debug/Array --sidebar-liveness-check
  run_app_check .build/debug/Array --sidebar-sort-check
  run_app_check .build/debug/Array --sidebar-realtime-check
  run_app_check .build/debug/Array --sidebar-lead-tally-live-check
  run_app_check .build/debug/Array --compact-status-row-skip-check
  matrix_report 'Sidebar streaming budget matrix (targeted; already built)'
  exit $?
fi

# Offline replay checks never start the app or a provider. This subset permits
# managed agents to verify them without entering the bare CoreChecks suite.
run_leg python3 benchmarks/replay/check.py --replay-grader-check
run_leg python3 benchmarks/replay/check.py --replay-isolation-check
run_leg python3 benchmarks/replay/check.py --replay-scoring-check
run_leg python3 benchmarks/replay/check.py --replay-containment-check
run_leg python3 benchmarks/replay/check_live_temp.py
if [[ "${REPLAY_CHECKS_ONLY:-0}" == "1" ]]; then
  matrix_finish_jobs
  matrix_report "Offline replay matrix"
  exit $?
fi

if [[ "${REPLAY_DRIVER_ONLY:-0}" == "1" ]]; then
  run swift build --configuration debug --product array-workspace-mcp -j 2
  run swift build --configuration debug --product Array -j 2
  run_app_check .build/debug/Array --replay-driver-check
  matrix_finish_jobs
  matrix_report "Replay driver matrix"
  exit $?
fi

# Ticket P0.11: first leg, so a matrix that lost a check goes red before it
# spends minutes building. The guard is a normal leg, so deleting it removes its
# own inventory record and trips the same gate.
run_leg scripts/check-matrix-inventory.sh
run_leg python3 scripts/check-matrix-build-ordering.py
run_leg python3 scripts/check-gate-prepass.py
run_leg scripts/check-candidate-prepass.sh
run_leg python3 scripts/check-prepass-process-bounds.py
run_leg python3 scripts/check-prepass-source-patterns.py
run_leg python3 scripts/check-prepass-source-patterns.py Sources/ContinuumRevived/Resources/GatePrepass/evaluator.py
run_leg python3 scripts/check-prepass-signature-safety.py
run_leg python3 scripts/check-prepass-signature-safety.py Sources/ContinuumRevived/Resources/GatePrepass/evaluator.py
# Sticky head review: serialized, isolated neighbors; no preview bundle rebuild.
if [[ "$STICKY_HEAD_ONLY" -eq 1 ]]; then
  run swift build --product Array -j 2
  run_leg scripts/check-matrix-inventory.sh
  run_app_check .build/debug/Array --sticky-head-performance-check
  run_app_check .build/debug/Array --sticky-head-gesture-check
  run_app_check .build/debug/Array --agent-jump-composer-check
  run_app_check .build/debug/Array --tile-agent-bubble-check
  run_app_check .build/debug/Array --tile-agent-bubble-drag-check
  run_app_check .build/debug/Array --tile-agent-icon-styles-check
  run_app_check .build/debug/Array --tile-character-check
  run_app_check .build/debug/Array --sidebar-row-reveal-check
  run_app_check .build/debug/Array --agent-inbox-check
  run_app_check .build/debug/Array --inbox-reveal-project-check
  run_app_check .build/debug/Array --leader-jump-check
  run_app_check .build/debug/Array --leader-jump-framing-check
  run_app_check .build/debug/Array --leader-zone-jump-check
  run_app_check .build/debug/Array --leader-activation-check
  run_app_check .build/debug/Array --leader-snap-check
  run_app_check .build/debug/Array --leader-modal-recovery-check
  run_app_check .build/debug/Array --leader-jump-visible-indicators-check
  # 0.7.56: the mic pre-warm waited on itself, so a press after it never left
# "Getting ready…" — a fake cold prepare, then a press, must return within 2s.
run_app_check .build/debug/Array --dictation-warmup-check
run_app_check .build/debug/Array --palette-jump-check
  run_app_check .build/debug/Array --palette-jump-framing-check
  run_app_check .build/debug/Array --tile-reveal-work-check
  run_app_check .build/debug/Array --canvas-zoom-momentum-check
  run_app_check .build/debug/Array --agent-local-file-link-check
  run_app_check .build/debug/Array --focus-border-check
  run_app_check .build/debug/Array --canvas-visibility-index-check
  run_app_check .build/debug/Array --timestamp-formatter-reuse-check
  run_app_check .build/debug/Array --perf-budget-camera-slope-check
  run_app_check .build/debug/Array --camera-chrome-redraw-check
  run_app_check .build/debug/Array --tile-chrome-scale-check
  run_app_check .build/debug/Array --agent-tile-chrome-consolidation-check
  run_app_check .build/debug/Array --workspace-api-agent-camera-check
  run_app_check .build/debug/Array --workspace-api-canvas-check
  run_app_check .build/debug/Array --workspace-api-open-check
  run_app_check .build/debug/Array --workspace-scene-owner-check
  run_app_check .build/debug/Array --zone-chrome-zorder-check
  run_app_check .build/debug/Array --settings-panel-check
  run_app_check .build/debug/Array --settings-modal-check
  run_app_check .build/debug/Array --settings-search-check
  run_app_check .build/debug/Array --perf-budget-zoom-check
  run_app_check .build/debug/Array --perf-budget-magnify-slope-check
  run_app_check .build/debug/Array --tile-chrome-canvas-check
  run_app_check .build/debug/Array --agent-tile-click-focus-check
  run_app_check .build/debug/Array --subagent-sidebar-open-check
  matrix_report 'Sticky head matrix (targeted)'
  exit $?
fi
if [[ "$BROWSER_SCHEDULING_ONLY" -eq 1 ]]; then
  run swift build --disable-sandbox --skip-update --product Array
  run_app_check .build/debug/Array --browser-background-scheduling-check
  ARRAY_FOCUS_FREE_TIER_A=1 run_app_check .build/debug/Array --browser-focus-restoration-check
  run_app_check .build/debug/Array --browser-focus-restoration-check
  run_app_check .build/debug/Array --browser-automation-engine-check
  ARRAY_FOCUS_FREE_TIER_A=1 run_app_check .build/debug/Array --browser-native-select-preflight-check
  run_app_check .build/debug/Array --browser-native-select-preflight-check
  ARRAY_FOCUS_FREE_TIER_A=1 run_app_check .build/debug/Array --browser-durable-takeover-check
  run_app_check .build/debug/Array --browser-durable-takeover-check
  run_app_check .build/debug/Array --workspace-api-browser-check
  matrix_report 'Focus-free backend Tier A matrix (targeted; faked key state)'
  exit $?

fi
if [[ "$FOCUS_SAFE_INPUT_ONLY" -eq 1 ]]; then
  run swift build --disable-sandbox --skip-update --product Array
  run swift build --disable-sandbox --skip-update --product ContinuumRevivedCoreChecks
  run_app_check .build/debug/Array --browser-background-scheduling-check
  run_app_check .build/debug/Array --browser-focus-restoration-check
  ARRAY_FOCUS_FREE_TIER_A=1 run_app_check .build/debug/Array --browser-focus-restoration-check
  run_app_check .build/debug/Array --browser-select-check
  ARRAY_FOCUS_FREE_TIER_A=1 run_app_check .build/debug/Array --browser-native-select-preflight-check
  run_app_check .build/debug/Array --browser-native-select-preflight-check
  run_app_check .build/debug/Array --browser-automation-engine-check
  run_app_check .build/debug/Array --workspace-api-browser-check
  run_app_check .build/debug/Array --browser-unrelated-input-check
  run_app_check .build/debug/Array --browser-ref-identity-check
  run_app_check .build/debug/Array --browser-action-results-check
  run_app_check .build/debug/Array --browser-writer-transfer-check
  ARRAY_FOCUS_FREE_TIER_A=1 run_app_check .build/debug/Array --browser-durable-takeover-check
  run_app_check .build/debug/Array --browser-durable-takeover-check
  run_app_check .build/debug/Array --browser-handback-check
  run_app_check .build/debug/Array --browser-action-queue-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --workspace-api-exposure-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --workspace-api-contract-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --workspace-api-agents-contract-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --resource-bundle-layout-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --workspace-mcp-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --role-registry-check
  run git diff --check
  matrix_report 'Stage 1 browser input matrix (targeted)'
  exit $?
fi
if [[ "$PERMISSION_UX_ONLY" -eq 1 ]]; then
  run swift build --disable-sandbox --skip-update --product array-workspace-mcp
  run swift build --disable-sandbox --skip-update --product Array
  run_app_check .build/debug/Array --workspace-api-free-permissions-check
  run_app_check .build/debug/Array --workspace-api-session-permissions-check
  run_app_check .build/debug/Array --workspace-api-grants-check
  run_app_check .build/debug/Array --workspace-api-agent-camera-check
  run_app_check .build/debug/Array --workspace-api-browser-check
  run_app_check .build/debug/Array --browser-focus-restoration-check
  run_app_check .build/debug/Array --browser-select-check
  ARRAY_FOCUS_FREE_TIER_A=1 run_app_check .build/debug/Array --browser-native-select-preflight-check
  run_app_check .build/debug/Array --browser-native-select-preflight-check
  run_app_check .build/debug/Array --browser-automation-engine-check
  run_app_check .build/debug/Array --workspace-api-device-check
  run git diff --check
  matrix_report 'Permission UX matrix (targeted)'
  exit $?
fi
if [[ "$COMPACTION_REPLAY_ONLY" -eq 1 ]]; then
  run swift build --disable-sandbox --skip-update --product Array
  run_app_check .build/debug/Array --live-compaction-replay-check
  run_app_check .build/debug/Array --agent-compaction-ui-check
  run_app_check .build/debug/Array --transcript-save-perf-check
  run_app_check .build/debug/Array --tool-detail-refresh-perf-check
  matrix_report 'Compaction replay matrix (targeted)'
  exit $?
fi
if [[ "$AGENT_SCHEDULES_ONLY" -eq 1 ]]; then
  run swift build --disable-sandbox --skip-update --product Array
  run swift build --disable-sandbox --skip-update --product ContinuumRevivedCoreChecks
  run_leg .build/debug/ContinuumRevivedCoreChecks --workspace-api-contract-check
  export CONTINUUM_PRESENCE_SECTIONS=schedules
  run_app_check .build/debug/Array --agent-presence-check
  matrix_report 'Agent schedules matrix (targeted)'
  exit $?
fi
# Focused form of the existing real-relay share leg, including explicit
# revocation, host teardown, persistence and visible ownership state.
if [[ "$SHARE_COPY_LATENCY_ONLY" -eq 1 ]]; then
  run swift build --disable-sandbox --skip-update --product Array
  run swift build --disable-sandbox --skip-update --product continuum-relay
  run_app_check .build/debug/Array --share-copy-latency-check
  matrix_report 'Share Copy link matrix (targeted)'
  exit $?
fi
if [[ "$SHARE_REVOCATION_ONLY" -eq 1 ]]; then
  run swift build --disable-sandbox --skip-update --product Array
  run swift build --disable-sandbox --skip-update --product continuum-relay
  run_app_check .build/debug/Array --share-agent-relay-check
  matrix_report 'Share revocation matrix (targeted)'
  exit $?
fi
if [[ "$COMPOSER_COMPLETIONS_ONLY" -eq 1 ]]; then
  run swift build --product Array
  run swift build --product ContinuumRevivedCoreChecks
  run_leg scripts/check-slash-command-data.sh .build/debug/ContinuumRevivedCoreChecks --slash-command-data-check
  run_app_check scripts/check-slash-command-data.sh .build/debug/Array --slash-command-supervisor-check
  run_app_check scripts/check-slash-command-data.sh .build/debug/Array --command-resource-watch-check
  run_app_check .build/debug/Array --composer-popover-motion-check
  run_app_check .build/debug/Array --agent-completion-semantic-check
  run_app_check .build/debug/Array --agent-tile-file-mention-check
  run_app_check .build/debug/Array --choice-geometry-check
  run_app_check .build/debug/Array --composer-key-routing-check
  run_app_check .build/debug/Array --composer-dictation-check
  run_app_check .build/debug/Array --composer-outline-check
  run_app_check .build/debug/Array --composer-mounted-containment-check
  run_app_check .build/debug/Array --composer-image-components-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --agent-composer-draft-store-check
  matrix_report 'Composer completions matrix (targeted)'
  exit $?
fi
if [[ "$COMPOSER_SEND_ONLY" -eq 1 ]]; then
  run swift build --disable-sandbox --skip-update --product Array
  run_app_check .build/debug/Array --agent-first-paint-check
  run_app_check .build/debug/Array --composer-key-routing-check
  matrix_report 'Composer send matrix (targeted)'
  exit $?
fi
if [[ "$COLLABORATION_ONLY" -eq 1 ]]; then
  run swift build --disable-sandbox --skip-update --product Array
  run swift build --disable-sandbox --skip-update --product ContinuumRevivedCollaborationChecks
  run swift build --disable-sandbox --skip-update --product ContinuumRevivedCollaborationServiceChecks
  run swift build --disable-sandbox --skip-update --product continuum-relay
  run swift build --disable-sandbox --skip-update --product ContinuumRevivedRelayCoreChecks
  run swift build --disable-sandbox --skip-update --product ContinuumRevivedRelayIntegrationChecks
  run swift build --disable-sandbox --skip-update --product ContinuumRevivedCoreChecks
  run_leg .build/debug/ContinuumRevivedCollaborationChecks
  run_leg .build/debug/ContinuumRevivedCollaborationServiceChecks
  run_app_check .build/debug/Array --collaboration-native-check
  run_app_check .build/debug/Array --collaboration-full-access-check
  run_app_check .build/debug/Array --collaboration-cursor-motion-check
  run_app_check .build/debug/Array --shared-area-zone-check
  run_app_check .build/debug/Array --shared-agent-migration-check
  run_app_check .build/debug/Array --share-agent-relay-check
  run_app_check .build/debug/Array --share-under-load-check
  run_app_check .build/debug/Array --share-copy-latency-check
  run_app_check .build/debug/Array --shared-agent-render-check
  run_app_check .build/debug/Array --shared-agent-transcript-parity-check
  # The host's transcript publisher: main-thread budget per patch, and the same
  # frames as when it planned on the main actor.
  run_app_check .build/debug/Array --shared-agent-transcript-publisher-perf-check
  run_app_check .build/debug/Array --shared-agent-helpers-check
  run_app_check .build/debug/Array --shared-agent-sidebar-check
  run_app_check .build/debug/Array --shared-agent-chrome-check
  run_app_check .build/debug/Array --shared-portal-migration-check
  run_app_check .build/debug/Array --shared-portal-render-check
  # Every other tile kind (.plans/105-collaboration/SHARE-KINDS.md): the note
  # CRDT, the live-tile relay lane, the guest's tiles in light and dark, and two
  # real apps sharing a note, file, diff, browser and terminal on a local relay.
  run_leg .build/debug/ContinuumRevivedCollaborationChecks --note-text-only
  run_leg .build/debug/ContinuumRevivedCollaborationChecks --live-tile-only
  run_app_check .build/debug/Array --shared-tile-render-check
  run_app_check .build/debug/Array --portal-kinds-check
  # Host vs guest of each shared kind through the production share path
  # (view classes, elements, pixels; light and dark).
  run_app_check .build/debug/Array --shared-tile-parity-check
  run_app_check .build/debug/Array --portal-board-check
  run_leg python3 scripts/check-multiplayer-journey.py --relay local --only kinds --name ShareKinds --no-lock
  # A shared terminal streamed from its tmux pane (.plans/114-terminal-sharing):
  # the follower and the stream lane, the guest's Ghostty mirror in light and
  # dark, and two real apps through a local relay.
  run_leg .build/debug/ContinuumRevivedCollaborationChecks --terminal-stream-only
  run_app_check .build/debug/Array --shared-terminal-render-check
  run_app_check .build/debug/Array --shared-terminal-tmux-unresponsive-check
  run_leg python3 scripts/check-multiplayer-journey.py --relay local --mode terminal --name ShareTerminal --no-lock
  run_app_check .build/debug/Array --ui-probe-check
  run_app_check .build/debug/Array --menu-contract-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --collaboration-usage-telemetry-check
  run_leg python3 scripts/check-collaboration-pair.py
  # Every feature stage between two real processes; a PENDING stage fails.
  run_leg python3 scripts/check-collaboration-pair-features.py
  run_leg swift run --skip-build ContinuumRevivedRelayCoreChecks
  run_leg swift run --skip-build ContinuumRevivedRelayIntegrationChecks
  # The Linux relay leg runs separately (scripts/run-matrix.sh
  # --notifications-linux) and outside the build lock: a hung container must
  # never hold every other gate behind it.
  MATRIX_NOTES+=("Linux relay leg not run here; run scripts/run-matrix.sh --notifications-linux separately, outside the build lock.")
  matrix_report 'Collaboration matrix (targeted)'
  exit $?
fi
# These focused legs consume fresh app/MCP products and use offline provider doubles.
if [[ "$EFFORT_CATALOG_ONLY" -eq 1 ]]; then
  run_app_check .build/debug/Array --effort-catalog-check
  run_app_check .build/debug/Array --managed-mode-launch-check
  run_app_check .build/debug/Array --part-contract-check
  matrix_report 'Effort catalogue matrix (targeted)'
  exit $?
fi
# Startup spike witnesses use products built separately after the resource gate.
if [[ "$STARTUP_SPIKE_ONLY" -eq 1 ]]; then
  run_app_check .build/debug/Array --restore-delivery-scaling-check
  run_app_check .build/debug/Array --startup-branch-warm-check
  run_app_check .build/debug/Array --helper-completion-check
  run_app_check .build/debug/Array --agent-restore-check
  run_app_check .build/debug/Array --restore-scaling-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --agent-report-contract-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --worktree-pipe-lifecycle-check
  matrix_report 'Startup spike matrix (targeted)'
  exit $?
fi
# Offline launch regression subset. Uses the same result reporting and app isolation
# as the full gate; every product is rebuilt before its witnesses run.
if [[ "$RESTORE_SCALING_ONLY" -eq 1 ]]; then
  run swift build --product Array -j 2
  run swift build --product ContinuumRevivedCoreChecks -j 2
  # The full --skip-awake pass defers CoreChecks; keep this offline scaling
  # witness visible in the targeted gate's result accounting as well.
  run_leg .build/debug/ContinuumRevivedCoreChecks --activity-snapshot-scaling-check
  run_app_check .build/debug/Array --restore-scaling-check
  run_app_check .build/debug/Array --agent-record-archive-check
  run_app_check .build/debug/Array --agent-restore-check
  run_app_check .build/debug/Array --workspace-scene-owner-check
  run_app_check .build/debug/Array --workspace-api-delegation-check
  run_app_check .build/debug/Array --workspace-api-cross-harness-delegation-check
  run_app_check .build/debug/Array --agent-message-bus-check
  run_app_check .build/debug/Array --strict-agent-harness-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --codex-agent-backend-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --codex-appserver-runner-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --agent-composer-draft-store-check
  matrix_report 'Restore scaling matrix (targeted)'
  exit $?
fi
if [[ "$CROSS_HARNESS_DELEGATION_ONLY" -eq 1 ]]; then
  run swift build --disable-sandbox --skip-update
  run_app_check .build/debug/Array --workspace-api-cross-harness-delegation-check
  run_app_check .build/debug/Array --workspace-api-delegation-check
  run_app_check .build/debug/Array --strict-agent-harness-check
  run_app_check .build/debug/Array --inbox-parent-fold-check
  run_app_check .build/debug/Array --agent-tile-reference-check
  run_app_check .build/debug/Array --helper-watchdog-check
  run_app_check .build/debug/Array --agent-message-bus-check
  matrix_report 'Cross-harness delegation matrix (targeted)'
  exit $?
fi
if [[ "$CODEX_PERMISSIONS_ONLY" -eq 1 ]]; then
  run swift build --disable-sandbox --skip-update --product ContinuumRevivedCoreChecks
  run_leg .build/debug/ContinuumRevivedCoreChecks --provider-context-support-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --codex-appserver-runner-check
  matrix_report 'Codex permissions matrix (targeted)'
  exit $?
fi
if [[ "$SIDEBAR_FOLD_BAND_ONLY" -eq 1 ]]; then
  run swift build --product Array -j 2
  run_app_check .build/debug/Array --sidebar-fold-expand-check
  run_app_check .build/debug/Array --sidebar-truth-check
  matrix_report 'Sidebar fold band matrix (targeted)'
  exit $?
fi
if [[ "$SIDEBAR_REFINEMENTS_ONLY" -eq 1 ]]; then
  run_leg scripts/check-color-hygiene.sh
  run swift build --disable-sandbox --skip-update --product Array
  run_app_check .build/debug/Array --helper-names-check
  run_app_check .build/debug/Array --sidebar-workspace-treatment-check
  run_app_check .build/debug/Array --inbox-parent-fold-check
  run_app_check .build/debug/Array --sidebar-ux-check
  run_app_check .build/debug/Array --sidebar-search-typing-check
  run_app_check .build/debug/Array --sidebar-hover-text-check
  run_app_check .build/debug/Array --sidebar-pills-check
  run_app_check .build/debug/Array --sidebar-hide-any-row-check
  run_app_check .build/debug/Array --sidebar-hidden-footer-check
  run_app_check .build/debug/Array --sidebar-bulk-hide-check
  run_app_check .build/debug/Array --sidebar-quiet-inbox-check
  run_app_check .build/debug/Array --sidebar-history-footnote-check
  run_app_check .build/debug/Array --sidebar-dogfood-check
  run_app_check .build/debug/Array --sidebar-stuck-rows-check
  run_app_check .build/debug/Array --sidebar-pinned-lead-check
  run_app_check .build/debug/Array --sidebar-family-cap-check
  run_app_check .build/debug/Array --sidebar-scope-popover-check
  run_app_check .build/debug/Array --sidebar-ownership-check
  run_app_check .build/debug/Array --sidebar-fold-expand-check
  run_app_check .build/debug/Array --sidebar-ledger-check
  run_app_check .build/debug/Array --sidebar-layouts-check
  run_app_check .build/debug/Array --sidebar-clear-tiles-check
  run_app_check .build/debug/Array --hide-external-rows-check
  run_app_check .build/debug/Array --sidebar-truth-check
  run_app_check .build/debug/Array --subagent-sidebar-open-check
  run_app_check .build/debug/Array --sidebar-row-reveal-check
  matrix_report 'Sidebar refinements matrix (targeted)'
  exit $?
fi
# Isolated dropdown pickup: use the same accounting and state isolation as full runs.
if [[ "$WORKSPACE_SELECTOR_ONLY" -eq 1 ]]; then
  run_leg scripts/check-color-hygiene.sh
  run swift build --disable-sandbox --skip-update --product Array
  run_app_check .build/debug/Array --workspace-selector-check
  run_app_check .build/debug/Array --top-bar-icons-check
  run_app_check .build/debug/Array --workspace-top-bar-check
  run_app_check .build/debug/Array --workspace-management-polish-check
  run_app_check .build/debug/Array --workspace-delete-failure-check
  run_app_check .build/debug/Array --workspace-switch-confidence-check
  run_app_check .build/debug/Array --choice-geometry-check
  run_app_check .build/debug/Array --workspace-filter-sheet-check
  run_app_check .build/debug/Array --ui-probe-check
  run_app_check .build/debug/Array --window-chrome-check
  matrix_report 'Workspace selector matrix (targeted)'
  exit $?
fi

if [[ "$COMPANION_TASKS_ONLY" -eq 1 ]]; then
  # Explicitly start and verify this owned namespace before supervisor coverage.
  tmux new-session -d -s companion-matrix-guard
  MATRIX_TASK_SOCKET=$(tmux display-message -p '#{socket_path}')
  python3 -c 'import pathlib,sys; assert pathlib.Path(sys.argv[1]).resolve().is_relative_to(pathlib.Path(sys.argv[2]).resolve())' "$MATRIX_TASK_SOCKET" "$TMUX_TMPDIR"
  trap 'tmux kill-server >/dev/null 2>&1 || true; rm -rf "$MATRIX_TMUX_TMPDIR"' EXIT
  run_leg python3 scripts/check-notification-map.py --self-test
  run swift build --disable-sandbox --skip-update --product ContinuumRevivedCoreChecks
  run swift build --disable-sandbox --skip-update --product ContinuumRevivedSyncChecks
  run swift build --disable-sandbox --skip-update --product Array
  run swift build --disable-sandbox --skip-update --product ContinuumRevivedRelayIntegrationChecks
  run swift build --disable-sandbox --skip-update --product continuum-relay-legacy
  run swift build --disable-sandbox --skip-update --product ContinuumRevivedRelayChecks
  run_leg .build/debug/ContinuumRevivedCoreChecks --companion-task-ledger-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --companion-agent-destination-check
  run_leg .build/debug/ContinuumRevivedSyncChecks --companion-task-publication-check
  run_app_check .build/debug/Array --companion-task-host-check
  run_app_check .build/debug/Array --agent-notify-check
  run_app_check .build/debug/Array --companion-command-check
  run_app_check .build/debug/Array --agent-supervisor-check
  run_leg swift run --skip-build ContinuumRevivedRelayIntegrationChecks
  # agent.notify end to end: host ledger -> published wire -> relay task policy;
  # phone Stop/Approve: phone client -> relay command queue -> Mac sync service.
  run_leg swift run --skip-build ContinuumRevivedRelayChecks
  MATRIX_NOTES+=("Task ownership is source only; no deployment, prod state, phone push or exact-task phone navigation is exercised.")
  matrix_report 'Companion tasks matrix (targeted)'
  exit $?
fi
if [[ "$NOTIFICATIONS_LINUX_ONLY" -eq 1 ]]; then
  run_leg bash scripts/check-relay-linux.sh
  MATRIX_NOTES+=("Linux/amd64 release checks use fake APNs and isolated stores; no live device acceptance.")
  matrix_report 'Linux notifications matrix (targeted)'
  exit $?
fi
if [[ "$NOTIFICATIONS_ONLY" -eq 1 ]]; then
  run_leg python3 scripts/check-notification-map.py --self-test
  run swift build --disable-sandbox --skip-update --product ContinuumRevivedRelayCoreChecks
  run swift build --disable-sandbox --skip-update --product ContinuumRevivedRelayIntegrationChecks
  run swift build --disable-sandbox --skip-update --product continuum-relay
  run_leg swift run --skip-build ContinuumRevivedRelayCoreChecks
  run_leg swift run --skip-build ContinuumRevivedRelayIntegrationChecks
  MATRIX_NOTES+=("Offline notification behavior only; real TestFlight/APNs presentation is not exercised.")
  matrix_report 'Notifications matrix (targeted)'
  exit $?
fi
if [[ "$TOOL_CONTEXT_ONLY" -eq 1 ]]; then
  run swift build --disable-sandbox --skip-update --product array-workspace-mcp -j 4
  run swift build --disable-sandbox --skip-update --product ContinuumRevivedCoreChecks -j 4
  run_leg .build/debug/ContinuumRevivedCoreChecks --workspace-tool-context-check
  matrix_report 'Tool context matrix (targeted)'
  exit $?
fi
if [[ "$HELPER_ISOLATION_ONLY" -eq 1 ]]; then
  run swift build --disable-sandbox --skip-update --product Array -j 4
  run swift build --disable-sandbox --skip-update --product array-workspace-mcp -j 4
  run_app_check .build/debug/Array --first-helper-isolation-check
  matrix_report 'Helper isolation matrix (targeted)'
  exit $?
fi
# The diet compatibility slice is offline and rebuilds its actual launch path.
if [[ "$HELPER_CONTEXT_DIET_ONLY" -eq 1 ]]; then
  diet_build_preflight() {
    python3 - <<'DIET_RESOURCE_PY'
import os, re, subprocess
builds = sum(line.startswith('/Applications/Xcode.app/') and '/usr/bin/swift-build' in line
             for line in subprocess.check_output(['ps', '-Ao', 'command'], text=True).splitlines())
free = int(re.search(r'free percentage: (\d+)', subprocess.check_output(['memory_pressure'], text=True))[1])
st = os.statvfs('.')
gib = st.f_bavail * st.f_frsize / 2**30
print(f'diet build preflight: {builds} builds, {free}% free memory, {gib:.1f} GiB available')
if builds >= 4 or free < 25 or gib < 20:
    raise SystemExit('Refusing build: requires <4 builds, >=25% memory and >=20 GiB disk')
DIET_RESOURCE_PY
  }
  diet_build_preflight
  run swift build --product Array -j 2
  diet_build_preflight
  run swift build --product array-workspace-mcp -j 2
  diet_build_preflight
  run swift build --product ContinuumRevivedCoreChecks -j 2
  run_leg .build/debug/ContinuumRevivedCoreChecks --workspace-api-exposure-check
  run_app_check .build/debug/Array --helper-context-diet-check
  matrix_report 'Helper context diet matrix (targeted)'
  exit $?
fi
if [[ "$MANAGED_MODE_ONLY" -eq 1 ]]; then
  run swift build --disable-sandbox --skip-update --product Array
  run swift build --disable-sandbox --skip-update --product ContinuumRevivedCoreChecks
  run swift build --disable-sandbox --skip-update --product array-workspace-mcp
  # These app/resource witnesses require this checkout's successful builds.
  run_app_check .build/debug/Array --candidate-prepass-check
  run_leg python3 scripts/check-candidate-prepass-bundle.py
  run_app_check .build/debug/Array --settings-usage-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --claude-hook-bridge-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --managed-duckherd-check
  if [[ "${CONTINUUM_CHECK_MANAGED_DUCKHERD_LIVE:-0}" == "1" ]]; then
    run_leg .build/debug/ContinuumRevivedCoreChecks --managed-duckherd-live-check
  fi
  run_leg .build/debug/ContinuumRevivedCoreChecks --workspace-mcp-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --agent-report-contract-check
  run_app_check .build/debug/Array --workspace-hook-bridge-check
  run_app_check .build/debug/Array --workspace-mcp-host-check
  run_app_check .build/debug/Array --workspace-agent-report-check
  run_app_check .build/debug/Array --helper-command-evidence-check
  run_app_check .build/debug/Array --helper-message-result-check
  run_app_check .build/debug/Array --helper-wake-setting-check
  run_app_check .build/debug/Array --helper-provider-retry-check
  run_app_check .build/debug/Array --helper-completion-check
  run_app_check .build/debug/Array --helper-watchdog-check
  run_app_check .build/debug/Array --helper-liveness-check
  run_app_check .build/debug/Array --workspace-hook-pushback-check
  run_app_check .build/debug/Array --claude-adopted-turn-check
  run_app_check .build/debug/Array --sidebar-agent-status-line-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --workspace-api-exposure-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --settings-schema-check
  run_app_check .build/debug/Array --settings-panel-check
  run_app_check .build/debug/Array --settings-search-check
  run_app_check .build/debug/Array --managed-setting-check
  run_app_check .build/debug/Array --managed-mode-launch-check
  run_app_check .build/debug/Array --managed-lead-tool-loading-check
  run_app_check .build/debug/Array --managed-mode-hooks-check
  run_app_check .build/debug/Array --managed-mode-persistence-check
  run_app_check .build/debug/Array --managed-run-ledger-check
  run_app_check .build/debug/Array --helper-evidence-provider-check
  run_app_check .build/debug/Array --helper-protected-paths-check
  run_app_check .build/debug/Array --lead-checkout-ledger-check
  run_app_check .build/debug/Array --request-telemetry-check
  run_app_check .build/debug/Array --run-ledger-gaps-check
  run_app_check .build/debug/Array --lead-ask-anchor-check
  run_app_check .build/debug/Array --lead-ask-strip-check
  run_app_check .build/debug/Array --lead-ask-ended-check
  run_app_check .build/debug/Array --lead-ask-intent-check
  run_app_check .build/debug/Array --lead-ask-results-check
  run_app_check .build/debug/Array --lead-ask-state-check
  run_app_check .build/debug/Array --lead-ask-archive-check
  run_app_check .build/debug/Array --lead-ask-needs-you-check
  run_app_check .build/debug/Array --lead-ask-replay-check
  run_app_check .build/debug/Array --lead-ask-phone-check
  run_app_check .build/debug/Array --managed-lead-plan-check
  run_app_check .build/debug/Array --lead-plan-steady-check
  run_app_check .build/debug/Array --lead-plan-model-check
  run_app_check .build/debug/Array --sidebar-footer-idle-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --codex-hook-bridge-check
  run_app_check .build/debug/Array --workspace-codex-hook-check
  run_app_check .build/debug/Array --managed-codex-launch-check
  run_app_check .build/debug/Array --managed-codex-hooks-check
  run_app_check .build/debug/Array --managed-mode-gemini-check
  run_app_check .build/debug/Array --harness-parity-check
  run_app_check .build/debug/Array --first-helper-isolation-check
  run_app_check .build/debug/Array --helper-retry-check
run_app_check .build/debug/Array --helper-context-diet-check
run_app_check .build/debug/Array --helper-usage-check
  run_app_check .build/debug/Array --orchestration-plan-check
  run_app_check .build/debug/Array --orchestration-request-lifecycle-check
  run_app_check .build/debug/Array --orchestration-request-policy-check
  run_app_check .build/debug/Array --part-contract-check
  run_app_check .build/debug/Array --helper-worktree-check
  run_app_check .build/debug/Array --helper-checkout-reclaim-check
  run_app_check .build/debug/Array --helper-tile-lifecycle-check
  run_app_check .build/debug/Array --helper-tile-cap-check
  run_app_check .build/debug/Array --helper-tile-auto-fold-check
  run_app_check .build/debug/Array --workspace-api-cross-harness-delegation-check
  matrix_report 'Managed mode matrix (targeted)'
  exit $?
fi
if [[ "$HOOK_BRIDGE_ONLY" -eq 1 ]]; then
  run swift build --disable-sandbox --skip-update --product Array
  run swift build --disable-sandbox --skip-update --product ContinuumRevivedCoreChecks
  run swift build --disable-sandbox --skip-update --product array-workspace-mcp
  run_leg .build/debug/ContinuumRevivedCoreChecks --claude-hook-bridge-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --managed-duckherd-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --codex-hook-bridge-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --workspace-mcp-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --agent-report-contract-check
  run_app_check .build/debug/Array --helper-message-result-check
  run_app_check .build/debug/Array --helper-wake-setting-check
  run_app_check .build/debug/Array --helper-provider-retry-check
  run_app_check .build/debug/Array --helper-completion-check
  run_app_check .build/debug/Array --helper-watchdog-check
  run_app_check .build/debug/Array --helper-liveness-check
  run_app_check .build/debug/Array --workspace-hook-bridge-check
  run_app_check .build/debug/Array --workspace-codex-hook-check
  run_app_check .build/debug/Array --workspace-mcp-host-check
  run_app_check .build/debug/Array --workspace-mcp-disconnect-check
  run_app_check .build/debug/Array --workspace-agent-report-check
  run_app_check .build/debug/Array --workspace-hook-pushback-check
  run_app_check .build/debug/Array --claude-adopted-turn-check
  run_app_check .build/debug/Array --sidebar-agent-status-line-check
  matrix_report 'Hook bridge matrix (targeted)'
  exit $?
fi
if [[ "$IOS_PREVIEW_TILE_ONLY" -eq 1 ]]; then
  run swift build --disable-sandbox --skip-update --product Array
  run swift build --disable-sandbox --skip-update --product ContinuumRevivedCoreChecks
  run swift build --disable-sandbox --skip-update --product array-workspace-mcp
  run_app_check .build/debug/Array --ios-preview-tile-check
  run_app_check .build/debug/Array --ios-preview-reclaim-check
  run_app_check .build/debug/Array --workspace-api-device-check
  run_app_check .build/debug/Array --workspace-mcp-host-check
  run_app_check .build/debug/Array --workspace-mcp-disconnect-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --workspace-mcp-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --role-registry-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --agent-tool-detail-store-check
  run_leg node Tools/IOSPreviewProof/check-bridge.cjs
  run_leg python3 Tools/IOSPreviewProof/check-command-process-tree.py
  run_leg .build/debug/ContinuumRevivedCoreChecks --workspace-api-exposure-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --command-center-check
  run_leg scripts/check-color-hygiene.sh
  matrix_report 'iOS preview tile matrix (targeted)'
  exit $?
fi
if [[ "$IOS_PREVIEW_LIVE_ONLY" -eq 1 ]]; then
  if [[ "${IOS_PREVIEW_LIVE_TEST_CANVAS:-0}" == 1 ]]; then
    run swift build --disable-sandbox --skip-update --product Array
    export IOS_PREVIEW_LIVE_ARRAY_BIN="$ROOT_DIR/.build/debug/Array"
    export IOS_PREVIEW_LIVE_ARRAY_CHECK=--ios-preview-live-tile-check
  fi
  run_leg scripts/check-ios-preview-live.sh
  matrix_report 'iOS preview live matrix (targeted)'
  exit $?
fi
if [[ "$IOS_PREVIEW_PROOF_ONLY" -eq 1 ]]; then
  run_leg scripts/check-ios-preview-proof.sh
  MATRIX_NOTES+=("Fixture transport only; this gate does not exercise live simulator, paste or production canvas integration.")
  matrix_report 'iOS preview proof matrix (targeted)'
  exit $?
fi
# The executable-prefix structural guards already ran above. The scoped
# reference gate leaves their lengthy mutation self-tests to the full matrix.
if [[ "$AGENT_TILE_MENU_ONLY" -eq 1 ]]; then
  run_leg scripts/check-color-hygiene.sh
  run swift build --product Array
  run_app_check .build/debug/Array --agent-tile-fit-check
  run_app_check .build/debug/Array --tile-chrome-scale-check
  run_app_check .build/debug/Array --agent-native-menu-check
  run_app_check .build/debug/Array --managed-agent-page-zoom-check
  run_app_check .build/debug/Array --agent-face-switch-check
  run_app_check .build/debug/Array --agent-identity-color-check
  run_app_check .build/debug/Array --agent-tile-rename-check
  run_app_check .build/debug/Array --location-action-surface-check
  run_app_check .build/debug/Array --camera-chrome-redraw-check
  run_app_check .build/debug/Array --choice-geometry-check
  run_app_check .build/debug/Array --workspace-selector-check
  run_app_check .build/debug/Array --ui-probe-check
  run_app_check .build/debug/Array --composer-mounted-containment-check
  matrix_report 'Agent tile menu matrix (targeted)'
  exit $?
fi
if [[ "$AGENT_ICONS_ONLY" -eq 1 ]]; then
  run_leg scripts/check-color-hygiene.sh
  run swift build --product Array
  if [[ ${#MATRIX_SELECTED[@]} -eq 0 ]] ||
    matrix_list_contains --agent-character-roster-check "${MATRIX_SELECTED[@]}" ||
    matrix_list_contains --agent-character-theme-check "${MATRIX_SELECTED[@]}"; then
    run swift build --product ContinuumRevivedCoreChecks
  fi
  run_leg .build/debug/ContinuumRevivedCoreChecks --agent-character-roster-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --agent-character-theme-check
  run_app_check .build/debug/Array --character-roster-check
  run_app_check .build/debug/Array --character-settings-check
  run_app_check .build/debug/Array --found-character-themes-check
  run_app_check .build/debug/Array --duckherd-theme-check
  run_app_check .build/debug/Array --agent-native-menu-check
  run_app_check .build/debug/Array --workspace-api-agent-character-check
  run_app_check .build/debug/Array --choice-geometry-check
  matrix_report 'Agent icons matrix (targeted)'
  exit $?
fi
if [[ "$TRANSCRIPT_VIEWPORT_ONLY" -eq 1 ]]; then
  run_leg scripts/check-color-hygiene.sh
  run swift build --product Array
  run_app_check .build/debug/Array --transcript-viewport-clipping-check
  run_app_check .build/debug/Array --agent-tile-chrome-consolidation-check
  run_app_check .build/debug/Array --agent-presence-check
  run_app_check .build/debug/Array --managed-agent-page-zoom-check
  run_app_check .build/debug/Array --transcript-canvas-check
  run_app_check .build/debug/Array --tile-chrome-canvas-check
  matrix_report 'Transcript viewport matrix (targeted)'
  exit $?
fi
if [[ "$BOARD_COMMENTS_ONLY" -eq 1 ]]; then
  run_leg scripts/check-color-hygiene.sh
  run swift build --product Array
  run swift build --product ContinuumRevivedCoreChecks
  run_app_check .build/debug/Array --board-comments-check
  run_app_check .build/debug/Array --portal-board-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --workspace-api-board-contract-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --workspace-api-exposure-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --board-model-check
  run_leg npm --prefix Tools/TaskEditor test
  matrix_report 'Card comments matrix (targeted)'
  exit $?
fi
if [[ "$BOARDS_ONLY" -eq 1 ]]; then
  run_leg scripts/check-color-hygiene.sh
  run swift build --product Array
  run swift build --product ContinuumRevivedCoreChecks
  run_app_check .build/debug/Array --board-comments-check
  run_app_check .build/debug/Array --portal-board-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --workspace-api-board-contract-check
  run_app_check .build/debug/Array --board-library-check
  run_app_check .build/debug/Array --board-tile-lifecycle-check
  run_app_check .build/debug/Array --board-interaction-check
  run_app_check .build/debug/Array --workspace-api-board-check
  run_app_check .build/debug/Array --agent-tile-reference-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --agent-composer-draft-store-check
  run_app_check .build/debug/Array --board-task-workflow-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --board-model-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --workspace-api-exposure-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --agent-transcript-projection-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --agent-prompt-image-contract-check
  run_leg swift run ContinuumRevivedPaletteChecks
  matrix_report 'Board matrix (targeted)'
  exit $?
fi
if [[ "$AGENT_REFERENCE_ONLY" -eq 1 ]]; then
  run_leg scripts/check-color-hygiene.sh
  run swift build --product Array
  run swift build --product ContinuumRevivedCoreChecks
  run_app_check .build/debug/Array --agent-tile-reference-check
  run_app_check .build/debug/Array --canvas-pointer-path-check
  run_app_check .build/debug/Array --tile-multiselect-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --agent-composer-draft-store-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --agent-transcript-projection-check
  run_leg .build/debug/ContinuumRevivedCoreChecks --agent-prompt-image-contract-check
  matrix_report 'Agent reference matrix (targeted)'
  exit $?
fi
if [[ "$TILE_SELECTION_ONLY" -eq 1 ]]; then
  run_leg scripts/check-color-hygiene.sh
  run swift build --product Array
  run swift build --product ContinuumRevivedCoreChecks
  run_leg .build/debug/ContinuumRevivedCoreChecks --tile-selection-geometry-check
  run_app_check .build/debug/Array --tile-multiselect-check
  matrix_report 'Tile selection matrix (targeted)'
  exit $?
fi
# Fail before building when the requested awake pass cannot run. Check again
# immediately before its serial group, since independent legs can take minutes.
if [[ "$MATRIX_MODE" != skip-awake ]]; then matrix_require_awake; fi
run env IOS_PREVIEW_PROOF_OUT="$MATRIX_RESULTS/ios-preview-proof" scripts/check-ios-preview-proof.sh --prepare-only
# Ticket P1.7: colour hygiene. A pure grep lint over the view layers, so it runs
# before the build for the same reason as the inventory guard — a new raw colour
# should be named in seconds, not after a full build. Red on any raw colour or
# any Apple semantic colour on a hardcoded fill that is not line-scoped in
# docs/38-tickets/90-agent-ux/color-hygiene-allowlist.txt, and equally red when
# an allowlisted line disappears, so the list cannot rot.
run_leg scripts/check-color-hygiene.sh
run swift build
# A clean/stale checkout must build both Array and its MCP helper before any
# pre-pass app flag or bundle witness can execute.
run_app_check .build/debug/Array --candidate-prepass-check
run_leg python3 scripts/check-candidate-prepass-bundle.py
run_ios_build
run_leg npm ci --offline --no-audit --no-fund --prefix Tools/TaskEditor
run_leg scripts/check-cursor-contrast.sh
# .plans/73-film-studio: every scene in film/scenes/ still runs on this checkout's
# app, so a UI change that breaks filming is red the day it lands. Builds the film
# build in its own scratch path (.build-film).
if [[ "${CONTINUUM_CHECK_FILM_SCENES:-0}" == "1" ]]; then
  run_leg scripts/check-film-scenes.sh
fi
MATRIX_JOBS=${ARRAY_MATRIX_JOBS:-$(sysctl -n hw.logicalcpu | awk '{ n=int($1/2); if(n<4)n=4; if(n>6)n=6; print n }')}
[[ "$MATRIX_JOBS" =~ ^[1-9][0-9]*$ ]] || { echo 'ARRAY_MATRIX_JOBS must be a positive integer' >&2; exit 2; }
run scripts/make-app-bundle.sh --skip-build --configuration debug --output "$MATRIX_RESULTS/Array.app"
for journey in ShareKinds ShareTerminal; do
  run python3 scripts/check-multiplayer-journey.py --relay local --name "$journey" --prepare-only
 done
export ARRAY_MATRIX_PREBUILT=1
MATRIX_SCHEDULING=1
run_leg env IOS_PREVIEW_PROOF_OUT="$MATRIX_RESULTS/ios-preview-proof" scripts/check-ios-preview-proof.sh --skip-build
printf '\n==> Independent group (%s workers), then serial awake group; mode=%s\n' "$MATRIX_JOBS" "$MATRIX_MODE"
# .plans/73-film-studio: the film recorder is compiled only into the film build
# (-DARRAY_FILM). The normal binary must carry none of it and refuse --film.
run_leg scripts/check-film-absent.sh
# Release pipeline witnesses (fast ship): pre-existing reds classify from
# scripts/matrix-known-failures.json with one serial retry; the appcast only
# ever appends; publishing waits for the live feed and both downloads; the
# continuous gate builds a candidate only when green and a ship reuses it; the
# feature gate's affected-legs selection narrows a real range and fails safe.
run_leg python3 scripts/check-matrix-known-failures.py
run_leg python3 scripts/check-appcast-append.py
run_leg python3 scripts/check-wait-live-release.py
run_leg python3 scripts/check-ship-release.py
run_leg python3 scripts/check-leg-coverage.py
# A bench in use is never offered for removal or stripping.
run_leg scripts/check-benches.sh
run_leg .build/debug/ContinuumRevivedCollaborationChecks
run_leg .build/debug/ContinuumRevivedCollaborationServiceChecks
run_leg .build/debug/ContinuumRevivedCoreChecks --workspace-tool-context-check
run_leg .build/debug/ContinuumRevivedCoreChecks
# CLI compatibility data must be checked by its focused witnesses too.
run_leg .build/debug/ContinuumRevivedCoreChecks --cli-install-owner-check
run_leg .build/debug/ContinuumRevivedCoreChecks --gemini-agent-backend-check
run_leg .build/debug/ContinuumRevivedCoreChecks --dictation-vocabulary-check
run_leg .build/debug/ContinuumRevivedCoreChecks --context-meter-contract-check
run_leg .build/debug/ContinuumRevivedCoreChecks --uuid-string-order-check
run_leg .build/debug/ContinuumRevivedCoreChecks --sidebar-history-scope-check
# A restored Bash row keeps claude's description as its title, never "Tool".
run_leg .build/debug/ContinuumRevivedCoreChecks --restored-bash-title-check
# One agent line, saved file or peer message must never trap the app. The git
# classifier case (a URL-shaped shell token) lives in the awareness checks.
run_leg .build/debug/ContinuumRevivedCoreChecks --agent-awareness-check
run_leg .build/debug/ContinuumRevivedCoreChecks --untrusted-input-check
# Which agent owns a running process, its ports and Stop, over real processes.
# A Claude CLI's stdin-fed helpers (its git fsmonitor daemon, stdio MCP
# servers) are never an agent's background job; its tool calls still are.
run_leg .build/debug/ContinuumRevivedCoreChecks --agent-process-tracking-check
# Live-usage profile 2026-11-12: the activity fold copied every agent entry per
# event (a rebuild went quadratic in agents). Scaling ratio at 575 vs 2,300 agents.
run_leg .build/debug/ContinuumRevivedCoreChecks --activity-snapshot-scaling-check
run_leg scripts/check-slash-command-data.sh .build/debug/ContinuumRevivedCoreChecks --slash-command-data-check
run_app_check scripts/check-slash-command-data.sh .build/debug/Array --slash-command-supervisor-check
run_app_check scripts/check-slash-command-data.sh .build/debug/Array --command-resource-watch-check
# .plans/116 part 16: the project standards parser over fixtures it writes,
# with explicit issues for broken standards and nothing read outside the checkout.
run_leg .build/debug/ContinuumRevivedCoreChecks --project-standards-index-check
if [[ "${CONTINUUM_CHECK_MANAGED_DUCKHERD_LIVE:-0}" == "1" ]]; then
  run_leg .build/debug/ContinuumRevivedCoreChecks --managed-duckherd-live-check
fi
run_leg scripts/capture-cli-fixtures.sh check
run_leg .build/debug/ContinuumRevivedAgentUIChecks
# Ticket 91/P0.2: the semantic agent-content module's own leg. It links
# AgentContent alone, so it proves the dependency direction the same way the
# AgentUI leg does, and it scans the module's sources and both manifest target
# blocks so a forbidden import or declared dependency is red before it is ever
# used. Fast and pure: no app bundle, no display, no provider process.
run_leg .build/debug/ContinuumRevivedAgentContentChecks
run_leg .build/debug/ContinuumRevivedAgentContentChecks --parser-identity-prefix-check
run_leg .build/debug/ContinuumRevivedSyncChecks
# Ticket 86 (D4-R1): relay hub core — auth/scope, lossless catch-up, I5 gate.
run_leg .build/debug/ContinuumRevivedRelayChecks
# Friends-alpha relay: Foundation wire schema, durable per-instance core, and
# real NIO public/admin listener startup plus graceful shutdown.
run_leg .build/debug/ContinuumRevivedRelayProtocolChecks
run_leg .build/debug/ContinuumRevivedRelayCoreChecks
run_leg python3 scripts/check-notification-map.py --self-test
run_leg .build/debug/ContinuumRevivedRelayIntegrationChecks
# Ticket 57: gated real-CloudKit backend leg. Skips gracefully (exit 0,
# cloudkit_available=false in the manifest) unless CLOUDKIT_ENABLED=1 is set
# — never set in this matrix; the real leg is device-gate-owed. Explicitly
# forced to 0 here (round-3 reviewer concern #3) so this invocation can never
# accidentally go live against a real, unentitled CKContainer just because
# CLOUDKIT_ENABLED=1 happens to be exported in the ambient shell environment
# the matrix runs in.
CLOUDKIT_ENABLED=0 run_leg .build/debug/ContinuumRevivedSyncIntegrationChecks
run_leg .build/debug/ContinuumRevivedPaletteChecks
run_leg .build/debug/ContinuumRevivedFileTreeChecks
run_leg .build/debug/ContinuumRevivedPerfChecks
run_app_check .build/debug/Array --companion-sync-health-check
run_app_check .build/debug/Array --push-payload-dump-check
run_app_check .build/debug/Array --palette-duplicate-root-check
run_app_check .build/debug/Array --floating-toolbar-check
# 0.7.27: the toolbar's agent menu, through the boot mount, in every zone of a
# multi-project workspace and in a fresh workspace after a switch, where the
# stale boot zone made every choice fail with "SpawnError error 2".
run_app_check .build/debug/Array --floating-toolbar-agent-spawn-check
# Ordered HERE, ahead of the KNOWN-RED restore leg below: this script is
# `set -euo pipefail` with bare calls, so it aborts at the first red leg and
# everything after it never runs. A witness the gate cannot reach never runs at all.
run_app_check .build/debug/Array --strict-agent-harness-check
run_app_check .build/debug/Array --managed-agent-model-spawn-check
# CX-01 (.plans/59): the pi host tool bridge through the real supervisor runner
# factory against a fake pi on PATH. Ordered here for the same reason as the two
# legs above: a witness the gate cannot reach never runs at all.
run_app_check .build/debug/Array --workspace-api-pi-bridge-check
# S1 (.plans/80-browser-computer-use): the real array-workspace-mcp helper
# against the real host. Proves a reply answered later reaches the helper while
# main keeps running, and that a reply's picture leaves as an MCP image item.
# The leg existed since T3 (0.7.26) but was never registered, so it never ran.
run_app_check .build/debug/Array --workspace-mcp-host-check
run_app_check .build/debug/Array --workspace-mcp-disconnect-check
# .plans/102 P1: the real `array-workspace-mcp hook` command against the same
# production listener: inert without the marker, exits 0 silently when Array is
# down or silent, refuses a wrong token, and records a recorded claude
# SubagentStart/SubagentStop pair on the calling agent without changing it.
run_app_check .build/debug/Array --workspace-hook-bridge-check
run_app_check .build/debug/Array --workspace-codex-hook-check
# .plans/102 P2a: array_report/array_status through the real binary and host
# (bounds, the right agent, another agent's token refused, status declared),
# and wait_agents: setting off, today's entry plus report; on, the report in
# the final text's place; a later turn without one carries none.
run_app_check .build/debug/Array --workspace-agent-report-check
run_app_check .build/debug/Array --helper-command-evidence-check
run_app_check .build/debug/Array --helper-message-result-check
# array_message_agent to a parent or peer is a note (no turn) unless wake:
# true; it shows in the tile and reaches the next turn; down-messages wake.
run_app_check .build/debug/Array --agent-message-note-check
run_app_check .build/debug/Array --helper-wake-setting-check
run_app_check .build/debug/Array --helper-provider-retry-check
run_app_check .build/debug/Array --helper-completion-check
run_app_check .build/debug/Array --helper-watchdog-check
run_app_check .build/debug/Array --helper-liveness-check
# The opt-in push-back through the real hook command: silent while off; on,
# one block for a helper's long hand-back, and silent for a continuation, a
# short one, a top-level Stop, or an app that is down or silent.
run_app_check .build/debug/Array --workspace-hook-pushback-check
run_app_check .build/debug/Array --managed-setting-check
run_app_check .build/debug/Array --managed-mode-launch-check
run_app_check .build/debug/Array --managed-lead-tool-loading-check
run_app_check .build/debug/Array --managed-mode-hooks-check
run_app_check .build/debug/Array --personal-rules-delegation-check
run_app_check .build/debug/Array --reply-rules-launch-check
run_app_check .build/debug/Array --managed-lead-context-transition-check
run_app_check .build/debug/Array --managed-compaction-tools-check
run_app_check .build/debug/Array --managed-mode-persistence-check
run_app_check .build/debug/Array --managed-run-ledger-check
run_app_check .build/debug/Array --helper-evidence-provider-check
run_app_check .build/debug/Array --helper-protected-paths-check
run_app_check .build/debug/Array --lead-checkout-ledger-check
run_app_check .build/debug/Array --request-telemetry-check
run_app_check .build/debug/Array --run-ledger-gaps-check
run_app_check .build/debug/Array --lead-ask-anchor-check
run_app_check .build/debug/Array --lead-ask-strip-check
run_app_check .build/debug/Array --lead-ask-ended-check
run_app_check .build/debug/Array --lead-ask-intent-check
run_app_check .build/debug/Array --lead-ask-results-check
run_app_check .build/debug/Array --lead-ask-state-check
run_app_check .build/debug/Array --lead-ask-archive-check
run_app_check .build/debug/Array --lead-ask-needs-you-check
run_app_check .build/debug/Array --lead-ask-replay-check
run_app_check .build/debug/Array --lead-ask-phone-check
run_app_check .build/debug/Array --managed-lead-plan-check
run_app_check .build/debug/Array --lead-plan-steady-check
run_app_check .build/debug/Array --lead-plan-model-check
run_app_check .build/debug/Array --sidebar-footer-idle-check
run_app_check .build/debug/Array --codex-process-isolation-check
run_app_check .build/debug/Array --managed-codex-launch-check
run_app_check .build/debug/Array --managed-codex-hooks-check
run_app_check .build/debug/Array --managed-mode-gemini-check
run_app_check .build/debug/Array --harness-parity-check
run_app_check .build/debug/Array --first-helper-isolation-check
run_leg python3 scripts/check-fake-cli-leaks-test.py
run_leg python3 scripts/check-fake-cli-leaks-test.py --real-bench .build/debug/Array
run_app_check .build/debug/Array --fake-cli-lifecycle-check
run_app_check .build/debug/Array --helper-retry-check
run_app_check .build/debug/Array --helper-context-diet-check
run_app_check .build/debug/Array --helper-usage-check
run_app_check .build/debug/Array --orchestration-plan-check
run_app_check .build/debug/Array --orchestration-request-lifecycle-check
run_app_check .build/debug/Array --orchestration-request-policy-check
run_app_check .build/debug/Array --part-contract-check
run_app_check .build/debug/Array --board-upkeep-check
run_app_check .build/debug/Array --helper-worktree-check
run_app_check .build/debug/Array --helper-checkout-reclaim-check
run_app_check .build/debug/Array --helper-tile-lifecycle-check
run_app_check .build/debug/Array --helper-tile-cap-check
run_app_check .build/debug/Array --helper-tile-auto-fold-check
# .plans/102 P2b: the line under an agent's name in the shipped sidebar, from
# real records: its declared now or "Needs you" (amber) while it works, its
# report's check result once done, nothing from an earlier turn, one truncated
# line, and the card height never moving.
run_app_check .build/debug/Array --sidebar-agent-status-line-check
# S2 (.plans/80-browser-computer-use): the engine an agent drives a browser
# tile through. Outline past a tampering page, trusted clicks at three canvas
# zooms without moving the user's focus, typing, the user-typing hold, refusals,
# dialogs answered for the agent, and screenshots hidden and off-window.
run_app_check .build/debug/Array --browser-automation-engine-check
run_app_check .build/debug/Array --workspace-api-browser-check
run_app_check .build/debug/Array --browser-background-scheduling-check
ARRAY_FOCUS_FREE_TIER_A=1 run_app_check .build/debug/Array --browser-focus-restoration-check
run_app_check .build/debug/Array --browser-focus-restoration-check
run_app_check .build/debug/Array --browser-select-check
ARRAY_FOCUS_FREE_TIER_A=1 run_app_check .build/debug/Array --browser-native-select-preflight-check
run_app_check .build/debug/Array --browser-native-select-preflight-check
run_app_check .build/debug/Array --agent-browser-spawn-check
run_app_check .build/debug/Array --browser-unrelated-input-check
run_app_check .build/debug/Array --browser-ref-identity-check
run_app_check .build/debug/Array --browser-action-results-check
run_app_check .build/debug/Array --browser-writer-transfer-check
ARRAY_FOCUS_FREE_TIER_A=1 run_app_check .build/debug/Array --browser-durable-takeover-check
run_app_check .build/debug/Array --browser-durable-takeover-check
run_app_check .build/debug/Array --browser-handback-check
run_app_check .build/debug/Array --browser-action-queue-check
run_app_check .build/debug/Array --browser-lease-check
run_app_check .build/debug/Array --palette-first-responder-restore-check
run_app_check .build/debug/Array --palette-captures-keys-over-browser-check
run_app_check .build/debug/Array --settings-panel-check
# Launch polish: settings as an in-window modal, and its search.
run_app_check .build/debug/Array --settings-modal-check
run_app_check .build/debug/Array --settings-search-check
run_app_check .build/debug/Array --settings-usage-check
run_app_check .build/debug/Array --cli-update-settings-check
run_app_check .build/debug/Array --agent-awareness-check
run_app_check .build/debug/Array --completion-awareness-check
run_app_check .build/debug/Array --silent-check-audio-check
run_app_check .build/debug/Array --throbber-timeline-check
run_app_check .build/debug/Array --onboarding-panel-check
run_app_check .build/debug/Array --provider-model-picker-check
# Popover ROW and trigger geometry for the agent tile selects: a row must be
# able to draw its own title at the width the panel sized itself to.
run_app_check .build/debug/Array --choice-geometry-check
run_app_check .build/debug/Array --zone-cancel-menu-check
run_app_check .build/debug/Array --border-census-check
# The outline measured in the window server's own composite, at canvas zooms
# and off-pixel origins: the census only caps widths, and a 0.5pt line passed
# it while one edge of the composer read half as strong as the others.
run_app_check .build/debug/Array --composer-outline-check
run_app_check .build/debug/Array --composer-inside-check
# The mic, Send and Stop glyphs: rendered ink centred, not image frames.
run_app_check .build/debug/Array --composer-glyph-ink-check
run_app_check .build/debug/Array --corner-style-check
# Channel split: the bare binary must resolve the DEV store ("Array Dev").
run_app_check .build/debug/Array --app-support-channel-check
# Ticket P0.2: the UIProbe substrate every later phase-0 gate layers on — asserts a
# component really renders at the requested size in the requested NSAppearance, and
# that .aqua vs .darkAqua produce different pixels.
run_app_check .build/debug/Array --ui-probe-check
# Ticket P0.3: geometry gates over the probed managed-agent tile — width-fill ratios,
# card/model parity, no zero-size or ambiguous views, no clipping at the tile minimum
# width, and a non-vacuous scrolled-to-bottom assertion, in both appearances.
run_app_check .build/debug/Array --ui-geometry-check
# Ticket P0.4, wired by P1.6: WCAG contrast over the REAL view tree in both
# appearances — every text/background and border/fill pair the lab surfaces render.
# Built in P0.4 and deliberately left unwired: it was red on 177 of 446 pairs while
# the app still painted literals. P1.10/P1.11 adopted the tokens (177 -> 78 -> 11)
# and P1.6 closed the last 11, so it is a gate now. There is no allowlist and no
# exemption: a failing pair means the colour is wrong.
run_app_check .build/debug/Array --ui-contrast-check
# Ticket P0.5: numeric pixel probes over the probed managed-agent tile — a label's
# rect must be modulated (text that never drew is flat) and a border band must
# differ from the fill inside it, in both appearances. Flatness only; WCAG ratios
# are --ui-contrast-check's business.
run_app_check .build/debug/Array --ui-pixel-check
# Ticket P0.6: committed PNG baselines for every static Component Lab card in both
# appearances. Catches regressions nobody wrote an assertion for; blessing is
# explicit (CONTINUUM_UPDATE_BASELINES=1 ./scripts/run-matrix.sh) and never implicit.
# Ticket P0.9: the advisory tour — a labelled contact sheet of the agent surfaces
# (managed-agent tile in four states x three widths, transcript cards at three
# widths, status chips, sidebar, settings) in both appearances, written to
# qa-runs/<ts>/tour/ with an index.md.
#
# NOT a gate, by packet instruction: its exit status is captured and reported, never
# propagated, so it can never fail the matrix. The check itself contains no visual
# assertion either, so the only thing it can complain about is mechanical (a surface
# fixture vanished, a render threw, artifacts unwritable) — which is why the warning
# below is loud rather than silent. If it fails the build on aesthetics, workers
# start "fixing" screenshots instead of bugs.
ui_tour_status=0
run_app_check .build/debug/Array --ui-tour-check || ui_tour_status=$?
if [[ "$ui_tour_status" -ne 0 ]]; then
  printf '\nrun-matrix: WARNING — the advisory UI tour exited %d (see above). It does NOT gate the matrix; the deterministic UI gates are --ui-probe/geometry/pixel/baseline-check.\n' "$ui_tour_status"
fi
run_app_check .build/debug/Array --ui-test-support-check
# Ticket P2A.3: the supervisor owns the runners, not the tile — a scripted runner
# (no Pi, no network) fans one agent's event sequence out to two live subscribers
# and one late one, stop terminates a blocked runner, and the record persists.
# Also source-scans Sources/ContinuumRevived so no view can construct its own
# PiAgentRunner and become a second owner.
run_app_check .build/debug/Array --agent-supervisor-check
run_leg .build/debug/ContinuumRevivedSyncChecks --companion-task-publication-check
run_app_check .build/debug/Array --companion-task-host-check
run_app_check .build/debug/Array --agent-notify-check
run_app_check .build/debug/Array --companion-command-check
# TR-04: the completion/dispatch seam driven through the REAL composer, popover
# and synthetic key events — a typed payload (command, file, directory) must
# never degrade into literal text in the draft. This check has existed since it
# was written and was invoked by nothing; `.plans/44` recorded it as unregistered
# on 2026-08-21 and it was still unregistered at 0.7.15. Offline and
# display-independent, so it belongs in the gate like any other app leg.
run_app_check .build/debug/Array --agent-completion-semantic-check
# Completion animations change the pixels immediately without delaying key routing.
run_app_check .build/debug/Array --composer-popover-motion-check
# The same `@` menu in the agent tile that ships, over the real file index:
# the semantic check above drives a bare composer and a probe source, so the
# tile rebinding its context on every agent event (which closed the menu while
# an agent worked) was invisible to it.
run_app_check .build/debug/Array --agent-tile-file-mention-check
# Forty tiles on one checkout share one `@` file index: each kept its own, 76 MB
# apiece on a 45k-file checkout, most of a 7.6 GB heap after 2.5 days (0.7.47).
run_app_check .build/debug/Array --agent-file-index-memory-check
# A long session holds memory to its transcripts' text: 24 agents streaming
# for five simulated hours. 0.7.52 grew ~55 MB/h in use (5 GB after 20 h):
# every turn's runner leaked, all resting tiles shared one Auto Layout engine,
# and every line a transcript ever drew stayed as CoreText.
run_app_check .build/debug/Array --long-session-memory-check
# Per streamed chunk, a real agent tile leaves unchanged chrome clean and serves
# cached tool rows without re-running the secret redaction (120 Hz with 36 agents).
run_app_check .build/debug/Array --agent-streaming-chunk-work-check
run_app_check .build/debug/Array --agent-tile-reference-check
# Resize, title-bar focus, Shift-select, live agent moves, header references
# and swaps, through NSApp.sendEvent: the window hit-test and the focus monitor
# that direct `mouseDown` calls skipped while all four regressed in 0.7.31.
run_app_check .build/debug/Array --canvas-pointer-path-check
# A tile dragged out of its zone stays bare through auto layout, a zone move,
# undo and a remount, through NSApp.sendEvent (.plans/auto-layout-night).
run_app_check .build/debug/Array --bare-tile-check
run_leg .build/debug/ContinuumRevivedCoreChecks --zone-membership-repair-check
run_app_check .build/debug/Array --agent-compaction-ui-check
# The compact status row skips an identical apply and repaints any change it
# shows: presentation, last prompt, background jobs or a quarter-point width.
run_app_check .build/debug/Array --compact-status-row-skip-check
# Offline seed replay shares the live acceptance tile fixture, without CLI usage.
run_app_check .build/debug/Array --live-compaction-replay-check
run_app_check .build/debug/Array --agent-account-usage-check
# Usage stops read as stops: Claude's limit line and rejected reading, Codex's
# usage_limit_exceeded (usage-resume step 1).
run_leg .build/debug/ContinuumRevivedCoreChecks --agent-usage-limit-check
# A usage stop pauses the agent, tells its lead, and resumes the same session
# on the same harness at the reset or the first proof of room, staggered.
run_app_check .build/debug/Array --agent-usage-resume-check
# A window opening resumes every paused agent, one per stagger of a few seconds,
# never all at once (2026-11-20 herd) and never capped.
run_app_check .build/debug/Array --usage-resume-herd-check
# A runner killed by a signal Array did not send stays down, queue held.
run_app_check .build/debug/Array --runner-signal-kill-check
# A paused queue logs why, and agent messages cannot be stranded in one.
run_app_check .build/debug/Array --agent-queue-drain-check
# A queued message's images survive draft cleanup and a restart; a missing one never drops it.
run_app_check .build/debug/Array --queued-attachment-check
# A usage pause ends when the account in use becomes one with room; retryOf
# continues the same session and a spawned replacement supersedes its helper.
run_app_check .build/debug/Array --usage-pause-account-switch-check
# An account switch always ends: it redraws, moves blocked turns, says what is
# left after its deadline, and can be finished or switched back (0.7.64 stuck).
run_app_check .build/debug/Array --account-switch-stuck-check
# A live turn that goes silent reads "No output for N min" with Stop and Retry,
# clears when output resumes, and is never stopped by Array.
run_app_check .build/debug/Array --turn-stall-check
# A Codex sub-agent that never reports finishing releases its parent; one still
# writing is left to finish.
run_app_check .build/debug/Array --codex-silent-child-check
# A CLI that ignores SIGTERM, or leaves a helper holding its output, still lets
# readiness settle, and the next probe runs.
run_app_check .build/debug/Array --cli-probe-hang-check
run_app_check .build/debug/Array --usage-account-fallback-check
run_app_check .build/debug/Array --delegation-account-check
# While any account has room, paused agents and new delegations go to it.
run_app_check .build/debug/Array --usage-switch-when-needed-check
run_app_check .build/debug/Array --helper-retry-session-check
# A helper replaced by retryOf never starts another turn.
run_app_check .build/debug/Array --helper-retry-retire-check
# A usage stop holds a queue for usage (never as a Stop) and the reset releases it.
run_app_check .build/debug/Array --usage-stop-queue-check
# Failover, the "usage back" note, a lead's message and the hold agree (2026-11-25).
run_app_check .build/debug/Array --usage-hold-truth-check
# A held helper is reported held (why, until when) by message, inspect and
# stop, and stop withdraws what would start it later (2026-12-08).
run_app_check .build/debug/Array --held-helper-truth-check
run_app_check .build/debug/Array --agent-account-manage-check
# Real installed-provider warning/compaction/task-retention acceptance spends
# subscription usage. Opt in explicitly; ordinary matrix runs stay offline.
if [[ "${CONTINUUM_CHECK_CONTEXT_LIVE_COMPACTION:-0}" == "1" ]]; then
  run_app_check .build/debug/Array --agent-context-live-compaction-check
fi
run_app_check .build/debug/Array --agent-display-name-check
run_app_check .build/debug/Array --helper-names-check
# P2A.7: agents persisted by a previous launch are adopted at boot — idle, with
# their identity/model/role intact, the tiled one re-resolved from its tileId and
# carrying a previous-session notice — and a prompt is what starts them again.
run_app_check .build/debug/Array --restore-scaling-check
# A launch lists each helper journal and reads each Codex rollout once, not per agent.
run_app_check .build/debug/Array --boot-read-budget-check
run_app_check .build/debug/Array --window-restoration-check
run_app_check .build/debug/Array --orphan-reaper-check
run_app_check .build/debug/Array --launch-trace-guard-check
run_app_check .build/debug/Array --helper-release-revalidate-check
run_app_check .build/debug/Array --restore-adopt-batch-check
# A check that spends subscription usage refuses to run without its opt-in.
run_app_check .build/debug/Array --live-check-guard-check
run_leg .build/debug/ContinuumRevivedCoreChecks --live-check-guard-check
# A mistyped flag, a check that boots the app and a QA run start no real CLI.
run_app_check .build/debug/Array --check-boot-probe-check
run_app_check .build/debug/Array --previous-focus-navigation-check
run_app_check .build/debug/Array --startup-branch-warm-check
run_leg .build/debug/ContinuumRevivedCoreChecks --worktree-pipe-lifecycle-check
run_app_check .build/debug/Array --restore-delivery-scaling-check
run_app_check .build/debug/Array --agent-restore-check
# Performance at scale, item 4: with agents.recordArchive.enabled (off in code),
# old finished tile-less records move to agents/archive/ and the next boot skips
# them; any lookup by id brings one back; repair still treats them as owners.
run_app_check .build/debug/Array --agent-record-archive-check
# P2D.6: selecting N queue rows starts one isolated agent per row. Three rows in a
# real temp repo get three worktrees, three branches and their own prompts;
# completing one checks off exactly its row; six items past the cap start four and
# report the two deferred; a repeat is refused; and the item→agent mapping survives
# a second supervisor built over the same store.
run_app_check .build/debug/Array --agent-fanout-check
# P2B.2: the inbox lists agents from EVERY project. Two temp project roots hold a
# legacy managed-session record each and a third registry entry points at a root
# that is gone; `currentManagedAgentActivities()` publishes both with no canvas
# and no workspace runtime (observer-independence, P2B.8).
run_app_check .build/debug/Array --cross-project-agents-check
# P2B.4: the sidebar tree, the canvas tile badge + zone rollup, the dock attention
# count and the companion payload all read ONE `ActivityLogSnapshot`. Five agents
# across two projects (one managed, one headless, one shell that is not an agent)
# agree after a single `applyObserverStatuses`, and a flipped status moves all four.
run_app_check .build/debug/Array --agent-inventory-wiring-check
# Symbol raster cache: repeated symbol draws hit one cached raster instead of re-rasterising.
run_app_check .build/debug/Array --symbol-raster-cache-check
# P2B.6: the canvas sweep never erases a badge it has no entry for. A managed tile
# with a live view and nothing on disk keeps the status its own ingest set across
# two observer sweeps; an entry that says `idle` still clears a terminal's badge.
run_app_check .build/debug/Array --observer-sweep-badge-check
# P2B.7: an agent's own event folds into the held snapshot with no disk read — the
# fixture is DELETED from disk before the event is fed, and the bystander agent
# survives untouched — while the change-set names exactly the agents that moved.
run_app_check .build/debug/Array --agent-incremental-refresh-check
run_app_check .build/debug/Array --sidebar-liveness-check
# Live-usage profile 2026-11-11: tool chatter patches the chattering agents'
# rows and a focus move between read agents only moves the open row; neither
# builds every sidebar row.
run_app_check .build/debug/Array --sidebar-event-cost-check
# 2,000+ agents streaming: a long list derives off main, a camera gesture holds
# the swap, and a focus change mid-push carries the pending rows, never drops them.
run_app_check .build/debug/Array --sidebar-stream-cost-check
# Twelve agents stream through scripted runners in an offscreen workspace.
# Budget sidebar updates, clipped tile work, visible stream frames and tool detail.
# Unchanged rows stay untouched, and completing one turn updates only that row.
run_app_check .build/debug/Array --sidebar-streaming-budget-check
# 0.7.59 hotfix: pushes faster than one off-main build threw every finished build
# away, so a delete never reached the table and an unfold redrew the deleted row.
run_app_check .build/debug/Array --sidebar-realtime-check
# Live-usage sample 2026-11-14: every app switch re-read every project's stores
# and rebuilt every sidebar row (24.5% of main at ~2,400 agents). A switch now
# reads nothing and builds rows only when the clock has moved one.
run_app_check .build/debug/Array --app-switch-cost-check
# P2B.8: with no ZoneRuntimeController and no canvas, every agent is still listed
# from disk with its persisted status and marked as unobserved; a live view or
# observer status overrides the file and clears the mark.
run_app_check .build/debug/Array --agent-observer-independence-check
run_app_check .build/debug/Array --keybind-edit-check
run_app_check .build/debug/Array --browser-url-focus-check
run_app_check .build/debug/Array --browser-ui-delegate-check
run_app_check .build/debug/Array --browser-passkey-notice-check
run_app_check .build/debug/Array --web-link-open-check
run_app_check .build/debug/Array --browser-element-context-check
run_app_check .build/debug/Array --browser-target-blank-check
run_app_check .build/debug/Array --browser-download-check
run_app_check .build/debug/Array --browser-auth-challenge-check
run_app_check .build/debug/Array --palette-browser-spawn-check
run_app_check .build/debug/Array --spawn-focus-policy-check
run_app_check .build/debug/Array --focus-broker-activation-check
run_app_check .build/debug/Array --nav-mode-check
run_app_check .build/debug/Array --leader-activation-check
run_app_check .build/debug/Array --leader-jump-check
run_app_check .build/debug/Array --leader-zone-jump-check
# Confidence pass S6: the hold-⌥ leader against keys it does not own, through
# NSApp.sendEvent with the production monitors — ⌥↩ queues in a working
# composer, ⌥→ and ⌥3 (#) edit text, a quick ⌥-chord never opens the leader.
run_app_check .build/debug/Array --composer-key-routing-check
# Canvas navigation focus: hold-⌥ over a focused composer navigates (⌥→ docks,
# ⌥-letters still type), ⌥↩ fits and focuses the current tile (a draft still
# queues), and a header click focuses the same way unless Settings turns it off.
run_app_check .build/debug/Array --leader-composer-hold-check
run_app_check .build/debug/Array --leader-return-focus-check
run_app_check .build/debug/Array --header-click-focus-check
# DI-01: composer dictation through the real agent tile — a hypothesis never
# reaches the draft store or sends, ↩ finishes, Esc removes only dictated words,
# undo, focus loss, unbind, tile close, failure copy and the Settings toggle.
run_app_check .build/debug/Array --composer-dictation-check
run_app_check .build/debug/Array --palette-jump-check
run_app_check .build/debug/Array --palette-zone-check
run_app_check .build/debug/Array --palette-open-file-check
# ⌘K create-vs-find: a bare kind noun or a create verb leads with New …,
# a specific tile name leads with that tile, his last pick for the same
# query wins; and a keystroke on an 800-tile workspace stays within budget.
run_app_check .build/debug/Array --palette-intent-check
run_app_check .build/debug/Array --palette-latency-check
# Launch polish: hold-⌥ Quick Jump over text input, ⌥+arrow dock in the
# mounted scene, leader recovery with no focused surface, per-harness ⌘K
# agents, reveal in Finder, spawn-then-settle saves, and slide-between.
run_app_check .build/debug/Array --nav-overlay-visible-check
run_app_check .build/debug/Array --leader-jump-visible-indicators-check
run_app_check .build/debug/Array --leader-modal-recovery-check
run_app_check .build/debug/Array --palette-agent-harness-check
run_app_check .build/debug/Array --reveal-in-finder-check
run_app_check .build/debug/Array --spawn-arrange-commit-check
run_app_check .build/debug/Array --spawn-sizing-check
run_app_check .build/debug/Array --tile-insert-slide-check
run_app_check .build/debug/Array --tile-multiselect-check
run_app_check .build/debug/Array --settle-closes-tile-check
run_app_check .build/debug/Array --inbox-parent-fold-check
run_app_check .build/debug/Array --sidebar-halo-default-check
# M1.11 (.plans/46): the toolbar "+" creates an EMPTY workspace and switches into
# it, which releases every controller. openProfilePalette guarded on
# activeController, so Cmd+K and the Add button then did nothing at all --
# silently, in the one state where the user most needs a way to add something.
# Note and browser spawning guarded only on tileSpawner, which fell back to the
# DEPARTED project's boot spawner and wrote into its canvas.
run_app_check .build/debug/Array --empty-workspace-creation-check
# T1-T5 (.plans/47): the zone new tiles land in must follow the user. Its only
# input, CanvasNSView.activeProjectZoneId, was written at scene mount, workspace
# switch, file-open and onboarding -- and by no user action at all. Creating a
# second zone moved the controller but not the canvas, so a tile made "in" it used
# the FIRST zone's project Home; and because .zone outranks .recentExplicit, the
# scope picker's correction was overruled on the very next spawn.
run_app_check .build/debug/Array --zone-arming-check
# Confidence pass S2: a tile dropped into another zone of its own project moves
# to that zone's layer at its WORLD frame, persists the new stamp, and undoes.
# Membership used to be re-read from the retired flat snapshot, so after the
# mount no tile could ever change zone.
run_app_check .build/debug/Array --zone-layer-move-check
# Confidence pass S2: a canvas.json that exists and decodes nowhere read as
# EMPTY; the mount built empty layers over it and the first pan saved that over
# the file. The project is now unavailable: no layer, no write, a message.
run_app_check .build/debug/Array --canvas-unreadable-check
# Confidence pass S2: closing a project zone stranded its tiles. Keep now moves
# them into the project's remaining (or a fresh) zone unmoved, Delete Tiles
# deletes them, the canvas re-arms off the closed zone, and a project's last
# zone closing releases it from the workspace.
run_app_check .build/debug/Array --zone-close-strand-check
# Confidence pass S2: tiles stamped with a zone no registered workspace holds
# (Dylan's harmony/selectus shapes) were hidden forever. The mount now preserves
# and classifies them and offers Recover, which brings each project's group back
# into a new zone of its own, layout exact, overlapping nothing.
run_app_check .build/debug/Array --stranded-tile-recovery-check
# Confidence pass S2: the layout commit skipped tiles it could place in no file
# and still reported success. It now fails, the move rolls back, and it says so.
run_app_check .build/debug/Array --layout-commit-truth-check
# A drag or tidy commit reads and writes only the projects it touched, flat in
# the workspace's project count (.plans/auto-layout-night).
run_app_check .build/debug/Array --layout-commit-scope-check
# A tidy that grows a zone pushes its neighbours clear as rigid bodies; a shrink
# pulls nothing in; Tidy Canvas over a 2x3 grid fills and is a fixed point.
run_app_check .build/debug/Array --tidy-zone-neighbours-check
# Confidence pass S2: a refused or failed spawn left its web view running and
# its tile drawn with nothing on disk. It now takes back what it made.
run_app_check .build/debug/Array --refused-spawn-teardown-check
# WS3: visibility DISCOVERY must not grow with parked tiles. `visibleTileViews`
# walked every world-plane subview per camera commit — a cost invisible to a
# chrome counter. The plane now keeps a spatial index; this counts the candidate
# visits and cross-checks the index against a brute-force walk.
run_app_check .build/debug/Array --canvas-visibility-index-check
# WS3: the file-tree scanner emits a growing FULL snapshot every 512 nodes, each
# of which used to get its own main-actor task and a full outline reload. This
# bounds both the applies and the scheduled drains.
run_app_check .build/debug/Array --file-tree-snapshot-coalescing-check
# WS9: a zone below the live hydration tier must still create into its OWN
# project. Controllers were acquired only at mount, so such a zone had none and
# creation silently fell back to the active project's spawner.
run_app_check .build/debug/Array --zone-unacquired-project-check
# WS2 F2: `persistLayoutTransaction` is the only route from a committed canvas
# gesture to durable storage, and it converted world frames to zone-local before
# writing them — while both durable stores (the workspace `ambientTiles` register
# and `canvas.json`) hold WORLD. The origin was subtracted twice, so a moved tile
# came back displaced by its zone origin, accumulating per cycle.
run_app_check .build/debug/Array --ambient-tile-frame-space-check
run_app_check .build/debug/Array --tile-reveal-work-check
run_app_check .build/debug/Array --leader-snap-check
run_app_check .build/debug/Array --zindex-relaunch-hit-test-check
run_app_check .build/debug/Array --single-zone-compat-check
run_app_check .build/debug/Array --unified-model-boot-check
run_app_check .build/debug/Array --workspace-boot-persistence-check
run_app_check .build/debug/Array --workspace-restart-fault-check
run_app_check .build/debug/Array --zone-move-unified-check
run_app_check .build/debug/Array --multi-zone-render-check
run_app_check .build/debug/Array --zone-create-gesture-check
run_app_check .build/debug/Array --zone-autoname-check
run_app_check .build/debug/Array --zone-rename-inline-check
# A zone rename still being typed survives a consumed app chord, the close
# button and quit: real field, production keyDown monitor, workspace file bytes.
run_app_check .build/debug/Array --zone-rename-hotkey-check
run_app_check .build/debug/Array --zone-create-encloses-check
run_app_check .build/debug/Array --zone-breakout-check
run_app_check .build/debug/Array --zone-close-keep-delete-check
run_app_check .build/debug/Array --zone-chrome-zorder-check
run_app_check .build/debug/Array --zone-resize-check
run_app_check .build/debug/Array --jelly-auto-layout-check
# Everyday drags in a tidied mixed zone stay legal (unequal swaps trade row
# positions), and the jelly trajectory probe, now with a tidied mixed zone, finds
# no ORTHO/FLIP/TELEPORT/STUCK frame and no overlapping drop (.plans/auto-layout-night).
run_app_check .build/debug/Array --drag-in-tidy-check
run_leg .build/debug/ContinuumRevivedCoreChecks --jelly-trajectory-probe
run_app_check .build/debug/Array --auto-layout-fanout-app-check
# Deterministic tidy corpus and synthetic/offscreen production behavior. Optional
# PNG output is omitted; these checks require no real pointer or key injection.
# Tidy packer remains targeted-only: paired 0.7.48/head debug runs both
# exceed its unchanged 25ms budget under build load; see GAPS-0749.md.
run_app_check .build/debug/Array --tidy-offscreen-defer-check
run_app_check .build/debug/Array --tidy-zone-shortcut-check
run_app_check .build/debug/Array --undo-toast-placement-check
run_app_check .build/debug/Array --tidy-camera-check
run_app_check .build/debug/Array --auto-layout-tidy-latency-check
run_app_check .build/debug/Array --zone-adaptive-bounds-check
run_app_check .build/debug/Array --agent-status-check
run_app_check .build/debug/Array --tile-world-bounds-check
run_app_check .build/debug/Array --tile-drag-grab-check
run_app_check .build/debug/Array --tile-chrome-scale-check
# 0.7.40: the under-bar's pills stop at their 100% size, and the composer stays
# inside the tile, across zooms, text zooms and character sizes.
run_app_check .build/debug/Array --composer-mounted-containment-check
run_app_check .build/debug/Array --agent-tile-fit-check
run_app_check .build/debug/Array --camera-chrome-redraw-check
run_app_check .build/debug/Array --resize-dimensions-hud-check
run_app_check .build/debug/Array --bring-to-front-focus-check
# P5.5 correction: the same click-focus contract for the v2 agent composer — the
# broker steal, an editor-glyph click, and a padding-ring click all land in the editor.
# Dead air: the two failures behind "I send a message and nothing happens". The
# prompt echo must precede the action sink (it used to sit behind an actor hop, a
# draft-journal write, a store flock and a role-directory scan), a refused
# submission must say so rather than leaving an optimistic prompt on screen, and
# the spawn window must carry a state, a word and a clock instead of presenting
# "idle" while a CLI process starts. Asserted as ordering, never as elapsed time.
run_app_check .build/debug/Array --agent-first-paint-check
# Hidden agents cost main almost nothing: 20 fake streaming agents, 18 hidden, deliveries/s
# and exact transcript equality against a never-hidden control (AgentEventCoalescer).
run_app_check .build/debug/Array --hidden-agent-ingest-check
# Confidence pass S3: one owner for turn presence (`AgentTurnPresence`). Drives
# the production claude, codex and pi runners against their reactive fakes with
# a real tile attached, and asserts every surface reads Starting from Return to
# the provider's own turn start — through codex's resume prefix and pi's session
# header, which used to paint Idle with Send disabled.
run_app_check .build/debug/Array --agent-steering-recovery-check
run_app_check .build/debug/Array --agent-presence-check
run_app_check .build/debug/Array --claude-idle-session-check
run_app_check .build/debug/Array --claude-light-helper-check
# A browser screenshot published while events are still queued for the tile
# lands in the tile where the saved transcript (and so a guest or a reload)
# has it, not ahead of the events the tile had not read yet.
run_app_check .build/debug/Array --agent-notice-order-check
# .plans/102: the PARENT's side of a background subagent's hand-back. The
# production claude runner and supervisor against the fake replaying a real
# claude 2.1.312 stream: claude's own second turn (fresh init, second result)
# is adopted as the parent's second turn, working -> done twice, the second
# completion carrying the child's answer, nothing doubled.
run_app_check .build/debug/Array --claude-adopted-turn-check
# TR-06: responding to a request the provider is HOLDING. Drives the real
# `wireManagedAgentTile` and asserts the response transport is bound by
# production — the seam sat declared-and-unbound through every release of the
# request system, and the one check that touched it bound the closure itself.
# Also gates the rules that keep a press honest: a runner with no transport
# offers no controls at all, a press dispatches exactly once, dispatching is
# never resolving, and a failed delivery leaves the request open and answerable.
run_app_check .build/debug/Array --provider-request-response-check
# WS5: per-managed-agent-tile page zoom. Six discrete rungs reflowing REAL AppKit
# geometry — the tile's composition constraints, the transcript's measurement
# identity and prepared layout, the composer and every rail — while the tile's
# world frame, title bar, zone stamp and the canvas viewport stay byte-identical,
# nothing reaches persistence, and two tiles hold different rungs at once.
run_app_check .build/debug/Array --managed-agent-page-zoom-check
# .plans/79 stream D: one agent tile, two faces. The band's ×, ⋯ and Array |
# Terminal switch on a real agent tile in a real canvas, clicked with real
# mouse events at widths 320/480/900 × canvas zoom 0.1/0.3/1/2 × page zoom
# 80/150%: nothing overlaps, every control keeps its 22px floor, each click
# fires its own action, and a switch the band has no room for is still in the
# tile menu. Then the flip itself, with a stand-in claude on PATH in this
# matrix's isolated tmux: the managed claude stops before the TUI starts, a
# busy flip waits, /exit flips back and appends the terminal's turns once,
# and a relaunch reattaches.
run_app_check .build/debug/Array --agent-face-switch-check
run_app_check .build/debug/Array --agent-face-flip-check
# Far terminals stop drawing and wake on return; an agent's Terminal face
# opened after a pan in its Array face renders at once, not after a camera step.
run_app_check .build/debug/Array --terminal-viewport-visibility-check
# A trackpad scroll reaches Ghostty flagged precise (pixels), a wheel click does not.
run_app_check .build/debug/Array --terminal-wheel-scroll-check
run_app_check .build/debug/Array --terminal-scroll-ergonomics-check
# .plans/79 edge case 4: claude typed into a real shell tile (in this matrix's
# isolated tmux, stand-in claude, fixture home), discovered and mapped to that
# tile, offered in its band, and clicked: an agent tile beside it on the same
# session with its history once; Array types /exit only into an idle claude,
# a busy one is waited out; one sidebar row for the session throughout.
run_app_check .build/debug/Array --shell-open-as-agent-check
# The composer's paste/drop intake: image decoding, thumbnail cache, attachment
# rail, cross-agent rebind isolation, and the shared mixed image/file-reference
# route through the real managed attachment store. It shipped with 44fbe73 but
# was never wired here, so a full matrix went green over a red witness.
run_app_check .build/debug/Array --composer-image-components-check
# Queue 91 P3.7/P3.S1: the real Home action policy rejects file, missing,
# non-file, and stale registered roots without mutating the agent; the native
# menu switches from Change Home to New Agent Here after work/history exists.
run_app_check .build/debug/Array --location-action-surface-check
run_app_check .build/debug/Array --workspace-chrome-polish-check
run_app_check .build/debug/Array --focus-scope-dispatch-check
run_app_check .build/debug/Array --reserved-dispatch-check
run_app_check .build/debug/Array --tile-action-check
run_app_check .build/debug/Array --input-gate-check
run_app_check .build/debug/Array --drag-magnetize-check
run_app_check .build/debug/Array --resize-snap-check
run_app_check .build/debug/Array --resize-corner-cursor-check
run_app_check .build/debug/Array --browser-note-action-check
run_app_check .build/debug/Array --focus-border-check
run_app_check .build/debug/Array --browser-restore-state-check
run_app_check .build/debug/Array --browser-inspector-tile-shell-check
run_app_check .build/debug/Array --browser-inspector-dom-tree-check
run_app_check .build/debug/Array --browser-inspector-console-check
run_app_check .build/debug/Array --browser-inspector-styles-check
run_app_check .build/debug/Array --browser-inspector-network-lite-check
run_app_check .build/debug/Array --browser-inspector-link-lifecycle-check
run_app_check .build/debug/Array --browser-inspector-actions-check
run_app_check .build/debug/Array --agent-inbox-check
# Confidence pass S4: closing a tile (idle, busy, parent) and a lost tile, driven
# through the mounted scene and read off the drawn inbox.
run_app_check .build/debug/Array --sidebar-truth-check
run_app_check .build/debug/Array --sidebar-truthful-rows-check
# Click and type through the sidebar window's real pointer and hotkey monitors.
run_app_check .build/debug/Array --sidebar-search-typing-check
# Hover reveals row actions while using the available title width.
run_app_check .build/debug/Array --sidebar-hover-text-check
# Queue 94 P0.2: offscreen sidebar probe — per-label drawable-vs-needed width at
# 220/280/320 pt in both appearances, materialized before rows are applied.
run_app_check .build/debug/Array --sidebar-ux-check
run_app_check .build/debug/Array --sidebar-workspace-treatment-check
# Program 96 P0.1/P0.2. The corpus drives real writers and reads rendered cells; the
# screenshot leg asserts only mechanics (files written, manifest parity, nothing blank,
# appearances differ) and never on taste. The LIVE capture is deliberately absent — it
# needs a WindowServer and Screen Recording permission; run scripts/capture-sidebar-96.sh.
run_app_check .build/debug/Array --sidebar-production-corpus-check
run_app_check .build/debug/Array --sidebar-screenshot-check
run_app_check .build/debug/Array --sidebar-indicator-settings-check
# Helper-row hover: a pill on exactly the hovered row, through NSApp.sendEvent.
run_app_check .build/debug/Array --sidebar-helper-hover-check
run_app_check .build/debug/Array --sidebar-hover-card-overlay-check
run_app_check .build/debug/Array --sidebar-more-click-check
run_app_check .build/debug/Array --sidebar-lead-tally-live-check
run_app_check .build/debug/Array --workspace-sidebar-shell-check
# .plans/86: the multi-workspace checklist driven through the real popover.
run_app_check .build/debug/Array --workspace-filter-sheet-check
run_app_check .build/debug/Array --workspace-sidebar-default-visible-check
run_app_check .build/debug/Array --workspace-sidebar-actions-check
run_app_check .build/debug/Array --workspace-sidebar-live-status-check
run_app_check .build/debug/Array --workspace-top-bar-check
# 0721: the workspace create/rename/delete verbs and the ways deleting one can
# fail. `--workspace-management-polish-check` has existed since P3.14 and was
# never a matrix leg, so a witness the gate never reported was guarding the
# delete path; registered here with the delete-failure leg beside it.
run_app_check .build/debug/Array --workspace-management-polish-check
run_app_check .build/debug/Array --workspace-delete-failure-check
# 0.7.21: the top bar IS the titlebar now. Asserts window metrics and frames —
# full-frame content, a full-width bar at the top of it, the split strictly below,
# and the workspace name clear of the traffic lights.
run_app_check .build/debug/Array --window-chrome-check
run_app_check .build/debug/Array --top-bar-icons-check
run_app_check .build/debug/Array --workspace-selector-check
run_app_check .build/debug/Array --browser-profile-persistence-check
# Hidden note autosave plus Preview/Edit and same-identity Save-as-Markdown conversion.
run_app_check .build/debug/Array --note-file-tile-spawn-check
# A note typed in Edit, switched to Split and back by real clicks keeps every keystroke.
run_app_check .build/debug/Array --note-split-edit-check
run_app_check .build/debug/Array --run-artifacts-tile-check
run_app_check .build/debug/Array --zone-hydration-lifecycle-check
run_app_check .build/debug/Array --zone-save-isolation-check
run_app_check .build/debug/Array --zone-project-session-naming-check
run_app_check .build/debug/Array --zone-lazy-resume-check
run_app_check .build/debug/Array --board-task-workflow-check
# The TaskEditor tests import its locked devDependencies (jsdom, @tiptap/*),
# and a fresh worktree has no node_modules, so the test leg used to fail with
# ERR_MODULE_NOT_FOUND on every bench. Install exactly the lockfile, OFFLINE:
# npm never touches the network here, and a package missing from the local npm
# cache fails this leg by name (ENOTCACHED) rather than hiding in the test leg.
run_leg npm test --prefix Tools/TaskEditor
run_app_check .build/debug/Array --board-interaction-check
run_app_check .build/debug/Array --board-tile-lifecycle-check
run_app_check .build/debug/Array --board-library-check
run_app_check .build/debug/Array --zone-registry-refcount-check
run_app_check .build/debug/Array --agent-message-bus-check
run_app_check .build/debug/Array --workspace-runtime-install-check
run_app_check .build/debug/Array --workspace-switch-check
# M1.1 (.plans/46): a workspace switch must leave REAL tile views, not
# DescriptorTileNSView placeholders. The three legs above assert zone identity,
# ref-counts, focus and viewport across a switch and never the CLASS of the
# resulting view, which is why every tile becoming a dead placeholder after the
# first in-process switch has been green this whole time.
run_app_check .build/debug/Array --zone-tile-hydration-check
run_app_check .build/debug/Array --zone-hydration-stall-check
run_app_check .build/debug/Array --unloaded-zone-paths-check
run_app_check .build/debug/Array --collaboration-native-check
run_app_check .build/debug/Array --collaboration-full-access-check
run_app_check .build/debug/Array --shared-host-idle-check
run_app_check .build/debug/Array --collaboration-cursor-motion-check
run_app_check .build/debug/Array --shared-area-zone-check
# Mode A (share one agent, .plans/105): the one-agent zone migration, a real
# header Share against a local continuum-relay, and the tile in light and dark.
run_app_check .build/debug/Array --shared-agent-migration-check
run_app_check .build/debug/Array --share-copy-latency-check
run_app_check .build/debug/Array --share-agent-relay-check
# Share with a slow relay and a big agent: refused transcript uploads back off,
# a lead with 32 helpers settles inside the relay's per-agent budget and its
# guest reads the tail, a share waits out the account lane, Copy is local, and
# a link refused with 413 says so and releases the lane.
run_app_check .build/debug/Array --share-under-load-check
run_app_check .build/debug/Array --shared-agent-render-check
run_app_check .build/debug/Array --shared-agent-transcript-parity-check
# The host's transcript publisher: under 4 ms of main-thread time per streaming
# patch on a ~500 KB transcript, and the same frames as when it planned on main.
run_app_check .build/debug/Array --shared-agent-transcript-publisher-perf-check
run_app_check .build/debug/Array --shared-agent-helpers-check
run_app_check .build/debug/Array --shared-agent-sidebar-check
# A shared agent's guest tile shows the host tile's chrome: title, status,
# meter, chips, Stop, menu, and the host's own character set (or the built-in
# one when the set is invalid, too large or missing).
run_app_check .build/debug/Array --shared-agent-chrome-check
# Mode B (the portal, .plans/105): old shared zones become portal tiles on
# load, and the portal in light and dark.
run_app_check .build/debug/Array --shared-portal-migration-check
run_app_check .build/debug/Array --shared-portal-render-check
# Every other tile kind (.plans/105-collaboration/SHARE-KINDS.md).
run_leg .build/debug/ContinuumRevivedCollaborationChecks --note-text-only
run_leg .build/debug/ContinuumRevivedCollaborationChecks --live-tile-only
run_app_check .build/debug/Array --shared-tile-render-check
run_app_check .build/debug/Array --portal-kinds-check
# Host vs guest of each shared kind through the production share path: view
# classes, rendered elements and pixels, light and dark.
run_app_check .build/debug/Array --shared-tile-parity-check
run_app_check .build/debug/Array --portal-board-check
run_leg python3 scripts/check-multiplayer-journey.py --relay local --only kinds --name ShareKinds --skip-build
# A shared terminal streamed from its tmux pane (.plans/114-terminal-sharing):
# the follower and the stream lane, the guest's Ghostty mirror in light and
# dark, and two real apps through a local relay.
run_leg .build/debug/ContinuumRevivedCollaborationChecks --terminal-stream-only
run_app_check .build/debug/Array --shared-terminal-render-check
# Sharing a terminal whose tmux never answers must not freeze the app; a
# stand-in tmux, never a real server.
run_app_check .build/debug/Array --shared-terminal-tmux-unresponsive-check
run_leg python3 scripts/check-multiplayer-journey.py --relay local --mode terminal --name ShareTerminal --skip-build
run_leg python3 scripts/check-collaboration-pair.py
# M1.10 (.plans/46): WorkspaceRuntime.canvasView is written in exactly one place,
# install(into:appRegistry:), and NOTHING in production has ever called it -- so
# every canvas call in switchWorkspace optional-chained through nil and did
# nothing, while the document, the registry and the header all changed. The six
# M1 scene legs were green because each one calls install(into:) itself. This leg
# drives mountWorkspaceSceneAtBoot, the method applicationDidFinishLaunching
# calls, and never install(into:).
run_app_check .build/debug/Array --workspace-scene-owner-check
run_app_check .build/debug/Array --unloaded-file-reuse-check
run_app_check .build/debug/Array --visible-tile-delete-check
run_app_check .build/debug/Array --note-delete-recovery-check
run_app_check .build/debug/Array --note-delete-canvas-fault-check
run_app_check .build/debug/Array --cold-file-callback-reveal-check
run_app_check .build/debug/Array --ios-preview-tile-check
run_app_check .build/debug/Array --ios-preview-reclaim-check
run_app_check .build/debug/Array --workspace-api-device-check
run_leg node Tools/IOSPreviewProof/check-bridge.cjs
run_leg python3 Tools/IOSPreviewProof/check-command-process-tree.py
# .plans/67 slice 0: the workspace invariants fixture every later workspace
# witness builds on. Two workspaces mounted through mountWorkspaceSceneAtBoot,
# a StoreFileWriter fault seam, and negative controls (1pt shift, foreign zone,
# ghost layer, acknowledged-but-dropped write) that must each be caught.
run_app_check .build/debug/Array --workspace-invariants-check
# .plans/67 slice 1: the data-protection patches, each on the fixture above.
run_app_check .build/debug/Array --workspace-saver-identity-check
run_app_check .build/debug/Array --note-conversion-writer-check
run_app_check .build/debug/Array --retired-flat-write-check
run_app_check .build/debug/Array --flat-spawn-migration-check
run_app_check .build/debug/Array --canvas-save-receipt-check
run_app_check .build/debug/Array --picker-epoch-fence-check
# .plans/67 ARC-3: a zone's header is derived from its placement, registry entry,
# rollup and provisional state. Mount, rename, Home change through the picker,
# Create Zone, rollup ticks, switch and remount each compare the DRAWN header text
# with the canonical inputs; provisional, unbound, registry-miss and unavailable
# projects each draw their own Home label.
run_app_check .build/debug/Array --zone-presentation-check
# .plans/67 §3.2 / hazard 10: a managed-agent tile with no record in this
# channel's store renders an explicit unbound state and mints nothing across
# mount, switch and remount; one whose agent's Home is gone renders
# unavailable and refuses a prompt; only a prompt the person sends starts a new
# agent for the unbound tile.
run_app_check .build/debug/Array --agent-tile-binding-check
# An agent's identity colour: no colour by default; the tile's Color submenu
# persists a zone-palette name through the supervisor (fresh store and relaunch
# read it back); top bar draws a muted stripe on the title bar's edge, Settings'
# Full border swaps it for a muted outline; None restores the zero-perimeter rest
# state; the sidebar row menu's Color › sets it too, with a dot before the name.
run_app_check .build/debug/Array --agent-identity-color-check
# Native AppKit validation and dispatch through the production agent tile menus.
run_app_check .build/debug/Array --agent-native-menu-check
# .plans/67 ARC-4a: replacing the view of an existing tile is not a spawn.
# Budget eviction, panning a zone out and back, terminal restart, file-tree
# restore, hydration on switch and remount, and note conversion (and its
# rolled-back save) keep a hand-spaced scene's world frames, membership and
# z-order identical in the model and on disk; the replaced view retires once.
# A real palette spawn into the same zone must still move things.
run_app_check .build/debug/Array --tile-materialize-check
# A tile's own project owns everything done to it, never the armed zone's: with
# project A1 armed, A2's note and file-tree saves, its tile closes (canvas.json,
# stores, surface), a shell exit's placeholder and Restart, a status write and a
# link opened beside its tile all land in A2; switching away and quitting leave
# no Ghostty surface alive at ghostty_app_free. Spawner callbacks survive arming
# another project; a tile record change, a browser profile deletion, the quit
# sweep, a ticket dispatch, focus pairing and review flyback all act in A2; a
# surface a teardown missed is freed by Ghostty shutdown instead of trapping.
run_app_check .build/debug/Array --tile-project-scope-check
# Dispatched since P3 but never registered, so the gate never reported it.
run_app_check .build/debug/Array --workspace-switch-polish-check
# .plans/70 S5: a workspace switch is instant, certain and cheap to undo, through
# mountWorkspaceSceneAtBoot and launch's own project factory. Counted across each
# switch: A→B→A re-attaches a warm scene (no tile view built, the same terminal
# runtimes and web view, descriptors untouched), no synchronous tmux round trip
# on the main thread, one sidebar reload, the camera where it was left, nothing
# re-planned after the switch returns. A released workspace keeps its terminal
# descriptors; a nested switch is refused; a held project lock fails with the
# project's name and no modal; a failed registry commit releases every
# acquisition and lock; an editor that never answers costs a bounded wait; the
# titlebar names the target before the work and reverts on failure.
run_app_check .build/debug/Array --workspace-switch-confidence-check
# .plans/70 S5: delete, create and rename. ⌘K "Rename X…" asks for the name;
# deleting the current workspace lands on the most recently used one that
# mounts (a fresh empty one if none does) and moves its directory to the
# workspace trash byte for byte; a deleted warm workspace's controllers and
# locks are released; a created workspace becomes the launch workspace only
# once mounted; a create whose registry write fails leaves no orphan document.
run_app_check .build/debug/Array --workspace-lifecycle-check
# CX-01 (.plans/59): the workspace API drives mountWorkspaceSceneAtBoot and the
# production dispatch entry. Same-named file in two checkouts, dirty draft
# preserved, world frames at a non-zero zone origin, partial relationship
# failure, unhydrated/duplicate refusals; then grants, trusted approval,
# forgery, revocation and all five presentation dimensions under user input.
run_app_check .build/debug/Array --workspace-api-open-check
run_app_check .build/debug/Array --workspace-api-grants-check
run_app_check .build/debug/Array --workspace-api-agent-camera-check
# CX-01 Phase 2a: agent.find / agent.inspect — ranking, ambiguity, self-inspect
# preset, other-agent approval, byte caps, zero lifecycle side effects.
# Agent colour: durable record update through the real workspace API.
run_app_check .build/debug/Array --workspace-api-agent-colour-check
# .plans/116 part 16: standards.read offered only where a checkout has standards,
# through Claude's and Codex's MCP launch, the real MCP server, Pi's argv,
# environment and extension, and the production dispatch.
run_app_check .build/debug/Array --standards-resolution-check
# Plan 110: a per-agent character through agent.update and the tile's own menu.
run_app_check .build/debug/Array --workspace-api-agent-character-check
# Agent rename: agent.update displayName — self without approval, another agent
# under the canvas-write grant, a proactive rename refused on a name the user
# typed, a requested one allowed, the titler yielding to an agent-set name.
run_app_check .build/debug/Array --workspace-api-agent-rename-check
# Agent rename from the tile: double-click the title (or the menu's Rename),
# type, Enter / Escape / empty, through NSApp.sendEvent into a production mount.
run_app_check .build/debug/Array --agent-tile-rename-check
run_agent_title_checks
run_app_check .build/debug/Array --workspace-api-agents-check
# CX-01 Phase 4: canvas.query paging/coverage/byte cap, and canvas.apply through
# the drag's own owner route — the persisted WORLD frame, untouched and
# unhydrated tiles surviving, and every conflict (stale revision, live gesture,
# unhydrated or foreign target) applying nothing.
run_app_check .build/debug/Array --workspace-api-canvas-check
# KB-01: board discovery and every task mutation through the production API
# dispatch and BoardRuntime persistence/broadcast/undo path, including stale
# writes, anchor rebasing, idempotency, pointer ownership and start-work lifecycle.
run_app_check .build/debug/Array --workspace-api-board-check
# CX-01 Phase 2b (.plans/59, §10): visible delegation with safe retry — create
# once under retry, idempotency conflict, the child tile inside the parent's zone,
# a presentation failure repaired by agent.reveal, operation.get per step, and
# cancellation reporting the child truthfully.
# Busy messages: position/replay, sender/hops, two callers with turn-specific
# results, caller-scoped restart replay, paused recovery and storage refusal.
run_app_check .build/debug/Array --effort-catalog-check
run_app_check .build/debug/Array --workspace-api-delegation-check
run_app_check .build/debug/Array --replay-driver-check
run_app_check .build/debug/Array --helper-wait-input-check
run_leg python3 scripts/check-interruptible-helper-waits.py
run_leg node --experimental-strip-types --no-warnings scripts/check-pi-helper-waits.mjs
run_app_check .build/debug/Array --workspace-api-cross-harness-delegation-check
# Tidy finished helper tiles: a helper delegated over the real API, finished
# and delivered to its lead, has its tile closed to History by Array after the
# grace period; failed, looked-at, typed-into, resized and user-started agents,
# and every agent with the setting off, keep their tiles.
run_app_check .build/debug/Array --helper-tile-tidy-check
# A lead opens and closes its own helpers' tiles over the production workspace
# API (agent.open_tile / agent.close_tile): the tile lands in the lead's zone,
# opening twice returns one tile, a close leaves the agent, session and
# transcript running, non-descendants and a tile the user is using are refused,
# and the closed state survives a reload.
run_app_check .build/debug/Array --workspace-api-helper-tile-check
# .plans/79: a parent delegates and messages a child over the real API and pi
# bridge. The child draws both as cards from the parent (name, colour, a reveal
# that works), never as user prompts; the parent's row reads "Messaged …"; a
# restore of the child's session file draws the identical cards.
run_app_check .build/debug/Array --agent-message-card-check
# An agent's message echoed mid-reply waits for the reply's block boundary:
# one reply entry and one drawn run, the card after it, and the card's edges
# draw the same pixels left and right in light and dark (no one-sided bar).
run_app_check .build/debug/Array --agent-message-placement-check
run_app_check .build/debug/Array --agent-message-border-check
# Agent permissions (Settings ▸ Agents), Free within a project by default:
# delegate and message any agent in the project without a prompt, while
# cross-project reach asks or is refused, the per-agent switch revokes, an
# agent-to-agent chain stops, leaving Free takes its grants back, Off mints
# agents without workspace tools.
run_app_check .build/debug/Array --workspace-api-free-permissions-check
run_app_check .build/debug/Array --workspace-api-session-permissions-check
# 0.7.30: an agent's background jobs reach its tile chip and the top bar's
# menu through the boot mount's tracker, a port opens in a browser beside the
# agent in its own zone, and Stop All ends every process.
run_app_check .build/debug/Array --agent-process-tracker-check
# An idle agent gets one completion wake for tracked shell work, with CLI-owned
# background work handled by the CLI.
run_app_check .build/debug/Array --idle-waker-check
# LaunchServices app lifetimes leave liveness and completion wakes quiet.
run_app_check .build/debug/Array --agent-idle-waker-open-app-check
# .plans/79: sessions from other apps are rows of the production sidebar, keyed
# by session, marked where they live, scoped by "This Mac", never doubled; Copy
# forks one into a managed Claude agent in its project.
run_app_check .build/debug/Array --external-sessions-sidebar-check
run_app_check .build/debug/Array --hide-external-rows-check
# .plans/87 (quick hide/show): the sidebar's toggle pills, the hide × and ⌫, the Hidden footer, bulk hide from a host label and the scope popover fixes, each driven through real events on the production sidebar.
run_app_check .build/debug/Array --sidebar-pills-check
run_app_check .build/debug/Array --sidebar-hide-any-row-check
run_app_check .build/debug/Array --sidebar-hidden-footer-check
run_app_check .build/debug/Array --sidebar-bulk-hide-check
# A cleanup of subagent rows never takes their lead, and Delete can be taken back: ⌘-click, ⇧-range, bulk bar, row menu, ⌘Z and the command center, through real events.
run_app_check .build/debug/Array --agent-bulk-delete-check
run_app_check .build/debug/Array --agent-delete-recovery-check
# Return keeps a board; deleting a helper keeps the lead's result file; bulk
# delete keeps an agent that started working under its dialog.
run_app_check .build/debug/Array --delete-guards-check
run_app_check .build/debug/Array --sidebar-scope-popover-check
# Sidebar round, Quiet inbox layout: live Layout switch, the Needs you box (never empty), one chip per family, Clear/Undo, through real events.
run_app_check .build/debug/Array --sidebar-quiet-inbox-check
run_app_check .build/debug/Array --sidebar-history-footnote-check
# Quiet inbox dogfood fixes (0.7.54), on the production sidebar through real events: History cards per family dated by the last real turn, a cleared card kept opaque across unrelated pushes and rapid reversals, live usage items following probe and runner quota both ways plus time-only expiry, Switch only for a distinct login, and History skipped on chatter.
run_app_check .build/debug/Array --sidebar-dogfood-check
# A fold never lends a helper another helper's cached card with that agent's content still on it (0.7.56 stuck "review files" rows), through real clicks and pushes.
run_app_check .build/debug/Array --sidebar-stuck-rows-check
# A pinned (standing) lead draws a pin beside its clock, and an unpinned lead none; there is no heading to say it.
run_app_check .build/debug/Array --sidebar-pinned-lead-check
# An open family of 30 helpers with 3 retry pairs draws at most 8, every live helper, and no helper its retry replaced.
run_app_check .build/debug/Array --sidebar-family-cap-check
# .plans/106: who owns whom. Subagents are one-line rows in their lead's card:
# each count drawn once, no repeated project or branch, a subagent's ask raised
# on its lead, the stem's lanes, the card's light, and Pop out / Stop on hover
# and the right-click tile verbs through real events, in light and dark.
run_app_check .build/debug/Array --sidebar-ownership-check
# .plans/106: a lead's "40 more, all done" line, clicked on its words through
# real events: it lights and presses like a subagent row, opens all 43 in the
# visible rows' style and order, "Show less" holds through a refresh and live
# pushes (a folded subagent's change rebuilds nothing; a new one leaves the row
# being read in place), and folds back under the pointer. Also clicks the words
# of the Snoozed and History headings and History's "Show 25 more" footer, and
# asserts each opens or pages its rows.
run_app_check .build/debug/Array --sidebar-fold-expand-check
# Sidebar round: the Ledger layout on the production list, through real events
# in both appearances: one reconciled count per lead (shown + folded = total,
# failed said once), one action per failure class, Clear N leaving blockers and
# returning on Undo and after a reload, a live layout switch, tile-less helpers
# drawn like their siblings.
run_app_check .build/debug/Array --sidebar-ledger-check
run_app_check .build/debug/Array --sidebar-layouts-check
# Sidebar round: Clear is sidebar-only. Through the real app, Clear leaves
# every tile on the canvas and settles nothing, and Switch & resume opens
# Settings > Agents.
run_app_check .build/debug/Array --sidebar-clear-tiles-check
# Presentation-layer sampling across helper completion, arrival, reload and unfold.
run_app_check .build/debug/Array --sidebar-row-presentation-check
# .plans/113: the header's sort list (Most active, By project, Newest first)
# picked through its real popover: the drawn order and project headings in
# each mode, the project filter in two of them, the stored choice restored by
# the app's own sidebar wiring, and a re-sort held while the pointer is over
# the list or a row is being renamed, then sliding into place.
run_app_check .build/debug/Array --sidebar-sort-check
# The sidebar's project icon: `.array/icon.*` beats a shipped favicon; static/,
# website/public/, Packaging/*.icns and an xcassets AppIcon resolve; a miss is
# cached, and an added override or an edited winning file still shows.
run_app_check .build/debug/Array --project-icon-check
# .plans/79 phase 2: a session another app holds. Clicking its row watches it
# read-only in its project — no runner, the file never written, appended lines
# rendered once, the same tile on a second click, Ended then Continue here on
# the same id. Move here waits while the session is open and goes live the
# moment its process is gone (first turn `--resume`), Cancel and Copy instead.
# An Array agent whose session opens in another app pauses (runner stopped,
# sends refused) and resumes with what was written there; its own tagged
# runner and Terminal face never pause it. Stand-in claude on PATH, no tmux.
run_app_check .build/debug/Array --external-session-watch-check
run_app_check .build/debug/Array --external-session-move-check
# Session discovery is event-driven: no pass on an idle Mac, a new session file
# seen within 1 s, a burst coalesced (the production monitor over a synthetic home).
run_app_check .build/debug/Array --external-session-fsevents-check
run_app_check .build/debug/Array --agent-paused-elsewhere-check
# CX-01: the bundled pi extensions through the REAL pi's own parser. Nothing else
# in the repo ever asks pi to PARSE these files, which is how a merge-spliced
# syntax error in continuum-workspace-tools.ts reached the branch with every leg
# green. Carries a positive control (a deliberately broken copy must be
# rejected); SKIPS loudly, exit 0, when pi is not on PATH.
run_app_check .build/debug/Array --pi-extension-load-check
# M1.0 (.plans/46): a project's canvas.json must only ever receive that project's
# tiles. setZones never updates the flat canvasState, and retireFlatCompatibilityScene
# deliberately leaves canvasState.tiles alone, so it keeps the DEPARTED project's
# tiles; ZoneRuntimeController.flushCanvasSave then persists that flat state into
# whichever project is now active. Unlike the placeholder defect above, this one is
# not undone by relaunching -- it overwrites the file.
run_app_check .build/debug/Array --canvas-persistence-model-check
# WS7 (.plans/54): the canvas background. Three legs, split by what they can
# actually prove.
#
# The pure model/geometry suite runs inside the full CoreChecks leg above too;
# this targeted arm exists because the background's arithmetic (negative-safe
# phase, adaptive stride hysteresis, Fill/Fit, the malformed corpus, the managed
# asset contract) is exhaustive and fast, and a long process-heavy binary is a
# bad place to bisect it.
# .plans/70 S5: project ownership is recorded once. Both field registry shapes
# (2026-10-05 consistent, 2026-09-27 four-of-seven disagreeing) decode through
# RegistryStore without an ownership throw and migrate losslessly and
# idempotently; deleting a workspace never un-owns another workspace's project
# and falls back to the most recently mounted survivor.
# The RENDERER, in pixels, in an offscreen fixture window: it sits below
# worldPlane and hit-transparent, base+image are screen-fixed while the grid is
# world-aligned (sampled before and after a pan into negative world space), a
# camera step costs zero decodes/cache misses/tile layouts, image Fill vs Fit and
# opacity 0/.35/1, and a missing or corrupt asset falls back to base+pattern.
run_app_check .build/debug/Array --canvas-background-render-check
# The EDITOR and the PRECEDENCE, on a real WorkspaceRuntime with real
# WorkspaceStores: accessibility and the key-view loop, that selecting a scope
# writes nothing while the first edit forks an override, and that an override in
# one workspace survives A->B->A and a relaunch without leaking to the other.
run_app_check .build/debug/Array --canvas-background-settings-check
# M1.3 (.plans/46): a controller survives a workspace switch whenever its project
# is shared between the two workspaces, and its runtimes/browserRuntimes are plain
# arrays with no uniqueness invariant. restartTerminalTile never consults them --
# it always mints a new GhosttyTerminalRuntime and re-binds to the persisted tmux
# window -- so hydrating such a tile twice puts two Ghostty surfaces on one pty.
# NOT named --terminal-tmux-*: that prefix opts a leg out of this script's
# -continuum.terminal.tmux.enabled NO injection, and this one needs it.
run_app_check .build/debug/Array --zone-runtime-duplication-check
# M1.3b (.plans/46): attachActiveControllerUI built exactly ONE TileSpawner, for
# the active controller, so every other live zone's terminals and browsers could
# not hydrate -- a two-zone workspace came back with a live tile in the zone you
# were looking at and a dead placeholder in the other. The leg also pins the
# subset contract: a non-active controller gets a spawner and NOT the session
# observer or the tmux reaper, which are process-wide and belong to one zone.
run_app_check .build/debug/Array --zone-spawner-coverage-check
# M1.4 (.plans/46): setZones unregistered focus, released surface residency and
# removed the view -- and never told the view. Only TWO production callers of
# ManagedAgentTileNSView.detach() existed, so every workspace switch orphaned an
# agent tile's event subscription, three supervisor observer tokens and its
# stale-location timer. turnCapabilityObservers is flat and un-keyed, so one
# leaked entry runs for every agent in the app, not just its own.
run_app_check .build/debug/Array --zone-tile-detach-sweep-check
# M1.6 (.plans/46): revealing a headless agent from the inbox used the app-wide
# spawner, so the tile landed in the ACTIVE project while the agent's record went
# on naming a different one -- the old code logged that mismatch on stderr and
# then committed it. Behavioural on purpose: the pre-existing coverage of this
# method is a source scan, which stays green while the behaviour is inverted.
run_app_check .build/debug/Array --inbox-reveal-project-check
# A subagent opened from its parent's chip was scoped to its project's FIRST
# zone, so in a project with two zones every child of a parent in the second
# landed in the first (the dictation film's swarm spike). World frame against
# the parent zone's world rect, not the zone stamp (hazard 9).
run_app_check .build/debug/Array --subagent-tile-zone-check
# A subagent's sidebar row refused to open ("This helper has no available lead
# or canvas") under a managed lead whose tile was plainly on the canvas: a
# native subagent, a lead lent into a shared area, a lead in another workspace,
# a helper in another project. A real row click must open the subagent's tile
# in each, with tmux off and with a failing tmux shim that must never be called.
run_app_check .build/debug/Array --subagent-sidebar-open-check
# 0.7.51: a row highlighted and the canvas stayed put. A push that re-rendered
# the inbox between mouse-down and mouse-up left `clickedRow` naming the old
# slot, so the click opened the neighbour. A real click in a key window must
# put the camera on the agent's tile and focus it, in the armed zone, another
# zone, after an app switch, while agents stream and with a row arriving mid-click.
run_app_check .build/debug/Array --sidebar-row-reveal-check
# A jump to an agent taller than the screen framed its top, leaving the
# composer off screen. A real sidebar click and an API reveal must land the
# composer on screen with its text view focused, never zoom out, and pin the
# tile's head at the top edge; a click on the head focuses the tile; a tile that
# fits is framed whole; the setting off restores the old jump.
run_app_check .build/debug/Array --agent-jump-composer-check
run_app_check .build/debug/Array --sticky-head-performance-check
run_app_check .build/debug/Array --sticky-head-gesture-check
# With auto-layout OFF, a zone's automatic placement clamped only the camera, so
# a tile could be framed past the zone's edge; auto-layout's settle grew the zone
# over it and hid that. Toolbar spawns into one zone until it is full, asserting
# each WORLD frame against the zone's content rect, not the zone stamp (hazard 9).
run_app_check .build/debug/Array --zone-spawn-containment-check
# M1.7/M1.9 (.plans/46): AgentRunning.stop() is non-throwing and reports nothing;
# what happens is that it SIGTERMs the child and run() throws on the way out. The
# supervisor turned that into .runtimeError -> didFail -> .failed, persisted, and
# pushed to the phone as "agent failed" -- with all eleven consumers of
# TurnOutcome.interrupted already correct and no producer anywhere. The seven
# existing stop checks drive a ScriptedAgentRunner that returns NORMALLY after
# stop(), so none of them could observe the throw; M1.9's stopError seam is that
# shape. Act 3 is the guard against laundering every error into an interruption.
run_app_check .build/debug/Array --agent-stop-outcome-check
run_app_check .build/debug/Array --gemini-stop-check
# .plans/15: opening a project file resolves the ACTIVE project/zone at invocation
# time. Before the repair, an open after an in-process workspace switch installed
# into the departed zone's model and persisted through the boot project's store.
run_app_check .build/debug/Array --file-open-active-context-check
run_app_check .build/debug/Array --project-file-operation-check
# T8 (.plans/48): the agent<->document connector painted at worldOrigin + W,
# displaced by exactly the camera pan, because the overlay was handed raw
# worldPlane frames while its own bounds origin stayed at zero. Runs at a
# NON-ZERO viewport and a zoom other than 1 -- the existing coverage builds its
# canvas at viewport (0,0), where the offset is exactly zero.
run_app_check .build/debug/Array --relationship-geometry-check
# .plans/45: the transcript's rhythm and hierarchy, asserted as RENDERED OUTCOME.
# Every defect it gates is a value computed and then discarded -- the heading
# level reaches only the accessibility string, the bullet is built into the text
# run -- so it reads the font on the glyph and the gap between prepared frames,
# never what a renderer was asked for. It exists as its own leg because the
# transcript's other structural witness lives in --component-lab-check, which is
# KNOWN-RED, so an assertion added there would never run.
run_app_check .build/debug/Array --transcript-rhythm-check
run_app_check .build/debug/Array --transcript-provider-parity-check
# Confidence pass S8: direction C turn cards on a REAL tile (two restored turns
# folded, one live card: Ask, live work strip, answer, outcome chips), one left
# edge and a 640pt measure, plus the strip never silent from Return to settle on
# claude, codex and pi fakes. Writes facts.json + PNGs (never compared).
run_app_check .build/debug/Array --transcript-turn-cards-check
# TR-01 — the change card's file list and counts. Drives the RESTORE path
# (`renderRehydratedPreviousSession`) end to end, pins that two edits to one path
# stay two cards, and pins that no card prints a count it did not measure.
run_app_check .build/debug/Array --file-card-check
# The Changes card's thumbnail strip, and the files agents make through the
# shell and inside codex's exec tool: a claude session and a codex rollout
# restored through the real tile must show every made file, and no file the
# command only read or left in a temp folder.
run_app_check .build/debug/Array --transcript-file-strip-check
# A helper's created files on its lead's turn: the real supervisor, a helper
# streamed through the real claude translator (a Write and a shell-made PNG),
# its result waking the lead, live and after a relaunch.
run_app_check .build/debug/Array --lead-helper-files-check
run_app_check .build/debug/Array --shell-tool-row-check
# The host-local tool-detail supply: immutable scope, expiry, and the real
# translator sequences (claude search + delegation, pi delegation, codex exit
# code) driven through the host's own capture path.
#
# This leg has existed since `.plans/45` and was registered NOWHERE — called out
# in `.plans/44`, and found independently by TR-01 (which leans on the store for
# its file counts) and TR-03 (whose tool rows are entirely fed by it) while they
# were running in parallel. Two tickets tripping over the same hole is the
# clearest evidence there is that a witness the gate does not report is not a
# witness (CLAUDE.md, non-negotiable #2).
run_app_check .build/debug/Array --tool-detail-check
# A burst of tool events: the capture's refreshes stay under 4 ms of main-thread
# time per frame during and after it, and hold exactly the store's records.
run_app_check .build/debug/Array --tool-detail-refresh-perf-check
# A burst of finished turns: transcript saves stay under 4 ms of main-thread time
# per frame during and after it, and save exactly the supervisor's document.
run_app_check .build/debug/Array --transcript-save-perf-check
# 2,300 agents: finished agents no view follows release their decoded
# transcripts, reopen with the same transcript, and keep history across a turn.
run_app_check .build/debug/Array --transcript-retention-check
# Directory-aware Markdown: a real title-bar mouse click reaches Preview/Edit;
# unsaved preview, explicit atomic save, clean reload, and conflict overwrite are witnessed.
run_app_check .build/debug/Array --file-markdown-preview-check
run_app_check .build/debug/Array --editor-web-bridge-check
run_app_check .build/debug/Array --file-initial-load-check
run_app_check .build/debug/Array --file-image-check
run_app_check .build/debug/Array --file-tile-zoom-check
run_app_check .build/debug/Array --file-data-grid-check
run_app_check .build/debug/Array --file-formats-scene-check
run_app_check .build/debug/Array --file-surface-routing-check
run_app_check .build/debug/Array --editor-navigation-check
# A transcript file link resolves against its source checkout/zone, canonicalizes
# to one tile, preserves line reveal, and records/draws multiple referring agents.
run_app_check .build/debug/Array --agent-local-file-link-check
# .plans/15: one AppKit view per semantic block is ruinous for a big file — 546 KB
# of Markdown built 12,000 TextKit stacks, 1.39 GB resident, and the process died.
# Preview is budgeted and says where it stopped, and a relayout re-measures nothing.
run_app_check .build/debug/Array --file-markdown-perf-check
# Markdown preview with only the rows its clip shows attached (dev switch
# markdownVisibleRows): pixels, scrolling, selection/copy and accessibility
# against the switch-off document. Off-screen windows.
run_app_check .build/debug/Array --markdown-visible-rows-check
# A paired mouse flips macOS to legacy scrollers mid-run. The scroller must not
# take width from the text, or every Markdown tile re-measures on the main thread.
run_app_check .build/debug/Array --file-markdown-scroller-check
# Standing performance budgets (docs/internals/performance-budgets.md). The pan
# leg gates: a camera pan must cost no bounds write, no tile-model write and no
# text re-measurement, over a canvas of large Markdown tiles. The zoom leg is
# KNOWN-RED on purpose — its number is published every run so the gap stays
# visible while the camera still resizes tile views.
run_app_check .build/debug/Array --perf-budget-check --scenario canvas.pan
# The fractional-pan leg gates the float-tolerance trap: AppKit keeps the
# bounds/frame SCALE and recomputes bounds from it, so at any zoom != 1 an
# exact "skip unchanged writes" compare reads 420 back as 420.00000000000006
# and rewrites every tile's bounds on every step — worse than no guard at all.
# The zoom-1 pan leg above is structurally blind to that defect; this leg pans
# the same fixture at zoom 0.35 and must stay at zero bounds writes.
run_app_check .build/debug/Array --perf-budget-check --scenario canvas.fractional-pan
# The camera COMPLEXITY witness, KNOWN-RED on purpose and for the same
# architectural reason as the zoom leg: it sweeps installed tiles 16→128 with the
# visible count held fixed, and today every installed tile takes a frame write on
# every camera step, so the work grows with tiles the user cannot see. It goes
# green with the retained world plane (.plans/22 Slice 3), which is also when both
# it and --perf-budget-zoom-check leave MATRIX_KNOWN_RED.
run_app_check .build/debug/Array --perf-budget-camera-slope-check
# The STREAMING axis of the scalability contract, KNOWN-RED on purpose and for
# the same shape of reason as the camera legs: the cost driver is history length,
# so a fixture that never varies it can sit green while a delta is linear in the
# conversation. apply(document:patch:) receives a real AgentDocumentPatch naming
# the changed nodes and then calls flatten(document) anyway, walking every entry
# and every block — measured at 10,000 nodes and 36 ms for ONE revised tail row
# on a 10,000-row transcript, while the same run reports it invalidated exactly
# 1 top-level row. The locality is already known and thrown away. Goes green with
# .plans/22 Slice 4, which is also when it leaves MATRIX_KNOWN_RED.
run_app_check .build/debug/Array --perf-budget-transcript-delta-check
# WHY a zoom lays out every tile when a pan lays out none. Both gestures move the
# same single ancestor through the same setViewport funnel, so the difference had
# to be isolated rather than assumed — and the standing hypothesis, that AppKit
# treats the plane's bounds-SIZE change as a resize and propagates needsLayout,
# turned out to be wrong. Measured: bounds-origin 0 passes, bounds-SIZE 0 passes,
# the whole production camera path minus the zoom branch 0 passes, the production
# ZOOM 696 over 60 steps on 12 tiles. The cost is entirely refreshZoomDependentChrome,
# which is our own per-tile-per-step call, not the camera mechanism. KNOWN-RED
# against that product target until the chrome floor stops moving every step.
run_app_check .build/debug/Array --canvas-zoom-invalidation-probe-check
# A zoom step moves the device-pixel grid, and AppKit retiled every scroll view
# to re-snap its clip view to it: 128 code-block retiles per step in the motion
# workload's four visible Markdown tiles, each reflowing its document. They wait
# for the settle now. Off-screen window, production camera driver entry.
run_app_check .build/debug/Array --canvas-zoom-step-cost-check
# Zoom pixel snapping re-rounds widths by a device pixel; at far zoom that passed
# the fixed re-wrap guard and measured every Markdown row again mid-gesture.
run_app_check .build/debug/Array --zoom-reflow-check
# The same scene with the Markdown visible-rows switch on and off, six
# interleaved pairs: switch on must repaint fewer layers every pair, at most half
# the Markdown text views, and never remount a row during a zoom. ms reported only.
run_app_check .build/debug/Array --markdown-visible-rows-zoom-cost-check
# A tile far-parked while its Markdown is scrolled or resized must come back with
# every row the clip shows attached.
run_app_check .build/debug/Array --markdown-park-wake-check
# AppKit makes every text view outside a clip view observe EVERY view's frame
# changes; a visible-rows document's unattached rows made one unrelated frame
# change cost 423 µs instead of 2.5 in the motion scene.
run_app_check .build/debug/Array --markdown-frame-observer-check
# The Slice 2 contract (.plans/22): N input events inside one display interval
# cause a bounded number of camera commits and preserve the final desired
# viewport. The control condition drives 6 direct setViewport calls and must
# count 6 applies (the counter cannot go blind); the driven condition sends 6
# precise scroll events through the REAL scrollWheel handler with the driver's
# clock frozen and must land at most 2 (leading-edge apply + one coalesced
# flush). Before CanvasCameraDriver, the driven condition measured 6.
run_app_check .build/debug/Array --canvas-camera-coalesce-check
run_app_check .build/debug/Array --canvas-native-pacing-check
# The pinch glide's mechanics, on deterministic time: a flick above the engage
# threshold glides and terminates on its own; a deliberate stop stays dead; a
# new pinch or an EXTERNAL viewport write (navigation snap, pointer drag)
# cancels the glide; the zoom clamp stops it in ~2 steps where decay alone
# would take ~45; and pan input COMPOSES with a live glide in ONE commit —
# the property whose absence was the zoom→pan transition lag.
run_app_check .build/debug/Array --canvas-zoom-momentum-check
# The gesture TRANSITION, which every pure-gesture scenario is blind to — the
# complaint that reframed the zoom program ("it lags when zooming when you
# start panning") lived at the seam. Four windows on the canvas.pan/zoom
# fixture: the pan window after a zoom handoff must inherit ZERO chrome
# redraws and ZERO layout passes, and a strict interleave must add exactly
# zero work over the same zoom sequence run pure. Own leg name so a
# transition regression can be known-red without dragging the gating pan
# legs with it.
# Zoom's O(1)-in-tiles contract: installed 16 -> 128 with visible pinned at 12,
# work slopes must be exactly zero. KNOWN-RED on durationSlope only — the AppKit
# traversal residual documented in MATRIX_KNOWN_RED above.
# The RASTERIZATION witness. Every other camera leg counts asks (invalidations,
# layout) and never renders — which is how canvas.zoom reported green while a
# real pinch was visibly bad. This pumps window.displayIfNeeded per camera step
# and counts EXECUTED title-bar draws: a pan rasterizes zero chrome, a zoom
# rasterizes chrome only at bucket crossings, and every draw traces to an
# invalidation we chose. Display-dependent, so it defers with the baselines.
if [[ "${CONTINUUM_SKIP_UI_BASELINES:-0}" == "1" ]]; then
  printf '\n==> SKIPPED (display-dependent, CONTINUUM_SKIP_UI_BASELINES=1): --perf-budget-raster-check — needs a WindowServer session to pump real draws.\n'
else
  run_app_check .build/debug/Array --perf-budget-raster-check
fi
# The profiled backing cascade, isolated before the geometry-hold mechanism:
# 10 real managed-agent tiles x 6 turns, ABBA, bounds size stepped once per tick
# versus held for the same display pumps plus one final bake. Both arms call
# CATransaction.flush(); without it the backing/raster work never lands inside
# the synchronous harness. Gating and display-dependent for the same reason as
# canvas.raster; it is NOT a KNOWN-RED product-mechanism leg.
if [[ "${CONTINUUM_SKIP_UI_BASELINES:-0}" == "1" ]]; then
  printf '\n==> SKIPPED (display-dependent, CONTINUUM_SKIP_UI_BASELINES=1): --perf-budget-geometry-hold-probe-check — needs a WindowServer session to commit real managed-agent backing stores.\n'
else
  run_app_check .build/debug/Array --perf-budget-geometry-hold-probe-check
fi

# The Shape A camera witness (.plans/34 I15). Three arms over ONE real
# managed-agent fixture at 5/15/25/50 tiles, every step a real production
# CanvasCameraDriver commit: deep native tiles, flat layer-hosting surface hosts at
# the same installed count, and surface hosts culled to the viewport's presentation
# set. Array-owned CPU and the CATransaction flush are reported as SEPARATE stages,
# because the flush can block on the render server and folding the two together
# reports compositor synchronisation as if it were Array cost — which is what made
# the first version of this leg look over budget while Array's own camera work was
# 0.07 ms. Display-dependent for the same reason as canvas.raster and
# geometry-hold-probe; gating, not KNOWN-RED. Published in
# docs/internals/performance-budgets.md. Takes ~90s: it bakes one distinct real
# surface per host, so it is a memory event as well as a CPU one.
if [[ "${CONTINUUM_SKIP_UI_BASELINES:-0}" == "1" ]]; then
  printf '\n==> SKIPPED (display-dependent, CONTINUUM_SKIP_UI_BASELINES=1): --perf-budget-surface-host-slope-check — needs a WindowServer session to bake real agent bodies and commit surface backing stores.\n'
else
  run_app_check .build/debug/Array --perf-budget-surface-host-slope-check
fi
# The production counterpart to surface-host-slope: does surface residency hold its
# promises in the REAL canvas, driver and tile views? Its subject is not speed but
# the requirement speed has to survive — that a user cannot tell. It gates the
# producer's pixel fidelity against a native bake of the same body at the same
# instant (mean channel difference 0.000; TILE_SURFACE_HALF_SCALE=1 is the negative
# witness that drives it to 1.156 and fails), that a surface less sharp than the
# screen needs is REFUSED rather than shown, that a click during the settle window
# reaches the real body, that streaming survives a park, that the flag being off
# changes nothing, and that nothing is stranded when tiles or projects leave. The
# gesture-start transition cost is PUBLISHED, not gated: it killed the
# surfaced-in-motion-only policy (.plans/36) and there is no regression left in it
# to catch. Display-dependent for the same reason as the leg above.
if [[ "${CONTINUUM_SKIP_UI_BASELINES:-0}" == "1" ]]; then
  printf '\n==> SKIPPED (display-dependent, CONTINUUM_SKIP_UI_BASELINES=1): --tile-surface-residency-check — needs a WindowServer session to bake real agent bodies and compare surfaced pixels.\n'
else
  run_app_check .build/debug/Array --tile-surface-residency-check
fi
# The live gesture log names the first and the worst frame of every gesture and
# what each paid for (a hit-test promotion, a far-parked return, text measures, a
# zone install). Percentiles never move for one slow frame, and one slow frame is
# what Dylan reported. Not display-dependent: far parking bakes nothing.
run_app_check .build/debug/Array --gesture-telemetry-check
# Streaming ingest (.plans/84 motion benchmark): the supervisor's transcript copy
# re-parses an open message at its own low rate and keeps every chunk. A streamed
# phase change refreshes the tile status, and steady text schedules nothing.
run_app_check .build/debug/Array --streaming-ingest-check
# While the camera moves, an off-screen agent's tool steps never flush its held
# backlog, and nothing is lost or reordered. Off-screen window.
run_app_check .build/debug/Array --gesture-defer-tools-check
# A hidden agent's turn that ends mid-pan: the same transcript, status and saved
# archive as without the hold, and the turn end replays only the last few events.
run_app_check .build/debug/Array --gesture-replay-parity-check
# The one-view CoreText transcript behind ARRAY_TRANSCRIPT_RENDERER=canvas, driven
# through a real agent tile: a delta re-lays out only its block, tail follow,
# selection + Cmd-C, link click, and a redraw at 2x/4x zoom with no layout.
run_app_check .build/debug/Array --transcript-canvas-check
# Long synthetic history: actual canvas append, update, and scroll drawing. A
# private archive may be supplied explicitly for local performance investigation.
run_app_check .build/debug/Array --long-transcript-performance-check
# Pixels outside the transcript remain unchanged while prose, code and cards
# scroll across either edge (screen composite, or offline production drawing).
run_app_check .build/debug/Array --transcript-viewport-clipping-check
run_app_check .build/debug/Array --agent-tile-chrome-consolidation-check
# The resting agent tile behind the same switch: its chrome detached and drawn by
# one view, at most 6 views at rest, resting and live window-server pictures equal
# within 0.03% of pixels, and presses on the drawn composer, picker, ⋯ and × reach
# the real controls through NSApp.sendEvent. Also: a pan sliding tiles under a still
# pointer wakes none until the settle wakes the one under it; wake/rest at any zoom
# leaves every transcript line where it was; unchanged streamed chunks redraw nothing.
run_app_check .build/debug/Array --tile-chrome-canvas-check
# The correctness oracle for the incremental row index, and the reason the cheap
# path is allowed to exist. transcript.delta measures what a delta COSTS and is
# structurally blind to a fast path that is cheap and WRONG — every count budget
# in it passes if the wrong row is rebuilt. This drives the real
# apply(document:patch:) funnel through local and structural mutations and, after
# each one, asserts the live index is indistinguishable from a from-scratch walk.
# It also asserts WHICH path ran, so the day the fast path declines everything the
# oracle fails instead of passing perfectly with the feature gone.
run_app_check .build/debug/Array --transcript-delta-index-oracle-check
# The camera's correctness oracle, recorded BEFORE the retained world plane so it
# can mean something afterwards: two independent mechanisms — the model
# (CanvasEngine over world rects) and the installed view geometry (front-to-back,
# through AppKit's own conversion) — must name the same tile at every point of a
# pan/zoom sweep, and paint order must follow the model's z-order. This is the
# gate that catches a plane whose transform is subtly wrong while the model stays
# right. GREEN today and must stay green.
run_app_check .build/debug/Array --canvas-camera-hit-oracle-check
run_app_check .build/debug/Array --workspace-profile-check
run_app_check .build/debug/Array --add-zone-check
run_app_check .build/debug/Array --browser-lru-budget-check
run_app_check .build/debug/Array --browser-click-recency-check
run_app_check .build/debug/Array --language-server-release-check
run_app_check .build/debug/Array --zone-tier-transition-check
run_app_check .build/debug/Array --spawn-placement-check
run_app_check .build/debug/Array --spawn-framing-check
run_app_check .build/debug/Array --spawn-live-framing-check
run_app_check .build/debug/Array --focus-mode-check
run_app_check .build/debug/Array --spawn-rate-limit-check
run_app_check .build/debug/Array --file-tree-boot-persistence-check
run_app_check .build/debug/Array --persistence-crash-safe-check
run_app_check .build/debug/Array --ticket-queue-tile-check
run_app_check .build/debug/Array --conductor-queue-tile-check
run_app_check .build/debug/Array --agent-input-check
# Plan 110 (agent characters), slice 3: 100 sprites for 10 s cause no layout or
# draw, install one animation per plan change, share one atlas per character, and
# show the parser's exact pixels in unflipped and flipped hosts.
run_app_check .build/debug/Array --character-sprite-check
# Plan 110, slice 4: characters on the real sidebar, light and dark: placement
# beside the mark, hover fade, recycled cells, scroll layouts on = off, occlusion.
run_app_check .build/debug/Array --sidebar-character-check
# Plan 110, slice 5: the agent tile header, driven by supervisor events: slot at
# every chrome scale, title clear of the pill, far park / out of window hold still,
# and a ⌘-scroll zoom through the window costs the bar nothing extra.
run_app_check .build/debug/Array --tile-character-check
# Floating agent bubble: rendering, working state, camera cost and production drag parity.
run_app_check .build/debug/Array --tile-agent-bubble-check
run_app_check .build/debug/Array --tile-agent-bubble-drag-check
# Tile icon styles and size: every style opaque, Minimal holds the provider mark,
# the size setting changes the on-screen side at 30/80/125%, the rim light attaches
# only while working, Orb art stays unwarped, icons off draw nothing.
run_app_check .build/debug/Array --tile-agent-icon-styles-check
# Plan 110: other agents'' characters in a lead's drawn transcript: each child's
# chip in that child's pose, a sender's card, a Task row, off-viewport slots own
# no sprite, and off restores today's icons at the same chip height.
run_app_check .build/debug/Array --transcript-character-check
# Plan 110 › size: Small / Medium / Large through the setting's notification:
# tile bar 28/36/54 at 100% (today's zoom floor on top), sidebar row +0/8/20 pt,
# the character at whole device pixels per art pixel and centred with the mark,
# title, pill, ⋯ and ×, a note unchanged, Small byte-identical to today.
run_app_check .build/debug/Array --character-size-check
# Plan 110 › lead: a lead with helpers draws lead art in its row and header, its
# helpers draw distinct characters in delegation order (stable over a restore), a
# manual pick wins, a lone agent keeps its hash, a set with no lead art falls back.
# The mounted composer footer repaints its helper avatars when Settings changes packs.
run_app_check .build/debug/Array --lead-character-check
# Plan 110 › Duckherd themes as they ship: a set shaped like the shared Bleach set
# (16 helpers, scale 4, trimmed lead frames up to 111 rows, shift, a level by
# index, voices) imports through Settings and draws its lead and helpers in the
# sidebar and header at Small, Medium and Large.
run_app_check .build/debug/Array --duckherd-theme-check
# Plan 110, slice 6: Settings › Appearance › Agent characters: import copies one
# file, a bad file shows its problems and imports nothing, discovery uses a fixture
# home only, and the preview grid renders in both appearances (still under RM).
run_app_check .build/debug/Array --character-settings-check
# Plan 110 › found themes: "Found on this Mac" through the real Settings rows,
# light and dark: each file's title, characters and plugin, Import / Imported /
# Update by content hash, one row per byte-identical file, an invalid file's
# reason in place of its at-rest preview; Import and Update pressed in the view.
run_app_check .build/debug/Array --found-character-themes-check
# Character sounds (MAC-10…MAC-13): a set's voices import within caps (bad audio
# left out with a reason); through the supervisor's delivery each moment plays one
# sound from the set's clip or the bundled Duckherd sound into a recording sink;
# toggle off, master off and hidden characters are silent; an alert sound wins.
run_app_check .build/debug/Array --character-sounds-check
# Plan 110: agent-made sets in the themes folder reach the row and the tile header
# live (new, edited, half-written, removed), and the validator binary's verdicts.
run_app_check .build/debug/Array --character-themes-live-check
# Plan 118: 1,025 roster icons import as an index; the sidebar draws a character
# off-main. Settings and the tile picker search and scroll every icon with bounded
# live rows and decoded art. The tile's picker persists a filtered selection.
run_app_check .build/debug/Array --character-roster-check
# Any-size sets: a 1,025-character roster loads as an index (0 decoded), N agents
# decode N characters off the main thread, Duckherd JSON keeps the reference corpus
# verdicts with no helper count cap.
run_leg .build/debug/ContinuumRevivedCoreChecks --agent-character-roster-check
run_leg .build/debug/ContinuumRevivedCoreChecks --agent-character-theme-check
# Plan 110, slice 8: characters on vs off at 80 agent tiles + 60 sidebar rows,
# idle / pan / zoom through window dispatch: equal bar and card layout and draw
# counts, no sprite install during gestures (times printed, not gated).
run_app_check .build/debug/Array --character-perf-check
run_app_check .build/debug/Array --diff-tile-check
run_app_check .build/debug/Array --diff-review-off-main-check
run_app_check .build/debug/Array --attention-notification-check
run_app_check .build/debug/Array --file-tree-hardening-check
run_app_check .build/debug/Array --viewport-sanitize-check
run_app_check .build/debug/Array --project-lock-check
run_app_check .build/debug/Array --project-root-resolution-check
run_app_check .build/debug/Array --project-picker-resolution-check
run_app_check .build/debug/Array --fresh-install-check
run_app_check .build/debug/Array --checks-never-take-focus-check
run_app_check .build/debug/Array --child-crash-isolation-check
run_app_check .build/debug/Array --sidebar-push-coalescing-check
run_app_check .build/debug/Array --topology-migration-check
run_app_check .build/debug/Array --terminal-tmux-persistence-check
# A terminal spawn whose tmux never answers (a server held on a consent
# prompt) must not freeze the app; uses a stand-in tmux, never a real server.
run_app_check .build/debug/Array --terminal-tmux-unresponsive-check
# No tmux server is started while its config cannot be read (an unanswered
# consent prompt); the waiting terminals say why and Retry brings them back.
run_app_check .build/debug/Array --terminal-tmux-config-gate-check
run_app_check .build/debug/Array --terminal-tmux-no-mirror-check
run_app_check .build/debug/Array --new-tile-cwd-check
run_app_check .build/debug/Array --terminal-tmux-delete-lifecycle-check
run_app_check .build/debug/Array --terminal-tmux-ambient-workspace-check
run_app_check .build/debug/Array --session-observer-check
run_app_check .build/debug/Array --terminal-tmux-observer-check
run_app_check .build/debug/Array --terminal-tmux-observer-wiring-check
# These render a real terminal/Ghostty surface and time out in a headless
# sandbox ("waiting for initial real terminal surface"; --session-resume-check
# ticks ghostty_app_tick until real output appears and times out identically
# when the display is asleep/locked — proven at base commit edf2486 with no
# ticket code in the tree, 2026-07-02). Set
# CONTINUUM_SKIP_SURFACE_CHECKS=1 to skip them (they belong to the supervised
# visual gate — run the full matrix on a GUI host to cover them). Not fake-green:
# they are deferred to where they can actually run, and the skip is printed loudly.
if [[ "${CONTINUUM_SKIP_SURFACE_CHECKS:-0}" == "1" ]]; then
  printf '\n==> SKIPPED (headless, CONTINUUM_SKIP_SURFACE_CHECKS=1): --terminal-tmux-live-integration-check, --terminal-theme-fidelity-check, --terminal-snapshot-tier-check, --terminal-fills-tile-check, --session-resume-check, --terminal-process-exit-event-check, --terminal-clipboard-check, --terminal-focus-grab-check, --terminal-cmd-w-check, --terminal-default-readability-check, --terminal-zoom-pan-stability-check — surface-rendering checks deferred to the supervised GUI matrix pass.\n'
else
  run_app_check .build/debug/Array --terminal-tmux-live-integration-check
  run_app_check .build/debug/Array --terminal-theme-fidelity-check
  run_app_check .build/debug/Array --terminal-snapshot-tier-check
  run_app_check .build/debug/Array --terminal-fills-tile-check
  run_app_check .build/debug/Array --terminal-process-exit-event-check
  run_app_check .build/debug/Array --session-resume-check
  run_app_check .build/debug/Array --terminal-clipboard-check
  run_app_check .build/debug/Array --terminal-focus-grab-check
  run_app_check .build/debug/Array --terminal-cmd-w-check
  # A default shell spawns at 80 columns, in view; zoom and pan keep its grid.
  run_app_check .build/debug/Array --terminal-default-readability-check
  run_app_check .build/debug/Array --terminal-zoom-pan-stability-check
fi
run_app_check .build/debug/Array --stray-window-audit-check
run_app_check .build/debug/Array --update-channel-check
if [[ "$FAST" -eq 0 ]]; then
  # `run_leg`, not `run`: a red bundle probe used to abort the whole script under
  # `set -e`, so `matrix_report` never ran. A real 216-leg run therefore printed
  # NO summary at all — no leg count, no KNOWN-RED tally, no failure list — and
  # the two legs after this one never executed. That is the "matrix halts hide
  # legs" hazard, which classify-and-continue already fixed everywhere else.
  # The bundle probe is a leg like any other: it must be REPORTED, not fatal.
  run_leg scripts/check-app-bundle.sh --configuration debug --bundle "$MATRIX_RESULTS/Array.app"
else
  printf '\n==> skipping scripts/check-app-bundle.sh --configuration debug (--fast)\n'
fi
run_leg scripts/check-root-docs.sh
run_leg git diff --check

run_app_check .build/debug/Array --board-comments-check

# Offline app checks that no script ran, so they guarded nothing.
# Canvas, notes and sidebar.
run_app_check .build/debug/Array --canvas-undo-check
run_app_check .build/debug/Array --zone-framing-readability-check
run_app_check .build/debug/Array --note-click-focus-check
run_app_check .build/debug/Array --sidebar-row-grammar-check
run_app_check .build/debug/Array --sidebar-click-cost-check
# Responsiveness: the stall log, idle frames, released and parked tiles.
run_app_check .build/debug/Array --hitch-log-check
run_app_check .build/debug/Array --idle-frames-check
run_app_check .build/debug/Array --transcript-dormancy-check
run_app_check .build/debug/Array --far-park-backing-check
run_app_check .build/debug/Array --tile-chrome-return-check
run_app_check .build/debug/Array --zoom-chrome-sync-check
# Agent runtime: ledger, scans, outbox, spawn limit, compaction, images, lead plan.
run_app_check .build/debug/Array --ledger-batch-check
run_app_check .build/debug/Array --ledger-recover-check
run_app_check .build/debug/Array --rollout-scan-check
run_app_check .build/debug/Array --subscription-scan-check
run_app_check .build/debug/Array --outbox-drain-cost-check
run_app_check .build/debug/Array --agent-spawn-limit-check
run_app_check .build/debug/Array --compaction-stall-check
run_app_check .build/debug/Array --image-supervisor-check
run_app_check .build/debug/Array --lead-plan-popover-check
# Browser tiles: tab model, restore, one live web view, credential and inspector rules.
run_app_check .build/debug/Array --browser-tab-model-schema-check
run_app_check .build/debug/Array --browser-tab-restore-check
run_app_check .build/debug/Array --browser-tab-ui-single-live-check
run_app_check .build/debug/Array --browser-credential-guardrails-check
run_app_check .build/debug/Array --browser-inspection-policy-check

matrix_finish_jobs

if [[ "$FAST" -eq 1 ]]; then
  matrix_report "Fast matrix"
else
  matrix_report "Matrix"
fi

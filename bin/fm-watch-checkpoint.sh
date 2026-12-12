#!/usr/bin/env bash
# Run one bounded foreground watcher checkpoint for harnesses that should not
# rely on background-task completion to wake the model.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SECONDS_ARG=${FM_CODEX_WATCH_CHECKPOINT:-180}
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

usage() {
  cat <<'EOF'
Usage: fm-watch-checkpoint.sh [--seconds <n>]

Run bin/fm-watch.sh in the foreground for a bounded checkpoint.
On an actionable watcher wake, pass through the watcher output and exit 0.
On a quiet checkpoint, print "checkpoint: no actionable wake within <n>s" and exit 124.
Cancellation retires the owned watcher and returns 128 plus the signal number.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --seconds)
      [ "$#" -gt 1 ] || { echo "error: --seconds requires a value" >&2; exit 2; }
      SECONDS_ARG=$2
      shift 2
      ;;
    --seconds=*)
      SECONDS_ARG=${1#--seconds=}
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "$SECONDS_ARG" in
  ''|*[!0-9]*) echo "error: --seconds must be a positive integer" >&2; exit 2 ;;
  0) echo "error: --seconds must be greater than zero" >&2; exit 2 ;;
esac

OUT=$(mktemp "${TMPDIR:-/tmp}/fm-watch-checkpoint.out.XXXXXX") || exit 1
ERR=$(mktemp "${TMPDIR:-/tmp}/fm-watch-checkpoint.err.XXXXXX") || {
  rm -f "$OUT"
  exit 1
}
COMMAND_STATUS=$(mktemp "${TMPDIR:-/tmp}/fm-watch-checkpoint.status.XXXXXX") || {
  rm -f "$OUT" "$ERR"
  exit 1
}
trap 'rm -f "$OUT" "$ERR" "$COMMAND_STATUS"' EXIT

CHECKPOINT_PID=
CANCEL_RC=
checkpoint_retire() {
  [ -n "$CHECKPOINT_PID" ] || return 0
  # timeout can return as soon as its direct shell dies on TERM, leaving a
  # resistant descendant behind before its own kill-after timer ever fires.
  if kill -0 -- "-$CHECKPOINT_PID" 2>/dev/null; then
    # Deadline/cancellation already sent a terminating signal. Sending another
    # TERM can interrupt the watcher's EXIT cleanup before it releases its lock.
    if [ -z "$CANCEL_RC" ] && [ "${RC:-0}" -ne 124 ]; then
      kill -TERM -- "-$CHECKPOINT_PID" 2>/dev/null || true
    fi
    sleep 1
    kill -KILL -- "-$CHECKPOINT_PID" 2>/dev/null || true
  fi
  wait "$CHECKPOINT_PID" 2>/dev/null || true
  CHECKPOINT_PID=
}

checkpoint_cancel() {
  local signal=$1 status=$2
  CANCEL_RC=${CANCEL_RC:-$status}
  # Before the fork, keep caught dispositions so the child cannot inherit an
  # ignored TERM. Once its PID is known, repeated signals must not break wait.
  if [ -n "$CHECKPOINT_PID" ]; then
    trap '' HUP INT TERM
    kill -"$signal" "$CHECKPOINT_PID" 2>/dev/null || true
  fi
}
# shellcheck disable=SC2329 # Invoked by the EXIT trap.
checkpoint_cleanup() {
  local status=$?
  checkpoint_retire
  rm -f "$OUT" "$ERR" "$COMMAND_STATUS"
  exit "${CANCEL_RC:-$status}"
}
trap checkpoint_cleanup EXIT
trap 'checkpoint_cancel HUP 129' HUP
trap 'checkpoint_cancel INT 130' INT
trap 'checkpoint_cancel TERM 143' TERM

TIMEOUT_RUNNER=
if command -v timeout >/dev/null 2>&1; then
  TIMEOUT_RUNNER=timeout
elif command -v gtimeout >/dev/null 2>&1; then
  TIMEOUT_RUNNER=gtimeout
fi

run_checkpoint() {
  if [ -z "$TIMEOUT_RUNNER" ]; then
    fm_exec_perl_timeout "$SECONDS_ARG" "$SCRIPT_DIR/fm-watch.sh"
  fi
  # Record the command result to distinguish its own signal death from GNU
  # timeout killing its entire group (137) after the deadline plus grace.
  # shellcheck disable=SC2016 # The child shell expands these variables.
  exec "$TIMEOUT_RUNNER" -k 1 "$SECONDS_ARG" bash -c '
    status_file=$1
    shift
    "$@"
    rc=$?
    printf "%s\n" "$rc" > "$status_file"
    exit "$rc"
  ' _ "$COMMAND_STATUS" "$SCRIPT_DIR/fm-watch.sh"
}

# Keep the supervisor as a direct child with an owned group and a retained PID.
# Asynchronous wait lets Bash handle cancellation immediately, rather than
# deferring its trap until a foreground external command eventually returns.
set -m
run_checkpoint >"$OUT" 2>"$ERR" &
CHECKPOINT_PID=$!
set +m
# A signal can arrive between the fork and recording its PID.
[ -z "$CANCEL_RC" ] || checkpoint_cancel TERM "$CANCEL_RC"
RC=0
wait "$CHECKPOINT_PID" 2>/dev/null || RC=$?
if [ -n "$CANCEL_RC" ]; then
  checkpoint_retire
  exit "$CANCEL_RC"
fi
checkpoint_retire
CHECKPOINT_PID=
trap - HUP INT TERM
if [ -n "$TIMEOUT_RUNNER" ] && [ "$RC" -eq 137 ] && [ ! -s "$COMMAND_STATUS" ]; then
  RC=124
fi

if { [ "$RC" -eq 0 ] || [ "$RC" -eq 124 ]; } && grep -E '^(signal:|stale:|check:|context:|heartbeat($|:))' "$OUT" >/dev/null 2>&1; then
  cat "$OUT"
  [ ! -s "$ERR" ] || cat "$ERR" >&2
  exit 0
fi

if grep -E '^watcher: already running' "$OUT" "$ERR" >/dev/null 2>&1; then
  [ ! -s "$OUT" ] || cat "$OUT"
  [ ! -s "$ERR" ] || cat "$ERR" >&2
  echo "checkpoint: watcher is already running outside this foreground checkpoint" >&2
  exit 1
fi

if [ "$RC" -eq 124 ]; then
  printf 'checkpoint: no actionable wake within %ss\n' "$SECONDS_ARG"
  exit 124
fi

[ ! -s "$OUT" ] || cat "$OUT"
[ ! -s "$ERR" ] || cat "$ERR" >&2
exit "$RC"

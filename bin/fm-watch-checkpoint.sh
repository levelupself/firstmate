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
COMMAND_STATUS="$OUT.status"
trap 'rm -f "$OUT" "$ERR" "$COMMAND_STATUS"' EXIT

CHECKPOINT_PID=
CANCEL_RC=
checkpoint_retire() {
  [ -n "$CHECKPOINT_PID" ] || return 0
  # timeout can return as soon as its direct shell dies on TERM, leaving a
  # resistant descendant behind before its own kill-after timer ever fires.
  if kill -0 -- "-$CHECKPOINT_PID" 2>/dev/null; then
    kill -TERM -- "-$CHECKPOINT_PID" 2>/dev/null || true
    perl -e 'select undef, undef, undef, 0.2'
    kill -KILL -- "-$CHECKPOINT_PID" 2>/dev/null || true
  fi
  wait "$CHECKPOINT_PID" 2>/dev/null || true
}

checkpoint_cancel() {
  local signal=$1 status=$2
  CANCEL_RC=$status
  # Repeated cancellation must not interrupt retirement or the final wait.
  trap '' HUP INT TERM
  [ -z "$CHECKPOINT_PID" ] || kill -"$signal" "$CHECKPOINT_PID" 2>/dev/null || true
}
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
[ -z "$CANCEL_RC" ] || kill -TERM "$CHECKPOINT_PID" 2>/dev/null || true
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

if grep -E '^(signal:|stale:|check:|context:|heartbeat($|:))' "$OUT" >/dev/null 2>&1; then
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

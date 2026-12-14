#!/usr/bin/env bash
# Behavior tests for per-task GOTMPDIR support (fm-gotmp).
#
# fm-spawn allocates and records an owned root with nested gotmp/. Cleanup
# validates that ownership and preserves ambiguous legacy resources.
#
# These tests exercise fm-teardown directly as a subprocess against a fake FM_HOME/FM_ROOT
# built so the real script resolves into it, with stub helper scripts.
# The isolated fm-spawn subprocess in fm-kimi-harness.test.sh covers temp-root creation,
# metadata publication, and the pane environment export.
set -u

# This suite does not source tests/lib.sh, so exempt its teardown subprocess from
# the gate-lifecycle refusal (bin/fm-gate-refuse-lib.sh) the way lib.sh does for
# the rest of the suite: the no-mistakes gate runs this suite from a gate worktree,
# which the guard would otherwise refuse.
export FM_GATE_REFUSE_BYPASS=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEARDOWN="$ROOT/bin/fm-teardown.sh"
# shellcheck source=bin/fm-task-tmp-lib.sh
. "$ROOT/bin/fm-task-tmp-lib.sh"
TEMP_CHILD=

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

pass() {
  printf 'ok - %s\n' "$1"
}

TMP_ROOT=

cleanup() {
  if [ -n "$TEMP_CHILD" ]; then
    kill "$TEMP_CHILD" 2>/dev/null || true
    wait "$TEMP_CHILD" 2>/dev/null || true
  fi
  if [ -n "${TMP_ROOT:-}" ]; then
    rm -rf "$TMP_ROOT"
  fi
}
trap cleanup EXIT

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-gotmp-tests.XXXXXX")

# These filesystem cases must never touch a real terminal endpoint.
mkdir -p "$TMP_ROOT/terminal-bin"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP_ROOT/terminal-bin/tmux"
chmod +x "$TMP_ROOT/terminal-bin/tmux"
export PATH="$TMP_ROOT/terminal-bin:$PATH"

# Build a fake FM_HOME/FM_ROOT so the real fm-teardown.sh (symlinked in) resolves
# state and helper scripts inside it. Stub the helper scripts fm-teardown calls so no
# live tmux/treehouse/fleet state is touched. A nonexistent worktree path makes both
# `if [ -d "$WT" ]` guards skip, so teardown runs straight to the cleanup + state rm.
make_fake_root() {
  local id=$1 tasktmp=$2
  local fake="$TMP_ROOT/$id"
  mkdir -p "$fake/bin/backends" "$fake/state"
  # Symlink the REAL teardown so the test exercises actual code, not a copy.
  ln -s "$TEARDOWN" "$fake/bin/fm-teardown.sh"
  # fm-backend.sh + its tmux adapter: symlink the REAL files (teardown sources
  # fm-backend.sh unconditionally, and dispatches the kill call through the
  # tmux adapter; both are unchanged by this suite's fixture, just newly
  # required siblings since the P1 backend extraction).
  ln -s "$ROOT/bin/fm-backend.sh" "$fake/bin/fm-backend.sh"
  ln -s "$ROOT/bin/fm-process-lib.sh" "$fake/bin/fm-process-lib.sh"
  ln -s "$ROOT/bin/backends/tmux.sh" "$fake/bin/backends/tmux.sh"
  ln -s "$ROOT/bin/fm-tmux-lib.sh" "$fake/bin/fm-tmux-lib.sh"
  ln -s "$ROOT/bin/fm-composer-lib.sh" "$fake/bin/fm-composer-lib.sh"
  ln -s "$ROOT/bin/fm-nm-run-lib.sh" "$fake/bin/fm-nm-run-lib.sh"
  # Teardown sources the shared return-prune and footprint helpers at startup.
  ln -s "$ROOT/bin/fm-build-output-lib.sh" "$fake/bin/fm-build-output-lib.sh"
  ln -s "$ROOT/bin/fm-pool-footprint-lib.sh" "$fake/bin/fm-pool-footprint-lib.sh"
  # fm-lock-lib.sh: teardown sources it for the shared lock-staleness proof.
  ln -s "$ROOT/bin/fm-lock-lib.sh" "$fake/bin/fm-lock-lib.sh"
  # Lifecycle serialization, status presentation retirement, and shared adapter
  # ownership are sourced by teardown.
  ln -s "$ROOT/bin/fm-control-lib.sh" "$fake/bin/fm-control-lib.sh"
  ln -s "$ROOT/bin/fm-classify-lib.sh" "$fake/bin/fm-classify-lib.sh"
  ln -s "$ROOT/bin/fm-wake-lib.sh" "$fake/bin/fm-wake-lib.sh"
  ln -s "$ROOT/bin/fm-supervision-marker-lib.sh" "$fake/bin/fm-supervision-marker-lib.sh"
  # fm-gate-refuse-lib.sh: teardown sources it before any fleet mutation.
  ln -s "$ROOT/bin/fm-gate-refuse-lib.sh" "$fake/bin/fm-gate-refuse-lib.sh"
  # fm-pr-lib.sh: teardown uses its canonical task-ID validator for poll cleanup.
  ln -s "$ROOT/bin/fm-pr-lib.sh" "$fake/bin/fm-pr-lib.sh"
  ln -s "$ROOT/bin/fm-backlog-integrity.sh" "$fake/bin/fm-backlog-integrity.sh"
  ln -s "$ROOT/bin/fm-backlog-tsv.sh" "$fake/bin/fm-backlog-tsv.sh"
  # fm-public-followup-lib.sh (and the fm-x-lib.sh it sources): teardown sources
  # it for the relay-activation gate on the promised-public-reply check. Neither
  # does anything in this fixture, which has no .env, but both are real siblings
  # teardown now requires.
  ln -s "$ROOT/bin/fm-public-followup-lib.sh" "$fake/bin/fm-public-followup-lib.sh"
  ln -s "$ROOT/bin/fm-x-lib.sh" "$fake/bin/fm-x-lib.sh"
  ln -s "$ROOT/bin/fm-task-tmp-lib.sh" "$fake/bin/fm-task-tmp-lib.sh"
  ln -s "$ROOT/bin/fm-task-meta-lock-lib.sh" "$fake/bin/fm-task-meta-lock-lib.sh"
  ln -s "$ROOT/bin/fm-secondmate-registry-lib.sh" "$fake/bin/fm-secondmate-registry-lib.sh"
  ln -s "$ROOT/bin/fm-secondmate-parent-lib.sh" "$fake/bin/fm-secondmate-parent-lib.sh"
  # Effort capture is a required teardown lifecycle producer. Stub its public
  # command here because this fixture intentionally owns no durable data store.
  cat > "$fake/bin/fm-effort-store.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-effort-store.sh"
  # fm-guard.sh: stub (teardown calls it with `|| true`).
  cat > "$fake/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-guard.sh"
  # fm-fleet-sync.sh: stub (called for non-scout/non-local-only teardowns).
  cat > "$fake/bin/fm-fleet-sync.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-fleet-sync.sh"
  # fm-tasks-axi-lib.sh: stub (teardown sources it). Report no backend so
  # backlog_refresh_reminder takes the plain-message path; no tasks-axi here.
  cat > "$fake/bin/fm-tasks-axi-lib.sh" <<'SH'
fm_tasks_axi_backend_available() { return 1; }
SH
  # Meta with a nonexistent worktree so the dirty/treehouse blocks skip.
  cat > "$fake/state/$id.meta" <<META
window=fakeses:fm-$id
worktree=$TMP_ROOT/nonexistent-worktree-$id
project=$TMP_ROOT/nonexistent-project-$id
harness=claude
kind=ship
mode=no-mistakes
yolo=off
tasktmp=$tasktmp
META
  mkdir -p "$fake/data"
  cat > "$fake/data/backlog.md" <<BACKLOG
# Backlog

## In flight
- **$id** - Test fixture work (repo: fixture) (kind: ship)

## Queued

## Done
BACKLOG
  printf '%s' "$fake"
}

# --- fm-teardown side (real subprocess) ---

test_teardown_removes_tasktmp_dir() {
  local id=td-rm-z2
  local task_tmp fake
  fake=$(make_fake_root "$id" "")
  TMPDIR="$TMP_ROOT" fm_task_tmp_create "$fake" "$fake/state" "$id" || fail "fixture allocation failed"
  task_tmp=$TASK_TMP
  sed '/^tasktmp=/d' "$fake/state/$id.meta" > "$fake/state/new-meta"
  mv "$fake/state/new-meta" "$fake/state/$id.meta"
  printf 'tasktmp=%s\ntasktmp_owner=%s\n' "$task_tmp" "$TASK_TMP_OWNER" >> "$fake/state/$id.meta"
  printf 'leftover\n' > "$task_tmp/gotmp/build-artifact"
  # Sanity: dir + contents exist before teardown.
  [ -d "$task_tmp/gotmp" ] || fail "precondition: gotmp missing before teardown"
  # Run the REAL teardown against the fake root.
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 \
    || fail "teardown exited non-zero with a valid tasktmp"
  [ ! -e "$task_tmp" ] \
    || fail "teardown did not remove the tasktmp dir ($task_tmp still exists)"
  pass "fm-teardown removes the dir pointed to by tasktmp= in meta"
}

test_teardown_skips_gracefully_without_tasktmp() {
  # Backward compat: a meta from a pre-fix task has no tasktmp= line. Teardown must
  # not error and must not remove anything.
  local id=td-absent-z3
  local fake="$TMP_ROOT/$id-root"
  mkdir -p "$fake/bin/backends" "$fake/state"
  ln -s "$TEARDOWN" "$fake/bin/fm-teardown.sh"
  ln -s "$ROOT/bin/fm-backend.sh" "$fake/bin/fm-backend.sh"
  ln -s "$ROOT/bin/fm-process-lib.sh" "$fake/bin/fm-process-lib.sh"
  ln -s "$ROOT/bin/backends/tmux.sh" "$fake/bin/backends/tmux.sh"
  ln -s "$ROOT/bin/fm-tmux-lib.sh" "$fake/bin/fm-tmux-lib.sh"
  ln -s "$ROOT/bin/fm-composer-lib.sh" "$fake/bin/fm-composer-lib.sh"
  ln -s "$ROOT/bin/fm-nm-run-lib.sh" "$fake/bin/fm-nm-run-lib.sh"
  # Teardown sources the shared return-prune and footprint helpers at startup.
  ln -s "$ROOT/bin/fm-build-output-lib.sh" "$fake/bin/fm-build-output-lib.sh"
  ln -s "$ROOT/bin/fm-pool-footprint-lib.sh" "$fake/bin/fm-pool-footprint-lib.sh"
  ln -s "$ROOT/bin/fm-lock-lib.sh" "$fake/bin/fm-lock-lib.sh"
  ln -s "$ROOT/bin/fm-control-lib.sh" "$fake/bin/fm-control-lib.sh"
  ln -s "$ROOT/bin/fm-classify-lib.sh" "$fake/bin/fm-classify-lib.sh"
  ln -s "$ROOT/bin/fm-wake-lib.sh" "$fake/bin/fm-wake-lib.sh"
  ln -s "$ROOT/bin/fm-supervision-marker-lib.sh" "$fake/bin/fm-supervision-marker-lib.sh"
  # fm-gate-refuse-lib.sh: teardown sources it before any fleet mutation.
  ln -s "$ROOT/bin/fm-gate-refuse-lib.sh" "$fake/bin/fm-gate-refuse-lib.sh"
  # fm-pr-lib.sh: teardown uses its canonical task-ID validator for poll cleanup.
  ln -s "$ROOT/bin/fm-pr-lib.sh" "$fake/bin/fm-pr-lib.sh"
  ln -s "$ROOT/bin/fm-backlog-integrity.sh" "$fake/bin/fm-backlog-integrity.sh"
  ln -s "$ROOT/bin/fm-backlog-tsv.sh" "$fake/bin/fm-backlog-tsv.sh"
  # fm-public-followup-lib.sh (and the fm-x-lib.sh it sources): teardown sources
  # it for the relay-activation gate on the promised-public-reply check. Neither
  # does anything in this fixture, which has no .env, but both are real siblings
  # teardown now requires.
  ln -s "$ROOT/bin/fm-public-followup-lib.sh" "$fake/bin/fm-public-followup-lib.sh"
  ln -s "$ROOT/bin/fm-x-lib.sh" "$fake/bin/fm-x-lib.sh"
  ln -s "$ROOT/bin/fm-task-tmp-lib.sh" "$fake/bin/fm-task-tmp-lib.sh"
  ln -s "$ROOT/bin/fm-task-meta-lock-lib.sh" "$fake/bin/fm-task-meta-lock-lib.sh"
  ln -s "$ROOT/bin/fm-secondmate-registry-lib.sh" "$fake/bin/fm-secondmate-registry-lib.sh"
  ln -s "$ROOT/bin/fm-secondmate-parent-lib.sh" "$fake/bin/fm-secondmate-parent-lib.sh"
  cat > "$fake/bin/fm-effort-store.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-effort-store.sh"
  cat > "$fake/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-guard.sh"
  cat > "$fake/bin/fm-fleet-sync.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-fleet-sync.sh"
  cat > "$fake/bin/fm-tasks-axi-lib.sh" <<'SH'
fm_tasks_axi_backend_available() { return 1; }
SH
  # No tasktmp= line at all.
  cat > "$fake/state/$id.meta" <<META
window=fakeses:fm-$id
worktree=$TMP_ROOT/nonexistent-wt-$id
project=$TMP_ROOT/nonexistent-proj-$id
harness=claude
kind=ship
mode=no-mistakes
yolo=off
META
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 \
    || fail "teardown exited non-zero when tasktmp= was absent"
  pass "fm-teardown skips gracefully when tasktmp= is absent (backward compat)"
}

test_teardown_skips_gracefully_when_dir_missing() {
  # tasktmp= points to a path that does not exist. Teardown must not error.
  local id=td-missing-z4
  local task_tmp="$TMP_ROOT/never-created-fm-$id"
  # Intentionally do NOT create $task_tmp.
  [ ! -e "$task_tmp" ] || fail "precondition: task_tmp should not exist yet"
  local fake
  fake=$(make_fake_root "$id" "$task_tmp")
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 \
    || fail "teardown exited non-zero when tasktmp dir was missing"
  [ ! -e "$task_tmp" ] || fail "teardown created/left the tasktmp dir unexpectedly"
  pass "fm-teardown skips gracefully when tasktmp= points to a nonexistent dir"
}

test_teardown_preserves_legacy_unowned_root() {
  local id=td-legacy-shared task_tmp="$TMP_ROOT/legacy-root" fake
  mkdir -p "$task_tmp/gotmp"
  printf 'other home\n' > "$task_tmp/gotmp/sentinel"
  fake=$(make_fake_root "$id" "$task_tmp")
  ( cd "$task_tmp" && exec sleep 300 ) &
  TEMP_CHILD=$!
  sleep 0.2
  kill -0 "$TEMP_CHILD" 2>/dev/null || fail "legacy fixture child did not start"
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" > "$TMP_ROOT/legacy.log" 2>&1 \
    || fail "teardown should retire a legacy record while preserving its ambiguous root"
  [ -f "$task_tmp/gotmp/sentinel" ] || fail "teardown deleted an unowned legacy temporary root"
  kill -0 "$TEMP_CHILD" 2>/dev/null || fail "teardown reaped a process under an unowned legacy root"
  kill "$TEMP_CHILD" 2>/dev/null || true
  wait "$TEMP_CHILD" 2>/dev/null || true
  TEMP_CHILD=
  pass "teardown preserves legacy temporary roots without ownership evidence"
}

test_teardown_refuses_wrong_or_symlinked_owner() {
  local variant id fake task_tmp owner rc
  for variant in token marker root marker-link home task state missing-owner; do
    id="td-owner-$variant"
    fake=$(make_fake_root "$id" "")
    TMPDIR="$TMP_ROOT" fm_task_tmp_create "$fake" "$fake/state" "$id" || fail "fixture allocation failed"
    task_tmp=$TASK_TMP
    owner=$TASK_TMP_OWNER
    printf 'preserve\n' > "$task_tmp/sentinel"
    case "$variant" in
      token) owner=00000000000000000000000000000000 ;;
      marker) printf 'wrong\n' > "$task_tmp/.fm-task-owner" ;;
      root) mv "$task_tmp" "$task_tmp-real"; ln -s "$task_tmp-real" "$task_tmp" ;;
      marker-link) mv "$task_tmp/.fm-task-owner" "$task_tmp/marker-real"; ln -s marker-real "$task_tmp/.fm-task-owner" ;;
      home) sed "s|^home=.*|home=$TMP_ROOT/another-home|" "$task_tmp/.fm-task-owner" > "$task_tmp/new-marker"; mv "$task_tmp/new-marker" "$task_tmp/.fm-task-owner" ;;
      task) sed 's/^id=.*/id=other-task/' "$task_tmp/.fm-task-owner" > "$task_tmp/new-marker"; mv "$task_tmp/new-marker" "$task_tmp/.fm-task-owner" ;;
      state) sed "s|^state=.*|state=$TMP_ROOT/other-state|" "$task_tmp/.fm-task-owner" > "$task_tmp/new-marker"; mv "$task_tmp/new-marker" "$task_tmp/.fm-task-owner" ;;
      missing-owner) rm "$task_tmp/.fm-task-owner" ;;
    esac
    sed '/^tasktmp=/d' "$fake/state/$id.meta" > "$fake/state/new-meta"
    mv "$fake/state/new-meta" "$fake/state/$id.meta"
    printf 'tasktmp=%s\ntasktmp_owner=%s\n' "$task_tmp" "$owner" >> "$fake/state/$id.meta"
    rc=0
    FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" > "$TMP_ROOT/$variant.log" 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || fail "cleanup accepted $variant ownership mismatch"
    [ -f "$fake/state/$id.meta" ] || fail "ownership refusal lost the task record"
    [ -f "$task_tmp/sentinel" ] || fail "ownership refusal deleted the root"
  done
  pass "cleanup refuses mismatched home/state/task/token/marker and symlinked allocations"
}

test_teardown_refuses_wrong_or_symlinked_owner

test_teardown_preserves_legacy_unowned_root

test_teardown_removes_tasktmp_dir
test_teardown_skips_gracefully_without_tasktmp
test_teardown_skips_gracefully_when_dir_missing

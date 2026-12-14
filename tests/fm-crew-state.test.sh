#!/usr/bin/env bash
# Behavior tests for bin/fm-crew-state.sh - the deterministic crew-current-state
# helper.
#
# The status file (state/<id>.status) is a best-effort append-only EVENT LOG, so
# `tail -1` of it reports the last event, not the current state. fm-crew-state
# reads the AUTHORITATIVE source (a matching no-mistakes run-step, else the
# semantic busy-state contract) and reconciles the possibly-stale log against it. These
# cases pin every branch of that logic, hermetically, over real throwaway git
# repos with a fake `no-mistakes` (run-step source) and a fake `tmux` (pane
# source):
#   (a) active run-step is authoritative                          -> run-step
#   (b) needs-decision/blocked log + resumed run = SUPERSEDED     -> run-step
#   (c) genuine parked run + needs-decision log = NOT superseded  -> run-step
#   (d) terminal run-step (passed/failed) is authoritative        -> run-step
#   (e) cross-branch attribution: this branch's own run found via list lookup
#   (f) no run + semantic busy                                    -> pane
#   (g) no run + semantic idle falls to the status-log verb       -> status-log
#   (h) dead pane: no run -> unknown/none; with a run -> run-step (not the shell)
#   (i) kind=scout skips the run lookup                           -> pane/status-log
#   (j) torn-down worktree / missing meta                         -> unknown/none
#   (k) crew_is_provably_working end-to-end over the REAL helper (not a canned
#       fake fm-crew-state.sh verdict): cross-branch attribution via the runs
#       list -> absorbed; genuinely no run anywhere + idle pane -> surfaced.
#       This is the direct regression pair for the 2026-07-02 herdr incident,
#       proving the watcher's own absorb-only-when-provably-working predicate
#       benefits from the fix in both directions.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-classify-lib.sh"
# shellcheck source=bin/fm-supervision-marker-lib.sh
. "$ROOT/bin/fm-supervision-marker-lib.sh"

CREW_STATE="$ROOT/bin/fm-crew-state.sh"
TMP_ROOT=$(fm_test_tmproot fm-crew-state)
fm_git_identity fmtest fmtest@example.invalid

# A real git repo checked out on <branch>, so the helper's branch attribution
# (git symbolic-ref) resolves like it would for a live crew worktree.
make_repo_on_branch() {  # <dir> <branch>
  local dir=$1 branch=$2
  mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" commit -q --allow-empty -m init
  git -C "$dir" checkout -q -b "$branch"
  # Real worktree HEAD for run head-binding (fixtures read FM_FAKE_RUN_HEAD).
  FM_FAKE_RUN_HEAD=$(git -C "$dir" rev-parse HEAD)
  export FM_FAKE_RUN_HEAD
}

# A fakebin with a fake `no-mistakes` (serves the env-driven run output) and a
# fake `tmux` (serves a busy or idle pane). The fake no-mistakes mirrors the real
# command surface the helper uses: `axi status`, `axi status --run <id>` (the
# `axi` surface - no runs-listing subcommand exists under it, verified against
# the real CLI), and the actual top-level run-listing command, `no-mistakes
# runs --limit N`, which is plain text - no run id, no quoting - serving
# FM_FAKE_RUNS_LIST verbatim.
make_fakebin() {  # <dir> -> echoes fakebin path
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/no-mistakes" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  axi)
    shift
    case "${1:-}" in
      status)
        shift
        if [ "${1:-}" = --run ]; then printf '%s\n' "${FM_FAKE_AXI_STATUS_RUN:-}"
        else printf '%s\n' "${FM_FAKE_AXI_STATUS:-}"; fi ;;
      logs)
        printf '%s\n' "${FM_FAKE_CI_LOGS:-}" ;;
    esac
    ;;
  runs)
    printf '%s\n' "${FM_FAKE_RUNS_LIST:-}" ;;
esac
exit 0
SH
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  list-windows)
    # The agent-liveness classifier (bin/backends/tmux.sh) trusts a window's
    # foreground command only after the session inventory names it.
    [ "${FM_FAKE_TMUX_MISSING:-0}" = 1 ] && exit 1
    [ -z "${FM_FAKE_TMUX_WINDOWS:-}" ] || printf '%s\n' "$FM_FAKE_TMUX_WINDOWS" ;;
  display-message)
    [ "${FM_FAKE_TMUX_MISSING:-0}" = 1 ] && exit 1
    case "$*" in
      *pane_current_command*) printf '%s\n' "${FM_FAKE_TMUX_CURRENT_COMMAND:-zsh}" ;;
      *pane_tty*) exit 1 ;;
      *) printf '%%1\n' ;;
    esac ;;
  capture-pane)
    [ "${FM_FAKE_TMUX_MISSING:-0}" = 1 ] && exit 1
    if [ "${FM_FAKE_BUSY:-0}" = 1 ]; then printf 'work in progress\n%s\n' "${FM_FAKE_BUSY_TEXT:-esc to interrupt}"
    else printf 'all quiet\n> \n'; fi ;;
esac
exit 0
SH
  cat > "$fb/herdr" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  status)
    [ "${2:-}" = --json ] && {
      printf '{"client":{"version":"0.7.1","protocol":14},"server":{"running":true}}\n'
      exit 0
    } ;;
  server)
    exit 0 ;;
  pane)
    case "${2:-}" in
      read)
        [ "${FM_FAKE_HERDR_MISSING:-0}" = 1 ] && exit 1
        if [ "${FM_FAKE_HERDR_BUSY:-0}" = 1 ]; then printf 'work in progress\nesc to interrupt\n'
        else printf 'all quiet\n> \n'; fi
        exit 0 ;;
    esac ;;
  agent)
    case "${2:-}" in
      get)
        [ -n "${FM_FAKE_HERDR_AGENT_STATUS:-}" ] || exit 1
        printf '{"result":{"agent":{"agent_status":"%s"}}}\n' "$FM_FAKE_HERDR_AGENT_STATUS"
        exit 0 ;;
    esac ;;
esac
exit 0
SH
  chmod +x "$fb/no-mistakes" "$fb/tmux" "$fb/herdr"
  printf '%s\n' "$fb"
}

make_no_timeout_toolbin() {  # <dir> -> echoes toolbin path
  local dir=$1 tb="$1/notimeoutbin" tool real
  mkdir -p "$tb"
  for tool in bash git grep sed head cut tail dirname perl; do
    real=$(command -v "$tool" || true)
    [ -n "$real" ] || fail "missing tool for no-timeout path: $tool"
    ln -s "$real" "$tb/$tool"
  done
  printf '%s\n' "$tb"
}

# Run the helper for one case dir. FM_FAKE_* env (run output, busy flag) are read
# from the caller's environment by the fakes above.
# A fake `no-mistakes` that hangs until fm-crew-state's timeout bound kills it.
# It blocks instead of spinning a core, and expires on its own after
# FM_FAKE_NM_HANG_SECS: the bound runs it in a separate process group, so an
# aborted helper would otherwise orphan it for good. It records its PID
# (FM_FAKE_NM_PIDS) for the leak check and marks <pids-file>.expired when it
# expires rather than being killed.
write_hanging_nm() {  # <fakebin>
  cat > "$1/no-mistakes" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_NM_CALLS:-/dev/null}"
printf '%s\n' "$$" >> "${FM_FAKE_NM_PIDS:-/dev/null}"
read -r -t "${FM_FAKE_NM_HANG_SECS:-5}" <> <(:)
[ -z "${FM_FAKE_NM_PIDS:-}" ] || : > "$FM_FAKE_NM_PIDS.expired"
SH
  chmod +x "$1/no-mistakes"
}

# Fail if any fake recorded in <pids-file> is still alive after <secs>; a
# survivor is reaped by its recorded PID so a failing run never leaks it.
assert_no_fake_survives() {  # <pids-file> <secs> <label>
  local pids_file=$1 secs=$2 label=$3 pid tries survivors=
  [ -s "$pids_file" ] || fail "$label: fake no-mistakes never recorded a PID"
  while IFS= read -r pid; do
    tries=$((secs * 10))
    while kill -0 "$pid" 2>/dev/null && [ "$tries" -gt 0 ]; do
      sleep 0.1
      tries=$((tries - 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL "$pid" 2>/dev/null || true
      survivors="$survivors $pid"
    fi
  done < "$pids_file"
  [ -z "$survivors" ] || fail "$label: fake no-mistakes outlived the test (pid$survivors)"
}

run_crew_state() {  # <case-dir> <id>
  PATH="$1/fakebin:$PATH" FM_STATE_OVERRIDE="$1/state" "$CREW_STATE" "$2"
}

new_case() {  # <name> -> echoes case dir with an empty state/
  local d="$TMP_ROOT/$1"
  mkdir -p "$d/state"
  printf '%s\n' "$d"
}

arm_idle_record() {  # <state-dir> <id>
  local state=$1 id=$2 gen
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" "$id")
  "$ROOT/bin/fm-busy-event.sh" apply "$state" "$id" idle --gen "$gen" \
    --source claude-hook --event stop
}

# Clear the fake-driver vars and (re-)mark them exported, so the per-test plain
# assignments below stay exported into the fakes without an `export VAR=$(...)`
# command-substitution assignment (SC2155).
reset_fakes() {
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_AXI_STATUS_RUN=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=0
  FM_FAKE_BUSY_TEXT=
  FM_FAKE_TMUX_MISSING=0
  FM_FAKE_HERDR_BUSY=0
  FM_FAKE_HERDR_MISSING=0
  FM_FAKE_HERDR_AGENT_STATUS=""
  FM_FAKE_CI_LOGS=""
  FM_FAKE_TMUX_WINDOWS=""
  FM_FAKE_TMUX_CURRENT_COMMAND=""
  export FM_FAKE_AXI_STATUS FM_FAKE_AXI_STATUS_RUN FM_FAKE_RUNS_LIST FM_FAKE_BUSY FM_FAKE_BUSY_TEXT FM_FAKE_TMUX_MISSING
  export FM_FAKE_HERDR_BUSY FM_FAKE_HERDR_MISSING FM_FAKE_HERDR_AGENT_STATUS FM_FAKE_CI_LOGS
  export FM_FAKE_TMUX_WINDOWS FM_FAKE_TMUX_CURRENT_COMMAND
}

# --- run-object fixtures (TOON, as `no-mistakes axi status` emits) -----------

run_running() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: running
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: ""
  findings: none
  steps[2]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,running,0,0
EOF
}

run_fixing() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: fixing
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: ""
  findings: none
EOF
}

run_pipeline_owned_fixing() {  # <branch> <submitted-head> <current-head>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: fixing
  head: "$3"
  pr: ""
  findings: none
  branch_sync:
    state: pipeline_owned
    local:
      head: "$2"
      clean: true
    pipeline:
      submitted_head: "$2"
      current_head: "$3"
  steps[2]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,fixing,1,0
EOF
}

# The shape `no-mistakes axi status` actually publishes: `branch_sync:` is a
# SIBLING of `run:` at indent 0, emitted after the step tables, with `state:`
# and `pipeline:` at +2 and `submitted_head:` at +4. `pr_state:` and
# `local.head:` are the real neighbours that shadow the keys being read, and the
# run's own head is abbreviated. Owner binding must hold against this shape, not
# only against the run-nested fixtures above.
run_pipeline_owned_published_shape() {  # <branch> <submitted-head> <current-head>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: fixing
  head: $3
  pr: ""
  findings: none
steps[2]{step,status,findings,duration_ms}:
  intent,completed,0,0
  review,fixing,1,0
active_steps[1]{step,status}:
  review,fixing
branch_sync:
  pr_state: none
  safety: safe
  state: pipeline_owned
  local:
    head: $2
    clean: true
  pipeline:
    submitted_head: $2
    current_head: $3
  next_action: none
EOF
}

run_top_level_ci() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: ci
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: "https://github.com/o/r/pull/2"
  findings: none
EOF
}

run_parked() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: awaiting_approval
  awaiting_agent: parked 2m10s
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: ""
  findings[2]{id,severity,file,line,action,description}:
    r1,warning,a.go,,auto-fix,ignored error
    r2,error,b.go,,ask-user,changes product behavior
gate: review
EOF
}

run_parked_scalar_gate_running() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: running
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: ""
  findings[1]{id,severity,file,line,action,description}:
    r1,error,b.go,,ask-user,changes product behavior
gate: review
EOF
}

run_parked_in_gate_block() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: running
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: ""
  findings[1]{id,severity,file,line,action,description}:
    r1,error,b.go,,ask-user,changes product behavior
gate:
  step: review
  status: fix_review
steps[3]{step,status,findings,duration_ms}:
  intent,completed,0,0
  review,fix_review,1,0
  test,pending,0,0
EOF
}

run_passed() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: completed
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: "https://github.com/o/r/pull/1"
  findings: none
outcome: passed
EOF
}

run_failed() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: completed
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: ""
  findings: none
outcome: failed
EOF
}

run_ci_monitoring() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: running
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: "https://github.com/o/r/pull/2"
  findings: none
  steps[4]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,completed,0,0
    push,completed,0,0
    ci,running,0,0
EOF
}

run_fixing_ci_running() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: fixing
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: "https://github.com/o/r/pull/2"
  findings: none
  steps[4]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,completed,0,0
    push,completed,0,0
    ci,running,0,0
EOF
}

run_ci_fixing() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: fixing
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: "https://github.com/o/r/pull/2"
  findings: none
  steps[4]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,completed,0,0
    push,completed,0,0
    ci,fixing,0,0
EOF
}

# ---------------------------------------------------------------------------
# (a) active run-step is authoritative
test_active_run_is_authoritative() {
  reset_fakes
  local d; d=$(new_case active)
  make_repo_on_branch "$d/wt" fm/feat-a
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-a.meta" "window=fm:fm-feat-a" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running fm/feat-a)"
  local out; out=$(run_crew_state "$d" feat-a)
  assert_contains "$out" "state: working" "active run -> working"
  assert_contains "$out" "source: run-step" "active run -> run-step source"
  assert_contains "$out" "validating (running)" "active run reports the step"
  pass "active run-step is authoritative"
}

# (b) needs-decision log + a resumed (running/fixing) run = SUPERSEDED
test_stale_needs_decision_superseded() {
  reset_fakes
  local d; d=$(new_case superseded)
  make_repo_on_branch "$d/wt" fm/feat-b
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-b.meta" "window=fm:fm-feat-b" "worktree=$d/wt" "kind=ship"
  printf 'working: started\nneeds-decision: pick A or B\n' > "$d/state/feat-b.status"
  FM_FAKE_AXI_STATUS="$(run_fixing fm/feat-b)"
  local out; out=$(run_crew_state "$d" feat-b)
  assert_contains "$out" "state: working" "resumed run -> working despite needs-decision log"
  assert_contains "$out" "source: run-step" "resumed run -> run-step source"
  assert_contains "$out" "superseded" "stale needs-decision log flagged superseded"
  pass "stale needs-decision over active run is superseded"
}

# blocked log + a resumed run is also superseded
test_stale_blocked_superseded() {
  reset_fakes
  local d; d=$(new_case superseded-blocked)
  make_repo_on_branch "$d/wt" fm/feat-bb
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-bb.meta" "window=fm:fm-feat-bb" "worktree=$d/wt" "kind=ship"
  printf 'blocked: waiting on review answer\n' > "$d/state/feat-bb.status"
  FM_FAKE_AXI_STATUS="$(run_running fm/feat-bb)"
  local out; out=$(run_crew_state "$d" feat-bb)
  assert_contains "$out" "state: working" "resumed run -> working despite blocked log"
  assert_contains "$out" "superseded" "stale blocked log flagged superseded"
  pass "stale blocked over active run is superseded"
}

# (c) genuine parked run + needs-decision log AGREE -> parked, NOT superseded
test_genuine_parked_not_superseded() {
  reset_fakes
  local d; d=$(new_case parked)
  make_repo_on_branch "$d/wt" fm/feat-c
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-c.meta" "window=fm:fm-feat-c" "worktree=$d/wt" "kind=ship"
  printf 'needs-decision: review gate\n' > "$d/state/feat-c.status"
  FM_FAKE_AXI_STATUS="$(run_parked fm/feat-c)"
  local out; out=$(run_crew_state "$d" feat-c)
  assert_contains "$out" "state: parked" "genuine parked run -> parked"
  assert_contains "$out" "source: run-step" "parked -> run-step source"
  assert_contains "$out" "2 finding(s)" "parked includes gate finding count"
  assert_contains "$out" "ask-user" "parked surfaces ask-user finding"
  assert_not_contains "$out" "superseded" "agreeing parked+needs-decision not flagged stale"
  pass "genuine parked run is not flagged superseded"
}

test_scalar_gate_parked_not_superseded() {
  reset_fakes
  local d; d=$(new_case parked-scalar-gate)
  make_repo_on_branch "$d/wt" fm/feat-cs
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cs.meta" "window=fm:fm-feat-cs" "worktree=$d/wt" "kind=ship"
  printf 'needs-decision: review gate\n' > "$d/state/feat-cs.status"
  FM_FAKE_AXI_STATUS="$(run_parked_scalar_gate_running fm/feat-cs)"
  local out; out=$(run_crew_state "$d" feat-cs)
  assert_contains "$out" "state: parked" "scalar gate wait -> parked"
  assert_contains "$out" "source: run-step" "scalar gate wait -> run-step source"
  assert_contains "$out" "parked at review" "scalar gate wait names the gate"
  assert_contains "$out" "1 finding(s)" "scalar gate wait includes finding count"
  assert_not_contains "$out" "superseded" "scalar gate wait not flagged stale"
  pass "scalar gate parked run is not flagged superseded"
}

test_gate_block_parked_not_superseded() {
  reset_fakes
  local d; d=$(new_case parked-gate-block)
  make_repo_on_branch "$d/wt" fm/feat-cb
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cb.meta" "window=fm:fm-feat-cb" "worktree=$d/wt" "kind=ship"
  printf 'needs-decision: review gate\n' > "$d/state/feat-cb.status"
  FM_FAKE_AXI_STATUS="$(run_parked_in_gate_block fm/feat-cb)"
  local out; out=$(run_crew_state "$d" feat-cb)
  assert_contains "$out" "state: parked" "gate block wait -> parked"
  assert_contains "$out" "source: run-step" "gate block wait -> run-step source"
  assert_contains "$out" "parked at review" "gate block wait names the gate"
  assert_contains "$out" "1 finding(s)" "gate block wait includes finding count"
  assert_not_contains "$out" "superseded" "gate block wait not flagged stale"
  pass "gate block parked run is not flagged superseded"
}

test_ci_ready_done_log_beats_monitoring_run() {
  reset_fakes
  local d; d=$(new_case ci-ready)
  make_repo_on_branch "$d/wt" fm/feat-ci
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-ci.meta" "window=fm:fm-feat-ci" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/2 checks green\n' > "$d/state/feat-ci.status"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-ci)"
  local out; out=$(run_crew_state "$d" feat-ci)
  assert_contains "$out" "state: done" "ci-ready status log -> done"
  assert_contains "$out" "source: status-log" "ci-ready state comes from the status log"
  assert_contains "$out" "checks green" "ci-ready detail preserves the report"
  assert_not_contains "$out" "state: working" "ci-ready is not hidden by monitoring run"
  pass "ci-ready status log beats monitoring run"
}

test_ci_ready_done_log_does_not_complete_new_validation() {
  reset_fakes
  local d short step logs out results=
  d=$(new_case ci-ready-new-validation)
  make_repo_on_branch "$d/wt" fm/feat-ci-new
  short=$(git -C "$d/wt" rev-parse --short=7 HEAD)
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-ci-new.meta" "window=fm:fm-feat-ci-new" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/2 checks green\n' > "$d/state/feat-ci-new.status"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-ci-new)"
  out=$(run_crew_state "$d" feat-ci-new)
  assert_contains "$out" "state: done" "prior CI-monitoring run is ready"

  # A distinct validation at the same head must outrank the prior ready event,
  # whether the CI log is empty or contains no recognized readiness marker.
  for step in review test; do
    for logs in '' 'CI log unavailable'; do
      FM_FAKE_AXI_STATUS=$(run_running fm/feat-ci-new | sed "s/01RUN/02RUN/; s/review,running/$step,running/")
      FM_FAKE_CI_LOGS=$logs
      out=$(run_crew_state "$d" feat-ci-new)
      results="${results}full-$step-${logs:-empty}: $out"$'\n'
    done
  done

  # A runs-list row proves activity and code identity, but cannot prove that
  # this run is in CI monitoring. Another branch's CI state cannot supply it.
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/other-crew)"
  FM_FAKE_RUNS_LIST="running    fm/feat-ci-new $short  2026-12-12 12:00"
  FM_FAKE_CI_LOGS='all CI checks passed - still monitoring until merged or closed'
  out=$(run_crew_state "$d" feat-ci-new)
  results="${results}coarse: $out"

  assert_not_contains "$results" "state: done" "prior readiness cannot complete a new non-CI or phase-unknown run"
  for step in review test; do
    for logs in '' 'CI log unavailable'; do
      assert_contains "$results" "full-$step-${logs:-empty}: state: working · source: run-step" \
        "new $step run remains authoritative"
    done
  done
  assert_contains "$results" "coarse: state: working · source: run-step" "coarse running row remains authoritative"
  pass "prior checks-green event cannot complete new validation at the same head"
}

# Regression for the PR #252 incident: the crew's own status log never got a
# "done: ... checks green" line (log_reports_ci_ready above does not apply),
# but the ci step's log tail shows CI is actually green and only waiting on
# merge/close. fm-crew-state must surface this as done, not "validating
# (running)", so a green PR is never silently absorbed as still-in-progress.
test_ci_monitoring_checks_green_surfaces_done() {
  reset_fakes
  local d; d=$(new_case ci-green)
  make_repo_on_branch "$d/wt" fm/feat-cigreen
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cigreen.meta" "window=fm:fm-feat-cigreen" "worktree=$d/wt" "kind=ship"
  # No status-log line at all: the crew never reported its own checks-green line.
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cigreen)"
  FM_FAKE_CI_LOGS=$(cat <<'EOF'
CI checks running, waiting for results...
all CI checks passed - still monitoring until merged or closed
EOF
)
  local out; out=$(run_crew_state "$d" feat-cigreen)
  assert_contains "$out" "state: done" "green ci-monitor run -> done"
  assert_contains "$out" "source: run-step" "green ci-monitor -> run-step source"
  assert_contains "$out" "checks green" "green ci-monitor detail mentions checks green"
  assert_not_contains "$out" "state: working" "green ci-monitor must not read as still validating"
  pass "ci-monitoring run with checks already green surfaces done"
}

test_top_level_ci_checks_green_surfaces_done() {
  reset_fakes
  local d; d=$(new_case top-level-ci-green)
  make_repo_on_branch "$d/wt" fm/feat-topcigreen
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-topcigreen.meta" "window=fm:fm-feat-topcigreen" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_top_level_ci fm/feat-topcigreen)"
  FM_FAKE_CI_LOGS="all CI checks passed - still monitoring until merged or closed"
  local out; out=$(run_crew_state "$d" feat-topcigreen)
  assert_contains "$out" "state: done" "top-level ci with green log -> done"
  assert_contains "$out" "source: run-step" "top-level ci green -> run-step source"
  assert_contains "$out" "checks green" "top-level ci green detail mentions checks green"
  assert_not_contains "$out" "state: working" "top-level ci green must not stay working"
  pass "top-level ci status uses ci log green marker"
}

test_ci_monitoring_no_checks_terminal_surfaces_done() {
  reset_fakes
  local d; d=$(new_case ci-nochecks)
  make_repo_on_branch "$d/wt" fm/feat-cinochecks
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cinochecks.meta" "window=fm:fm-feat-cinochecks" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cinochecks)"
  FM_FAKE_CI_LOGS="no CI checks reported - still monitoring until merged or closed"
  local out; out=$(run_crew_state "$d" feat-cinochecks)
  assert_contains "$out" "state: done" "terminal no-checks ci-monitor run -> done"
  assert_contains "$out" "checks green" "terminal no-checks ci-monitor detail mentions checks green"
  pass "terminal no-checks ci-monitor marker surfaces done"
}

test_ci_monitoring_green_then_rearm_stays_working() {
  reset_fakes
  local d; d=$(new_case ci-green-then-rearm)
  make_repo_on_branch "$d/wt" fm/feat-cirearm
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cirearm.meta" "window=fm:fm-feat-cirearm" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cirearm)"
  FM_FAKE_CI_LOGS=$(cat <<'EOF'
all CI checks passed - still monitoring until merged or closed
base branch advanced (aaaaaaa..bbbbbbb), re-arming CI monitor timeout
EOF
)
  local out; out=$(run_crew_state "$d" feat-cirearm)
  assert_contains "$out" "state: working" "base-advance rearm marker -> working"
  assert_not_contains "$out" "state: done" "base-advance rearm marker must not read as done"
  assert_not_contains "$out" "checks green" "base-advance rearm marker must not read as checks green"
  pass "base-advance rearm after green stays working"
}

test_ci_monitoring_no_checks_yet_stays_working() {
  reset_fakes
  local d; d=$(new_case ci-nochecks-yet)
  make_repo_on_branch "$d/wt" fm/feat-cinochecksyet
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cinochecksyet.meta" "window=fm:fm-feat-cinochecksyet" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cinochecksyet)"
  FM_FAKE_CI_LOGS=$(cat <<'EOF'
no CI checks reported - still monitoring until merged or closed
base branch advanced (aaaaaaa..bbbbbbb), re-arming CI monitor timeout
no CI checks reported yet, waiting for checks to register...
EOF
)
  local out; out=$(run_crew_state "$d" feat-cinochecksyet)
  assert_contains "$out" "state: working" "pending no-checks marker -> working"
  assert_not_contains "$out" "state: done" "pending no-checks marker must not read as done"
  assert_not_contains "$out" "checks green" "pending no-checks marker must not read as checks green"
  pass "pending no-checks ci-monitor marker stays working"
}

test_ci_monitoring_still_waiting_stays_working() {
  reset_fakes
  local d; d=$(new_case ci-waiting)
  make_repo_on_branch "$d/wt" fm/feat-ciwait
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-ciwait.meta" "window=fm:fm-feat-ciwait" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-ciwait)"
  FM_FAKE_CI_LOGS="CI checks running, waiting for results..."
  local out; out=$(run_crew_state "$d" feat-ciwait)
  assert_contains "$out" "state: working" "ci step still red -> working"
  assert_not_contains "$out" "checks green" "no green marker present -> no checks-green detail"
  pass "ci-monitoring run with checks not yet green stays working"
}

# Declared parks can use the bounded pause cadence only with positive evidence
# that the matched run is solely waiting on external CI. Exercise the real
# crew-state helper through the watcher's sourced classification interface.
test_declared_park_external_ci_wait() {
  reset_fakes
  local d out declaration marker key
  key=$(fm_supervision_marker_key fm:fm-parked-ci)
  d=$(new_case parked-ci-wait)
  make_repo_on_branch "$d/wt" fm/parked-ci
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/parked-ci.meta" "window=fm:fm-parked-ci" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/parked-ci)"
  for declaration in 'captain-held: awaiting CI authorization' \
    'captain-held [key=ci]: awaiting CI authorization' 'paused: waiting on external CI'; do
    printf '%s\n' "$declaration" > "$d/state/parked-ci.status"
    for marker in 'no CI checks reported yet, waiting for checks to register...' \
      'CI checks running, waiting for results...'; do
      FM_FAKE_CI_LOGS=$marker
      out=$(run_crew_state "$d" parked-ci)
      assert_contains "$out" 'state: paused' "declared park with external CI wait -> paused"
      assert_contains "$out" 'source: run-step' "external wait is run-step sourced"
      assert_contains "$out" 'waiting on external CI' "external wait detail names CI"
      out=$(PATH="$d/fakebin:$PATH" FM_STATE_OVERRIDE="$d/state" \
        FM_CREW_STATE_BIN="$CREW_STATE" bash -c '
          . "$1"
          pause_state_class fm:fm-parked-ci parked-ci
        ' _ "$ROOT/bin/fm-watch.sh")
      [ "$out" = paused ] || fail "watcher classified a declared external CI wait as $out"
    done
  done

  # Repeated idle observations use pause tracking, clearing the previous wedge
  # ladder. Aging the declaration then produces a bounded recheck, never a wedge.
  printf '143\n' > "$d/state/.wedge-escalations-$key"
  printf '1\n' > "$d/state/.stale-since-$key"
  out=$(PATH="$d/fakebin:$PATH" FM_STATE_OVERRIDE="$d/state" \
    FM_CREW_STATE_BIN="$CREW_STATE" FM_PAUSE_RESURFACE_SECS=240 bash -c '
      . "$1"
      for round in 1 2 3 4; do
        class=$(pause_state_class fm:fm-parked-ci parked-ci)
        [ "$class" = paused ] || exit 1
        handle_paused_stale fm:fm-parked-ci parked-ci "$round"
      done
    ' _ "$ROOT/bin/fm-watch.sh") || fail "CI park did not survive repeated idle observations"
  [ -z "$out" ] || fail "CI park emitted a premature recheck: $out"
  [ -e "$d/state/.paused-$key" ] || fail "CI park did not enter the pause cadence"
  [ ! -e "$d/state/.stale-since-$key" ] || fail "CI park retained the wedge timer"
  [ ! -e "$d/state/.wedge-escalations-$key" ] || fail "CI park retained its wedge escalation count"
  touch -t 200001010000 "$d/state/parked-ci.status"
  out=$(PATH="$d/fakebin:$PATH" FM_STATE_OVERRIDE="$d/state" bash -c '
    . "$1"
    handle_paused_stale fm:fm-parked-ci parked-ci aged
  ' _ "$ROOT/bin/fm-watch.sh")
  assert_contains "$out" 'awaiting external - declared pause' 'aged CI park resurfaces for a bounded recheck'
  assert_not_contains "$out" 'possible wedge' 'CI recheck is not a wedge'
  out=$(PATH="$d/fakebin:$PATH" FM_STATE_OVERRIDE="$d/state" bash -c '
    . "$1"
    handle_paused_stale fm:fm-parked-ci parked-ci same-window
  ' _ "$ROOT/bin/fm-watch.sh")
  [ -z "$out" ] || fail "CI park resurfaced twice inside its recheck window: $out"
  pass "declared external CI waits use the bounded pause cadence without wedge escalations"
}

test_declared_ci_park_does_not_mask_active_work() {
  reset_fakes
  local d out marker step
  d=$(new_case parked-ci-active)
  make_repo_on_branch "$d/wt" fm/parked-ci-active
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/parked-ci-active.meta" "window=fm:fm-parked-ci-active" "worktree=$d/wt" "kind=ship"
  printf 'captain-held: waiting for CI\n' > "$d/state/parked-ci-active.status"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/parked-ci-active)"
  for marker in '' 'CI log unavailable' \
    $'CI checks running, waiting for results...\nissues detected: merge conflict - auto-fixing' \
    $'CI checks running, waiting for results...\nchecks failed' \
    $'CI checks running, waiting for results...\nbase branch advanced (aaaaaaa..bbbbbbb), re-arming CI monitor timeout'; do
    FM_FAKE_CI_LOGS=$marker
    out=$(run_crew_state "$d" parked-ci-active)
    assert_contains "$out" 'state: working' 'ambiguous or failed CI is not an external wait'
  done
  FM_FAKE_CI_LOGS='no CI checks reported yet, waiting for checks to register...'
  for step in running fixing review test rebase-fixing ci-fixing top-fixing; do
    case "$step" in
      running) FM_FAKE_AXI_STATUS="$(run_running fm/parked-ci-active)" ;;
      fixing) FM_FAKE_AXI_STATUS="$(run_fixing fm/parked-ci-active)" ;;
      review|test)
        FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/parked-ci-active)"
        FM_FAKE_AXI_STATUS=${FM_FAKE_AXI_STATUS/review,completed/$step,running} ;;
      rebase-fixing)
        FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/parked-ci-active)"
        FM_FAKE_AXI_STATUS=${FM_FAKE_AXI_STATUS/review,completed/rebase,fixing} ;;
      ci-fixing) FM_FAKE_AXI_STATUS="$(run_ci_fixing fm/parked-ci-active)" ;;
      top-fixing) FM_FAKE_AXI_STATUS="$(run_fixing_ci_running fm/parked-ci-active)" ;;
    esac
    out=$(run_crew_state "$d" parked-ci-active)
    assert_contains "$out" 'state: working' "active $step must outrank a declared CI park"
    out=$(PATH="$d/fakebin:$PATH" FM_STATE_OVERRIDE="$d/state" \
      FM_CREW_STATE_BIN="$CREW_STATE" bash -c '
        . "$1"
        pause_state_class fm:fm-parked-ci-active parked-ci-active
      ' _ "$ROOT/bin/fm-watch.sh")
    [ "$out" = working ] || fail "watcher masked active $step as $out"
  done
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/parked-ci-active)"
  FM_FAKE_CI_LOGS='all CI checks passed - still monitoring until merged or closed'
  out=$(run_crew_state "$d" parked-ci-active)
  assert_contains "$out" 'state: done' 'green CI remains ready despite a declared park'
  pass "declared CI parks do not mask active implementation, uncertain CI, or green results"
}

# A later merge-conflict auto-fix round after an earlier green reading must
# not be masked: the MOST RECENT marker in the log tail wins.
test_ci_monitoring_green_then_new_issue_stays_working() {
  reset_fakes
  local d; d=$(new_case ci-green-then-issue)
  make_repo_on_branch "$d/wt" fm/feat-cirelapse
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cirelapse.meta" "window=fm:fm-feat-cirelapse" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cirelapse)"
  FM_FAKE_CI_LOGS=$(cat <<'EOF'
all CI checks passed - still monitoring until merged or closed
base branch advanced (aaaaaaa..bbbbbbb), re-arming CI monitor timeout
issues detected: merge conflict - auto-fixing (attempt 2/10)...
EOF
)
  local out; out=$(run_crew_state "$d" feat-cirelapse)
  assert_contains "$out" "state: working" "a later relapse marker must win over an earlier green one"
  assert_not_contains "$out" "state: done" "relapsed ci run must not read as done"
  pass "a fresh issue after an earlier green reading is not masked"
}

test_ci_ready_done_log_relapse_stays_working() {
  reset_fakes
  local d; d=$(new_case ci-ready-then-relapse)
  make_repo_on_branch "$d/wt" fm/feat-cireadyrelapse
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cireadyrelapse.meta" "window=fm:fm-feat-cireadyrelapse" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/2 checks green\n' > "$d/state/feat-cireadyrelapse.status"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cireadyrelapse)"
  FM_FAKE_CI_LOGS=$(cat <<'EOF'
all CI checks passed - still monitoring until merged or closed
base branch advanced (aaaaaaa..bbbbbbb), re-arming CI monitor timeout
CI checks running, waiting for results...
EOF
)
  local out; out=$(run_crew_state "$d" feat-cireadyrelapse)
  assert_contains "$out" "state: working" "a stale ready status must not mask a later CI relapse"
  assert_contains "$out" "source: run-step" "relapsed ci run remains run-step sourced"
  assert_not_contains "$out" "state: done" "relapsed ci run with stale done log must not read as done"
  pass "stale checks-green status log does not mask CI relapse"
}

test_ci_fixing_after_green_stays_working() {
  reset_fakes
  local d; d=$(new_case ci-fixing-after-green)
  make_repo_on_branch "$d/wt" fm/feat-cifixing
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cifixing.meta" "window=fm:fm-feat-cifixing" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/2 checks green\n' > "$d/state/feat-cifixing.status"
  FM_FAKE_AXI_STATUS="$(run_ci_fixing fm/feat-cifixing)"
  FM_FAKE_CI_LOGS="all CI checks passed - still monitoring until merged or closed"
  local out; out=$(run_crew_state "$d" feat-cifixing)
  assert_contains "$out" "state: working" "ci fixing step must stay working"
  assert_contains "$out" "source: run-step" "ci fixing remains run-step sourced"
  assert_not_contains "$out" "state: done" "ci fixing must not read as checks-green done"
  pass "ci fixing is not overridden by an earlier green marker"
}

test_top_level_fixing_ci_running_after_green_stays_working() {
  reset_fakes
  local d; d=$(new_case top-level-fixing-ci-running)
  make_repo_on_branch "$d/wt" fm/feat-topfixingci
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-topfixingci.meta" "window=fm:fm-feat-topfixingci" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_fixing_ci_running fm/feat-topfixingci)"
  FM_FAKE_CI_LOGS="all CI checks passed - still monitoring until merged or closed"
  local out; out=$(run_crew_state "$d" feat-topfixingci)
  assert_contains "$out" "state: working" "top-level fixing with ci running must stay working"
  assert_contains "$out" "source: run-step" "top-level fixing with ci running remains run-step sourced"
  assert_contains "$out" "validating (fixing)" "top-level fixing keeps fixing detail"
  assert_not_contains "$out" "state: done" "top-level fixing must not use stale green marker"
  pass "top-level fixing is not overridden by a stale ci running row"
}

test_top_level_fixing_done_log_stays_working() {
  reset_fakes
  local d; d=$(new_case top-level-fixing-done-log)
  make_repo_on_branch "$d/wt" fm/feat-topfixing
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-topfixing.meta" "window=fm:fm-feat-topfixing" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/2 checks green\n' > "$d/state/feat-topfixing.status"
  FM_FAKE_AXI_STATUS="$(run_fixing fm/feat-topfixing)"
  FM_FAKE_CI_LOGS="all CI checks passed - still monitoring until merged or closed"
  local out; out=$(run_crew_state "$d" feat-topfixing)
  assert_contains "$out" "state: working" "top-level fixing must stay working"
  assert_contains "$out" "source: run-step" "top-level fixing remains run-step sourced"
  assert_contains "$out" "validating (fixing)" "top-level fixing keeps fixing detail"
  assert_not_contains "$out" "state: done" "top-level fixing must not read as stale checks-green done"
  pass "top-level fixing is not overridden by a stale done log"
}

# (d) terminal run-step is authoritative
test_terminal_passed() {
  reset_fakes
  local d; d=$(new_case passed)
  make_repo_on_branch "$d/wt" fm/feat-d
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-d.meta" "window=fm:fm-feat-d" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_passed fm/feat-d)"
  local out; out=$(run_crew_state "$d" feat-d)
  assert_contains "$out" "state: done" "passed run -> done"
  assert_contains "$out" "source: run-step" "passed -> run-step source"
  pass "terminal passed run is authoritative"
}

test_terminal_failed() {
  reset_fakes
  local d; d=$(new_case failed)
  make_repo_on_branch "$d/wt" fm/feat-e
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-e.meta" "window=fm:fm-feat-e" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_failed fm/feat-e)"
  local out; out=$(run_crew_state "$d" feat-e)
  assert_contains "$out" "state: failed" "failed run -> failed"
  assert_contains "$out" "source: run-step" "failed -> run-step source"
  pass "terminal failed run is authoritative"
}

# (e) cross-branch attribution: `axi status` returns ANOTHER branch's run (the
# routine case once more than one crew validates the same underlying repo
# concurrently - they share ONE no-mistakes repo registration), so the helper
# falls back to the real top-level `no-mistakes runs` listing to learn whether
# THIS branch has an active run of its own. Regression coverage for the
# 2026-07-02 herdr incident: the old fallback shelled out to `no-mistakes axi`
# (bare) expecting a `runs[N]{...}:` TOON table that the real CLI never emits
# (verified against the installed v1.32.2 - the `axi` surface has no
# runs-listing subcommand at all), so attribution silently failed every time
# the repo-wide answer was not this crew's own branch.
test_cross_branch_attribution_via_runs_list() {
  reset_fakes
  local d short; d=$(new_case crossbranch)
  make_repo_on_branch "$d/wt" fm/feat-f
  short=$(git -C "$d/wt" rev-parse --short=7 HEAD)
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-f.meta" "window=fm:fm-feat-f" "worktree=$d/wt" "kind=ship"
  # The repo-wide active/most-recent run belongs to a different crew's branch.
  FM_FAKE_AXI_STATUS="$(run_running fm/other-crew)"
  # Real `no-mistakes runs` shape: plain text, newest-first, no run id, no
  # quoting - "<status> <branch> <short-sha> <date> [<pr-url>]".
  FM_FAKE_RUNS_LIST="$(cat <<EOF
  running    fm/other-crew aaaaaaa  2026-07-02 22:10
  running    fm/feat-f ${short}  2026-07-02 22:05
EOF
)"
  local out; out=$(run_crew_state "$d" feat-f)
  assert_contains "$out" "state: working" "this branch's own run attributed via the runs list"
  assert_contains "$out" "source: run-step" "runs-list-resolved run -> run-step source"
  pass "cross-branch run is attributed via the real runs list"
}

# The runs list is newest-first; a branch with an OLDER completed run must not
# shadow its own newer active one - the first (topmost) matching row wins.
test_cross_branch_attribution_picks_most_recent_row() {
  reset_fakes
  local d short; d=$(new_case crossbranch-mostrecent)
  make_repo_on_branch "$d/wt" fm/feat-fq
  short=$(git -C "$d/wt" rev-parse --short=7 HEAD)
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-fq.meta" "window=fm:fm-feat-fq" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running fm/other-crew)"
  FM_FAKE_RUNS_LIST="$(cat <<EOF
  running    fm/other-crew aaaaaaa  2026-07-02 22:10
  running    fm/feat-fq ${short}  2026-07-02 21:50
  completed  fm/feat-fq bbbbbbb  2026-07-02 20:00  https://github.com/o/r/pull/1
EOF
)"
  local out; out=$(run_crew_state "$d" feat-fq)
  assert_contains "$out" "state: working" "most recent (running) row wins over an older completed row"
  assert_contains "$out" "source: run-step" "most-recent-row resolution -> run-step source"
  pass "cross-branch attribution picks the branch's most recent row"
}

test_coarse_run_does_not_probe_other_branch_ci_log_for_ready_status() {
  reset_fakes
  local d short; d=$(new_case coarse-ready-other-log)
  make_repo_on_branch "$d/wt" fm/feat-coarseready
  short=$(git -C "$d/wt" rev-parse --short=7 HEAD)
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-coarseready.meta" "window=fm:fm-feat-coarseready" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/4 checks green\n' > "$d/state/feat-coarseready.status"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/other-crew)"
  FM_FAKE_RUNS_LIST="$(cat <<EOF
  running    fm/other-crew aaaaaaa  2026-07-02 22:10
  running    fm/feat-coarseready ${short}  2026-07-02 22:05
EOF
)"
  FM_FAKE_CI_LOGS="CI checks running, waiting for results..."
  local out; out=$(run_crew_state "$d" feat-coarseready)
  assert_contains "$out" "state: working" "coarse running status cannot establish CI monitoring"
  assert_contains "$out" "source: run-step" "coarse running status remains authoritative"
  assert_not_contains "$out" "state: done" "another branch's CI log cannot establish readiness"
  pass "coarse running state is not overridden by old readiness or another branch's ci log"
}

# A different-branch run with NO matching runs-list row must NOT be
# misattributed, and must not be treated as a false "working" verdict either.
test_other_branch_run_ignored() {
  reset_fakes
  local d; d=$(new_case otherbranch)
  make_repo_on_branch "$d/wt" fm/feat-g
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-g.meta" "window=fm:fm-feat-g" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'done: implemented, ready to validate\n' > "$d/state/feat-g.status"
  FM_FAKE_AXI_STATUS="$(run_running fm/some-other)"
  FM_FAKE_RUNS_LIST="$(cat <<'EOF'
  running    fm/some-other aaaaaaa  2026-07-02 22:10
EOF
)"
  FM_FAKE_BUSY=0
  arm_idle_record "$d/state" feat-g
  local out; out=$(run_crew_state "$d" feat-g)
  assert_not_contains "$out" "source: run-step" "another branch's run not misattributed"
  assert_contains "$out" "source: status-log" "no own run -> falls back to status-log"
  assert_contains "$out" "state: done" "falls back to the log verb"
  pass "another branch's run is ignored, falls back"
}

# (f) no run for this crew + a busy pane -> working via pane
test_no_run_busy_pane() {
  reset_fakes
  local d; d=$(new_case busy)
  make_repo_on_branch "$d/wt" fm/feat-h
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-h.meta" "window=fm:fm-feat-h" "worktree=$d/wt" "kind=ship" "harness=claude"
  # No matching run anywhere. The busy verdict comes from the crew's own
  # semantic lifecycle record (bin/fm-busy-lib.sh), not from rendered text.
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=1
  local gen; gen=$("$ROOT/bin/fm-busy-event.sh" arm "$d/state" feat-h)
  "$ROOT/bin/fm-busy-event.sh" apply "$d/state" feat-h busy --gen "$gen" \
    --source claude-hook --event user-prompt-submit
  local out; out=$(run_crew_state "$d" feat-h)
  assert_contains "$out" "state: working" "busy record -> working"
  assert_contains "$out" "source: pane" "busy record -> pane source"
  assert_contains "$out" "claude-hook" "the working verdict names its semantic source"
  pass "no run + a busy semantic record reads working, attributed to its source"
}

# The captain-facing regression for the 2026-08-29 report "every running worker
# reads state unavailable": a live codex crew with an open turn in its own
# rollout log must read WORKING, and one whose rollout cannot be resolved must
# still read unknown with a detail that names why, never a confident state.
test_no_run_codex_rollout_reads_working() {
  reset_fakes
  local d out sessions day
  d=$(new_case codex-rollout)
  make_repo_on_branch "$d/wt" fm/feat-cx
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cx.meta" "window=fm:fm-feat-cx" "worktree=$d/wt" \
    "kind=ship" "harness=codex"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=1
  # The open turn is owned by a live codex process in the recorded window.
  FM_FAKE_TMUX_WINDOWS=fm-feat-cx
  FM_FAKE_TMUX_CURRENT_COMMAND=codex
  sessions="$d/codex-sessions"
  day="$sessions/2026/08/29"
  mkdir -p "$day"
  {
    printf '{"type":"session_meta","payload":{"cwd":"%s","originator":"codex-tui","source":"cli"}}\n' "$d/wt"
    printf '{"type":"event_msg","payload":{"type":"task_started"}}\n'
  } > "$day/rollout-2026-08-29T15-00-00-s-live.jsonl"
  printf 'sessions_root=%s\nworkspace_root=%s\n' "$sessions" "$d/wt" \
    > "$d/state/feat-cx.codex-session"
  out=$(run_crew_state "$d" feat-cx)
  assert_contains "$out" "state: working" "an open codex turn must read working"
  assert_contains "$out" "source: pane" "the codex verdict comes from the pane source"
  assert_contains "$out" "codex-rollout" "the working verdict must name its semantic source"
  assert_not_contains "$out" "state unavailable" \
    "a demonstrably working codex crew must never report state unavailable"

  # Closing that turn settles it, so the crew stops reading working.
  printf '{"type":"event_msg","payload":{"type":"task_complete"}}\n' \
    >> "$day/rollout-2026-08-29T15-00-00-s-live.jsonl"
  printf 'done: implemented, ready to validate\n' > "$d/state/feat-cx.status"
  out=$(run_crew_state "$d" feat-cx)
  assert_contains "$out" "source: status-log" "a settled codex turn falls through to the log verb"
  assert_contains "$out" "state: done" "a settled codex turn reports the log's own state"
  pass "a live codex crew reads working from its own rollout log, and settles when the turn closes"
}

test_codex_without_a_readable_rollout_stays_unknown_and_says_so() {
  reset_fakes
  local d out
  d=$(new_case codex-unreadable)
  make_repo_on_branch "$d/wt" fm/feat-cx2
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cx2.meta" "window=fm:fm-feat-cx2" "worktree=$d/wt" \
    "kind=ship" "harness=codex"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=1
  printf 'done: stale completion event\n' > "$d/state/feat-cx2.status"
  out=$(run_crew_state "$d" feat-cx2)
  assert_contains "$out" "state: unknown" "an unresolvable codex rollout must stay unknown"
  # Unknown has to LOOK unlike a known state and name the source that could not
  # be read, so the captain can tell it apart from a worker that really stopped.
  assert_contains "$out" "harness state unavailable (unknown codex-rollout)" \
    "an unreadable codex state must say which source could not be read"
  assert_not_contains "$out" "source: status-log" \
    "unknown semantic state must not fall through to a stale log"
  pass "a codex crew with no readable rollout reports unknown and names the unreadable source"
}

# A converted adapter must NOT read working from rendered footer text: the
# redesign removed that dependency, so a pane painting "esc to interrupt" with
# no semantic record is unknown, never working and never silently idle.
test_no_run_footer_text_alone_is_not_working() {
  reset_fakes
  local d; d=$(new_case busy-footer-only)
  make_repo_on_branch "$d/wt" fm/feat-h2
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-h2.meta" "window=fm:fm-feat-h2" "worktree=$d/wt" "kind=ship" "harness=claude"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=1
  printf 'done: stale completion event\n' > "$d/state/feat-h2.status"
  local out; out=$(run_crew_state "$d" feat-h2)
  assert_not_contains "$out" "state: working" "a footer alone must not read working for a converted adapter"
  assert_contains "$out" "state: unknown" "no semantic record -> unknown"
  assert_not_contains "$out" "source: status-log" "unknown semantic state must not fall through to a stale log"
  pass "a converted adapter never reads working from rendered footer text"
}

# Grok keeps its isolated temporary rendered-tail fallback until its structured
# lifecycle is live-verified, so a grok crew still reads working from its own
# verified signature.
test_no_run_grok_uses_isolated_fallback() {
  reset_fakes
  local d; d=$(new_case busy-grok)
  make_repo_on_branch "$d/wt" fm/feat-h3
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-h3.meta" "window=fm:fm-feat-h3" "worktree=$d/wt" "kind=ship" "harness=grok"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=1
  FM_FAKE_BUSY_TEXT='Ctrl+c:cancel'
  export FM_FAKE_BUSY_TEXT
  local out; out=$(run_crew_state "$d" feat-h3)
  assert_contains "$out" "state: working" "grok busy tail -> working"
  assert_contains "$out" "grok-regex" "the grok verdict names its isolated fallback source"
  pass "grok still reads working through its isolated rendered-tail fallback"
}

test_no_run_herdr_unknown_uses_backend_capture() {
  command -v jq >/dev/null 2>&1 || { pass "herdr pane fallback skipped without jq"; return; }
  reset_fakes
  local d; d=$(new_case herdr-busy)
  make_repo_on_branch "$d/wt" fm/feat-herdr
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-herdr.meta" "window=default:w1:p2" "worktree=$d/wt" "kind=ship" \
    "backend=herdr" "harness=claude"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_TMUX_MISSING=1
  FM_FAKE_HERDR_BUSY=1
  FM_FAKE_HERDR_AGENT_STATUS=working
  local out; out=$(run_crew_state "$d" feat-herdr)
  assert_contains "$out" "state: working" "herdr native busy -> working"
  assert_contains "$out" "source: pane" "herdr native busy -> pane source"
  assert_contains "$out" "herdr-native" "the herdr verdict names its native source"
  pass "herdr's native busy verdict reads working with no record present"
}

# Regression (2026-07 herdr false-surface incident, now solved semantically):
# herdr's agent.get reports generation state ("working" only while the model is
# actively streaming - docs/herdr-backend.md "Busy state"), not "this crew's
# turn is still in progress". A crew blocked on its own long-running foreground
# `no-mistakes axi run` (no --yes; blocks until a gate or outcome) is not
# generating for that whole span, so agent.get reads idle. The crew's own
# semantic lifecycle record still says busy for the whole turn, and it outranks
# the narrower native verdict - so the crew is no longer misread as not-working.
test_no_run_herdr_idle_agent_status_outranked_by_record() {
  command -v jq >/dev/null 2>&1 || { pass "herdr idle corroboration skipped without jq"; return; }
  reset_fakes
  local d; d=$(new_case herdr-idle-busy-record)
  make_repo_on_branch "$d/wt" fm/feat-herdr-idle
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-herdr-idle.meta" "window=default:w1:p3" "worktree=$d/wt" "kind=ship" \
    "backend=herdr" "harness=claude"
  # No run attributable (mirrors a no-mistakes run-step lookup that found no
  # matching row within the configured runs-list window): the crew's semantic
  # busy state is the only remaining signal.
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_TMUX_MISSING=1
  FM_FAKE_HERDR_AGENT_STATUS=idle
  FM_FAKE_HERDR_BUSY=0
  local gen; gen=$("$ROOT/bin/fm-busy-event.sh" arm "$d/state" feat-herdr-idle)
  "$ROOT/bin/fm-busy-event.sh" apply "$d/state" feat-herdr-idle busy --gen "$gen" \
    --source claude-hook --event user-prompt-submit
  local out; out=$(run_crew_state "$d" feat-herdr-idle)
  assert_contains "$out" "state: working" "a busy record with herdr idle agent_status -> working"
  assert_contains "$out" "claude-hook" "the record's source outranks herdr's narrower native verdict"
  pass "a mid-tool-call crew stays working because its record outranks herdr's generation state"
}

# The record must not mask a genuinely idle or human-blocked agent: an idle
# record with idle agent_status still reads not-busy.
test_no_run_herdr_idle_agent_status_and_idle_record_stays_idle() {
  command -v jq >/dev/null 2>&1 || { pass "herdr idle+idle-record skipped without jq"; return; }
  reset_fakes
  local d; d=$(new_case herdr-idle-idle-record)
  make_repo_on_branch "$d/wt" fm/feat-herdr-stopped
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-herdr-stopped.meta" "window=default:w1:p4" "worktree=$d/wt" "kind=ship" \
    "backend=herdr" "harness=claude"
  printf 'working: implementing\n' > "$d/state/feat-herdr-stopped.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_TMUX_MISSING=1
  FM_FAKE_HERDR_AGENT_STATUS=idle
  FM_FAKE_HERDR_BUSY=0
  local gen; gen=$("$ROOT/bin/fm-busy-event.sh" arm "$d/state" feat-herdr-stopped)
  "$ROOT/bin/fm-busy-event.sh" apply "$d/state" feat-herdr-stopped idle --gen "$gen" \
    --source claude-hook --event stop
  local out; out=$(run_crew_state "$d" feat-herdr-stopped)
  assert_not_contains "$out" "source: pane" "an idle record must not read as busy"
  assert_contains "$out" "source: status-log" "an idle record falls to the status log"
  pass "an idle record with idle agent_status stays not-busy (no regression for a human-blocked agent)"
}

# (g) no run + idle pane -> the status-log verb, as-is
test_no_run_idle_pane_uses_log() {
  reset_fakes
  local d; d=$(new_case idle)
  make_repo_on_branch "$d/wt" fm/feat-i
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-i.meta" "window=fm:fm-feat-i" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'needs-decision: which database?\n' > "$d/state/feat-i.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_BUSY=0
  arm_idle_record "$d/state" feat-i
  local out; out=$(run_crew_state "$d" feat-i)
  assert_contains "$out" "state: parked" "needs-decision log -> parked"
  assert_contains "$out" "source: status-log" "idle pane -> status-log source"
  pass "no run + idle pane uses the status-log verb"
}

test_no_run_idle_pane_uses_keyed_log() {
  reset_fakes
  local d; d=$(new_case keyed-idle)
  make_repo_on_branch "$d/wt" fm/feat-keyed
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-keyed.meta" "window=fm:fm-feat-keyed" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'needs-decision [key=q1]: which database?\n' > "$d/state/feat-keyed.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_BUSY=0
  arm_idle_record "$d/state" feat-keyed
  local out; out=$(run_crew_state "$d" feat-keyed)
  assert_contains "$out" "state: parked" "keyed needs-decision log -> parked"
  assert_contains "$out" "which database?" "key token is excluded from status detail"
  pass "no run + idle pane parses keyed status syntax"
}

# (g') no run + idle pane on a DECLARED external-wait pause -> state: paused, so a
# supervisor reading the crew sees a distinct pause (and its reason) rather than a
# wedge-suspect idle. This is the reader half the watcher/daemon build on.
test_no_run_idle_pane_paused() {
  reset_fakes
  local d; d=$(new_case paused)
  make_repo_on_branch "$d/wt" fm/feat-pause
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-pause.meta" "window=fm:fm-feat-pause" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'paused: holding for the upstream tool release\n' > "$d/state/feat-pause.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_BUSY=0
  arm_idle_record "$d/state" feat-pause
  local out; out=$(run_crew_state "$d" feat-pause)
  assert_contains "$out" "state: paused" "paused log -> paused"
  assert_contains "$out" "source: status-log" "idle pause -> status-log source"
  assert_contains "$out" "holding for the upstream tool release" "the pause reason is carried in the detail"
  pass "no run + idle pane on a paused: status reports state: paused with its reason"
}

# (g'') a DECLARED pause outranks a harness-busy reading whose owner is gone.
# The 2026-09-11 host-reboot case: firstmate parked every worker with a paused:
# line, no agent was running, and a stale busy reading left behind by the dead
# process kept the task reading working. A busy reading overrides a declared
# pause only while the backend confirms a live agent owns it; with the agent
# confirmed gone the pause stands, and an unverifiable owner leaves the busy
# reading in force so an unreadable backend never hides a genuinely running turn.
test_no_run_declared_pause_outranks_busy_reading_from_a_dead_agent() {
  reset_fakes
  local d out gen
  d=$(new_case paused-dead-busy)
  make_repo_on_branch "$d/wt" fm/feat-pause-dead
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-pd.meta" "window=fm:fm-feat-pd" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'paused: parked after the host reboot; no agent is running\n' > "$d/state/feat-pd.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$d/state" feat-pd)
  "$ROOT/bin/fm-busy-event.sh" apply "$d/state" feat-pd busy --gen "$gen" \
    --source claude-hook --event user-prompt-submit

  # The recorded window exists but its foreground is a bare shell: the agent
  # that wrote the busy record is confidently gone.
  FM_FAKE_TMUX_WINDOWS=fm-feat-pd
  FM_FAKE_TMUX_CURRENT_COMMAND=zsh
  out=$(run_crew_state "$d" feat-pd)
  assert_contains "$out" "state: paused" "a declared pause must stand over a busy reading with no live agent"
  assert_contains "$out" "source: status-log" "the standing pause is read from the status log"
  assert_contains "$out" "no agent is running" "the pause reason is carried in the detail"
  assert_not_contains "$out" "state: working" "a dead agent's busy reading must not override a declared pause"

  # The same reading with the agent alive is a resumed turn and outranks the pause.
  FM_FAKE_TMUX_CURRENT_COMMAND=claude
  out=$(run_crew_state "$d" feat-pd)
  assert_contains "$out" "state: working" "a live agent's busy reading outranks a declared pause"
  assert_contains "$out" "source: pane" "the live busy reading is attributed to the pane"

  # An unverifiable owner (a foreground the classifier cannot attribute) keeps
  # the busy reading in force rather than silently promoting the pause.
  FM_FAKE_TMUX_CURRENT_COMMAND=node
  out=$(run_crew_state "$d" feat-pd)
  assert_contains "$out" "state: working" "an unverifiable owner leaves the busy reading in force"
  pass "a declared pause outranks a busy reading only when the backend confirms its agent gone"
}

# The codex shape of the same regression, read through the real helper: the
# parked task's rollout still holds an open turn bracket, the pane is a bare
# shell, and the paused: line must be what the supervisor sees.
test_no_run_codex_open_turn_from_dead_process_reads_paused() {
  reset_fakes
  local d out sessions day
  d=$(new_case codex-parked)
  make_repo_on_branch "$d/wt" fm/feat-cx-parked
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cxp.meta" "window=fm:fm-feat-cxp" "worktree=$d/wt" \
    "kind=ship" "harness=codex"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_TMUX_WINDOWS=fm-feat-cxp
  FM_FAKE_TMUX_CURRENT_COMMAND=zsh
  sessions="$d/codex-sessions"
  day="$sessions/2026/09/10"
  mkdir -p "$day"
  {
    printf '{"type":"session_meta","payload":{"cwd":"%s","originator":"codex-tui","source":"cli"}}\n' "$d/wt"
    printf '{"type":"event_msg","payload":{"type":"task_started"}}\n'
  } > "$day/rollout-2026-09-10T23-04-22-s-parked.jsonl"
  printf 'sessions_root=%s\nworkspace_root=%s\n' "$sessions" "$d/wt" \
    > "$d/state/feat-cxp.codex-session"
  printf 'paused: parked by firstmate after the 2026-09-11 host reboot; no agent is running\n' \
    > "$d/state/feat-cxp.status"
  out=$(run_crew_state "$d" feat-cxp)
  assert_contains "$out" "state: paused" "a parked codex task with an orphaned open turn must read paused"
  assert_contains "$out" "source: status-log" "the declared pause is read from the status log"
  assert_not_contains "$out" "harness busy" "an open turn with no live process must not read as harness busy"
  pass "a parked codex task whose dead process left an open turn bracket reads paused, not working"
}

test_no_run_idle_pane_custom_paused_verb() {
  reset_fakes
  local d; d=$(new_case custom-paused)
  make_repo_on_branch "$d/wt" fm/feat-custom-pause
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-custom-pause.meta" "window=fm:fm-feat-custom-pause" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'awaiting: vendor maintenance window\n' > "$d/state/feat-custom-pause.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_BUSY=0
  arm_idle_record "$d/state" feat-custom-pause
  local out; out=$(FM_CLASSIFY_PAUSED_VERB=awaiting run_crew_state "$d" feat-custom-pause)
  assert_contains "$out" "state: paused" "custom paused verb -> paused"
  assert_contains "$out" "source: status-log" "custom paused verb -> status-log source"
  assert_contains "$out" "vendor maintenance window" "custom pause preserves its reason"
  printf 'paused: default verb no longer selected\n' > "$d/state/feat-custom-pause.status"
  out=$(FM_CLASSIFY_PAUSED_VERB=awaiting run_crew_state "$d" feat-custom-pause)
  assert_contains "$out" "state: unknown" "custom paused verb replaces the default"
  pass "no run + idle pane honors the configured paused verb"
}

# A trailing keyed resolved: event is a decision-CLOSING event, not a run-state
# verb. It must never become the current state or leak its resolution prose as the
# detail: a healthy idle secondmate that just closed a keyed decision falls through
# to the idle default (unknown/none), not `unknown` with the resolution note as its
# `doing`. Regression for the bearings render bug where such a secondmate showed
# state=unknown with resolution prose. The one-owner keyed fold in fm-classify-lib.sh
# is untouched; this only stops the deriver from reading a non-state event as state.
test_no_run_idle_secondmate_resolved_event_not_state() {
  reset_fakes
  local d; d=$(new_case resolved-idle)
  mkdir -p "$d/wt"
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/mate.meta" "window=fm:fm-mate" "worktree=$d/wt" "kind=secondmate" "home=$d/wt"
  printf 'needs-decision [key=race]: pick subscribe order\n' > "$d/state/mate.status"
  printf 'resolved [key=race]: went with subscribe-before-write\n' >> "$d/state/mate.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_BUSY=0
  local out; out=$(run_crew_state "$d" mate)
  assert_contains "$out" "state: unknown" "resolved-then-idle secondmate is not a spurious run-state"
  assert_contains "$out" "source: none" "a resolved event is not treated as a status-log state source"
  assert_not_contains "$out" "subscribe-before-write" "resolution prose must not leak into the detail"
  # A bare (non-keyed) resolved: closes the default key and behaves the same.
  printf 'blocked: waiting on infra\nresolved: infra access granted\n' > "$d/state/mate.status"
  out=$(run_crew_state "$d" mate)
  assert_contains "$out" "source: none" "a bare resolved: is not a state source either"
  assert_not_contains "$out" "infra access granted" "bare resolution prose must not leak into the detail"
  # Control: a genuine trailing state verb still renders from the log.
  printf 'working: reconciling routed items\n' > "$d/state/mate.status"
  out=$(run_crew_state "$d" mate)
  assert_contains "$out" "state: working" "a real trailing state verb still renders"
  assert_contains "$out" "reconciling routed items" "a real state line still carries its detail"
  pass "a trailing resolved: event does not corrupt state render (idle stays idle)"
}

test_dead_window_ignores_stale_status_log() {
  reset_fakes
  local d; d=$(new_case dead-window)
  make_repo_on_branch "$d/wt" fm/feat-dead
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-dead.meta" "window=fm:fm-feat-dead" "worktree=$d/wt" "kind=ship"
  printf 'done: old completion event\n' > "$d/state/feat-dead.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_TMUX_MISSING=1
  local out; out=$(run_crew_state "$d" feat-dead)
  assert_contains "$out" "state: unknown" "dead window -> unknown"
  assert_contains "$out" "source: none" "dead window -> none source"
  assert_not_contains "$out" "source: status-log" "dead window does not reuse stale log"
  pass "dead window ignores stale status log"
}

# A closed/unreadable pane must NOT mask an authoritative run-step: judge by the
# run-step, not the shell. The common case is a finished crew whose agent has
# exited and closed its window (the normal gap between completion and teardown) -
# it must still report its terminal run-step state (e.g. done), never unknown.
test_dead_window_still_reports_terminal_run_step() {
  reset_fakes
  local d; d=$(new_case dead-window-done)
  make_repo_on_branch "$d/wt" fm/feat-dead-done
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-dead-done.meta" "window=fm:fm-feat-dead-done" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/3 checks green\n' > "$d/state/feat-dead-done.status"
  FM_FAKE_AXI_STATUS="$(run_passed fm/feat-dead-done)"
  FM_FAKE_TMUX_MISSING=1   # the crew's window has closed
  local out; out=$(run_crew_state "$d" feat-dead-done)
  assert_contains "$out" "state: done" "closed pane still reports terminal run-step done"
  assert_contains "$out" "source: run-step" "closed pane does not mask the run-step"
  assert_not_contains "$out" "state: unknown" "closed pane with a run must never be unknown"
  pass "closed pane still reports a terminal run-step"
}

# The same for an active run: an agent pane that crashed mid-validation while the
# daemon-backed run continues must report the live run-step, not unknown.
test_dead_window_still_reports_active_run_step() {
  reset_fakes
  local d; d=$(new_case dead-window-active)
  make_repo_on_branch "$d/wt" fm/feat-dead-act
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-dead-act.meta" "window=fm:fm-feat-dead-act" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running fm/feat-dead-act)"
  FM_FAKE_TMUX_MISSING=1
  local out; out=$(run_crew_state "$d" feat-dead-act)
  assert_contains "$out" "state: working" "closed pane still reports active run-step"
  assert_contains "$out" "source: run-step" "closed pane does not mask the active run-step"
  assert_not_contains "$out" "state: unknown" "closed pane with an active run must never be unknown"
  pass "closed pane still reports an active run-step"
}

test_no_timeout_uses_perl_bound() {
  reset_fakes
  local d toolbin out start elapsed calls_file calls pids_file
  d=$(new_case no-timeout)
  make_repo_on_branch "$d/wt" fm/feat-timeout
  make_fakebin "$d" >/dev/null
  calls_file="$d/no-mistakes.calls"
  : > "$calls_file"
  write_hanging_nm "$d/fakebin"
  toolbin=$(make_no_timeout_toolbin "$d")
  fm_write_meta "$d/state/feat-timeout.meta" "window=fm:fm-feat-timeout" "worktree=$d/wt" "kind=ship" \
    "harness=claude"
  FM_FAKE_BUSY=1
  local gen; gen=$("$ROOT/bin/fm-busy-event.sh" arm "$d/state" feat-timeout)
  "$ROOT/bin/fm-busy-event.sh" apply "$d/state" feat-timeout busy --gen "$gen" \
    --source claude-hook --event user-prompt-submit
  start=$SECONDS
  pids_file="$d/no-mistakes.pids"
  : > "$pids_file"
  out=$(FM_FAKE_NM_CALLS="$calls_file" FM_FAKE_NM_PIDS="$pids_file" FM_FAKE_NM_HANG_SECS=4 \
    PATH="$d/fakebin:$toolbin" FM_STATE_OVERRIDE="$d/state" FM_CREW_STATE_NM_TIMEOUT=1 "$CREW_STATE" feat-timeout)
  elapsed=$((SECONDS - start))
  assert_no_fake_survives "$pids_file" 2 "bounded no-mistakes call"
  [ ! -e "$pids_file.expired" ] || fail "fake no-mistakes self-expired instead of being killed by the bound"
  assert_contains "$out" "state: working" "timed-out no-mistakes falls back to pane"
  assert_contains "$out" "source: pane" "timed-out no-mistakes -> pane source"
  [ "$elapsed" -lt 5 ] || fail "perl timeout did not bound no-mistakes calls (elapsed ${elapsed}s)"
  calls=$(awk 'END { print NR + 0 }' "$calls_file" 2>/dev/null || echo 0)
  [ "$calls" -eq 1 ] || fail "empty no-mistakes status triggered extra lookups ($calls calls)"
  pass "no timeout command uses perl bound"
}

# A helper killed mid-lookup (a suite timeout, an interrupted run) takes the
# timeout bound down with it, while the fake sits in the bound's own process
# group out of the killer's reach. The fake must still exit on its own.
test_aborted_lookup_does_not_orphan_fake() {
  reset_fakes
  local d toolbin pids_file setsid_bin pid pgid tries
  setsid_bin=$(command -v setsid) || { pass "aborted lookup (skipped: no setsid)"; return; }
  d=$(new_case no-timeout-abort)
  make_repo_on_branch "$d/wt" fm/feat-abort
  make_fakebin "$d" >/dev/null
  write_hanging_nm "$d/fakebin"
  toolbin=$(make_no_timeout_toolbin "$d")
  fm_write_meta "$d/state/feat-abort.meta" "window=fm:fm-feat-abort" "worktree=$d/wt" "kind=ship" \
    "harness=claude"
  pids_file="$d/no-mistakes.pids"
  : > "$pids_file"
  FM_FAKE_NM_PIDS="$pids_file" FM_FAKE_NM_HANG_SECS=2 PATH="$d/fakebin:$toolbin" \
    FM_STATE_OVERRIDE="$d/state" FM_CREW_STATE_NM_TIMEOUT=30 \
    "$setsid_bin" "$CREW_STATE" feat-abort >/dev/null 2>&1 &
  pid=$!
  tries=50
  while [ ! -s "$pids_file" ] && [ "$tries" -gt 0 ]; do sleep 0.1; tries=$((tries - 1)); done
  pgid=$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')
  if [ "$pgid" = "$pid" ]; then kill -KILL -- "-$pid" 2>/dev/null || true
  else kill -KILL "$pid" 2>/dev/null || true; fi
  wait "$pid" 2>/dev/null || true
  [ "$pgid" = "$pid" ] || fail "aborted lookup: helper did not lead its own process group"
  assert_no_fake_survives "$pids_file" 4 "aborted lookup"
  pass "aborted lookup does not orphan the fake no-mistakes"
}

# (i) kind=scout skips the run lookup entirely (its deliverable is a report).
test_scout_skips_run_lookup() {
  reset_fakes
  local d; d=$(new_case scout)
  make_repo_on_branch "$d/wt" fm/scout-j
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/scout-j.meta" "window=fm:fm-scout-j" "worktree=$d/wt" "kind=scout" \
    "harness=claude"
  # Even if a run existed on this branch, a scout must not read it.
  FM_FAKE_AXI_STATUS="$(run_running fm/scout-j)"
  FM_FAKE_BUSY=1
  local gen; gen=$("$ROOT/bin/fm-busy-event.sh" arm "$d/state" scout-j)
  "$ROOT/bin/fm-busy-event.sh" apply "$d/state" scout-j busy --gen "$gen" \
    --source claude-hook --event user-prompt-submit
  local out; out=$(run_crew_state "$d" scout-j)
  assert_not_contains "$out" "source: run-step" "scout ignores no-mistakes run-step"
  assert_contains "$out" "source: pane" "scout reads its semantic busy state"
  pass "scout skips the run lookup"
}

# (j) torn-down worktree and missing meta are graceful (unknown/none, exit 0)
test_torn_down_worktree() {
  reset_fakes
  local d; d=$(new_case torndown)
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/gone-k.meta" "window=fm:fm-gone-k" "worktree=$d/no-such-worktree" "kind=ship"
  local out rc
  out=$(run_crew_state "$d" gone-k); rc=$?
  expect_code 0 "$rc" "torn-down worktree exits 0"
  assert_contains "$out" "state: unknown" "torn-down -> unknown"
  assert_contains "$out" "source: none" "torn-down -> none source"
  pass "torn-down worktree is handled gracefully"
}

test_missing_meta() {
  reset_fakes
  local d; d=$(new_case nometa)
  make_fakebin "$d" >/dev/null
  local out rc
  out=$(run_crew_state "$d" ghost-z); rc=$?
  expect_code 0 "$rc" "missing meta exits 0"
  assert_contains "$out" "state: unknown" "missing meta -> unknown"
  assert_contains "$out" "source: none" "missing meta -> none source"
  pass "missing meta is handled gracefully"
}

# (k) crew_is_provably_working end-to-end over the REAL fm-crew-state.sh (not a
# canned fake verdict, unlike tests/fm-watch-triage.test.sh's classifier
# coverage). This is the direct regression pair for the 2026-07-02 herdr
# incident: a validating crew whose bare `axi status` answer belongs to
# another branch must still be absorbed by the watcher via the runs-list
# fallback (working), while a crew with genuinely no run anywhere and an idle
# pane must still surface (the safety property the fix must never widen away).
test_provably_working_via_runs_list_fallback() {
  reset_fakes
  local d short; d=$(new_case provably-working-crossbranch)
  make_repo_on_branch "$d/wt" fm/feat-provable
  short=$(git -C "$d/wt" rev-parse --short=7 HEAD)
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-provable.meta" "window=fm:fm-feat-provable" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running fm/other-crew)"
  FM_FAKE_RUNS_LIST="$(cat <<EOF
  running    fm/other-crew aaaaaaa  2026-07-02 22:10
  running    fm/feat-provable ${short}  2026-07-02 22:05
EOF
)"
  PATH="$d/fakebin:$PATH" FM_STATE_OVERRIDE="$d/state" crew_is_provably_working feat-provable \
    || fail "cross-branch attribution via the runs list was not treated as provably working"
  pass "crew_is_provably_working absorbs a validating crew found only via the runs-list fallback"
}

test_not_provably_working_when_stopped() {
  reset_fakes
  local d; d=$(new_case provably-working-stopped)
  make_repo_on_branch "$d/wt" fm/feat-stopped
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-stopped.meta" "window=fm:fm-feat-stopped" "worktree=$d/wt" "kind=ship"
  # Repo-wide run belongs to someone else, and this branch has no row in the
  # runs list either (it never validated, or genuinely finished/stopped) - the
  # only remaining signal is the pane, which is idle.
  FM_FAKE_AXI_STATUS="$(run_running fm/other-crew)"
  FM_FAKE_RUNS_LIST="$(cat <<'EOF'
  running    fm/other-crew aaaaaaa  2026-07-02 22:10
EOF
)"
  FM_FAKE_BUSY=0
  PATH="$d/fakebin:$PATH" FM_STATE_OVERRIDE="$d/state" crew_is_provably_working feat-stopped \
    && fail "a stopped crew with no run anywhere and an idle pane was treated as provably working"
  pass "crew_is_provably_working still surfaces a genuinely stopped crew (safety property preserved)"
}

# Usage error (no id) is the one non-zero exit.
test_usage_error() {
  reset_fakes
  local rc
  "$CREW_STATE" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "no-arg usage error exits 2"
  pass "usage error exits 2"
}

# Head-binding: same branch name with a rewritten/diverged worktree tip must not
# attribute a historical no-mistakes run (multi-stage branch reuse incident).
test_historical_same_branch_rewritten_head_not_current() {
  reset_fakes
  local d old_head new_head out
  d=$(new_case rewritten-head)
  make_repo_on_branch "$d/wt" fm/todo-flag
  old_head=$(git -C "$d/wt" rev-parse HEAD)
  # Simulate a rebase rewrite: orphan new history on the same branch name.
  git -C "$d/wt" checkout -q --orphan tmp-rewrite
  git -C "$d/wt" commit -q --allow-empty -m 'rewritten tip'
  git -C "$d/wt" branch -q -M fm/todo-flag
  new_head=$(git -C "$d/wt" rev-parse HEAD)
  [ "$old_head" != "$new_head" ] || fail "rewrite did not produce a new head"
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/wishlist.meta" "window=fm:fm-wishlist" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'working: stage 2 setup complete rebased onto merged #76\n' > "$d/state/wishlist.status"
  # Historical run still reports the pre-rewrite head on the reused branch.
  FM_FAKE_RUN_HEAD="$old_head"
  FM_FAKE_AXI_STATUS="$(run_parked fm/todo-flag)"
  FM_FAKE_BUSY=0
  arm_idle_record "$d/state" wishlist
  out=$(run_crew_state "$d" wishlist)
  assert_not_contains "$out" "source: run-step" "historical rewritten head must not use run-step"
  assert_not_contains "$out" "parked at" "historical parked run must not mask current state"
  assert_contains "$out" "source: status-log" "falls back to status-log after head mismatch"
  assert_contains "$out" "state: working" "status-log working: remains current"
  pass "historical same-branch rewritten head is not attributed as current"
}

# Head-binding: an active pipeline whose run head is a descendant of the local
# tip (fix commits on the same history) remains current.
test_active_run_descendant_fix_head_remains_current() {
  reset_fakes
  local d base_head fix_head out
  d=$(new_case pipeline-descendant)
  make_repo_on_branch "$d/wt" fm/feat-pipeline
  base_head=$(git -C "$d/wt" rev-parse HEAD)
  git -C "$d/wt" commit -q --allow-empty -m 'pipeline fix commit'
  fix_head=$(git -C "$d/wt" rev-parse HEAD)
  # Worktree still at the pre-fix tip; run reports the pipeline fix head.
  git -C "$d/wt" reset -q --hard "$base_head"
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/pipe.meta" "window=fm:fm-pipe" "worktree=$d/wt" "kind=ship"
  FM_FAKE_RUN_HEAD="$fix_head"
  FM_FAKE_AXI_STATUS="$(run_fixing fm/feat-pipeline)"
  out=$(run_crew_state "$d" pipe)
  assert_contains "$out" "source: run-step" "descendant pipeline fix head remains run-step"
  assert_contains "$out" "state: working" "active fixing run remains working"
  pass "active run with valid descendant fix head remains current"
}

# Pipeline-owned fix commits live only in no-mistakes' worktree before push.
# The published submitted-head relationship must bind that run without requiring
# its current head to resolve in the crew worktree.
test_pipeline_owned_unavailable_current_head_uses_submitted_head() {
  reset_fakes
  local d submitted_head unavailable_head out
  d=$(new_case pipeline-owned-unavailable-head)
  make_repo_on_branch "$d/wt" fm/feat-pipeline-owned
  submitted_head=$(git -C "$d/wt" rev-parse HEAD)
  unavailable_head=1111111111111111111111111111111111111111
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/pipe-owned.meta" "window=fm:fm-pipe-owned" "worktree=$d/wt" "kind=ship" "harness=codex"
  FM_FAKE_AXI_STATUS=$(run_pipeline_owned_fixing fm/feat-pipeline-owned "$submitted_head" "$unavailable_head")
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=1
  out=$(run_crew_state "$d" pipe-owned)
  assert_contains "$out" "source: run-step" "pipeline-owned run must outrank the unverifiable Codex pane"
  assert_contains "$out" "state: working" "pipeline-owned fixing run remains working"
  assert_contains "$out" "validating (fixing)" "the exact validation step must be rendered"
  pass "pipeline-owned run binds through submitted head when current head is unavailable"
}

test_pipeline_owned_binds_in_the_published_status_shape() {
  reset_fakes
  local d submitted_head out
  d=$(new_case pipeline-owned-published-shape)
  make_repo_on_branch "$d/wt" fm/feat-published
  submitted_head=$(git -C "$d/wt" rev-parse HEAD)
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/published.meta" "window=fm:fm-published" "worktree=$d/wt" "kind=ship" "harness=codex"
  FM_FAKE_AXI_STATUS=$(run_pipeline_owned_published_shape fm/feat-published "$submitted_head" 6c69c409)
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=1
  out=$(run_crew_state "$d" published)
  assert_contains "$out" "source: run-step" "the published top-level branch_sync shape must bind the run"
  assert_contains "$out" "state: working" "a pipeline-owned fixing run remains working in the published shape"
  assert_contains "$out" "validating (fixing)" "the exact validation step must be rendered from the published shape"
  pass "pipeline ownership binds in the shape axi status actually publishes"
}

test_pipeline_owned_published_shape_rejects_a_foreign_submitted_head() {
  reset_fakes
  local d short out
  d=$(new_case pipeline-owned-published-mismatch)
  make_repo_on_branch "$d/wt" fm/feat-published-mismatch
  short=$(git -C "$d/wt" rev-parse --short=7 HEAD)
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/published-mismatch.meta" "window=fm:fm-published-mismatch" "worktree=$d/wt" "kind=ship" "harness=codex"
  FM_FAKE_AXI_STATUS=$(run_pipeline_owned_published_shape fm/feat-published-mismatch \
    7777777777777777777777777777777777777777 6c69c409)
  FM_FAKE_RUNS_LIST="$(cat <<EOF
  running    fm/feat-published-mismatch ${short}  2026-08-10 09:00
EOF
)"
  out=$(run_crew_state "$d" published-mismatch)
  assert_not_contains "$out" "source: run-step" "a foreign submitted head must be rejected in the published shape too"
  assert_not_contains "$out" "background run" "the rejection must not be resurrected by the coarse runs list"
  assert_contains "$out" "state: unknown" "the rejected relationship leaves Codex unknown"
  pass "the published shape rejects a run bound to other code"
}

# The published relationship is a text contract from another process, so an
# incidental trailing space on the owner key must not silently unbind the run
# and strand the crew on the coarse-fallback-suppressed unknown row.
test_pipeline_owned_binds_despite_trailing_whitespace() {
  reset_fakes
  local d submitted_head out
  d=$(new_case pipeline-owned-trailing-space)
  make_repo_on_branch "$d/wt" fm/feat-trailing
  submitted_head=$(git -C "$d/wt" rev-parse HEAD)
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/trailing.meta" "window=fm:fm-trailing" "worktree=$d/wt" "kind=ship" "harness=codex"
  FM_FAKE_AXI_STATUS=$(run_pipeline_owned_fixing fm/feat-trailing "$submitted_head" 5555555555555555555555555555555555555555)
  FM_FAKE_AXI_STATUS=$(printf '%s\n' "$FM_FAKE_AXI_STATUS" | sed 's/^    pipeline:$/    pipeline: /')
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=1
  out=$(run_crew_state "$d" trailing)
  assert_contains "$out" "source: run-step" "a trailing space on the owner key must not unbind the run"
  assert_contains "$out" "validating (fixing)" "the exact validation step must still be rendered"
  pass "pipeline ownership binds through insignificant trailing whitespace"
}

test_pipeline_owned_different_branch_is_rejected() {
  reset_fakes
  local d submitted_head out
  d=$(new_case pipeline-owned-other-branch)
  make_repo_on_branch "$d/wt" fm/feat-local
  submitted_head=$(git -C "$d/wt" rev-parse HEAD)
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/other-branch.meta" "window=fm:fm-other-branch" "worktree=$d/wt" "kind=ship" "harness=codex"
  FM_FAKE_AXI_STATUS=$(run_pipeline_owned_fixing fm/feat-other "$submitted_head" 2222222222222222222222222222222222222222)
  FM_FAKE_RUNS_LIST=""
  out=$(run_crew_state "$d" other-branch)
  assert_not_contains "$out" "source: run-step" "a pipeline-owned run from another branch must be rejected"
  assert_contains "$out" "state: unknown" "unverifiable Codex pane stays unknown after branch mismatch"
  pass "pipeline-owned run from a different branch remains unmatched"
}

test_pipeline_owned_submitted_head_behind_local_work_is_rejected() {
  reset_fakes
  local d submitted_head short out
  d=$(new_case pipeline-owned-local-advanced)
  make_repo_on_branch "$d/wt" fm/feat-local-advanced
  submitted_head=$(git -C "$d/wt" rev-parse HEAD)
  git -C "$d/wt" commit -q --allow-empty -m 'additional local work'
  short=$(git -C "$d/wt" rev-parse --short=7 HEAD)
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/local-advanced.meta" "window=fm:fm-local-advanced" "worktree=$d/wt" "kind=ship" "harness=codex"
  FM_FAKE_AXI_STATUS=$(run_pipeline_owned_fixing fm/feat-local-advanced "$submitted_head" 3333333333333333333333333333333333333333)
  # The rejected run is also listed for THIS branch with a sha the coarse rule
  # would happily accept; ownership rejection must outrank that weaker rule.
  FM_FAKE_RUNS_LIST="$(cat <<EOF
  running    fm/feat-local-advanced ${short}  2026-08-10 09:00
EOF
)"
  out=$(run_crew_state "$d" local-advanced)
  assert_not_contains "$out" "source: run-step" "a submitted head behind local work must be rejected"
  assert_contains "$out" "state: unknown" "unverifiable Codex pane stays unknown after head mismatch"
  pass "pipeline-owned submitted head behind local work remains unmatched"
}

test_pipeline_owned_invalid_relationship_is_rejected() {
  local variant d head short out
  for variant in mismatch missing wrong-owner nested-owner; do
    reset_fakes
    d=$(new_case "pipeline-owned-$variant")
    make_repo_on_branch "$d/wt" fm/feat-invalid
    head=$(git -C "$d/wt" rev-parse HEAD)
    short=$(git -C "$d/wt" rev-parse --short=7 HEAD)
    make_fakebin "$d" >/dev/null
    fm_write_meta "$d/state/invalid.meta" "window=fm:fm-invalid" "worktree=$d/wt" "kind=ship" "harness=codex"
    FM_FAKE_AXI_STATUS=$(run_pipeline_owned_fixing fm/feat-invalid "$head" "$head")
    case "$variant" in
      mismatch) FM_FAKE_AXI_STATUS=$(printf '%s\n' "$FM_FAKE_AXI_STATUS" | sed 's/submitted_head:.*/submitted_head: "4444444444444444444444444444444444444444"/') ;;
      missing) FM_FAKE_AXI_STATUS=$(printf '%s\n' "$FM_FAKE_AXI_STATUS" | sed '/submitted_head:/d') ;;
      wrong-owner) FM_FAKE_AXI_STATUS=$(printf '%s\n' "$FM_FAKE_AXI_STATUS" | sed 's/    pipeline:/    unrelated:/') ;;
      nested-owner) FM_FAKE_AXI_STATUS=$(printf '%s\n' "$FM_FAKE_AXI_STATUS" | sed 's/      submitted_head:/        submitted_head:/') ;;
    esac
    # Same-branch runs-list row whose sha equals this worktree head: the coarse
    # ownership-blind rule would attribute it as "validating (background run)",
    # so it must stay unreachable once ownership authoritatively rejected it.
    FM_FAKE_RUNS_LIST="$(cat <<EOF
  running    fm/feat-invalid ${short}  2026-08-10 09:00
EOF
)"
    out=$(run_crew_state "$d" invalid)
    assert_not_contains "$out" "source: run-step" "$variant pipeline relationship must not fall back to equal legacy head"
    assert_not_contains "$out" "background run" "$variant rejection must not be resurrected by the coarse runs list"
    assert_contains "$out" "state: unknown" "$variant relationship leaves Codex unknown"
  done
  pass "invalid pipeline ownership cannot use legacy head fallback"
}

test_unmatched_codex_pane_remains_unknown() {
  reset_fakes
  local d out
  d=$(new_case codex-unverified)
  make_repo_on_branch "$d/wt" fm/feat-codex-unverified
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/codex-unverified.meta" "window=fm:fm-codex-unverified" "worktree=$d/wt" "kind=ship" "harness=codex"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=1
  out=$(run_crew_state "$d" codex-unverified)
  assert_contains "$out" "state: unknown" "Codex pane must remain unknown without a matching run"
  assert_contains "$out" "source: pane" "the unmatched crew falls through to the pane reader"
  assert_contains "$out" "harness state unavailable" "Codex fallback must continue refusing to guess"
  pass "unmatched Codex pane fallback remains unknown"
}

# Head-binding: local work that advanced past the run head invalidates the run.
test_local_advanced_past_run_head_invalidates() {
  reset_fakes
  local d run_head out
  d=$(new_case local-advanced)
  make_repo_on_branch "$d/wt" fm/feat-adv
  run_head=$(git -C "$d/wt" rev-parse HEAD)
  git -C "$d/wt" commit -q --allow-empty -m 'local stage-2 work after prior run'
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/adv.meta" "window=fm:fm-adv" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'working: stage 2 implementation in progress\n' > "$d/state/adv.status"
  FM_FAKE_RUN_HEAD="$run_head"
  FM_FAKE_AXI_STATUS="$(run_parked fm/feat-adv)"
  FM_FAKE_BUSY=0
  arm_idle_record "$d/state" adv
  out=$(run_crew_state "$d" adv)
  assert_not_contains "$out" "source: run-step" "local-advanced tip must not use historical run"
  assert_contains "$out" "source: status-log" "falls back after local advanced past run"
  assert_contains "$out" "state: working" "status-log working: is current"
  pass "local work advanced past run head invalidates attribution"
}

test_missing_run_head_falls_back_to_current_state() {
  reset_fakes
  local d out
  d=$(new_case missing-run-head)
  make_repo_on_branch "$d/wt" fm/feat-no-head
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/no-head.meta" "window=fm:fm-no-head" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'working: current stage still in progress\n' > "$d/state/no-head.status"
  FM_FAKE_AXI_STATUS=$(run_parked fm/feat-no-head | grep -v '^  head:')
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=0
  arm_idle_record "$d/state" no-head
  out=$(run_crew_state "$d" no-head)
  assert_not_contains "$out" "source: run-step" "missing run head must not permit branch-only attribution"
  assert_contains "$out" "source: status-log" "missing run head falls back to current state sources"
  assert_contains "$out" "state: working" "status-log remains current after missing run head"
  pass "missing run head falls back instead of matching by branch"
}

# Exercise the busy/capture shortcuts with the real attributed run classifier,
# rather than assuming the previous status declaration is still current.
test_busy_and_capture_parks_reconcile_current_run() {
  local phase lane d out key expected failed=0
  for phase in review fixing ci; do
    for lane in busy missing unavailable; do
      reset_fakes
      d=$(new_case "park-shortcut-$phase-$lane")
      make_repo_on_branch "$d/wt" fm/park-shortcut
      make_fakebin "$d" >/dev/null
      fm_write_meta "$d/state/park-shortcut.meta" "window=fm:fm-park-shortcut" \
        "worktree=$d/wt" "kind=ship" "backend=tmux" "harness=claude"
      printf 'captain-held: waiting on external CI\n' > "$d/state/park-shortcut.status"
      touch -t 200001010000 "$d/state/park-shortcut.status" "$d/state/park-shortcut.meta"
      FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/park-shortcut)"
      FM_FAKE_CI_LOGS='CI checks running, waiting for results...'
      case "$phase" in
        review) FM_FAKE_AXI_STATUS=${FM_FAKE_AXI_STATUS/review,completed/review,running} ;;
        fixing) FM_FAKE_AXI_STATUS="$(run_fixing_ci_running fm/park-shortcut)" ;;
      esac
      # Empty successful inventory confirms missing; a failed inventory leaves
      # capture unavailable. Both still have positively attributed run evidence.
      [ "$lane" != unavailable ] || FM_FAKE_TMUX_MISSING=1
      key=$(fm_supervision_marker_key fm:fm-park-shortcut)
      printf '1\n' > "$d/state/.stale-since-$key"
      printf '1\n' > "$d/state/.capture-since-$key"
      : > "$d/state/.paused-$key"
      touch -t 200001010000 "$d/state/.paused-rechecked-$key"
      out=$(PATH="$d/fakebin:$PATH" FM_HOME="$d" FM_STATE_OVERRIDE="$d/state" \
        FM_CREW_STATE_BIN="$CREW_STATE" FM_BUSY_TURN_MAX_SECS=240 \
        FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=3600 bash -c '
          . "$1"
          if [ "$2" = busy ]; then
            busy_bound_check fm:fm-park-shortcut park-shortcut 0 \
              "$STATE/.stale-since-$3" "$STATE/.wedge-escalations-$3" busy-hash
          else
            capture_failure_check fm:fm-park-shortcut park-shortcut ship "$3"
          fi
        ' _ "$ROOT/bin/fm-watch.sh" "$lane" "$key")
      if [ "$phase" = ci ]; then
        expected='awaiting external - declared pause'
      else
        case "$lane" in
          busy) expected='possible wedge' ;;
          missing) expected='endpoint missing' ;;
          unavailable) expected='capture unavailable' ;;
        esac
      fi
      if ! printf '%s\n' "$out" | grep -F "$expected" >/dev/null; then
        printf 'not ok - %s/%s expected %s, got: %s\n' "$phase" "$lane" "$expected" "$out" >&2
        failed=1
      elif [ "$phase" != ci ] && [ -e "$d/state/.paused-$key" ]; then
        printf 'not ok - %s/%s retained obsolete pause tracking\n' "$phase" "$lane" >&2
        failed=1
      else
        pass "busy/capture park reconciliation: $phase/$lane"
      fi
    done
  done
  [ "$failed" -eq 0 ] || fail 'busy/capture shortcuts masked attributed current work'
}

if [ "${1:-}" = --park-shortcuts ]; then
  test_busy_and_capture_parks_reconcile_current_run
  exit 0
fi

if [ "${1:-}" = --declared-ci ]; then
  test_declared_park_external_ci_wait
  test_declared_ci_park_does_not_mask_active_work
  test_busy_and_capture_parks_reconcile_current_run
  exit 0
fi

test_busy_and_capture_parks_reconcile_current_run
test_active_run_is_authoritative
test_stale_needs_decision_superseded
test_stale_blocked_superseded
test_genuine_parked_not_superseded
test_scalar_gate_parked_not_superseded
test_gate_block_parked_not_superseded
test_ci_ready_done_log_beats_monitoring_run
test_ci_ready_done_log_does_not_complete_new_validation
test_ci_monitoring_checks_green_surfaces_done
test_top_level_ci_checks_green_surfaces_done

test_ci_monitoring_no_checks_terminal_surfaces_done
test_ci_monitoring_green_then_rearm_stays_working
test_ci_monitoring_no_checks_yet_stays_working
test_ci_monitoring_still_waiting_stays_working
test_declared_park_external_ci_wait
test_declared_ci_park_does_not_mask_active_work
test_ci_monitoring_green_then_new_issue_stays_working
test_ci_ready_done_log_relapse_stays_working
test_ci_fixing_after_green_stays_working
test_top_level_fixing_ci_running_after_green_stays_working
test_top_level_fixing_done_log_stays_working
test_terminal_passed
test_terminal_failed
test_cross_branch_attribution_via_runs_list
test_cross_branch_attribution_picks_most_recent_row
test_coarse_run_does_not_probe_other_branch_ci_log_for_ready_status
test_other_branch_run_ignored
test_no_run_busy_pane
test_no_run_codex_rollout_reads_working
test_codex_without_a_readable_rollout_stays_unknown_and_says_so
test_no_run_footer_text_alone_is_not_working
test_no_run_grok_uses_isolated_fallback
test_no_run_herdr_unknown_uses_backend_capture
test_no_run_herdr_idle_agent_status_outranked_by_record
test_no_run_herdr_idle_agent_status_and_idle_record_stays_idle
test_no_run_idle_pane_uses_log
test_no_run_idle_pane_uses_keyed_log
test_no_run_idle_pane_paused
test_no_run_declared_pause_outranks_busy_reading_from_a_dead_agent
test_no_run_codex_open_turn_from_dead_process_reads_paused
test_no_run_idle_pane_custom_paused_verb
test_no_run_idle_secondmate_resolved_event_not_state
test_dead_window_ignores_stale_status_log
test_dead_window_still_reports_terminal_run_step
test_dead_window_still_reports_active_run_step
test_no_timeout_uses_perl_bound
test_aborted_lookup_does_not_orphan_fake
test_scout_skips_run_lookup
test_torn_down_worktree
test_missing_meta
test_provably_working_via_runs_list_fallback
test_not_provably_working_when_stopped
test_usage_error
test_historical_same_branch_rewritten_head_not_current
test_active_run_descendant_fix_head_remains_current
test_pipeline_owned_unavailable_current_head_uses_submitted_head
test_pipeline_owned_binds_despite_trailing_whitespace
test_pipeline_owned_binds_in_the_published_status_shape
test_pipeline_owned_published_shape_rejects_a_foreign_submitted_head
test_pipeline_owned_invalid_relationship_is_rejected
test_pipeline_owned_different_branch_is_rejected
test_pipeline_owned_submitted_head_behind_local_work_is_rejected
test_unmatched_codex_pane_remains_unknown
test_local_advanced_past_run_head_invalidates
test_missing_run_head_falls_back_to_current_state

echo "all fm-crew-state tests passed"

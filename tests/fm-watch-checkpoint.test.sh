#!/usr/bin/env bash
# Tests for bounded foreground watcher checkpoints used by Codex supervision.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHECKPOINT="$ROOT/bin/fm-watch-checkpoint.sh"
WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-checkpoint)

make_home() {
  local name=$1 home
  home="$TMP_ROOT/$name"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf '%s\n' "$home"
}

test_quiet_checkpoint_exits_124_cleanly() {
  local home out err status
  home=$(make_home quiet)
  out="$home/out.txt"
  err="$home/err.txt"
  # The checkpoint must outlast the watcher's startup so its quiet exit is
  # observed from a running cycle: on a loaded host the startup to the first
  # beacon takes seconds (docs/configuration.md FM_ARM_CONFIRM_TIMEOUT; about
  # 4s at load1 57 on an empty home), and a watcher stopped between its lock
  # claim and its cleanup trap leaves a dead-pid lock that this case would
  # misread as a live one. The 15s bound is a hang guard sized well above that
  # floor, not a latency contract.
  printf '%s\n' fm-pr-check-migration-scan-v1 > "$home/state/.pr-check-migration-scan-v1"
  printf '%s\n' fm-pr-check-migration-v1 > "$home/state/.pr-check-migration-v1"
  chmod 0600 "$home/state/.pr-check-migration-scan-v1" "$home/state/.pr-check-migration-v1"
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 "$CHECKPOINT" --seconds 15 >"$out" 2>"$err" || status=$?
  expect_code 124 "$status" "quiet checkpoint exit"
  assert_contains "$(cat "$out")" "checkpoint: no actionable wake within 15s" "quiet checkpoint line missing"
  assert_absent "$home/state/.watch.lock/pid" "watch lock pid survived quiet checkpoint timeout"
  pass "quiet checkpoint exits 124 with a clean checkpoint line and no live lock"
}

test_signal_passes_through_and_exits_zero() {
  local home out err status drained
  home=$(make_home signal)
  out="$home/out.txt"
  err="$home/err.txt"
  (
    sleep 1
    printf 'done: synthetic wake\n' > "$home/state/demo.status"
  ) &
  # The wake window must outlast the watcher's startup to its first beat (about
  # 4s at load1 57 on an empty home) or a loaded host reports the quiet 124
  # exit before the watcher ever scans the synthetic wake; a wider window costs
  # nothing when the wake passes through because the checkpoint exits on it.
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 "$CHECKPOINT" --seconds 20 >"$out" 2>"$err" || status=$?
  expect_code 0 "$status" "signal checkpoint exit"
  assert_contains "$(cat "$out")" "signal:" "signal wake was not passed through"
  drained=$(FM_HOME="$home" "$ROOT/bin/fm-wake-drain.sh")
  assert_contains "$drained" $'\tsignal\tdemo.status\t' "signal wake was not queued durably"
  pass "checkpoint passes through a real watcher wake and leaves the queue for drain"
}

test_registered_check_uses_preserved_watcher_environment() {
  local home out err status
  home=$(make_home check-env)
  out="$home/out.txt"
  err="$home/err.txt"
  printf '%s\n' fm-pr-check-migration-scan-v1 > "$home/state/.pr-check-migration-scan-v1"
  printf '%s\n' fm-pr-check-migration-v1 > "$home/state/.pr-check-migration-v1"
  chmod 0600 "$home/state/.pr-check-migration-scan-v1" "$home/state/.pr-check-migration-v1"
  cat > "$home/state/env-check.check.sh" <<'SH'
#!/usr/bin/env bash
printf 'env check fired with FM_CHECK_INTERVAL=%s\n' "${FM_CHECK_INTERVAL:-missing}"
SH
  chmod 0700 "$home/state/env-check.check.sh"
  FM_HOME="$home" "$ROOT/bin/fm-check-register.sh" env-check >/dev/null \
    || fail "could not register checkpoint custom check"
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" || status=$?
  expect_code 0 "$status" "check checkpoint exit"
  assert_contains "$(cat "$out")" "check:" "check wake was not passed through"
  assert_contains "$(cat "$out")" "FM_CHECK_INTERVAL=1" "watcher environment was not preserved"
  pass "checkpoint preserves watcher environment for registered custom checks"
}

test_existing_singleton_watcher_is_not_success() {
  local home out err status
  home=$(make_home singleton)
  out="$home/out.txt"
  err="$home/err.txt"
  printf '%s\n' fm-pr-check-migration-scan-v1 > "$home/state/.pr-check-migration-scan-v1"
  printf '%s\n' fm-pr-check-migration-v1 > "$home/state/.pr-check-migration-v1"
  chmod 0600 "$home/state/.pr-check-migration-scan-v1" "$home/state/.pr-check-migration-v1"
  mkdir "$home/state/.watch.lock"
  printf '%s\n' "$$" > "$home/state/.watch.lock/pid"
  status=0
  FM_HOME="$home" FM_GUARD_GRACE=300 "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" || status=$?
  expect_code 1 "$status" "singleton checkpoint exit"
  assert_contains "$(cat "$out")" "watcher: already running" "singleton watcher output was not passed through"
  assert_contains "$(cat "$err")" "outside this foreground checkpoint" "singleton watcher failure was not explained"
  pass "checkpoint rejects an existing watcher singleton as unowned"
}

test_term_during_nested_command_substitution_runs_cleanup() {
  local home state fakebin out err trigger pid status i proc_stat real_cut
  home=$(make_home term-cleanup)
  state="$home/state"
  fakebin="$home/fakebin"
  out="$home/out.txt"
  err="$home/err.txt"
  trigger="$home/signal-on-backend-cut"
  real_cut=$(command -v cut)
  mkdir -p "$fakebin"
  cat > "$fakebin/cut" <<'SH'
#!/usr/bin/env bash
set -u
input=$(cat)
case "$input" in
  backend=*)
    if [ -e "$FM_SIGNAL_TRIGGER" ]; then
      rm -f "$FM_SIGNAL_TRIGGER"
      watcher_pid=$(cat "$FM_STATE_OVERRIDE/.watch.lock/pid")
      kill -TERM "$watcher_pid"
    fi
    ;;
esac
printf '%s\n' "$input" | "$FM_REAL_CUT" "$@"
SH
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  capture-pane) printf 'fresh pane output\n'; exit 0 ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fakebin/cut" "$fakebin/tmux"
  printf 'window=test:fm-term-cleanup\nbackend=tmux\nkind=ship\n' > "$state/term-cleanup.meta"
  : > "$trigger"

  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_SIGNAL_TRIGGER="$trigger" FM_REAL_CUT="$real_cut" FM_POLL=5 \
    FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH" > "$out" 2> "$err" &
  pid=$!

  i=0
  while [ "$i" -lt 50 ]; do
    if ! kill -0 "$pid" 2>/dev/null; then
      break
    fi
    proc_stat=$(ps -p "$pid" -o stat= 2>/dev/null || true)
    case "$proc_stat" in Z*) break ;; esac
    sleep 0.1
    i=$((i + 1))
  done
  if [ "$i" -eq 50 ]; then
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "watcher survived TERM during nested command substitution: $(cat "$err")"
  fi
  status=0
  wait "$pid" || status=$?

  [ "$status" -eq 143 ] \
    || fail "TERM cleanup watcher exit: expected 143, got $status: $(cat "$err")"
  [ ! -s "$err" ] || fail "TERM cleanup printed a shell diagnostic: $(cat "$err")"
  assert_absent "$state/.watch.lock/pid" "watch lock pid survived TERM cleanup"
  assert_contains "$(cat "$state/.watcher-down" 2>/dev/null || true)" \
    "pending:downtime:" "TERM cleanup did not publish watcher downtime"
  pass "TERM during nested command substitution exits through watcher cleanup"
}


# Exercise the public checkpoint beside an owned synthetic watcher, so each
# process group can be tested without starting a fleet runtime.
make_deadline_fixture() {
  local dir=$1 tool path
  mkdir -p "$dir/bin" "$dir/path"
  cp "$CHECKPOINT" "$dir/bin/fm-watch-checkpoint.sh"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$dir/bin/"
  for tool in bash dirname mktemp rm perl grep cat sleep; do
    path=$(command -v "$tool")
    ln -s "$path" "$dir/path/$tool"
  done
  cat > "$dir/bin/fm-watch.sh" <<'SH'
#!/usr/bin/env perl
$SIG{TERM} = "IGNORE";
my $child = fork;
die "fork" unless defined $child;
if (!$child) {
  open my $f, ">", "$ENV{FM_TEST_DEADLINE_DIR}/descendant" or die $!;
  print {$f} "$$\n"; close $f;
  sleep 30;
  exit;
}
open my $f, ">", "$ENV{FM_TEST_DEADLINE_DIR}/watcher" or die $!;
print {$f} "$$\n"; close $f;
sleep 30;
SH
  chmod +x "$dir/bin/fm-watch.sh"
}

# A zombie cannot execute or retain resources; some container init processes
# defer reaping grandchildren, so assert liveness rather than PID existence.
deadline_pid_alive() {
  local stat
  stat=$(ps -o stat= -p "$1" 2>/dev/null) || return 1
  case "$stat" in ''|Z*) return 1 ;; esac
}

run_deadline_case() {
  local mode=$1 action=$2 dir pid i rc watcher child survivor=0 seconds=2
  if [ "$mode" != fallback ] && ! command -v timeout >/dev/null 2>&1 && ! command -v gtimeout >/dev/null 2>&1; then
    echo 'note: no installed timeout utility; exercising the portable fallback'
    return 0
  fi
  dir=$(make_home "deadline-$mode-$action")
  make_deadline_fixture "$dir"
  if [ "$mode" != fallback ]; then
    ln -s "$(command -v timeout || command -v gtimeout)" "$dir/path/$([ "$mode" = installed ] && echo timeout || echo gtimeout)"
  fi
  [ "$action" = deadline ] || seconds=30
  set -m
  PATH="$dir/path" FM_TEST_DEADLINE_DIR="$dir" \
    "$dir/bin/fm-watch-checkpoint.sh" --seconds "$seconds" >"$dir/out" 2>"$dir/err" &
  pid=$!
  set +m
  for ((i=0; i<100; i++)); do
    [ -s "$dir/watcher" ] && [ -s "$dir/descendant" ] && break
    sleep 0.02
  done
  [ -s "$dir/watcher" ] && [ -s "$dir/descendant" ] || fail "$mode fixture never started"
  watcher=$(cat "$dir/watcher"); child=$(cat "$dir/descendant")
  case "$action" in
    TERM|HUP|INT) kill -"$action" "$pid" ;;
    group-TERM) kill -TERM -- "-$pid" ;;
  esac
  for ((i=0; i<250; i++)); do
    deadline_pid_alive "$pid" || break
    sleep 0.02
  done
  if deadline_pid_alive "$pid"; then
    survivor=1
    kill -KILL "$pid" 2>/dev/null || true
  fi
  rc=0
  wait "$pid" 2>/dev/null || rc=$?
  for ((i=0; i<100; i++)); do
    if ! deadline_pid_alive "$watcher" && ! deadline_pid_alive "$child"; then break; fi
    sleep 0.02
  done
  if deadline_pid_alive "$watcher" || deadline_pid_alive "$child"; then
    survivor=1
  fi
  # Only PIDs emitted by the fixture we launched are eligible for cleanup.
  kill -KILL "$watcher" "$child" 2>/dev/null || true
  [ "$survivor" = 0 ] || fail "$mode $action left an owned process alive beyond deadline plus grace"
  case "$action" in
    TERM|group-TERM) expect_code 143 "$rc" "$mode cancellation status" ;;
    INT) expect_code 130 "$rc" "$mode cancellation status" ;;
    HUP) expect_code 129 "$rc" "$mode cancellation status" ;;
    deadline)
      expect_code 124 "$rc" "$mode deadline status"
      assert_contains "$(cat "$dir/out")" 'checkpoint: no actionable wake' "$mode lost quiet timeout distinction"
      ;;
  esac
  pass "$mode checkpoint $action retires its resistant watcher and descendant"
}

test_checkpoint_hard_deadlines() {
  run_deadline_case installed deadline
  run_deadline_case installed-gtimeout deadline
  run_deadline_case fallback deadline
}

test_checkpoint_cancellation() {
  run_deadline_case fallback TERM
  run_deadline_case fallback HUP
  run_deadline_case fallback INT
  run_deadline_case fallback group-TERM
  run_deadline_case installed TERM
  run_deadline_case installed INT
}

test_checkpoint_signal_exit() {
  local dir rc mode output
  for mode in installed fallback; do
    if [ "$mode" = installed ] && ! command -v timeout >/dev/null 2>&1 && ! command -v gtimeout >/dev/null 2>&1; then
      continue
    fi
    for output in quiet actionable; do
      dir=$(make_home "deadline-signal-$mode-$output")
      make_deadline_fixture "$dir"
      if [ "$mode" = installed ]; then
        ln -s "$(command -v timeout || command -v gtimeout)" "$dir/path/timeout"
      fi
      {
        printf '#!/usr/bin/env perl\n'
        [ "$output" = quiet ] || printf '$|=1; print "signal: before death\\n";\n'
        printf 'kill "KILL", $$;\n'
      } > "$dir/bin/fm-watch.sh"
      rc=0
      PATH="$dir/path" "$dir/bin/fm-watch-checkpoint.sh" --seconds 2 >"$dir/out" 2>"$dir/err" || rc=$?
      expect_code 137 "$rc" "$mode $output signal death status"
      if [ "$output" = actionable ]; then
        assert_contains "$(cat "$dir/out")" "signal: before death" "fixture did not emit actionable output"
      fi
    done
  done
  pass "checkpoint preserves watcher signal death even after partial actionable output"
}

test_custom_check_hard_deadlines() {
  local mode dir pid i rc survivor watcher child
  for mode in installed fallback; do
    if [ "$mode" = installed ] && ! command -v timeout >/dev/null 2>&1 && ! command -v gtimeout >/dev/null 2>&1; then
      continue
    fi
    dir=$(make_home "custom-deadline-$mode")
    make_deadline_fixture "$dir"
    # Reuse the resistant process and descendant through the production capture
    # interface; this intentionally does not use the compatibility run_check.
    printf '#!/usr/bin/env bash\nexec perl "%s/bin/fm-watch.sh"\n' "$dir" > "$dir/check.sh"
    FM_HOME="$dir" FM_CHECK_TIMEOUT=1 FM_CHECK_FORCE_FALLBACK="$([ "$mode" = fallback ] && echo 1 || echo 0)" \
      FM_TEST_DEADLINE_DIR="$dir" bash -c '
        . "$1"
        trap "fm_active_check_stop; fm_check_output_cleanup" EXIT
        run_check_capture "$2"
      ' _ "$WATCH" "$dir/check.sh" >"$dir/out" 2>"$dir/err" &
    pid=$!
    for ((i=0; i<100; i++)); do
      [ -s "$dir/watcher" ] && [ -s "$dir/descendant" ] && break
      sleep 0.02
    done
    [ -s "$dir/watcher" ] && [ -s "$dir/descendant" ] || fail "$mode custom check never started"
    watcher=$(cat "$dir/watcher"); child=$(cat "$dir/descendant")
    for ((i=0; i<250; i++)); do
      deadline_pid_alive "$pid" || break
      sleep 0.02
    done
    survivor=0
    if deadline_pid_alive "$pid"; then
      survivor=1
      kill -TERM "$pid" 2>/dev/null || true
      # Release the blocked capture so its normal cleanup and wait can finish.
      kill -KILL "$watcher" "$child" 2>/dev/null || true
    fi
    rc=0
    wait "$pid" 2>/dev/null || rc=$?
    if deadline_pid_alive "$watcher" || deadline_pid_alive "$child"; then survivor=1; fi
    kill -KILL "$watcher" "$child" 2>/dev/null || true
    [ "$survivor" = 0 ] || fail "$mode production check exceeded deadline plus grace"
    expect_code 0 "$rc" "$mode bounded custom check capture"
    pass "$mode production capture bounds resistant checks and descendants"
  done
}

# Optional function selection keeps adversarial regressions independently runnable.
if [ "$#" -gt 0 ]; then
  "$@"
  exit
fi

test_checkpoint_hard_deadlines
test_checkpoint_cancellation
test_checkpoint_signal_exit
test_custom_check_hard_deadlines
test_quiet_checkpoint_exits_124_cleanly
test_signal_passes_through_and_exits_zero
test_registered_check_uses_preserved_watcher_environment
test_existing_singleton_watcher_is_not_success
test_term_during_nested_command_substitution_runs_cleanup

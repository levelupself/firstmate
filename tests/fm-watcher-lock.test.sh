#!/usr/bin/env bash
# tests/fm-watcher-lock.test.sh - watcher singleton + lock-primitive races +
# PID identity stability + watch-arm liveness + guard warnings. These are
# safety-critical process invariants (a race bug may not reproduce through an
# e2e), so they stay as focused real-process units.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
WATCH_ARM="$ROOT/bin/fm-watch-arm.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
LIB="$ROOT/bin/fm-wake-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-watcher-lock-tests)

mark_pr_check_migration_complete() {
  local state=$1
  printf '%s\n' fm-pr-check-migration-scan-v1 > "$state/.pr-check-migration-scan-v1"
  printf '%s\n' fm-pr-check-migration-v1 > "$state/.pr-check-migration-v1"
  chmod 0600 "$state/.pr-check-migration-scan-v1" "$state/.pr-check-migration-v1"
}

drain_and_ack() {  # <state>
  local state=$1 err sequence generation
  err="$state/.test-drain.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2> "$err" || return 1
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  rm -f "$err"
  [ -n "$sequence" ] && [ -n "$generation" ] || return 1
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" \
    --recovery-generation "$generation"
}

# Interrupt the real claim after its output redirection has truncated pid but
# before printf writes it. BASH_ENV instrumentation runs only in this fixture;
# it adds no load and never signals a shared watcher.
test_term_during_marker_lock_claim() {
  local dir state rc
  dir=$(make_case term-mid-claim)
  state="$dir/state"
  mark_pr_check_migration_complete "$state"
  cat > "$dir/instrument.sh" <<'SH'
printf() {
  if [ "${FUNCNAME[1]:-}" = fm_lock_claim ] \
    && [ "${lockdir:-}" = "$FM_STATE_OVERRIDE/.watcher-down.lock" ] \
    && [ -n "${WATCHER_PID:-}" ] && [ ! -e "$FM_STATE_OVERRIDE/interrupted" ]; then
    [ -f "$lockdir/pid" ] && [ ! -s "$lockdir/pid" ] || exit 91
    builtin printf '%s\n' reached > "$FM_STATE_OVERRIDE/interrupted"
    kill -TERM "${BASHPID:-$$}"
  fi
  builtin printf "$@"
}
SH
  rc=0
  BASH_ENV="$dir/instrument.sh" PATH="$dir/fakebin:$PATH" \
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_POLL=0.1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    timeout -k 2 8 "$WATCH" > "$dir/watch.out" 2> "$dir/watch.err" || rc=$?
  [ -f "$state/interrupted" ] || fail "marker claim interruption was not reached (rc=$rc)"
  [ "$rc" -eq 143 ] || fail "TERM during marker lock claim did not exit promptly (rc=$rc)"
  [ ! -e "$state/.watch.lock" ] && [ ! -L "$state/.watch.lock" ] \
    || fail "TERM during marker claim retained watcher lock"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$FM_WAKE_QUEUE_LOCK" || exit 1
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  ' _ "$LIB" || fail "TERM during marker claim left queue lock unusable"
  [ ! -e "$state/.watcher-down.lock" ] && [ ! -L "$state/.watcher-down.lock" ] \
    || fail "TERM during marker claim retained marker lock"
  grep -E '^pending:downtime:[A-Za-z0-9._-]+$' "$state/.watcher-down" >/dev/null \
    || fail "TERM during marker claim did not publish downtime"
  pass "TERM during a zero-byte marker lock claim exits and releases locks"
}

# A bare return inside an EXIT trap can inherit the status that entered the
# trap. Exercise acquisition itself so both reclamation and the settle grace
# must remain correct regardless of the terminating command's status.
test_empty_lock_acquisition_in_exit_trap() {
  local dir state freshness exit_status rc expected
  for freshness in fresh stale; do
    for exit_status in 0 7; do
      dir=$(make_case "exit-trap-$freshness-$exit_status")
      state="$dir/state"
      mkdir "$state/.fixture.lock"
      if [ "$freshness" = stale ]; then
        touch -t 200001010000 "$state/.fixture.lock"
        expected=acquired
      else
        expected=refused
      fi
      rc=0
      FM_STATE_OVERRIDE="$state" FM_LOCK_STALE_AFTER=60 bash -c '
        . "$1"
        cleanup() {
          if fm_lock_try_acquire "$STATE/.fixture.lock"; then
            printf "acquired\n" > "$STATE/result"
            fm_lock_release "$STATE/.fixture.lock"
          else
            printf "refused\n" > "$STATE/result"
          fi
        }
        trap cleanup EXIT
        exit "$2"
      ' _ "$LIB" "$exit_status" || rc=$?
      [ "$rc" -eq "$exit_status" ] || fail "lock cleanup changed exit status $exit_status to $rc"
      [ "$(cat "$state/result")" = "$expected" ] \
        || fail "$freshness empty lock was not $expected in EXIT trap with status $exit_status"
    done
  done
  pass "EXIT trap acquisition preserves fresh-lock grace and reclaims stale empty locks"
}

test_singleton_start() {
  local dir state fakebin out1 out2 pid1 pid2 live i
  dir=$(make_case singleton)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out1="$dir/watch-one.out"
  out2="$dir/watch-two.out"
  mark_pr_check_migration_complete "$state"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out1" &
  pid1=$!
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out2" &
  pid2=$!
  i=0
  while [ "$i" -lt 50 ]; do
    live=0
    is_live_non_zombie "$pid1" && live=$((live + 1))
    is_live_non_zombie "$pid2" && live=$((live + 1))
    [ "$live" -eq 1 ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$live" -eq 1 ] || fail "expected exactly one live watcher, got $live"
  i=0
  while [ "$i" -lt 50 ] && ! grep -h 'watcher: already running pid ' "$out1" "$out2" >/dev/null 2>&1; do
    sleep 0.02
    i=$((i + 1))
  done
  grep -h 'watcher: already running pid ' "$out1" "$out2" >/dev/null || fail "second watcher did not report existing singleton"
  kill "$pid1" "$pid2" 2>/dev/null || true
  wait "$pid1" 2>/dev/null || true
  wait "$pid2" 2>/dev/null || true
  pass "simultaneous watcher starts leave exactly one live process"
}

test_stale_watch_lock_reclaimed() {
  local dir state fakebin out dead_pid pid live lock_pid i
  dir=$(make_case stale-lock)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  dead_pid=999999
  while kill -0 "$dead_pid" 2>/dev/null; do
    dead_pid=$((dead_pid + 1))
  done
  mkdir "$state/.watch.lock"
  printf '%s\n' "$dead_pid" > "$state/.watch.lock/pid"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  i=0
  live=0
  lock_pid=
  while [ "$i" -lt 50 ]; do
    live=0
    is_live_non_zombie "$pid" && live=1
    lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
    [ "$live" -eq 1 ] && [ "$lock_pid" != "$dead_pid" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$live" -eq 1 ] || fail "watcher did not reclaim stale lock and stay alive"
  [ "$lock_pid" != "$dead_pid" ] || fail "stale watch lock pid was not replaced"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pass "killed watcher stale lock is reclaimed"
}

test_live_stale_watch_lock_is_actionable() {
  local dir state fakebin out err status
  dir=$(make_case live-stale-lock)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  err="$dir/watch.err"
  mark_pr_check_migration_complete "$state"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$$" > "$state/.watch.lock/pid"
  touch -t 200001010000 "$state/.last-watcher-beat"
  status=0
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2> "$err" || status=$?
  [ "$status" -ne 0 ] || fail "watcher silently no-opped behind a live stale holder"
  grep -F 'heartbeat is stale' "$err" >/dev/null || fail "watcher did not explain the stale live lock"
  pass "live watcher lock with stale heartbeat is actionable"
}

test_guard_warnings() {
  # The guard's two operator-visible states, with resilient substrings instead of
  # four copy-coupled tests:
  #   (1) watcher DOWN + queued wakes: a prominent no-watcher banner leads (alarm
  #       title, in-flight count, beacon age, fix command), the queued-wakes
  #       warning follows it, and the guidance is repair-after-drain (never the
  #       old conflicting "restart NOW first").
  #   (2) a fresh watcher and an empty queue: total silence.
  local dir state err first banner_line queue_line pid identity
  dir=$(make_case guard)
  state="$dir/state"
  err="$dir/guard.err"

  # (1) watcher down (no beacon) + two in-flight tasks + a queued wake.
  # FM_ROOT_OVERRIDE points the worktree-tangle check at a non-git dir so it stays
  # inert here; this case is about the watcher-down banner, not the tangle guard.
  # Pin Claude so the host test runner's harness ancestry cannot change this fixture.
  printf 'project=x\n' > "$state/task.meta"
  printf 'project=y\n' > "$state/task2.meta"
  append_wake "$state" heartbeat heartbeat heartbeat || fail "guard heartbeat append failed"
  CLAUDECODE=1 PI_CODING_AGENT='' GROK_AGENT='' FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 "$ROOT/bin/fm-guard.sh" 2> "$err" >/dev/null || fail "guard failed"
  first=$(grep -v '^[[:space:]]*$' "$err" | head -1)
  case "$first" in
    '●'*) ;;
    *) fail "no-watcher banner is not the first thing the guard prints (got '$first')" ;;
  esac
  grep -F 'WATCHER DOWN - SUPERVISION IS OFF' "$err" >/dev/null || fail "guard banner missing the alarm title"
  grep -F '2 task(s) in flight' "$err" >/dev/null || fail "guard banner missing the in-flight count"
  grep -F 'last beat: never' "$err" >/dev/null || fail "guard banner missing the beacon age"
  grep -F 'guarded operation WILL still run' "$err" >/dev/null || fail "guard banner missing generic continuation wording"
  ! grep -F 'requested message WILL still be sent' "$err" >/dev/null || fail "shared guard used send-specific continuation wording"
  grep -F 'watcher supervision needs Stop-owned automatic recovery' "$err" >/dev/null || fail "guard banner missing neutral automatic-recovery guidance"
  grep -F 'queued wakes pending - drain them' "$err" >/dev/null || fail "guard did not warn about pending queue"
  grep -F 'After draining queued wakes, watcher supervision needs Stop-owned automatic recovery' "$err" >/dev/null || fail "guard did not order neutral automatic recovery after drain"
  ! grep -F 'Restart it NOW, before anything else' "$err" >/dev/null || fail "guard still gave conflicting restart-first instruction"
  ! grep -F 'as the harness-tracked background task' "$err" >/dev/null || fail "guard still printed the old universal background-task repair text"
  banner_line=$(grep -n 'WATCHER DOWN' "$err" | head -1 | cut -d: -f1)
  queue_line=$(grep -n 'queued wakes pending - drain them' "$err" | head -1 | cut -d: -f1)
  [ "$banner_line" -lt "$queue_line" ] || fail "queued-wakes warning printed before the no-watcher banner"

  dir=$(make_case guard-xmode)
  state="$dir/state"
  err="$dir/guard.err"
  mkdir -p "$dir/config"
  printf 'project=x\n' > "$state/task.meta"
  : > "$dir/config/x-mode.env"
  CLAUDECODE=1 PI_CODING_AGENT='' GROK_AGENT='' FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 "$ROOT/bin/fm-guard.sh" 2> "$err" >/dev/null || fail "guard failed"
  grep -F "source '$dir/config/x-mode.env' first" "$err" >/dev/null || fail "guard repair line did not source the X-mode cadence config"

  # (2) live watcher plus fresh beacon, empty queue -> silence.
  dir=$(make_case guard-fresh)
  state="$dir/state"
  err="$dir/guard.err"
  printf 'project=x\n' > "$state/task.meta"
  sleep 60 &
  pid=$!
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$pid") || fail "could not identify fresh guard watcher"
  mkdir -p "$state/.watch.lock"
  printf '%s\n' "$pid" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  touch "$state/.last-watcher-beat"
  # Non-git FM_ROOT keeps the worktree-tangle check inert so "fresh watcher ->
  # total silence" stays a pure assertion about watcher state.
  FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=300 "$ROOT/bin/fm-guard.sh" 2> "$err" >/dev/null || fail "guard failed"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  [ ! -s "$err" ] || fail "guard warned with a live watcher and fresh beacon: $(cat "$err")"
  pass "guard banner leads when down with pending wakes (repair-after-drain) and stays silent when live and fresh"
}

test_lock_single_winner_under_concurrency() {
  local dir state lockdir marker i pids pid wins
  dir=$(make_case lock-concurrency)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  marker="$dir/wins"
  : > "$marker"
  pids=
  i=1
  while [ "$i" -le 40 ]; do
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      if fm_lock_try_acquire "$2"; then
        printf "%s\n" "$$" >> "$3"
        # Stay alive so the held lock names a live pid for the whole window;
        # otherwise a late contender could legitimately reclaim a dead-pid lock.
        sleep 1
      fi
    ' _ "$LIB" "$lockdir" "$marker" &
    pids="$pids $!"
    i=$((i + 1))
  done
  for pid in $pids; do
    wait "$pid" 2>/dev/null || true
  done
  wins=$(awk 'NF { c++ } END { print c + 0 }' "$marker")
  [ "$wins" -eq 1 ] || fail "expected exactly one lock winner under concurrency, got $wins"
  pass "concurrent fm_lock_try_acquire yields exactly one winner"
}

test_lock_steals_dead_pid_lock() {
  local dir state lockdir dead rc newpid
  dir=$(make_case lock-dead-steal)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  dead=$(dead_pid)
  mkdir "$lockdir"
  printf '%s\n' "$dead" > "$lockdir/pid"
  rc=0
  newpid=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then cat "$2/pid"; else exit 7; fi
  ' _ "$LIB" "$lockdir") || rc=$?
  [ "$rc" -eq 0 ] || fail "acquirer failed to steal a dead-pid stale lock (rc=$rc)"
  [ "$newpid" != "$dead" ] || fail "stale dead-pid lock was not replaced (still $dead)"
  [ -n "$newpid" ] || fail "reclaimed lock has no pid recorded"
  pass "dead-pid stale lock is reclaimed by a single acquirer"
}

test_lock_stale_steal_single_winner_under_concurrency() {
  local dir state lockdir dead marker i pids pid wins
  dir=$(make_case lock-stale-concurrency)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  marker="$dir/wins"
  dead=$(dead_pid)
  mkdir "$lockdir"
  printf '%s\n' "$dead" > "$lockdir/pid"
  : > "$marker"
  pids=
  i=1
  while [ "$i" -le 40 ]; do
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      if fm_lock_try_acquire "$2"; then
        printf "%s\n" "${BASHPID:-$$}" >> "$3"
        sleep 1
      fi
    ' _ "$LIB" "$lockdir" "$marker" &
    pids="$pids $!"
    i=$((i + 1))
  done
  for pid in $pids; do
    wait "$pid" 2>/dev/null || true
  done
  wins=$(awk 'NF { c++ } END { print c + 0 }' "$marker")
  [ "$wins" -eq 1 ] || fail "expected exactly one stale-lock stealer, got $wins"
  pass "concurrent stale-lock steal yields exactly one winner"
}

test_lock_live_steal_mutex_is_not_reclaimed() {
  local dir state lockdir dead holder_file holder out i lockpid stealpid
  dir=$(make_case lock-live-stealer)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  holder_file="$dir/holder"
  dead=$(dead_pid)
  mkdir "$lockdir"
  printf '%s\n' "$dead" > "$lockdir/pid"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$2.steal" || exit 7
    printf "%s\n" "${BASHPID:-$$}" > "$3"
    sleep 2
    fm_lock_release "$2.steal"
  ' _ "$LIB" "$lockdir" "$holder_file" &
  holder=$!
  i=0
  while [ "$i" -lt 50 ] && [ ! -s "$holder_file" ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -s "$holder_file" ] || fail "live steal mutex holder did not start"
  out=$(FM_LOCK_STALE_AFTER=0 FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then rc=0; else rc=1; fi
    printf "rc=%s held=%s lockpid=%s stealpid=%s\n" "$rc" "${FM_LOCK_HELD_PID:-}" "$(cat "$2/pid" 2>/dev/null || true)" "$(cat "$2.steal/pid" 2>/dev/null || true)"
  ' _ "$LIB" "$lockdir")
  wait "$holder" || fail "live steal mutex holder failed"
  case "$out" in
    *"rc=1"*) ;;
    *) fail "stale lock was stolen while a live stealer held the mutex: $out" ;;
  esac
  lockpid=${out#*lockpid=}; lockpid=${lockpid%% *}
  stealpid=${out#*stealpid=}; stealpid=${stealpid%% *}
  [ "$lockpid" = "$dead" ] || fail "primary lock changed while live steal mutex was held: $out"
  [ "$stealpid" = "$(cat "$holder_file")" ] || fail "live steal mutex owner changed: $out"
  pass "live steal mutex is not reclaimed"
}

test_lock_does_not_steal_live_lock() {
  local dir state lockdir live out lockpid
  dir=$(make_case lock-live-noop)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  sleep 300 &
  live=$!
  mkdir "$lockdir"
  printf '%s\n' "$live" > "$lockdir/pid"
  out=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then rc=0; else rc=1; fi
    printf "rc=%s held=%s\n" "$rc" "${FM_LOCK_HELD_PID:-}"
  ' _ "$LIB" "$lockdir")
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  case "$out" in
    *"rc=1"*) ;;
    *) fail "live-held lock was acquired instead of refused: $out" ;;
  esac
  case "$out" in
    *"held=$live"*) ;;
    *) fail "live holder pid not reported via FM_LOCK_HELD_PID: $out" ;;
  esac
  lockpid=$(cat "$lockdir/pid" 2>/dev/null || true)
  [ "$lockpid" = "$live" ] || fail "live holder's lock pid was clobbered (got '$lockpid')"
  pass "live-held lock is not stolen"
}

test_lock_empty_pid_uses_minimum_grace() {
  local dir state lockdir out
  dir=$(make_case lock-empty-grace)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  mkdir "$lockdir"
  out=$(FM_LOCK_STALE_AFTER=0 FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then rc=0; else rc=1; fi
    printf "rc=%s held=%s\n" "$rc" "${FM_LOCK_HELD_PID:-}"
  ' _ "$LIB" "$lockdir")
  case "$out" in
    *"rc=1"*) ;;
    *) fail "empty mid-acquire lock was stolen with zero stale threshold: $out" ;;
  esac
  [ -d "$lockdir" ] || fail "empty mid-acquire lock dir was removed during grace"
  [ ! -e "$lockdir/pid" ] || fail "empty mid-acquire lock gained a pid during grace"
  pass "empty mid-acquire lock keeps a minimum grace"
}

test_lock_late_claim_loses_after_recreate() {
  local dir state lockdir out
  dir=$(make_case lock-late-claim)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  out=$(FM_LOCK_STALE_AFTER=0 FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    owner1=$(fm_lock_owner_dir "$2") || exit 20
    ln -s "$owner1" "$2" || exit 21
    touch -h -t 200001010000 "$2" 2>/dev/null || sleep 2
    if ! fm_lock_try_acquire "$2"; then exit 22; fi
    before=$(cat "$2/pid" 2>/dev/null || true)
    if fm_lock_claim "$2" "$owner1"; then late=won; else late=lost; fi
    after=$(cat "$2/pid" 2>/dev/null || true)
    current_owner=$(readlink "$2" 2>/dev/null || true)
    printf "late=%s before=%s after=%s owner_changed=%s\n" "$late" "$before" "$after" "$([ "$current_owner" != "$owner1" ] && echo yes || echo no)"
  ' _ "$LIB" "$lockdir")
  case "$out" in
    *"late=lost"*) ;;
    *) fail "late original claimant succeeded after lock recreation: $out" ;;
  esac
  case "$out" in
    *"owner_changed=yes"*) ;;
    *) fail "stale owner was not replaced before late claim: $out" ;;
  esac
  before=${out#*before=}; before=${before%% *}
  after=${out#*after=}; after=${after%% *}
  [ -n "$before" ] || fail "recreated lock did not record a pid: $out"
  [ "$before" = "$after" ] || fail "late claim changed the recreated lock pid: $out"
  pass "late original claimant cannot claim a recreated lock"
}

test_lock_paused_mid_acquire_claim_fails_during_steal() {
  local dir state lockdir out pid
  dir=$(make_case lock-paused-claim-steal)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  out=$(FM_LOCK_STALE_AFTER=0 FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    owner=$(fm_lock_owner_dir "$2") || exit 20
    ln -s "$owner" "$2" || exit 21
    fm_lock_try_acquire "$2.steal" || exit 22
    steal_owner=${FM_LOCK_OWNER_DIR:-}
    if fm_lock_claim "$2" "$owner"; then late=won; else late=lost; fi
    if fm_lock_try_create "$2" "$steal_owner"; then stealer=won; else stealer=lost; fi
    pid=$(cat "$2/pid" 2>/dev/null || true)
    printf "late=%s stealer=%s pid=%s\n" "$late" "$stealer" "$pid"
  ' _ "$LIB" "$lockdir")
  case "$out" in
    *"late=lost"*) ;;
    *) fail "paused claimant succeeded while steal mutex was held: $out" ;;
  esac
  case "$out" in
    *"stealer=won"*) ;;
    *) fail "stealer could not claim after paused claimant backed off: $out" ;;
  esac
  pid=${out#*pid=}; pid=${pid%% *}
  [ -n "$pid" ] || fail "stealer claim did not record a pid: $out"
  pass "paused mid-acquire claimant backs off to active stealer"
}

test_watch_restart_rejects_reused_pid() {
  local dir state fakebin out live pid i
  dir=$(make_case restart-reused-pid)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/restart.out"
  mark_pr_check_migration_complete "$state"
  sleep 300 &
  live=$!
  mkdir "$state/.watch.lock"
  printf '%s\n' "$live" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "stale watcher identity" > "$state/.watch.lock/pid-identity"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" --restart > "$out" &
  pid=$!
  i=0
  while [ "$i" -lt 80 ] && is_live_non_zombie "$pid"; do
    sleep 0.1
    i=$((i + 1))
  done
  is_live_non_zombie "$pid" \
    && fail "restart did not surface recovery after replacing a reused-pid lock"
  wait "$pid" 2>/dev/null || true
  grep -F 'check: rearm-resurface' "$out" >/dev/null \
    || fail "restart replaced reused-pid lock without surfacing recovery: $(cat "$out")"
  is_live_non_zombie "$live" || fail "restart killed a reused unrelated pid"
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  pass "watch restart preserves recovery without signaling a reused pid"
}

test_watch_restart_attaches_to_healthy_peer() {
  local dir state fakebin out peer_ready peer identity armpid status i
  dir=$(make_case restart-healthy-peer)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/restart.out"
  peer_ready="$dir/peer.ready"
  mark_pr_check_migration_complete "$state"
  node -e 'const fs = require("node:fs"); process.on("SIGTERM", () => {}); fs.writeFileSync(process.argv[1], "ready\n"); setTimeout(() => {}, 300000)' "$peer_ready" &
  peer=$!
  i=0
  while [ "$i" -lt 50 ] && [ ! -s "$peer_ready" ]; do
    sleep 0.1
    i=$((i + 1))
  done
  if [ ! -s "$peer_ready" ]; then
    kill -KILL "$peer" 2>/dev/null || true
    wait "$peer" 2>/dev/null || true
    fail "TERM-resistant peer did not become ready"
  fi
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$peer") || fail "could not identify peer pid"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$peer" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  touch "$state/.last-watcher-beat"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_ATTACH_POLL=0.1 FM_ARM_CONFIRM_TIMEOUT=1 "$WATCH_ARM" --restart > "$out" &
  armpid=$!
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF "watcher: attached pid=$peer" "$out" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "watcher: attached pid=$peer" "$out" || fail "restart did not attach to the verified healthy peer: $(cat "$out")"
  is_live_non_zombie "$armpid" || fail "restart arm exited instead of following the healthy peer"
  is_live_non_zombie "$peer" || fail "restart killed a TERM-resistant peer unexpectedly"
  kill -KILL "$peer" 2>/dev/null || true
  wait "$peer" 2>/dev/null || true
  wait_for_exit "$armpid" 80
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "restart arm did not fail after its attached peer ended without a successor (status $status)"
  grep -qF 'watcher: FAILED - cycle ended without an actionable reason' "$out" || fail "restart arm did not surface the attached cycle end"
  pass "watch restart attaches to a verified healthy peer and later surfaces a successor gap"
}

test_watcher_self_evicts_on_lock_takeover() {
  local dir state fakebin out pid i lock_pid
  dir=$(make_case self-evict)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  i=0
  while [ "$i" -lt 80 ]; do
    [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$pid" ] \
      && [ -s "$state/.watch.lock/pid-identity" ] \
      && [ -e "$state/.last-watcher-beat" ] \
      && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$pid" ] \
    && [ -s "$state/.watch.lock/pid-identity" ] \
    && [ -e "$state/.last-watcher-beat" ] \
    || fail "watcher did not finish publishing its lock ownership"
  # Simulate a second watcher taking over the singleton lock. $$ (the test
  # runner) is a live pid that is not the watcher.
  printf '%s\n' "$$" > "$state/.watch.lock/pid"
  wait_for_exit "$pid" 60 || fail "watcher did not self-evict after lock takeover"
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  [ "$lock_pid" = "$$" ] || fail "self-evicting watcher clobbered the new holder's lock (got '$lock_pid')"
  pass "watcher self-evicts when the lock pid no longer names it"
}

test_arm_self_eviction_is_loud_without_successor() {
  local dir state fakebin armout armpid watcher_pid status i
  dir=$(make_case arm-self-evict)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  mark_pr_check_migration_complete "$state"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT=1 "$WATCH_ARM" > "$armout" &
  armpid=$!
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF 'watcher: started pid=' "$armout" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  watcher_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  grep -qF "watcher: started pid=$watcher_pid" "$armout" || fail "arm did not start before self-eviction check"

  # A live but identity-mismatched replacement lock makes the owned watcher
  # self-evict normally. With no verified successor, the arm must turn that
  # otherwise clean empty close into the typed nonzero failure.
  printf '%s\n' "$$" > "$state/.watch.lock/pid"
  wait_for_exit "$armpid" 80
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "self-evicted arm did not fail nonzero (status $status)"
  grep -qF 'watcher: FAILED - cycle ended without an actionable reason' "$armout" || fail "self-evicted arm omitted the typed cycle-end failure"
  grep -q "reason=unexpected-clean-exit" "$state/.watch-cycle-exits.log" || fail "self-evicted cycle was not classified in the lifecycle ledger"
  pass "arm turns clean self-eviction without a successor into a typed failure"
}

test_arm_attaches_and_waits_for_live_fresh_watcher() {
  local dir state fakebin out armout i wpid armpid status
  dir=$(make_case arm-attach)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  armout="$dir/arm.out"
  # A genuinely live watcher with a fresh beacon already holds the singleton.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wpid=$!
  i=0
  while [ "$i" -lt 60 ]; do
    [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] && [ -e "$state/.last-watcher-beat" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] || fail "seed watcher did not take the lock"
  # Arming must attach to the existing watcher, NOT start a second one, and NOT
  # exit while the seed still holds the healthy lock.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_ARM_ATTACH_POLL=0.1 FM_ARM_CONFIRM_TIMEOUT=1 "$WATCH_ARM" > "$armout" &
  armpid=$!
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF "watcher: attached pid=$wpid" "$armout" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "watcher: attached pid=$wpid" "$armout" || fail "arm did not report attach to the live watcher"
  ! grep -qF 'watcher: started' "$armout" || fail "arm started a second watcher behind a healthy one"
  ! grep -qF 'watcher: FAILED' "$armout" || fail "arm reported FAILED for a healthy watcher"
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] || fail "arm disturbed the healthy watcher's lock"
  is_live_non_zombie "$armpid" || fail "arm exited while the seed watcher was still healthy"
  # After the seed dies without a successor, the attached arm must fail loudly.
  kill "$wpid" 2>/dev/null || true
  wait "$wpid" 2>/dev/null || true
  wait_for_exit "$armpid" 80
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "attached arm did not fail after seed died (status $status)"
  grep -qF 'watcher: FAILED - cycle ended without an actionable reason' "$armout" || fail "attached arm did not emit the typed cycle-end failure"
  pass "arm attaches to a live fresh watcher and fails loudly when that cycle has no successor"
}

test_attached_arm_signal_is_recorded_in_cycle_ledger() {
  local dir state fakebin out armout i wpid armpid status
  dir=$(make_case attached-arm-signal-ledger)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  armout="$dir/arm.out"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wpid=$!
  i=0
  while [ "$i" -lt 60 ]; do
    [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] && [ -e "$state/.last-watcher-beat" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] || fail "seed watcher did not take the lock"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_ARM_ATTACH_POLL=0.1 FM_ARM_CONFIRM_TIMEOUT=1 "$WATCH_ARM" > "$armout" &
  armpid=$!
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF "watcher: attached pid=$wpid" "$armout" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "watcher: attached pid=$wpid" "$armout" || fail "arm did not report attach before signal"
  kill -TERM "$armpid" 2>/dev/null || fail "could not signal the attached arm"
  wait_for_exit "$armpid" 80
  status=$?
  [ "$status" -eq 143 ] || fail "attached arm did not exit with TERM status (got $status)"
  grep -q "arm_pid=$armpid.*watcher_pid=$wpid.*origin=attached.*exit_code=143.*signal=TERM.*reason=arm-interrupted" "$state/.watch-cycle-exits.log" \
    || fail "attached arm signal was not recorded in the lifecycle ledger"
  is_live_non_zombie "$wpid" || fail "signaling an attached arm terminated the peer watcher"
  kill "$wpid" 2>/dev/null || true
  wait "$wpid" 2>/dev/null || true
  pass "attached arm signals record a classified lifecycle entry"
}

test_arm_starts_and_self_heals() {
  # Arming with no confirmable watcher must FORK one and confirm it live + fresh
  # before reporting 'started' - whether the lock is empty (clean start) or held
  # by a dead pid with a fresh-looking leftover beacon (self-heal). It must never
  # report 'healthy' off a dead pid. One row per pre-state, one assertion block.
  local row dir state fakebin armout armpid i lock_pid dead_pid
  for row in clean dead-pid; do
    dir=$(make_case "arm-$row")
    state="$dir/state"
    fakebin="$dir/fakebin"
    armout="$dir/arm.out"
    dead_pid=
    if [ "$row" = dead-pid ]; then
      dead_pid=999999
      while kill -0 "$dead_pid" 2>/dev/null; do dead_pid=$((dead_pid + 1)); done
      mkdir "$state/.watch.lock"
      printf '%s\n' "$dead_pid" > "$state/.watch.lock/pid"
      printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
      printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
      printf '%s\n' "dead watcher identity" > "$state/.watch.lock/pid-identity"
      touch "$state/.last-watcher-beat"
    fi
    PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
    armpid=$!
    i=0
    while [ "$i" -lt 80 ]; do
      if [ "$row" = dead-pid ]; then
        is_live_non_zombie "$armpid" || break
      else
        grep -qF 'watcher: started pid=' "$armout" 2>/dev/null && break
      fi
      sleep 0.1; i=$((i + 1))
    done
    if [ "$row" = dead-pid ]; then
      is_live_non_zombie "$armpid" \
        && fail "arm did not surface recovery after reclaiming a dead-pid lock"
      wait "$armpid" 2>/dev/null || true
      grep -F 'check: rearm-resurface' "$armout" >/dev/null \
        || fail "arm reclaimed dead-pid lock without surfacing recovery: $(cat "$armout")"
      continue
    fi
    grep -qF 'watcher: started pid=' "$armout" || fail "arm ($row) did not report a started watcher"
    ! grep -qE 'watcher: (healthy|attached)' "$armout" || fail "arm ($row) wrongly reported attached/healthy instead of starting a fresh watcher"
    lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
    # The 'started' line prints only after the fresh watcher passed (live pid +
    # fresh beacon), so it doubles as proof the beacon was confirmed fresh.
    grep -F "watcher: started pid=$lock_pid (beacon fresh)" "$armout" >/dev/null \
      || fail "arm ($row) started line did not name the confirmed live watcher (lock '$lock_pid')"
    kill -0 "$lock_pid" 2>/dev/null || fail "arm ($row) confirmed-started watcher is not actually alive"
    kill "$armpid" "$lock_pid" 2>/dev/null || true
    wait "$armpid" 2>/dev/null || true
  done
  pass "arm starts cleanly and resurfaces recovery after a dead-pid lock"
}

test_arm_hup_cleans_child_and_temp_output() {
  local dir state fakebin armout i armpid lock_pid status
  dir=$(make_case arm-hup-cleanup)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
  armpid=$!
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF 'watcher: started pid=' "$armout" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF 'watcher: started pid=' "$armout" || fail "arm did not start before HUP cleanup check"
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  kill -HUP "$armpid" 2>/dev/null || fail "could not send HUP to arm"
  wait_for_exit "$armpid" 80
  status=$?
  [ "$status" -eq 129 ] || fail "arm did not exit with HUP status (got $status)"
  i=0
  while [ "$i" -lt 80 ] && is_live_non_zombie "$lock_pid"; do
    sleep 0.1
    i=$((i + 1))
  done
  ! is_live_non_zombie "$lock_pid" || fail "HUP cleanup left watcher child running"
  ! ls "$state"/.watch-arm-output.* >/dev/null 2>&1 || fail "HUP cleanup left temp output behind"
  pass "arm cleans child watcher and temp output on HUP"
}

test_arm_propagates_immediate_wake_before_confirmation() {
  local dir state fakebin armout drain_out check_file rc
  dir=$(make_case arm-immediate-wake)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  drain_out="$dir/drain.out"
  check_file="$state/task.check.sh"
  printf '%s\n' fm-pr-check-migration-scan-v1 > "$state/.pr-check-migration-scan-v1"
  printf '%s\n' fm-pr-check-migration-v1 > "$state/.pr-check-migration-v1"
  chmod 0600 "$state/.pr-check-migration-scan-v1" "$state/.pr-check-migration-v1"
  cat > "$check_file" <<'SH'
#!/usr/bin/env bash
printf 'merged: https://example.test/pr/7\n'
SH
  chmod 0700 "$check_file"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-check-register.sh" task >/dev/null \
    || fail "could not register immediate-wake custom check"
  rc=0
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=0 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" || rc=$?
  [ "$rc" -eq 0 ] || fail "arm returned non-zero for an immediate wake (status $rc): $(cat "$armout")"
  grep -F "check: $check_file: merged: https://example.test/pr/7" "$armout" >/dev/null || fail "arm did not propagate the immediate check wake"
  ! grep -qF 'watcher: FAILED' "$armout" || fail "arm printed FAILED after a valid immediate wake"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" || fail "drain after immediate arm wake failed"
  grep "$(printf '\tcheck\t')" "$drain_out" | grep -F "$check_file" | grep -F 'merged: https://example.test/pr/7' >/dev/null || fail "immediate check wake was not queued"
  pass "arm propagates an immediate watcher wake before confirmation"
}

test_arm_waits_for_peer_beacon_after_child_stands_down() {
  local dir state fakebin armout peer identity armpid status i
  dir=$(make_case arm-peer-startup-race)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  mark_pr_check_migration_complete "$state"
  sleep 300 &
  peer=$!
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$peer") || fail "could not identify peer pid"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$peer" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT=1 FM_ARM_ATTACH_POLL=0.1 "$WATCH_ARM" > "$armout" &
  armpid=$!
  # Synchronize on the owned child declining the live peer lock before making
  # the peer healthy. Sleeping for the same one-second budget as the arm made
  # this regression fixture race the confirmation deadline under full-suite
  # load, rather than testing the intended successor-handshake boundary.
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF "watcher: already running pid $peer" "$state"/.watch-arm-output.* 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "watcher: already running pid $peer" "$state"/.watch-arm-output.* 2>/dev/null \
    || fail "arm child did not stand down behind the peer watcher"
  touch "$state/.last-watcher-beat"
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF "watcher: attached pid=$peer" "$armout" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "watcher: attached pid=$peer" "$armout" || fail "arm did not wait for and attach to the peer watcher: $(cat "$armout")"
  ! grep -qF 'watcher: FAILED' "$armout" || fail "arm falsely reported FAILED during peer startup race"
  is_live_non_zombie "$armpid" || fail "arm exited while the peer was still healthy"
  # After the peer dies without a successor, the attached arm must fail loudly.
  kill "$peer" 2>/dev/null || true
  wait "$peer" 2>/dev/null || true
  wait_for_exit "$armpid" 80
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "attached arm did not fail after peer died (status $status): $(cat "$armout")"
  grep -qF 'watcher: FAILED - cycle ended without an actionable reason' "$armout" || fail "peer-attached arm did not emit the typed cycle-end failure"
  pass "arm attaches to a peer watcher after child stands down and surfaces a missing successor"
}

test_arm_fails_loud_when_no_fresh_watcher_confirmable() {
  local dir state fakebin armout live armpid status
  dir=$(make_case arm-failed-stale)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  mark_pr_check_migration_complete "$state"
  sleep 300 &
  live=$!
  # A live process holds the lock but is NOT a confirmable watcher (no identity),
  # and the beacon is stale. The fresh child cannot steal a LIVE lock, so no
  # watcher can ever be confirmed - the honest answer is FAILED, not healthy.
  mkdir "$state/.watch.lock"
  printf '%s\n' "$live" > "$state/.watch.lock/pid"
  touch -t 200001010000 "$state/.last-watcher-beat"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT=3 "$WATCH_ARM" > "$armout" &
  armpid=$!
  wait_for_exit "$armpid" 120
  status=$?
  [ "$status" -ne 124 ] || fail "arm never returned for an unconfirmable watcher"
  [ "$status" -ne 0 ] || fail "arm exited zero when no fresh watcher could be confirmed"
  grep -F 'watcher: FAILED' "$armout" >/dev/null || fail "arm did not print a typed FAILED line"
  ! grep -qE 'watcher: (healthy|attached)' "$armout" || fail "arm reported attached/healthy off a stale beacon"
  ! grep -qF 'watcher: started' "$armout" || fail "arm falsely reported started"
  is_live_non_zombie "$live" || fail "arm killed the unrelated live lock holder"
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  pass "arm reports FAILED and exits non-zero when no fresh watcher can be confirmed"
}

# start_gated_migration <dir> <name>
# Runs a real migration whose under-lock scan blocks on "$dir/<name>.release",
# so a concurrent process can observe a migration holding the watcher lock for
# as long as the test needs. Sets GATED_PID; "$dir/<name>.gate" appears once the
# migration is under the lock.
GATED_PID=
start_gated_migration() {
  local dir=$1 name=$2 gatebin state real_basename i
  state="$dir/state"
  gatebin="$dir/gatebin-$name"
  real_basename=$(command -v basename)
  mkdir -p "$gatebin"
  # Lock acquisition itself calls basename before any pid is claimed; only a
  # call made while the lock records a holder is the migration's under-lock scan.
  cat > "$gatebin/basename" <<SH
#!/usr/bin/env bash
if [ -s '$state/.watch.lock/pid' ]; then
  : > '$dir/$name.gate'
  while [ ! -e '$dir/$name.release' ]; do sleep 0.02; done
fi
exec '$real_basename' "\$@"
SH
  chmod +x "$gatebin/basename"
  PATH="$gatebin:$PATH" FM_HOME="$dir" "$ROOT/bin/fm-pr-check-migrate.sh" > "$dir/$name.out" 2> "$dir/$name.err" &
  GATED_PID=$!
  i=0
  while [ "$i" -lt 100 ] && [ ! -e "$dir/$name.gate" ]; do sleep 0.05; i=$((i + 1)); done
  [ -e "$dir/$name.gate" ] || fail "gated migration never reached its under-lock scan"
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$GATED_PID" ] \
    || fail "gated migration did not hold the watcher lock at its scan"
}

test_arm_confirmation_waits_behind_sibling_migration() {
  # A PR check migration started elsewhere (a crewmate registering a PR check,
  # a session-start bootstrap) can hold the watcher lock for longer than the
  # confirmation budget. The arm's fresh child waits behind it, so the budget
  # must count from the migration's release, not from the fork; otherwise both
  # bounded Stop-owned attempts land inside one migration window and supervision
  # gives up while the home is being recovered.
  local dir state fakebin armout armpid migrate_pid lock_pid i
  dir=$(make_case arm-sibling-migration)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  printf 'window=fm-task-a
pr=https://github.com/o/r/pull/9
' > "$state/task-a.meta"
  printf 'legacy poll bytes
' > "$state/task-a.check.sh"
  chmod 0600 "$state/task-a.meta" "$state/task-a.check.sh"
  start_gated_migration "$dir" sibling
  migrate_pid=$GATED_PID

  # The budget restarts on the migration's release, so after it the child must
  # finish its own migration, claim the lock, and beat inside CONFIRM_TIMEOUT
  # to CONFIRM_TIMEOUT+1 seconds; a 1s budget is too tight for that on a loaded
  # machine, while the hold below still outlasts the budget plus its second of
  # slack, so only the extension can keep this arm alive.
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT=4 "$WATCH_ARM" > "$armout" &
  armpid=$!
  # Hold the lock well past the confirmation budget.
  sleep 7
  is_live_non_zombie "$armpid" || fail "arm gave up while a sibling migration held the lock: $(cat "$armout")"
  ! grep -qF 'watcher: FAILED' "$armout" || fail "arm reported FAILED behind a sibling migration: $(cat "$armout")"
  : > "$dir/sibling.release"
  wait "$migrate_pid" || fail "sibling migration failed: $(cat "$dir/sibling.err")"
  i=0
  while [ "$i" -lt 150 ] && ! grep -qF 'watcher: started pid=' "$armout" 2>/dev/null; do
    sleep 0.1; i=$((i + 1))
  done
  grep -qF 'watcher: started pid=' "$armout" || fail "arm did not start a watcher after the sibling migration released: $(cat "$armout")"
  ! grep -qF 'watcher: FAILED' "$armout" || fail "arm printed FAILED after the sibling migration released: $(cat "$armout")"
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  grep -F "watcher: started pid=$lock_pid (beacon fresh)" "$armout" >/dev/null \
    || fail "arm started line did not name the confirmed live watcher (lock '$lock_pid')"
  kill "$armpid" "$lock_pid" 2>/dev/null || true
  wait "$armpid" 2>/dev/null || true
  pass "arm confirmation budget counts from a sibling migration's release"
}

test_arm_fails_loud_when_migration_hold_never_releases() {
  # A recorded migration hold extends the confirmation budget, but only up to a
  # ceiling: a migration that wedges under the lock must still end in the
  # confirmation-timeout FAILED line so the bounded auto-arm can move on, and
  # the wedged holder must be left for inspection rather than killed.
  local dir state fakebin armout armpid migrate_pid status i
  dir=$(make_case arm-wedged-migration)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  printf 'window=fm-task-a
pr=https://github.com/o/r/pull/9
' > "$state/task-a.meta"
  printf 'legacy poll bytes
' > "$state/task-a.check.sh"
  chmod 0600 "$state/task-a.meta" "$state/task-a.check.sh"
  start_gated_migration "$dir" sibling
  migrate_pid=$GATED_PID

  # The child's own migration waits far longer than the arm's ceiling
  # (CONFIRM_TIMEOUT + GRACE + 1), so only the ceiling can end this arm.
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT=1 FM_GUARD_GRACE=1 FM_WATCHER_STALE_GRACE=300 "$WATCH_ARM" > "$armout" &
  armpid=$!
  wait_for_exit "$armpid" 300
  status=$?
  [ "$status" -ne 124 ] || fail "arm never returned while a migration hold stayed wedged: $(cat "$armout")"
  [ "$status" -ne 0 ] || fail "arm exited zero behind a wedged migration hold: $(cat "$armout")"
  grep -qF 'watcher: FAILED - no live watcher with a fresh beacon' "$armout" \
    || fail "arm did not end in the confirmation-timeout FAILED line: $(cat "$armout")"
  ! grep -qF 'watcher: started' "$armout" || fail "arm falsely reported started: $(cat "$armout")"
  is_live_non_zombie "$migrate_pid" || fail "arm killed the wedged migration holder"
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$migrate_pid" ] \
    || fail "wedged migration lost the watcher lock while the arm gave up"
  : > "$dir/sibling.release"
  wait "$migrate_pid" || fail "released migration failed: $(cat "$dir/sibling.err")"
  i=0
  while [ "$i" -lt 100 ] && [ -e "$state/.watch.lock" ]; do sleep 0.1; i=$((i + 1)); done
  pass "arm confirmation ends in FAILED when a migration hold never releases"
}

test_watch_claims_lock_after_recorded_migration_hold_releases() {
  # A queued migration can win the lock in the instant between the watcher's
  # own pre-lock migration returning and its acquire. That recorded hold is not
  # a peer watcher: the watcher waits for its release and then claims the lock
  # instead of exiting as "already running" or off a stale heartbeat.
  local dir state fakebin out err holder identity pid i lock_pid
  dir=$(make_case watch-behind-migration-hold)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  err="$dir/watch.err"
  mark_pr_check_migration_complete "$state"
  sleep 300 &
  holder=$!
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$holder") || fail "could not identify the migration holder pid"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$holder" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  printf '%s\n' migration > "$state/.watch.lock/role"
  touch -t 200001010000 "$state/.last-watcher-beat"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2> "$err" &
  pid=$!
  sleep 1
  is_live_non_zombie "$pid" || fail "watcher exited instead of waiting behind a recorded migration hold: $(cat "$out" "$err")"
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$holder" ] \
    || fail "watcher disturbed the migration hold while waiting"
  rm -rf "$state/.watch.lock"
  i=0
  while [ "$i" -lt 100 ]; do
    lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
    [ "$lock_pid" = "$pid" ] && [ -n "$(find "$state" -maxdepth 1 -name .last-watcher-beat -newer "$out" 2>/dev/null)" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$lock_pid" = "$pid" ] || fail "watcher did not claim the lock after the migration released: $(cat "$out" "$err")"
  [ -n "$(find "$state" -maxdepth 1 -name .last-watcher-beat -newer "$out" 2>/dev/null)" ] || fail "watcher did not beat after claiming the lock"
  is_live_non_zombie "$pid" || fail "watcher exited after claiming the lock: $(cat "$out" "$err")"
  ! grep -qF 'already running' "$out" "$err" || fail "watcher treated the migration hold as a running watcher: $(cat "$out" "$err")"
  ! grep -qF 'heartbeat is stale' "$err" || fail "watcher treated the migration hold as a stale watcher: $(cat "$err")"
  kill "$pid" "$holder" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  pass "watcher claims the lock once a recorded migration hold releases"
}

test_watch_waits_for_holder_inside_settle_grace_until_annotated() {
  # A migration publishes its pid on acquire and records its role a few forks
  # later. A watcher whose acquire lands inside that window sees a live holder
  # with no role yet; while the lock is younger than the mid-acquire settle
  # grace it must keep retrying, then follow the recorded hold to its release.
  local dir state fakebin out err holder identity pid i lock_pid
  dir=$(make_case watch-behind-settling-hold)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  err="$dir/watch.err"
  mark_pr_check_migration_complete "$state"
  sleep 300 &
  holder=$!
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$holder") || fail "could not identify the settling holder pid"
  touch -t 200001010000 "$state/.last-watcher-beat"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$holder" > "$state/.watch.lock/pid"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_LOCK_STALE_AFTER=10 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2> "$err" &
  pid=$!
  sleep 1
  is_live_non_zombie "$pid" || fail "watcher exited on a live holder still inside the settle grace: $(cat "$out" "$err")"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  printf '%s\n' migration > "$state/.watch.lock/role"
  sleep 1
  is_live_non_zombie "$pid" || fail "watcher exited once the holder recorded its migration role: $(cat "$out" "$err")"
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$holder" ] \
    || fail "watcher disturbed the settling hold while waiting"
  rm -rf "$state/.watch.lock"
  i=0
  while [ "$i" -lt 100 ]; do
    lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
    [ "$lock_pid" = "$pid" ] && [ -n "$(find "$state" -maxdepth 1 -name .last-watcher-beat -newer "$out" 2>/dev/null)" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$lock_pid" = "$pid" ] || fail "watcher did not claim the lock after the settled migration released: $(cat "$out" "$err")"
  [ -n "$(find "$state" -maxdepth 1 -name .last-watcher-beat -newer "$out" 2>/dev/null)" ] || fail "watcher did not beat after claiming the lock"
  ! grep -qF 'already running' "$out" "$err" || fail "watcher treated the settling hold as a running watcher: $(cat "$out" "$err")"
  ! grep -qF 'heartbeat is stale' "$err" || fail "watcher treated the settling hold as a stale watcher: $(cat "$err")"
  kill "$pid" "$holder" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  pass "watcher retries inside the settle grace and follows the hold once it is recorded"
}

test_watch_stands_down_at_once_behind_recorded_peer() {
  # A holder that has already recorded itself as this home's watcher has
  # nothing left to settle: a second watcher must stand down immediately, not
  # wait out the mid-acquire settle grace, because that wait is charged to the
  # arm's confirmation budget.
  local dir state fakebin out err peer identity pid status
  dir=$(make_case watch-behind-recorded-peer)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  err="$dir/watch.err"
  mark_pr_check_migration_complete "$state"
  sleep 300 &
  peer=$!
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$peer") || fail "could not identify the peer pid"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$peer" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  touch "$state/.last-watcher-beat"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_LOCK_STALE_AFTER=10 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2> "$err" &
  pid=$!
  wait_for_exit "$pid" 30
  status=$?
  [ "$status" -ne 124 ] || fail "watcher waited out the settle grace behind a recorded peer: $(cat "$out" "$err")"
  [ "$status" -eq 0 ] || fail "watcher did not stand down cleanly behind a recorded peer (status $status): $(cat "$err")"
  grep -qF "watcher: already running pid $peer" "$out" || fail "watcher did not report the recorded peer: $(cat "$out" "$err")"
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$peer" ] || fail "watcher disturbed the recorded peer's lock"
  is_live_non_zombie "$peer" || fail "watcher killed the recorded peer"
  kill "$peer" 2>/dev/null || true
  wait "$peer" 2>/dev/null || true
  pass "watcher stands down immediately behind a recorded peer"
}

test_cycle_exit_ledger_links_successor_and_stays_bounded() {
  local dir state fakebin armout check_file first_arm successor_arm successor_pid i size iteration
  dir=$(make_case cycle-ledger)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/first-arm.out"
  check_file="$state/task.check.sh"
  mark_pr_check_migration_complete "$state"
  cat > "$check_file" <<'SH'
#!/usr/bin/env bash
printf 'done: synthetic cycle\n'
SH
  chmod 0700 "$check_file"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-check-register.sh" task >/dev/null \
    || fail "could not register cycle-ledger check"

  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=0 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
  first_arm=$!
  wait "$first_arm" || fail "first ledger cycle did not surface its actionable wake"
  grep -q "arm_pid=$first_arm.*reason=actionable-check.*successor=none" "$state/.watch-cycle-exits.log" \
    || fail "first ledger record omitted its actionable classification"
  drain_and_ack "$state" || fail "first ledger wake handling acknowledgement failed"

  rm -f "$check_file" "$state/task.check-trust"
  armout="$dir/successor-arm.out"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_WATCH_PREDECESSOR_ARM_PID="$first_arm" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
  successor_arm=$!
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF 'watcher: started pid=' "$armout" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  successor_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  grep -qF "watcher: started pid=$successor_pid" "$armout" || fail "successor ledger cycle did not start"
  grep -q "arm_pid=$first_arm.*successor=started:$successor_pid" "$state/.watch-cycle-exits.log" \
    || fail "predecessor ledger record was not linked to its verified successor"
  kill -HUP "$successor_arm" 2>/dev/null || true
  wait "$successor_arm" 2>/dev/null || true
  # The forced interruption is a watcher-down interval. Consume the prior
  # delivered wake before beginning independent ledger cycles, just as the
  # recovery handling turn does, so this fixture does not intentionally carry a
  # durable wake into the next arm.
  drain_and_ack "$state" || fail "recovery drain after forced arm interruption failed"

  # Produce enough short cycles to cross a deliberately small cap. The cap is
  # applied by the arm layer itself and keeps only complete ledger records.
  iteration=0
  while [ "$iteration" -lt 6 ]; do
    armout="$dir/bounded-$iteration.out"
    PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_WATCH_CYCLE_LOG_MAX_BYTES=1400 FM_WATCH_CYCLE_LOG_KEEP_LINES=2 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
    successor_arm=$!
    i=0
    while [ "$i" -lt 80 ]; do
      grep -qF 'watcher: started pid=' "$armout" 2>/dev/null && break
      sleep 0.1
      i=$((i + 1))
    done
    grep -qF 'watcher: started pid=' "$armout" || fail "bounded ledger cycle $iteration did not start"
    kill -HUP "$successor_arm" 2>/dev/null || true
    wait "$successor_arm" 2>/dev/null || true
    drain_and_ack "$state" \
      || fail "recovery drain after bounded ledger cycle $iteration failed"
    iteration=$((iteration + 1))
  done
  size=$(wc -c < "$state/.watch-cycle-exits.log" | tr -d '[:space:]')
  [ "$size" -le 1400 ] || fail "cycle ledger exceeded its configured cap ($size bytes)"
  ! grep -v '^arm_pid=.*watcher_pid=.*started_at=.*ended_at=.*exit_code=.*signal=.*reason=.*beacon_age=.*lock_before=.*lock_after=.*successor=' "$state/.watch-cycle-exits.log" | grep . >/dev/null \
    || fail "bounded lifecycle ledger contains a partial or malformed record"
  pass "cycle-exit ledger links a verified successor and remains size-capped"
}

test_stopped_watcher_is_live_but_stale_then_exit_is_classified() {
  local dir state fakebin armout armpid watcher_pid i status
  dir=$(make_case stopped-watcher)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  mark_pr_check_migration_complete "$state"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
  armpid=$!
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF 'watcher: started pid=' "$armout" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  watcher_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  grep -qF "watcher: started pid=$watcher_pid" "$armout" || fail "load counterfactual watcher did not start"

  kill -STOP "$watcher_pid" 2>/dev/null || fail "could not SIGSTOP watcher"
  touch -t 200001010000 "$state/.last-watcher-beat"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_alive "$2"' _ "$LIB" "$watcher_pid" \
    || fail "SIGSTOP watcher was not classified as a live pid"
  if FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_watcher_healthy "$2" "$3" 300 "$4"' _ "$LIB" "$state" "$WATCH" "$dir"; then
    fail "SIGSTOP watcher with a stale beacon was classified healthy"
  fi

  kill -CONT "$watcher_pid" 2>/dev/null || true
  kill -TERM "$watcher_pid" 2>/dev/null || true
  wait_for_exit "$armpid" 80
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "terminated stopped-watcher cycle did not surface nonzero (status $status)"
  grep -Eq 'reason=(nonzero-exit|signal-exit)' "$state/.watch-cycle-exits.log" \
    || fail "terminated watcher exit was not classified in the lifecycle ledger"
  pass "SIGSTOP distinguishes live PID from stale beacon and termination records the exit class"
}

test_pid_identity_is_locale_invariant() {
  # The portable fallback records its process identity under one locale, then
  # arm/guard/turn-end re-read it under the machine's ambient locale. ps's lstart
  # date format follows LC_TIME, so an unpinned read on a non-C locale (e.g. ko_KR)
  # would reject a genuinely live watcher. The fallback pins LC_ALL=C inside
  # fm_pid_identity, so its output must be byte-identical regardless of the caller's
  # exported LC_ALL/LC_TIME. This stays deterministic on CI even where an alternate
  # locale like ko_KR.UTF-8 is not installed (the equality then holds trivially).
  local live no_proc fakebin locale_log baseline via_lc_all via_lc_time
  local real_first real_second observed
  sleep 300 &
  live=$!
  no_proc="$TMP_ROOT/no-proc"
  fakebin="$TMP_ROOT/locale-ps"
  locale_log="$TMP_ROOT/locale-ps.observed"
  mkdir -p "$fakebin"
  : > "$locale_log"
  # The stub renders lstart through date under whatever locale it inherits, so its
  # output really does change when the caller's locale leaks through. Dropping the
  # LC_ALL=C pin in fm_pid_identity therefore breaks the equality assertions below
  # on any host with a second locale installed, and the recorded LC_ALL below keeps
  # the pin asserted even where ko_KR.UTF-8 is missing and date falls back to C.
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${LC_ALL-<unset>}" >> "$FAKE_PS_LOCALE_LOG"
stamp=$(date -d @1784094040 '+%a %b %e %H:%M:%S %Y' 2>/dev/null) \
  || stamp=$(date -r 1784094040 '+%a %b %e %H:%M:%S %Y' 2>/dev/null) \
  || stamp='Mon Jul 28 20:00:00 2026'
printf '%s sleep 300\n' "$stamp"
SH
  chmod +x "$fakebin/ps"
  baseline=$(PATH="$fakebin:$PATH" FAKE_PS_LOCALE_LOG="$locale_log" FM_PROC_ROOT_OVERRIDE="$no_proc" LC_ALL=C bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  via_lc_all=$(PATH="$fakebin:$PATH" FAKE_PS_LOCALE_LOG="$locale_log" FM_PROC_ROOT_OVERRIDE="$no_proc" LC_ALL=ko_KR.UTF-8 bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  via_lc_time=$(PATH="$fakebin:$PATH" FAKE_PS_LOCALE_LOG="$locale_log" FM_PROC_ROOT_OVERRIDE="$no_proc" LC_TIME=ko_KR.UTF-8 bash -c 'unset LC_ALL; . "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  # Keep the real ps fallback exercised wherever it supports the portable -o fields.
  real_first=
  real_second=
  if LC_ALL=C ps -p "$live" -o lstart= -o command= >/dev/null 2>&1; then
    real_first=$(FM_PROC_ROOT_OVERRIDE="$no_proc" LC_ALL=C bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
    real_second=$(FM_PROC_ROOT_OVERRIDE="$no_proc" LC_TIME=ko_KR.UTF-8 bash -c 'unset LC_ALL; . "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  fi
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  [ -n "$baseline" ] || fail "fm_pid_identity produced no baseline identity under LC_ALL=C"
  [ "$via_lc_all" = "$baseline" ] || fail "fm_pid_identity varied with exported LC_ALL (got '$via_lc_all', want '$baseline')"
  [ "$via_lc_time" = "$baseline" ] || fail "fm_pid_identity varied with exported LC_TIME (got '$via_lc_time', want '$baseline')"
  while read -r observed; do
    [ "$observed" = C ] || fail "fm_pid_identity invoked ps without pinning LC_ALL=C (saw '$observed')"
  done < "$locale_log"
  if [ -n "$real_first" ]; then
    [ "$real_second" = "$real_first" ] \
      || fail "real ps fallback varied with exported LC_TIME (got '$real_second', want '$real_first')"
    pass "fm_pid_identity real ps fallback is locale-invariant"
  else
    pass "real ps fallback locale check skipped where ps -o lstart= is unsupported"
  fi
  pass "fm_pid_identity is locale-invariant across LC_ALL/LC_TIME"
}

write_fake_proc_identity() {
  local proc_root=$1 pid=$2 starttime=$3
  mkdir -p "$proc_root/$pid"
  printf '%s\n' "$pid (watcher ) with spaces) S 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 $starttime 20 21 22" > "$proc_root/$pid/stat"
  printf 'bash\0/path with spaces/fm-watch.sh\0--flag\0' > "$proc_root/$pid/cmdline"
}

test_proc_pid_identity_ignores_wall_clock_and_detects_pid_reuse() {
  local dir state proc_root pid identity_key before after_time_jump after_pid_reuse
  dir=$(make_case proc-pid-identity)
  state="$dir/state"
  proc_root="$dir/proc"
  pid=4242
  identity_key=proc-starttime
  [ "$(uname)" != Linux ] || identity_key=linux-starttime
  mkdir -p "$proc_root"
  printf 'btime 1784094040\n' > "$proc_root/stat"
  write_fake_proc_identity "$proc_root" "$pid" 987654

  before=$(FM_PROC_ROOT_OVERRIDE="$proc_root" FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$pid") \
    || fail "could not read initial fake Linux process identity"
  printf 'btime 1784094016\n' > "$proc_root/stat"
  after_time_jump=$(FM_PROC_ROOT_OVERRIDE="$proc_root" FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$pid") \
    || fail "could not re-read fake Linux process identity after btime change"

  [ "$after_time_jump" = "$before" ] \
    || fail "/proc process identity changed with btime (before '$before', after '$after_time_jump')"
  [ "$before" = "$identity_key=987654 cmdline-hex=62617368002f706174682077697468207370616365732f666d2d77617463682e7368002d2d666c616700" ] \
    || fail "/proc process identity did not combine parsed starttime field 22 with the full cmdline ('$before')"
  pass "/proc process identity ignores simulated btime changes"

  write_fake_proc_identity "$proc_root" "$pid" 987655
  after_pid_reuse=$(FM_PROC_ROOT_OVERRIDE="$proc_root" FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$pid") \
    || fail "could not read reused fake /proc pid identity"
  [ "$after_pid_reuse" != "$before" ] || fail "/proc process identity missed changed starttime for reused pid"
  pass "/proc process identity detects pid reuse"
}

test_stale_watch_reclaim_publishes_before_clear() {
  local dir state lockdir rc token
  dir=$(make_case stale-watch-publish-before-clear)
  state="$dir/state"
  lockdir="$state/.watch.lock"
  mkdir -p "$lockdir"
  printf '99999999\n' > "$lockdir/pid"

  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_remove_path() {
      if [ "$1" = "$STATE/.watch.lock" ]; then
        kill -KILL "${BASHPID:-$$}"
      fi
      return 1
    }
    fm_lock_try_acquire "$2"
  ' _ "$LIB" "$lockdir" >/dev/null 2>&1
  rc=$?
  [ "$rc" -ne 0 ] || fail "interrupted stale watcher reclaim unexpectedly completed"
  [ -e "$lockdir" ] || [ -L "$lockdir" ] \
    || fail "stale watcher lock cleared before recovery publication boundary"
  token=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_recovery_marker_read "$2" || exit 1
    printf "%s\n" "$FM_RECOVERY_MARKER_TOKEN"
  ' _ "$LIB" "$state/.watcher-down") \
    || fail "stale watcher reclaim interruption left no durable recovery evidence"
  case "$token" in
    pending:downtime:*) ;;
    *) fail "stale watcher reclaim published invalid recovery evidence: $token" ;;
  esac

  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$2" || exit 1
    fm_lock_release "$2"
  ' _ "$LIB" "$lockdir" \
    || fail "successor could not reclaim watcher lock after interrupted clear"
  pass "stale watcher reclaim publishes durable recovery evidence before clear"
}

test_msys_pid_identity_uses_proc() {
  local live identity
  case "$(uname)" in
    MSYS*|MINGW*|CYGWIN*) ;;
    *)
      pass "MSYS /proc process identity regression skipped on non-Windows host"
      return
      ;;
  esac
  sleep 300 &
  live=$!
  identity=$(bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  case "$identity" in
    proc-starttime=*" cmdline-hex="*) ;;
    *) fail "MSYS process identity did not use compatible /proc fields ('$identity')" ;;
  esac
  pass "MSYS process identity uses compatible /proc fields"
}


# Deterministic process tables keep PID reuse and zombie recovery independent of
# scheduler timing, while the real test shell remains the acquiring process.
test_coordination_reused() {
  local dir state
  dir=$(make_case coordination-reused)
  state="$dir/state"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_pid_alive() { return 0; }
    fm_pid_identity() { printf "incarnation-%s\n" "$1"; }
    for lock in "$STATE/.wake-queue.lock" "$STATE/.watcher-down.lock"; do
      mkdir "$lock"
      printf "4242\n" > "$lock/pid"
      printf "old-incarnation\n" > "$lock/pid-identity"
      fm_lock_try_acquire "$lock" || exit 11
      fm_lock_release "$lock"
    done
  ' _ "$LIB" || fail "generic queue/recovery locks did not recover a reused live PID"
  pass "coordination: queue and recovery locks reject reused PID ownership"
}

test_coordination_zombie() {
  local dir state
  dir=$(make_case coordination-zombie)
  state="$dir/state"
  write_fake_proc_identity "$dir/proc" "$$" 123
  sed 's/) S /) Z /' "$dir/proc/$$/stat" > "$dir/stat"
  mv "$dir/stat" "$dir/proc/$$/stat"
  # kill -0 on the test shell succeeds; the process table must override it.
  FM_PROC_ROOT_OVERRIDE="$dir/proc" FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_pid_alive "$2" && exit 11
    # Keep the fake process table self-contained on hosts whose ps fallback
    # lacks lstart/command (MSYS); this case isolates zombie classification.
    fm_pid_identity() { printf "fixture-incarnation-%s\n" "$1"; }
    mkdir "$STATE/.wake-queue.lock"
    printf "%s\n" "$2" > "$STATE/.wake-queue.lock/pid"
    fm_lock_try_acquire "$STATE/.wake-queue.lock" || exit 12
    fm_lock_release "$STATE/.wake-queue.lock"
  ' _ "$LIB" "$$" || fail "a zombie PID still blocks generic lock acquisition"
  pass "coordination: zombie holders are reclaimable"
}

test_coordination_bounded() {
  local dir state rc pid
  dir=$(make_case coordination-bounded)
  state="$dir/state"
  # Use a live legacy owner: missing incarnation evidence must not permit theft.
  mkdir "$state/.wake-queue.lock"
  printf '%s\n' "$$" > "$state/.wake-queue.lock/pid"
  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$STATE/.wake-queue.lock" 1
  ' _ "$LIB" > "$dir/out" 2> "$dir/err" &
  pid=$!
  wait_for_exit "$pid" 50 || rc=$?
  [ "$rc" -eq 75 ] || fail "bounded acquisition did not return unavailable (75), got $rc"
  grep -F 'lock unavailable:' "$dir/err" >/dev/null || fail "bounded acquisition did not explain the unavailable lock"
  [ "$(cat "$state/.wake-queue.lock/pid")" = "$$" ] || fail "bounded acquisition stole a live legacy holder"
  pass "coordination: bounded waits report unavailable and preserve live legacy holders"
}

test_coordination_callers() {
  local dir state lock operation rc pid
  dir=$(make_case coordination-callers)
  state="$dir/state"
  for operation in append recovery snapshot arm-check arm-marker drain; do
    lock="$state/.wake-queue.lock"
    case "$operation" in recovery|snapshot|arm-marker) lock="$state/.watcher-down.lock" ;; esac
    mkdir "$lock"
    printf '%s\n' "$$" > "$lock/pid"
    rc=0
    FM_WAKE_LOCK_TIMEOUT=0 FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      case "$2" in
        append) fm_wake_append check test "check: test" ;;
        recovery) fm_recovery_marker_publish "$STATE/.watcher-down" ;;
        snapshot) fm_recovery_marker_snapshot "$STATE/.watcher-down" ;;
        arm-check|arm-marker) fm_recovery_marker_arm_check "$STATE/.watcher-down" ;;
        drain) "$3" ;;
      esac
    ' _ "$LIB" "$operation" "$DRAIN" > "$dir/$operation.out" 2> "$dir/$operation.err" &
    pid=$!
    wait_for_exit "$pid" 50 || rc=$?
    [ "$rc" -eq 75 ] || fail "$operation did not propagate lock unavailable (75), got $rc"
    [ ! -e "$state/.wake-queue" ] || fail "$operation wrote a queue without acquiring its lock"
    [ ! -e "$state/.watcher-down" ] || fail "$operation wrote recovery without acquiring its lock"
    [ "$(cat "$lock/pid")" = "$$" ] || fail "$operation stole a live legacy holder"
    rm "$lock/pid"
    rmdir "$lock"
  done
  pass "coordination: queue, recovery, and drain callers propagate bounded failure without writing"
}

test_coordination_live() {
  local dir state
  dir=$(make_case coordination-live)
  state="$dir/state"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    mkdir "$STATE/.fixture.lock"
    printf "%s\n" "$2" > "$STATE/.fixture.lock/pid"
    fm_pid_identity "$2" > "$STATE/.fixture.lock/pid-identity" || exit 10
    touch -t 200001010000 "$STATE/.fixture.lock"
    fm_lock_try_acquire "$STATE/.fixture.lock" && exit 11
    [ "$(cat "$STATE/.fixture.lock/pid")" = "$2" ] || exit 12
    # An unreadable identity is insufficient evidence of death or PID reuse.
    fm_pid_identity() { return 1; }
    fm_lock_try_acquire "$STATE/.fixture.lock" && exit 13
    [ "$(cat "$STATE/.fixture.lock/pid")" = "$2" ] || exit 14
  ' _ "$LIB" "$$" > "$dir/out" 2> "$dir/err" || fail "an old live holder or unknown incarnation was stolen"
  pass "coordination: live slow holders and unknown identities remain protected"
}

test_coordination_presentation() {
  local dir state pid rc=0 i=0 expired=0
  dir=$(make_case coordination-presentation)
  state="$dir/state"
  mkdir "$state/.status-presentation-lock"
  printf '%s\n' "$$" > "$state/.status-presentation-lock/pid"
  FM_BACKEND=tmux FM_WAKE_LOCK_TIMEOUT=0 FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/out" 2> "$dir/err" &
  pid=$!
  while is_live_non_zombie "$pid" && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  if is_live_non_zombie "$pid"; then
    expired=1
    # The drain can be waiting in a command substitution, where TERM to the
    # parent is deferred. Release only this fixture lock so all its children
    # can finish, rather than leaving an orphaned waiting subshell.
    rm "$state/.status-presentation-lock/pid"
    rmdir "$state/.status-presentation-lock"
  fi
  wait "$pid" || rc=$?
  [ "$rc" -ne 124 ] || fail "presentation runner timed out"
  [ "$expired" -eq 0 ] || fail "status presentation waited beyond the bounded supervision budget"
  grep -F 'lock unavailable:' "$dir/err" >/dev/null || fail "status presentation did not explain unavailable coordination"
  [ "$(cat "$state/.status-presentation-lock/pid")" = "$$" ] || fail "status presentation stole a live holder"
  pass "coordination: status presentation returns within its lock budget"
}

test_coordination_recorded() {
  local dir state
  dir=$(make_case coordination-recorded)
  state="$dir/state"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$STATE/.fixture.lock" || exit 10
    current=${BASHPID:-$$}
    expected=$(fm_pid_identity "$current") || exit 11
    [ "$(cat "$STATE/.fixture.lock/pid-identity")" = "$expected" ] || exit 12
    # A late release by a reused PID must preserve the replacement record.
    printf "another-incarnation\n" > "$STATE/.fixture.lock/pid-identity"
    fm_lock_release "$STATE/.fixture.lock"
    [ -L "$STATE/.fixture.lock" ] || exit 13
    fm_pid_identity() { return 1; }
    fm_lock_release "$STATE/.fixture.lock"
    [ -L "$STATE/.fixture.lock" ] || exit 14
  ' _ "$LIB" || fail "generic acquisition/release is not bound to process incarnation"
  pass "coordination: acquisition records incarnation and release preserves another owner"
}

test_coordination_serialized() {
  local dir state
  dir=$(make_case coordination-serialized)
  state="$dir/state"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    owner="$STATE/.watch.lock.owner.old"
    mkdir "$owner"
    printf "99999999\n" > "$owner/pid"
    printf "old-incarnation\n" > "$owner/pid-identity"
    ln -s "$owner" "$STATE/.watch.lock"
    _fm_recovery_marker_publish() {
      # A contender must not acquire the target while stale removal owns its
      # recovery-publication boundary, even though the old owner is dead.
      ( fm_lock_try_acquire "$STATE/.watch.lock" ) && exit 11
      printf "published\n" > "$STATE/publication"
    }
    fm_recovery_transition "$STATE/.watcher-down" clear-stale-lock "$STATE/.watch.lock" downtime "$owner" 99999999 old-incarnation || exit 12
    [ -e "$STATE/publication" ] || exit 13
    [ ! -e "$STATE/.watch.lock" ] && [ ! -L "$STATE/.watch.lock" ] || exit 14
    [ ! -e "$STATE/.watch.lock.steal" ] && [ ! -L "$STATE/.watch.lock.steal" ] || exit 15
  ' _ "$LIB" || fail "stale watcher removal was not serialized with acquisition"
  pass "coordination: stale removal excludes acquisition through recovery publication"
}

test_coordination_replacement() {
  local dir state home fakebin owner successor unrelated arm i identity original_pid successor_alive=0
  dir=$(make_case "coordination-replacement-${1:-different-pid}")
  state="$dir/state"
  home="$dir/home"
  fakebin="$dir/fakebin"
  owner="$state/.watch.lock.owner.old"
  successor="$state/.watch.lock.owner.successor"
  mkdir -p "$home/data" "$owner" "$successor"
  mark_pr_check_migration_complete "$state"
  sleep 300 &
  unrelated=$!
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$unrelated")
  original_pid=$$
  [ "${1:-}" != same-pid ] || original_pid=$unrelated
  printf '%s\n' "$original_pid" > "$owner/pid"
  printf 'old-incarnation\n' > "$owner/pid-identity"
  printf '%s\n' "$unrelated" > "$successor/pid"
  printf '%s\n' "$identity" > "$successor/pid-identity"
  for record in "$owner" "$successor"; do
    printf '%s\n' "$home" > "$record/fm-home"
    printf '%s\n' "$WATCH" > "$record/watcher-path"
  done
  ln -s "$owner" "$state/.watch.lock"
  touch "$state/.last-watcher-beat"
  # Replace A after restart reads A pid but before it checks/clears A. The
  # successor is live and identity-matched; it must survive the entire restart.
  cat > "$fakebin/cat" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  "$RACE_STATE/.watch.lock/pid"|"$RACE_OWNER/pid")
    if [ ! -e "$RACE_STATE/replaced" ]; then
      /bin/cat "$@"
      rm "$RACE_STATE/.watch.lock"
      ln -s "$RACE_SUCCESSOR" "$RACE_STATE/.watch.lock"
      touch "$RACE_STATE/replaced"
      exit 0
    fi
    ;;
esac
exec /bin/cat "$@"
SH
  chmod +x "$fakebin/cat"
  PATH="$fakebin:$PATH" RACE_STATE="$state" RACE_OWNER="$owner" RACE_SUCCESSOR="$successor" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_ARM_CONFIRM_TIMEOUT=1 FM_ARM_ATTACH_POLL=0.1 \
    "$WATCH_ARM" --restart > "$dir/out" 2> "$dir/err" &
  arm=$!
  i=0
  while [ "$i" -lt 80 ]; do
    grep -F 'watcher: attached' "$dir/out" >/dev/null 2>&1 && break
    [ ! -e "$state/replaced" ] || [ "$(readlink "$state/.watch.lock")" = "$successor" ] || break
    sleep 0.1
    i=$((i + 1))
  done
  is_live_non_zombie "$unrelated" && successor_alive=1
  kill "$arm" 2>/dev/null || true
  wait "$arm" 2>/dev/null || true
  kill "$unrelated" 2>/dev/null || true
  wait "$unrelated" 2>/dev/null || true
  [ -e "$state/replaced" ] || fail "restart replacement interleaving did not execute"
  [ "$successor_alive" -eq 1 ] || fail "restart signaled a healthy replacement with the originally observed PID"
  [ "$(readlink "$state/.watch.lock")" = "$successor" ] || fail "restart removed a healthy successor lock"
  grep -F 'watcher: attached' "$dir/out" >/dev/null || fail "restart did not reconsider the replacement as a healthy successor"
  [ ! -e "$state/.watcher-down" ] || fail "restart published downtime for the healthy replacement"
  pass "coordination: restart preserves and attaches to a healthy replacement (${1:-different-pid})"
}

test_coordination_replacement_same_pid() {
  test_coordination_replacement same-pid
}

# Keep the high-contention legacy suite available while allowing this focused
# group to run serially on CPU-constrained certification hosts.
if [ "${1:-}" = --case ]; then
  case "${2:-}" in test_*) "$2"; exit $? ;; *) exit 2 ;; esac
fi
if [ "${1:-}" = --coordination ]; then
  for coordination_case in ${2:-reused zombie bounded callers live presentation recorded serialized replacement replacement_same_pid}; do
    "test_coordination_$coordination_case"
  done
  exit 0
fi

if [ "${1:-}" = --empty-claim ]; then
  test_term_during_marker_lock_claim
  test_empty_lock_acquisition_in_exit_trap
  exit 0
fi

test_term_during_marker_lock_claim
test_empty_lock_acquisition_in_exit_trap

test_singleton_start
test_pid_identity_is_locale_invariant
test_proc_pid_identity_ignores_wall_clock_and_detects_pid_reuse
test_msys_pid_identity_uses_proc
test_stale_watch_lock_reclaimed
test_stale_watch_reclaim_publishes_before_clear
test_live_stale_watch_lock_is_actionable
test_guard_warnings
test_lock_single_winner_under_concurrency
test_lock_steals_dead_pid_lock
test_lock_stale_steal_single_winner_under_concurrency
test_lock_live_steal_mutex_is_not_reclaimed
test_lock_does_not_steal_live_lock
test_lock_empty_pid_uses_minimum_grace
test_lock_late_claim_loses_after_recreate
test_lock_paused_mid_acquire_claim_fails_during_steal
test_watch_restart_rejects_reused_pid
test_watch_restart_attaches_to_healthy_peer
test_watcher_self_evicts_on_lock_takeover
test_arm_self_eviction_is_loud_without_successor
test_arm_attaches_and_waits_for_live_fresh_watcher
test_attached_arm_signal_is_recorded_in_cycle_ledger
test_arm_starts_and_self_heals
test_arm_hup_cleans_child_and_temp_output
test_arm_propagates_immediate_wake_before_confirmation
test_arm_waits_for_peer_beacon_after_child_stands_down
test_arm_fails_loud_when_no_fresh_watcher_confirmable
test_arm_confirmation_waits_behind_sibling_migration
test_arm_fails_loud_when_migration_hold_never_releases
test_watch_claims_lock_after_recorded_migration_hold_releases
test_watch_waits_for_holder_inside_settle_grace_until_annotated
test_watch_stands_down_at_once_behind_recorded_peer
test_cycle_exit_ledger_links_successor_and_stays_bounded
test_stopped_watcher_is_live_but_stale_then_exit_is_classified

for coordination_case in reused zombie bounded callers live presentation recorded serialized replacement replacement_same_pid; do
  "test_coordination_$coordination_case"
done

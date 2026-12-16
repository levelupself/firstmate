#!/usr/bin/env bash
# tests/fm-watch-triage.test.sh - the always-on wake triage built into
# bin/fm-watch.sh and the shared classifier (bin/fm-classify-lib.sh). The watcher
# now absorbs the benign majority of wakes in bash and exits ONLY on an actionable
# wake, so firstmate's LLM re-arms once per actionable event instead of once per
# wake. These tests cover the classifier predicates as pure functions, then drive
# a real fm-watch.sh subprocess to assert the behavioral contract:
# provably-working no-verb wakes absorbed (no exit, no queue entry, suppressor
# advanced, beacon fresh), stopped-crew no-verb wakes surfaced (queue + exit),
# provably-working stale panes absorbed-then-escalated past the threshold,
# terminal-looking stale status lines overridden by an active run, the heartbeat
# backstop fail-safe, and afk coherence (no double-triage while the away-mode
# daemon owns supervision).
#
# Daemon-side classification/injection lives in fm-daemon.test.sh; watcher/lock
# liveness in fm-watcher-lock.test.sh; the durable-queue safety matrix in
# fm-wake-queue.test.sh.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-classify-lib.sh"

WATCH="$ROOT/bin/fm-watch.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-triage-tests)

ack_stopped_cycle() {  # <state>
  local state=$1 err sequence generation
  err="$state/.test-cycle-drain.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2> "$err" || return 1
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  rm -f "$err"
  [ -n "$sequence" ] && [ -n "$generation" ] || return 1
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" \
    --recovery-generation "$generation"
}

# Common watcher knobs: tight poll/grace, no check or heartbeat cadence unless a
# test overrides them, so a test only exercises the path it targets. FM_CREW_STATE_BIN
# points at the case's hermetic fake fm-crew-state.sh (installed by make_case) so the
# absorb-only-when-provably-working triage reads a canned verdict; a test fixes that
# verdict via FM_FAKE_CREW_STATE in its environment before calling watch_bg.
watch_bg() {  # <state> <fakebin> <out> [extra env assignments...]
  local state=$1 fakebin=$2 out=$3
  shift 3
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$@" "$WATCH" > "$out" &
  await_watcher_loop "$state" "$!"
}

# Block until watcher <pid> is in its poll loop or has already exited, so the
# bounded waits a case runs afterwards measure poll cycles, not process startup.
# Startup - library sourcing, the PR-check migration scan, inactive-outcome
# reconciliation - costs a variable slice of a loaded host and has overrun the
# fixed 3s/4s budgets below on CI runners. The watcher claims state/.watch.lock
# with a fresh pid file naming its own pid during startup and touches the
# liveness beacon (state/.last-watcher-beat, fm-guard.sh's watcher-alive
# contract) at the top of every cycle, so a beat newer than this watcher's own
# lock pid file marks loop entry even when an earlier watcher's beat remains in
# the case. Bounded at 30s; a watcher that never gets there fails in the case's
# own assertions. Foreground sleeps only, so a caller's $! stays the watcher.
await_watcher_loop() {  # <state> <pid>
  local state=$1 pid=$2 lock_pid i=0
  lock_pid="$state/.watch.lock/pid"
  while [ "$i" -lt 300 ]; do
    if [ "$(cat "$lock_pid" 2>/dev/null || true)" = "$pid" ] \
      && [ "$state/.last-watcher-beat" -nt "$lock_pid" ]; then
      return 0
    fi
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 0
}

# Wait up to <limit> 0.1s ticks while <pid> stays alive; 0 if still alive, 1 if it died.
wait_live() {
  local pid=$1 limit=${2:-30} i=0
  while [ "$i" -lt "$limit" ]; do
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.1
    i=$((i + 1))
  done
  return 0
}

wait_numeric_file() {
  local file=$1 limit=${2:-30} i=0 value
  while [ "$i" -lt "$limit" ]; do
    value=$(cat "$file" 2>/dev/null || true)
    case "$value" in
      ''|*[!0-9]*) ;;
      *) return 0 ;;
    esac
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# Portable mtime in epoch seconds. Platform-detected, never the `stat -f || stat -c`
# fallback (which writes a partial filesystem dump on Linux; see fm-watch.sh).
file_mtime() {
  if [ "$(uname)" = Darwin ]; then stat -f %m "$1" 2>/dev/null; else stat -c %Y "$1" 2>/dev/null; fi
}

# Set <file>'s mtime to exactly <epoch> seconds, for aging a busy-turn marker by
# a precise amount (touch -t takes a local-time stamp, not an epoch, on both
# platforms, so convert via BSD `date -r` or GNU `date -d @`).
set_mtime() {  # <epoch> <file>
  local epoch=$1 f=$2 stamp
  if stamp=$(date -r "$epoch" +%Y%m%d%H%M.%S 2>/dev/null); then
    touch -t "$stamp" "$f"
  else
    stamp=$(date -d "@$epoch" +%Y%m%d%H%M.%S)
    touch -t "$stamp" "$f"
  fi
}

# Signature a primed .seen-* marker must hold so the per-poll signal scan does not
# fire on a pre-existing status (mirrors fm-watch.sh's stat_sig exactly).
seen_sig() {
  if [ "$(uname)" = Darwin ]; then stat -f '%z:%Fm' "$1" 2>/dev/null; else stat -c '%s:%Y' "$1" 2>/dev/null; fi
}

# Prime <file>'s .seen-* suppressor to its CURRENT signature, so the per-poll
# no-verb signal scan (which watches every *.turn-ended for a size:mtime change)
# treats a just-created or just-backdated turn-ended marker as already seen.
# Busy-turn-age fixtures create/backdate turn-ended directly (there is no real
# harness touching it), so without this the marker's own first sighting would
# fire an unrelated "signal:" wake and mask the busy-turn-age assertion under
# test. Call again after any further touch/set_mtime on the same file.
prime_turnend_seen() {  # <file>
  local f=$1 base
  base=$(fm_supervision_marker_key "$(basename "$f")")
  printf '%s' "$(seen_sig "$f")" > "$(dirname "$f")/.seen-$base"
}

record_pi_busy() {  # <state-dir> <id>
  local state=$1 id=$2 gen
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" "$id")
  "$ROOT/bin/fm-busy-event.sh" apply "$state" "$id" busy --gen "$gen" \
    --source pi-ext --event agent-start
}

# Wait up to <limit> 0.1s ticks for <file> to contain the fixed string.
wait_file_contains() {  # <file> <fixed-string> [limit]
  local file=$1 needle=$2 limit=${3:-30} i=0
  while [ "$i" -lt "$limit" ]; do
    grep -qF -- "$needle" "$file" 2>/dev/null && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# Wait up to <limit> 0.1s ticks for <file> to hold an integer >= <n>.
wait_count_at_least() {  # <file> <n> [limit]
  local file=$1 n=$2 limit=${3:-30} i=0 value
  while [ "$i" -lt "$limit" ]; do
    value=$(cat "$file" 2>/dev/null || true)
    case "$value" in
      ''|*[!0-9]*) ;;
      *) [ "$value" -ge "$n" ] && return 0 ;;
    esac
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

reap() { kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }

# How many stale wakes <state>'s durable queue holds for <window> - the count of
# supervision turns that window has cost. Prints 0 when no queue exists yet, so a
# fully absorbed window is asserted the same way as a noisy one.
count_window_stale_wakes() {  # <state> <window>
  local state=$1 window=$2
  [ -e "$state/.wake-queue" ] || { printf '0\n'; return; }
  awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue"
}

# --- pure classifier predicates (fm-classify-lib.sh) ------------------------

test_signal_reason_is_actionable_classifier() {
  local dir state
  dir=$(make_case classify-signal); state="$dir/state"
  printf 'working: step 1\nworking: step 2\n' > "$state/a.status"
  signal_reason_is_actionable "$state/a.status" && fail "benign working: signal classified actionable"
  printf 'working: x\nneeds-decision: pick A or B\n' > "$state/b.status"
  signal_reason_is_actionable "$state/b.status" || fail "captain-relevant signal classified benign"
  : > "$state/c.turn-ended"
  signal_reason_is_actionable "$state/c.turn-ended" && fail "a bare turn-ended marker classified actionable"
  # Coalesced batch: one benign + one captain-relevant -> actionable.
  signal_reason_is_actionable "$state/a.status" "$state/b.status" || fail "coalesced benign+actionable not actionable"
  # A failure and a merge result are captain-relevant and must always wake.
  printf 'failed: build broke on main\n' > "$state/d.status"
  signal_reason_is_actionable "$state/d.status" || fail "a failed: line was not actionable"
  printf 'merged\n' > "$state/e.status"
  signal_reason_is_actionable "$state/e.status" || fail "a legacy merged line was not actionable"
  pass "signal_reason_is_actionable: benign absorbed, captain verbs and coalesced batches surfaced"
}

test_stale_is_terminal_classifier() {
  local dir state
  dir=$(make_case classify-stale); state="$dir/state"
  printf 'done: ready in branch fm/x\n' > "$state/term.status"
  stale_is_terminal "sess:fm-term" "$state" || fail "terminal stale status not classified terminal"
  fm_write_meta "$state/herdr-term.meta" "window=default:w1:p2" "backend=herdr"
  printf 'done: ready in branch fm/herdr\n' > "$state/herdr-term.status"
  stale_is_terminal "default:w1:p2" "$state" || fail "terminal herdr stale status not resolved through metadata"
  printf 'working: compiling\n' > "$state/nonterm.status"
  stale_is_terminal "sess:fm-nonterm" "$state" && fail "non-terminal stale classified terminal"
  stale_is_terminal "sess:fm-missing" "$state" && fail "stale with no status classified terminal"
  pass "stale_is_terminal: terminal status surfaces, non-terminal and no-status are benign"
}

test_scan_captain_relevant_statuses_classifier() {
  local dir state out
  dir=$(make_case classify-scan); state="$dir/state"
  printf 'working: a\n' > "$state/one.status"
  printf 'blocked: no perms\n' > "$state/two.status"
  printf 'done: PR https://x/y/pull/1\n' > "$state/three.status"
  out=$(scan_captain_relevant_statuses "$state")
  printf '%s' "$out" | grep -F "two.status" >/dev/null || fail "scan missed a blocked: status"
  printf '%s' "$out" | grep -F "three.status" >/dev/null || fail "scan missed a done: status"
  printf '%s' "$out" | grep -F "one.status" >/dev/null && fail "scan surfaced a benign working: status"
  pass "scan_captain_relevant_statuses lists only captain-relevant statuses"
}

test_classifier_primitives() {
  local dir state open activity
  dir=$(make_case classify-primitives); state="$dir/state"
  printf 'working: a\n\ndone: b\n\n' > "$state/x.status"
  [ "$(last_status_line "$state/x.status")" = "done: b" ] || fail "last_status_line did not return the last non-blank line"
  status_is_captain_relevant "done: b" || fail "done: not recognized as captain-relevant"
  status_is_captain_relevant "needs-decision [key=q1]: b" || fail "keyed needs-decision not recognized as captain-relevant"
  status_is_captain_relevant "working: b" && fail "working: wrongly recognized as captain-relevant"
  # Incident regression: free-text "merged" inside a nonterminal working: line must
  # not become captain-relevant (AFK false-terminal path).
  status_is_captain_relevant \
    "working: stage 2 setup complete on PR #74 exact source branch rebased onto merged #76; task dates preserved" \
    && fail "working: ... merged #N wrongly recognized as captain-relevant"
  status_is_captain_relevant "working: rebased onto predecessor #76" \
    && fail "working: predecessor prose wrongly recognized as captain-relevant"
  status_is_captain_relevant "working: PR ready checks green merged ready in branch" \
    && fail "working: free-text tokens wrongly recognized as captain-relevant"
  status_is_captain_relevant "done: PR https://x/pull/76 checks green" \
    || fail "genuine done: checks green not captain-relevant"
  status_is_terminal_verb "done: PR https://x/pull/76 checks green" \
    || fail "done: not a terminal verb"
  status_is_terminal_verb "working: rebased onto merged #76" \
    && fail "working: wrongly classed as terminal verb"
  status_is_captain_relevant "merged" || fail "legacy bare merged free-text not captain-relevant"
  status_is_captain_relevant "PR ready https://x/pull/2" \
    || fail "legacy bare PR ready free-text not captain-relevant"
  [ "$(window_to_task "sess:fm-fix-login-k3")" = "fix-login-k3" ] || fail "window_to_task did not strip session+fm- prefix"
  fm_write_meta "$state/herdr-task.meta" "window=default:w1:p2" "backend=herdr"
  [ "$(window_to_task "default:w1:p2" "$state")" = "herdr-task" ] || fail "window_to_task did not resolve opaque backend target through metadata"
  FM_CAPTAIN_RE='custom-verb:' status_is_captain_relevant "custom-verb: x" || fail "FM_CAPTAIN_RE override not honored"
  FM_CAPTAIN_RE='custom-verb:' status_is_captain_relevant "done: x" && fail "FM_CAPTAIN_RE override did not replace the default verb set"
  FM_CAPTAIN_RE='merged|custom-verb:' status_is_captain_relevant "working: rebased onto merged #76" \
    && fail "FM_CAPTAIN_RE override bypassed working: suppression"
  FM_CAPTAIN_RE='checks green|custom-verb:' status_is_captain_relevant "paused: checks green pending approval" \
    && fail "FM_CAPTAIN_RE override bypassed paused: suppression"
  FM_CAPTAIN_RE='custom-verb:' status_is_captain_relevant "custom-verb: x" \
    || fail "nonterminal suppression weakened custom bare-line behavior"
  printf 'needs-decision: should docs mention [key=prose]?\nneeds-decision [key=q1]: real choice\nresolved: docs still mention [key=q1]\nneeds-decision [key=bad key]: malformed\n' > "$state/keys.status"
  open=$(status_open_decisions "$state/keys.status")
  printf '%s' "$open" | grep -F $'q1\t' >/dev/null \
    && fail "reserved key syntax in resolved note prose did not close the matching decision"
  printf '%s' "$open" | grep -F $'prose\t' >/dev/null \
    || fail "the first complete key marker in note prose did not open its decision"
  printf '%s' "$open" | grep -F $'bad key\t' >/dev/null \
    && fail "an invalid key slug entered the open-decision set"
  printf 'needs-decision: choose a release route\ncaptain-held: parked at the review gate\n' > "$state/parked-decision.status"
  open=$(status_open_decisions "$state/parked-decision.status")
  printf '%s' "$open" | grep -F $'default\tneeds-decision\tchoose a release route' >/dev/null \
    || fail "worker captain-held parking closed the still-open decision"
  printf 'needs-decision [key=x]: choose a release route\ncaptain-held [key=x]: parked at the review gate\n' > "$state/keyed-parked-decision.status"
  open=$(status_open_decisions "$state/keyed-parked-decision.status")
  printf '%s' "$open" | grep -F $'x\tneeds-decision\tchoose a release route' >/dev/null \
    || fail "keyed worker captain-held parking silently closed the still-open decision"
  printf 'captain-held: [key=x] parked at the review gate\n' >> "$state/keyed-parked-decision.status"
  open=$(status_open_decisions "$state/keyed-parked-decision.status")
  printf '%s' "$open" | grep -F $'x\tneeds-decision\tchoose a release route' >/dev/null \
    || fail "note-head keyed captain-held parking closed the still-open decision"
  printf 'captain-held [key=default]: tracked by parked-decision-default\n' >> "$state/parked-decision.status"
  open=$(status_open_decisions "$state/parked-decision.status")
  printf '%s' "$open" | grep -F $'default\tneeds-decision\tchoose a release route' >/dev/null \
    || fail "captain-held backlog bookkeeping closed the unresolved status decision"
  printf 'resolved [key=default]: captain chose the release route\n' >> "$state/parked-decision.status"
  open=$(status_open_decisions "$state/parked-decision.status")
  [ -z "$open" ] || fail "explicit keyed resolution did not close the decision: $open"
  cat > "$state/activity.status" <<'EOF'
working [key=phase7]: Phase 7 started
working [key=phase6]: Phase 6 started
working [key=legal]: reviewing legal dependency
done [key=phase6]: Phase 6 completed
resolved [key=phase7]: Phase 7 completed and moved to Done
paused [key=legal]: awaiting external counsel
resolved [key=legal]: legal item returned to the queue
working [key=phase8]: Phase 8 started
EOF
  activity=$(status_open_activities "$state/activity.status")
  printf '%s' "$activity" | grep -F $'phase8\tworking\tPhase 8 started' >/dev/null \
    || fail "the current keyed working phase was not retained"
  printf '%s' "$activity" | grep -F $'phase7\t' >/dev/null \
    && fail "a keyed resolved event did not close the older working phase"
  printf '%s' "$activity" | grep -F $'phase6\t' >/dev/null \
    && fail "a same-key terminal event did not supersede the older working phase"
  printf '%s' "$activity" | grep -F $'legal\t' >/dev/null \
    && fail "a keyed resolved event did not close the declared pause"
  printf 'working: legacy start\ndone: legacy completion\n' > "$state/legacy-activity.status"
  [ -z "$(status_open_activities "$state/legacy-activity.status")" ] \
    || fail "a legacy terminal event did not supersede the default working phase"
  pass "classifier primitives: keyed decisions and activity phases, captain relevance, window-to-task, and overrides"
}

# crew_is_provably_working: the absorb-only-when-provably-working predicate. It is
# benign (absorb) ONLY when fm-crew-state.sh reports the crew as working from an
# actively-running pipeline step (source run-step) or a busy pane (source pane);
# everything else - a stale working: status-log line, a finished/parked/failed run,
# an unknown/torn-down crew, or an empty id - is NOT provable, so it surfaces. The
# fake fm-crew-state.sh (FM_CREW_STATE_BIN) returns a canned verdict per case.
test_crew_is_provably_working_classifier() {
  local dir fakebin
  dir=$(make_case provably-working); fakebin="$dir/fakebin"
  # Point the predicate at this case's hermetic fake and drive its verdict per case.
  # export marks the var for the fake subprocess; it is unset again at the end so it
  # cannot leak into a later test (every behavioral test sets its own verdict anyway).
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  crew_is_provably_working a || fail "active run-step not treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  crew_is_provably_working a || fail "busy pane not treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: status-log · working: compiling'
  ! crew_is_provably_working a || fail "stale status-log working: treated as provably working"
  FM_FAKE_CREW_STATE='state: done · source: run-step · checks green'
  ! crew_is_provably_working a || fail "finished run treated as provably working"
  FM_FAKE_CREW_STATE='state: parked · source: run-step · parked at review'
  ! crew_is_provably_working a || fail "parked run treated as provably working"
  FM_FAKE_CREW_STATE='state: failed · source: run-step · run failed'
  ! crew_is_provably_working a || fail "failed run treated as provably working"
  FM_FAKE_CREW_STATE='state: unknown · source: none · worktree gone'
  ! crew_is_provably_working a || fail "unknown crew treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: run-step · x'
  ! crew_is_provably_working "" || fail "empty id treated as provably working"
  unset FM_FAKE_CREW_STATE
  pass "crew_is_provably_working: only working+run-step/pane is provable; idle/finished/parked/failed/unknown surface"
}

# status_is_paused: the shared pause verb test both consumers read (so neither
# hardcodes the literal). Matches only the verb before the first colon, so a reason
# that merely mentions "paused" does not false-match, and a genuine blocker stays a
# blocker.
test_status_is_paused_classifier() {
  status_is_paused 'paused: holding for the upstream release' || fail "paused verb not recognized"
  status_is_paused '  paused:   waiting on a rate-limit reset' || fail "leading-space paused verb not recognized"
  status_is_paused 'blocked: the build is paused upstream' && fail "a blocked line mentioning paused false-matched"
  status_is_paused 'working: paused the animation loop' && fail "a working line mentioning paused false-matched"
  status_is_paused 'done: shipped' && fail "done classified as paused"
  status_is_paused '' && fail "empty line classified as paused"
  # A pause is deliberately NOT captain-relevant: it is a stop-nagging signal, not
  # work to keep surfacing.
  status_is_captain_relevant 'paused: holding for the upstream release' && fail "paused is captain-relevant (should not be)"
  status_is_paused_or_captain_held 'paused: holding for the upstream release' \
    || fail "declared pause not recognized by the bounded-idle classifier"
  status_is_paused_or_captain_held 'captain-held [key=route]: tracked by task-decision-route' \
    || fail "captain-held transfer not recognized by the bounded-idle classifier"
  status_is_paused_or_captain_held 'resolved [key=route]: captain answered' \
    && fail "resolved decision remained classed as captain-held"
  pass "status_is_paused: only the leading paused verb matches, and paused is not captain-relevant"
}

# crew_absorb_class: the single fm-crew-state.sh read that returns BOTH absorb
# reasons - working (active run/busy pane), paused (declared external wait), or none
# (surface it) - so the watcher's stale path gets both for one bounded call.
# crew_is_paused delegates to it exactly as crew_is_provably_working does.
test_crew_absorb_class_classifier() {
  local dir fakebin
  dir=$(make_case absorb-class); fakebin="$dir/fakebin"
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  [ "$(crew_absorb_class a)" = working ] || fail "active run-step not classed working"
  FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  [ "$(crew_absorb_class a)" = working ] || fail "busy pane not classed working"
  FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting upstream'
  [ "$(crew_absorb_class a)" = paused ] || fail "declared pause not classed paused"
  crew_is_paused a || fail "crew_is_paused did not recognize a paused verdict"
  ! crew_is_provably_working a || fail "a paused crew was treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: status-log · working: compiling'
  [ "$(crew_absorb_class a)" = none ] || fail "stale working: status-log classed absorbable"
  FM_FAKE_CREW_STATE='state: unknown · source: none · worktree gone'
  [ "$(crew_absorb_class a)" = none ] || fail "unknown crew classed absorbable"
  ! crew_is_paused a || fail "unknown crew classed paused"
  [ "$(crew_absorb_class "")" = none ] || fail "empty id not classed none"
  unset FM_FAKE_CREW_STATE
  pass "crew_absorb_class: working/paused/none from one read; crew_is_paused and crew_is_provably_working agree"
}

# signal_crew_provably_working: a no-verb "signal:" wake is benign ONLY when EVERY
# task it references is provably working; if any crew has stopped, or no task can be
# resolved, it surfaces. Files map to ids by stripping .status / .turn-ended.
test_signal_crew_provably_working_classifier() {
  local dir fakebin state
  dir=$(make_case signal-provably-working); fakebin="$dir/fakebin"; state="$dir/state"
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE_a='state: working · source: run-step · running'
  export FM_FAKE_CREW_STATE_b='state: done · source: run-step · run passed'
  signal_crew_provably_working "$state/a.status" "$state/a.turn-ended" \
    || fail "a single provably-working crew (status+turn-end) was not benign"
  ! signal_crew_provably_working "$state/a.status" "$state/b.turn-ended" \
    || fail "a coalesced batch including a stopped crew was treated as benign"
  ! signal_crew_provably_working "$state/b.turn-ended" \
    || fail "a stopped crew's bare turn-end was treated as benign"
  ! signal_crew_provably_working "$state/a.meta" \
    || fail "a non-signal file resolved to a benign verdict"
  ! signal_crew_provably_working \
    || fail "an empty signal file list was treated as benign"
  unset FM_FAKE_CREW_STATE_a FM_FAKE_CREW_STATE_b
  pass "signal_crew_provably_working: benign only when every referenced crew is provably working"
}

test_secondmate_status_signal_never_absorbed_classifier() {
  local dir fakebin state
  dir=$(make_case secondmate-signal-classify); fakebin="$dir/fakebin"; state="$dir/state"
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  # Even PROVABLY working, a secondmate's .status signal is its routed-reply
  # channel and must surface; its bare turn-ended keeps the ordinary absorb.
  export FM_FAKE_CREW_STATE_sm='state: working · source: run-step · running'
  printf 'kind=secondmate\n' > "$state/sm.meta"
  printf 'working: routed reply for the parent\n' > "$state/sm.status"
  ! signal_crew_provably_working "$state/sm.status" \
    || fail "a working secondmate's status signal was treated as absorbable"
  signal_crew_provably_working "$state/sm.turn-ended" \
    || fail "a working secondmate's bare turn-end lost its ordinary absorb"
  # An ordinary crewmate with the same verdict stays absorbable: the rule is
  # keyed on recorded kind, not on task naming or content guessing.
  export FM_FAKE_CREW_STATE_crew='state: working · source: run-step · running'
  printf 'kind=ship\n' > "$state/crew.meta"
  printf 'working: progress\n' > "$state/crew.status"
  signal_crew_provably_working "$state/crew.status" \
    || fail "the secondmate rule leaked onto an ordinary crewmate status"
  unset FM_FAKE_CREW_STATE_sm FM_FAKE_CREW_STATE_crew
  pass "a secondmate's status signal is never absorbed as provably working; crewmates are unaffected"
}

# --- benign wakes are absorbed ONLY when the crew is provably working ---------

test_provably_working_signal_absorbed() {
  local dir state fakebin out status_file pid
  dir=$(make_case provably-working-signal); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: compiling step 2\n' > "$status_file"
  # The crew's pipeline is in an actively-running step: positive evidence it is
  # still working, so a no-verb working: signal is absorbed (the original low-churn
  # case during a long validation).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a working: signal whose crew is provably working (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "provably-working signal printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "provably-working signal enqueued a durable wake record"
  [ -s "$state/.seen-$(fm_supervision_marker_key "task.status")" ] || fail "provably-working signal did not advance its .seen-* suppressor"
  [ -e "$state/.last-watcher-beat" ] || fail "watcher beacon was not touched while absorbing"
  reap "$pid"
  pass "a no-verb signal whose crew is provably working is absorbed (no exit, no queue, suppressor advanced, beacon present)"
}

test_turn_ended_provably_working_absorbed() {
  local dir state fakebin out pid
  dir=$(make_case turn-ended-working); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  : > "$state/task.turn-ended"
  # A busy pane is the second form of positive evidence (covers a queued
  # continuation right after the turn-end).
  export FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a turn-end whose crew is provably working (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "provably-working turn-end printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "provably-working turn-end enqueued a durable wake record"
  reap "$pid"
  pass "a bare turn-end whose crew is provably working (busy pane) is absorbed"
}

# --- a no-verb signal whose crew is NOT provably working SURFACES -------------
# This is the swallowed-finish fix: a crew that finished (or stopped and waits)
# reports its final turn-end with no captain-relevant status and no running
# pipeline, so the wake must surface instead of being absorbed.

test_turn_ended_not_working_surfaced() {
  local dir state fakebin out drain_out pid
  dir=$(make_case turn-ended-stopped); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  : > "$state/task.turn-ended"
  # No running pipeline, no busy pane: the crew has stopped (e.g. it finished via
  # an interactive menu and wrote no done: status). Default unknown verdict.
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not surface a turn-end whose crew is not provably working"
  grep -F "signal: $state/task.turn-ended" "$out" >/dev/null || fail "watcher did not print the surfaced turn-end signal"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the surfaced turn-end failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/task.turn-ended" >/dev/null || fail "surfaced turn-end was not queued"
  pass "a bare turn-end whose crew is not provably working is surfaced (the swallowed-finish fix)"
}

test_working_note_not_working_surfaced() {
  local dir state fakebin out drain_out status_file pid
  dir=$(make_case working-note-stopped); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  printf 'working: compiling step 2\n' > "$status_file"
  # A non-no-mistakes crew (no run) whose pane went idle: fm-crew-state falls back
  # to the stale working: status-log line. That is NOT positive evidence, so the
  # wake must surface - these users must never be left hanging.
  export FM_FAKE_CREW_STATE='state: working · source: status-log · working: compiling step 2'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not surface a working: note whose crew has no running pipeline and an idle pane"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "watcher did not print the surfaced working: signal"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the surfaced working: note failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null || fail "surfaced working: note was not queued"
  [ -s "$state/.seen-$(fm_supervision_marker_key "task.status")" ] || fail "surfaced working: note did not advance its .seen-* suppressor"
  pass "a no-verb working: note whose crew is idle with no running pipeline is surfaced"
}

test_secondmate_status_note_surfaced_despite_busy_agent() {
  local dir state fakebin out drain_out pid
  dir=$(make_case secondmate-note-surfaced); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  printf 'kind=secondmate\n' > "$state/mate.meta"
  printf 'working: routed reply landed in the parent stream\n' > "$state/mate.status"
  # Busy evidence that would absorb an ordinary crewmate's no-verb note must
  # not absorb a secondmate's: its status stream is the routed-reply channel.
  export FM_FAKE_CREW_STATE='state: working · source: run-step · running'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher absorbed a busy secondmate's routed status note"
  grep -F "signal: $state/mate.status" "$out" >/dev/null \
    || fail "watcher did not print the surfaced secondmate note"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the surfaced note failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/mate.status" >/dev/null \
    || fail "surfaced secondmate note was not queued"
  pass "a secondmate's status note surfaces even while its own agent is busy"
}

test_self_announced_close_does_not_rewake_but_next_note_does() {
  local dir state fakebin out status_file pid rc
  dir=$(make_case self-close-quiet); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'needs-decision [key=k1]: pick one\n' > "$status_file"
  prime_status_seen "$state" "$status_file" || fail "could not prime the announced baseline"
  # The home's own bookkeeping close, written through the guarded
  # self-announced append this home's answerers use.
  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_wake_status_append_self_announced "$2" "$3" "resolved [key=k1]: answered: closed by this home"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" "$status_file" || rc=$?
  [ "$rc" -eq 0 ] || fail "the bookkeeping close was not self-announced (rc=$rc)"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · idle worker'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "the home's own bookkeeping close re-woke its own watcher: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "self-announced close printed a wake reason: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "self-announced close enqueued a durable wake"; }
  # A later, different note on the SAME task still wakes: dedup is keyed on the
  # exact announced bytes, never on task identity.
  printf 'needs-decision [key=k2]: a genuinely new decision\n' >> "$status_file"
  wait_for_exit "$pid" 100 || fail "a later different note after a self-announced close was swallowed"
  grep -F "signal: $status_file" "$out" >/dev/null \
    || fail "the later note did not surface as a signal"
  pass "a self-announced close never wakes its own home, and the next real note still does"
}

# --- actionable wakes are surfaced (queue + exit) ---------------------------

test_actionable_signal_surfaced() {
  local dir state fakebin out drain_out status_file pid
  dir=$(make_case actionable-signal); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  printf 'working: setup\nneeds-decision: pick A or B\n' > "$status_file"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not exit for an actionable needs-decision signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "watcher did not print the actionable signal reason"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the actionable signal failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null || fail "actionable signal was not queued"
  [ -s "$state/.hb-surfaced-$(fm_supervision_marker_key "task")" ] || fail "actionable signal did not record the surfaced marker"
  pass "captain-relevant signal is surfaced (queue + exit) and marked surfaced"
}

test_terminal_stale_surfaced() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case terminal-stale); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-done"
  printf 'finished, awaiting review' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/done.meta"
  printf 'done: PR https://example.test/pr/3\n' > "$state/done.status"
  sig=$(seen_sig "$state/done.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "done.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "finished, awaiting review")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_for_exit "$pid" 100 || fail "watcher did not exit for a stale pane on a terminal status"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "watcher did not print the terminal stale wake"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the terminal stale failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "terminal stale was not queued"
  pass "a stale pane sitting on a terminal status is surfaced (queue + exit)"
}

# --- stale pane, STALE terminal status overridden by an active run: absorbed ---
# Regression for the 2026-07 herdr false-surface incidents: a crew's own status
# log gets no new entry once firstmate hands it to a no-mistakes validation
# (AGENTS.md's sparse status-reporting contract), so the log keeps showing its
# pre-validation "done:" line as the LAST line for the run's entire (possibly
# many-minutes) duration. stale_is_terminal alone has no run-step awareness and
# would treat that leftover as still-current every time the pane goes quiet,
# immediately surfacing a crew that is actively validating. crew_is_provably_working
# must get a chance to override a captain-relevant-but-stale status line, exactly
# as it already does for a plain non-terminal one.
test_stale_terminal_status_overridden_by_active_run() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case terminal-stale-overridden); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-validating"
  printf 'no-mistakes axi run: validating...' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/validating.meta"
  # The crew reported done BEFORE firstmate triggered no-mistakes validation;
  # this line never gets superseded by a newer status-log entry while the
  # pipeline itself runs.
  printf 'done: implementation complete, ready to validate\n' > "$state/validating.status"
  sig=$(seen_sig "$state/validating.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "validating.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "no-mistakes axi run: validating...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # Phase A: a high escalation threshold means the first sighting is absorbed,
  # not surfaced, despite the captain-relevant "done:" status-log line.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a stale terminal-looking status the run-step overrides (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "the overridden stale terminal status printed a wake reason during absorb"
  [ ! -s "$state/.wake-queue" ] || fail "the overridden stale terminal status enqueued a wake during absorb"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor not advanced on absorb"
  [ -s "$state/.stale-since-$key" ] || fail "stale-since escalation timer was not recorded on absorb"
  [ ! -e "$state/.hb-surfaced-$(fm_supervision_marker_key "validating")" ] || fail "an absorbed wake must not mark the status line as surfaced"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional phase-A watcher stop"

  # Phase B: backdate the idle timer past the threshold; the run genuinely
  # wedges and the next poll escalates exactly like the non-terminal case.
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_for_exit "$pid" 100 || fail "watcher did not escalate an overridden stale terminal status past the threshold"
  grep -F "stale: $window" "$out" >/dev/null || fail "escalation did not print a stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "escalation did not flag a possible wedge"
  unset FM_FAKE_CREW_STATE
  pass "a stale terminal-looking status is overridden and absorbed while a run is actively working, then wedge-escalated"
}

# --- non-terminal stale, crew provably working: absorbed, then wedge-escalated ---
# A provably-working crew (an actively-running pipeline) legitimately sits on a
# static pane (e.g. waiting on CI), so a non-terminal stale is absorbed and only
# the wedge timer eventually escalates it - the low-churn behavior preserved.

test_nonterminal_stale_provably_working_absorbed_then_escalated() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-stale-working); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-quiet"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/quiet.meta"
  # Non-terminal status, and prime .seen-* so the signal scan does not pre-empt
  # the stale path.
  printf 'working: still compiling\n' > "$state/quiet.status"
  sig=$(seen_sig "$state/quiet.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "quiet.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # The crew's pipeline is actively running: a static pane is normal (waiting on CI).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · ci running'

  # Phase A: a high escalation threshold means the first sighting is absorbed.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a fresh provably-working non-terminal stale (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "fresh provably-working stale printed a wake reason during absorb"
  [ ! -s "$state/.wake-queue" ] || fail "fresh provably-working stale enqueued a wake during absorb"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor not advanced on absorb"
  [ -s "$state/.stale-since-$key" ] || fail "stale-since escalation timer was not recorded on absorb"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional phase-A watcher stop"

  # Phase B: backdate the idle timer past the threshold; the next run escalates.
  # (The subsequent-sight timer path does not re-read the crew state.)
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_for_exit "$pid" 100 || fail "watcher did not escalate a provably-working non-terminal stale past the threshold"
  grep -F "stale: $window" "$out" >/dev/null || fail "escalation did not print a stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "escalation did not flag a possible wedge"
  [ ! -e "$state/.stale-since-$key" ] || fail "stale-since timer was not cleared after escalation"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the wedge escalation failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "wedge escalation was not queued"
  pass "provably-working non-terminal stale is absorbed on first sight, then wedge-escalated past the threshold"
}

# --- non-terminal stale, crew NOT provably working: surfaced immediately ------
# The key requirement: a crew with no running pipeline that has gone quiet (and is
# not busy) has stopped - it may be done via interactive menus, waiting, or wedged.
# It must surface at once, never wait out the wedge timer, so these users (a
# non-no-mistakes crew, or any crew with no running pipeline) are never left hanging.

test_nonterminal_stale_not_working_surfaced() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-stale-stopped); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-stopped"
  printf 'idle prompt, finished' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/stopped.meta"
  # Non-terminal status (the crew never wrote a captain-relevant verb), .seen-*
  # primed so the signal scan does not pre-empt the stale path.
  printf 'working: implementing\n' > "$state/stopped.status"
  sig=$(seen_sig "$state/stopped.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "stopped.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "idle prompt, finished")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # No running pipeline; the pane is idle. NOT provably working.
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'

  # Even with a high wedge threshold, a not-provably-working stale surfaces at once.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_for_exit "$pid" 100 || fail "watcher did not surface a not-provably-working non-terminal stale at once"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "watcher did not print the immediate stale wake"
  grep -F "possible wedge" "$out" >/dev/null && fail "an immediate stopped-crew stale was mislabeled a wedge"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor was not advanced on surface"
  [ ! -e "$state/.stale-since-$key" ] || fail "stale-since timer should not be set when surfacing immediately"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the immediate stale failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "immediate stale wake was not queued"
  pass "a not-provably-working non-terminal stale is surfaced immediately (never left to wait out the timer)"
}

# --- non-terminal stale, crew DECLARED a pause: absorbed, re-surfaced on a long
#     cadence, never wedge-escalated ------------------------------------------
# The live 2026-07-09/10 case: a crew intentionally held awaiting an upstream tool
# release (paused: ...) whose idle pane tripped repeated possible-wedge escalations
# all day. With the paused verb, its stale is absorbed like a working crew but never
# uses the wedge timer; it re-surfaces once past PAUSE_RESURFACE_SECS (anchored on
# the pause's own status-file age, so a churny idle pane cannot reset the cadence)
# for a recheck, so a forgotten pause cannot rot invisibly.
test_nonterminal_stale_paused_absorbed_then_resurfaced() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid back statusf
  dir=$(make_case nonterminal-stale-paused); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-held"
  printf 'idle, holding for upstream' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/held.meta"
  statusf="$state/held.status"
  # A DECLARED pause (not captain-relevant), .seen-* primed so the signal scan does
  # not pre-empt the stale path.
  printf 'paused: holding for the upstream tool release\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "held.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "idle, holding for upstream")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # crew_absorb_class reads the declared pause from fm-crew-state.sh.
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · holding for the upstream tool release'

  # Phase A: a fresh pause (status file just written) under a high re-surface
  # threshold is absorbed - no wake, no wedge timer.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a fresh declared pause (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "fresh paused stale printed a wake reason during absorb"
  [ ! -s "$state/.wake-queue" ] || fail "fresh paused stale enqueued a wake during absorb"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor not advanced on paused absorb"
  [ -e "$state/.paused-$key" ] || fail "paused flag not recorded on absorb"
  [ ! -e "$state/.stale-since-$key" ] || fail "a paused absorb must not start the wedge timer"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional paused phase-A stop"

  # Phase B: age the pause past the (now normal) threshold by backdating its
  # status file, re-prime .seen-* to the new signature so the signal scan stays
  # quiet, and confirm it re-surfaces as a paused recheck - never a wedge.
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "held.status")"
  : > "$out"
  printf 'idle, holding for upstream (token 2)' > "$capture_file"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_for_exit "$pid" 100 || fail "watcher did not re-surface a declared pause past the threshold"
  grep -F "stale: $window" "$out" >/dev/null || fail "re-surface did not print a stale wake"
  grep -F "awaiting external" "$out" >/dev/null || fail "re-surface was not labeled a paused/awaiting-external recheck"
  grep -F "possible wedge" "$out" >/dev/null && fail "a declared pause was mislabeled a possible wedge"
  [ -e "$state/.paused-resurfaced-$key" ] || fail "the paused re-surface throttle marker was not recorded"
  [ ! -e "$state/.stale-since-$key" ] || fail "a paused re-surface must not use the wedge timer"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the paused re-surface failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "paused re-surface was not queued"
  pass "a declared pause is absorbed on first sight, then re-surfaced as a recheck past the threshold, never wedge-escalated"
}

# A captain-held crew can leave a stable backend endpoint after its agent exits.
# fm-crew-state then authoritatively reports stopped rather than paused, but the
# declared wait or captain-held transfer must retain bounded pause handling.
# A still-live agent at an external-decision gate is the same declaration and gets
# the same bounded handling: the agent being up is what makes an idle park
# credible, not what invalidates it. The unchanged hash must not append the same
# wake on every watcher re-arm, and a residual wedge timer must be discarded.
test_declared_pause_is_bounded_whether_or_not_the_agent_exited() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid back round wakes bare
  dir=$(make_case exited-declared-pause); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held.status"
  window="test:fm-held"
  printf 'idle bare shell after agent exit\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/held.meta"
  printf 'paused: held per captain while an external decision is pending\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "held.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "idle bare shell after agent exit")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"

  round=1
  while [ "$round" -le 6 ]; do
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
    pid=$!; await_watcher_loop "$state" "$pid"
    if wait_live "$pid" 15; then reap "$pid"; else wait "$pid" || fail "dead-agent watcher round $round failed"; fi
    round=$((round + 1))
  done
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue")
  bare=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w && $5 == "stale: " w { n++ } END { print n + 0 }' "$state/.wake-queue")
  [ "$wakes" -le 1 ] || fail "dead-agent declared pause flooded $wakes stale wakes across six unchanged polls"
  [ "$bare" -eq 0 ] || fail "dead-agent declared pause surfaced as $bare bare stopped-crew wakes"
  grep -F "awaiting external" "$state/.wake-queue" >/dev/null \
    || fail "dead-agent declared pause did not use the bounded paused recheck"

  dir=$(make_case exited-captain-held); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held.status"
  window="test:fm-held"
  printf 'idle bare shell after captain-held transfer\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/held.meta"
  printf 'captain-held [key=route]: tracked by held-decision-route\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "held.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "idle bare shell after captain-held transfer")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_for_exit "$pid" 100 || fail "captain-held dead-agent pane did not re-surface on the bounded cadence"
  grep -F "awaiting external" "$state/.wake-queue" >/dev/null \
    || fail "captain-held dead-agent pane surfaced as a stopped crew"

  dir=$(make_case alive-decision-gate); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/gate.status"
  window="test:fm-gate"
  printf 'idle external-decision gate\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/gate.meta"
  printf 'paused: waiting at an active external-decision gate\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "gate.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "idle external-decision gate")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"

  # First sight of a fresh declaration is absorbed onto the pause cadence, not
  # spent as a supervision turn, even though the agent is still up.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting at an active external-decision gate' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 30; then
    reap "$pid"
    fail "live external-decision gate surfaced instead of using the pause cadence: $(cat "$out")"
  fi
  [ -e "$state/.paused-$key" ] || { reap "$pid"; fail "live external-decision gate did not record the pause cadence"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional external-decision watcher stop"

  # Re-arm with the stale timer already beyond the wedge threshold. This is the
  # exact unchanged-hash fallback: it must retain the pause cadence and discard
  # any residual wedge timer instead of emitting a possible-wedge wake.
  printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting at an active external-decision gate' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 30; then
    reap "$pid"
    fail "live external-decision gate escalated on the wedge timer: $(cat "$out")"
  fi
  [ -e "$state/.paused-$key" ] || { reap "$pid"; fail "live external-decision gate lost its pause cadence marker"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "live external-decision gate retained the wedge timer"; }
  reap "$pid"
  wakes=$(count_window_stale_wakes "$state" "$window")
  [ "$wakes" -eq 0 ] || fail "live external-decision gate spent $wakes supervision turns inside its recheck window"
  pass "declared-pause and captain-held panes use the bounded pause cadence whether or not their agent exited"
}

# --- a LIVE worker parked on a captain decision -------------------------------
# The live 2026-08-08 case: a crewmate that appended `captain-held:` and went
# idle re-surfaced as a bare `stale: <window>` wedge again and again, because the
# bounded pause cadence could only engage once the backend reported the agent
# DEAD - and a worker parked on a decision is by definition still running. A
# parked pane keeps repainting its idle footer, so each new hash re-entered the
# stale path as a first sighting and spent another supervision turn. Liveness is
# what makes an idle park credible, not what invalidates it.
# --- a parked codex task whose dead process left an open turn bracket ------
# The 2026-09-11 host-reboot regression, driven through the REAL
# bin/fm-crew-state.sh rather than a canned verdict: every codex worker died
# mid-turn, so each rollout ended on an open task_started with no close, and
# the pane was a bare shell. Firstmate parked each task with a paused: line, yet
# the stale open bracket still read busy, so the busy-turn-age path ran the
# wedge timer and escalated a possible wedge every threshold, hundreds of times.
# A busy reading with no live owner must neither outrank the declared park nor
# feed the wedge timer, across repeated triage passes.
test_parked_codex_open_turn_from_dead_process_never_wedge_escalates() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid round wakes sessions day
  dir=$(make_case parked-codex-dead-turn); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/parked.status"
  window="test:fm-parked"
  key=$(fm_supervision_marker_key "$window")

  # The real helper reads a git worktree, a no-mistakes run lookup, and the
  # tmux pane; serve the last two from fakes that describe an agent-free pane.
  mkdir -p "$dir/wt"
  git -C "$dir/wt" init -q
  fm_git_identity fmtest fmtest@example.invalid
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -q --allow-empty -m init
  git -C "$dir/wt" checkout -q -b fm/parked
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/no-mistakes"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  list-windows) printf '%s\n' "${FM_FAKE_TMUX_WINDOW#*:}"; exit 0 ;;
  capture-pane) cat "$FM_FAKE_TMUX_CAPTURE"; exit 0 ;;
  display-message)
    case "$*" in
      *pane_current_command*) printf 'zsh\n'; exit 0 ;;
      *pane_tty*) exit 1 ;;
      *) printf '%%1\n'; exit 0 ;;
    esac ;;
esac
exit 1
SH
  chmod +x "$fakebin/tmux"

  printf 'idle bare shell after the host reboot\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=codex\nbackend=tmux\nworktree=%s\n' "$window" "$dir/wt" \
    > "$state/parked.meta"
  sessions="$dir/codex-sessions"
  day="$sessions/2026/09/10"
  mkdir -p "$day"
  {
    printf '{"type":"session_meta","payload":{"cwd":"%s","originator":"codex-tui","source":"cli"}}\n' "$dir/wt"
    printf '{"type":"event_msg","payload":{"type":"task_started"}}\n'
  } > "$day/rollout-2026-09-10T23-04-22-s-parked.jsonl"
  printf 'sessions_root=%s\nworkspace_root=%s\n' "$sessions" "$dir/wt" > "$state/parked.codex-session"
  printf 'paused: parked by firstmate after the 2026-09-11 host reboot; no agent is running\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "parked.status")"
  pane_hash=$(hash_text "idle bare shell after the host reboot")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # No completed turn was ever recorded, so the busy-turn bound ages the spawn
  # record; a stale busy reading would cross it on the first poll.
  touch -t 200001010000 "$state/parked.meta"

  round=1
  while [ "$round" -le 4 ]; do
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$ROOT/bin/fm-crew-state.sh" \
      FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=1 FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
    pid=$!; await_watcher_loop "$state" "$pid"
    if wait_live "$pid" 25; then reap "$pid"; else wait "$pid" || fail "parked codex watcher round $round failed: $(cat "$out")"; fi
    round=$((round + 1))
  done
  grep -F "possible wedge" "$out" >/dev/null \
    && fail "a parked codex task with a dead process was wedge-escalated: $(cat "$out")"
  if [ -e "$state/.wake-queue" ]; then
    grep -F "possible wedge" "$state/.wake-queue" >/dev/null \
      && fail "a parked codex task with a dead process queued a wedge escalation"
  fi
  [ ! -e "$state/.wedge-escalations-$key" ] \
    || fail "a parked codex task with a dead process accumulated wedge escalations ($(cat "$state/.wedge-escalations-$key"))"
  [ ! -e "$state/.stale-since-$key" ] || fail "a parked codex task with a dead process kept a wedge timer running"
  [ -e "$state/.paused-$key" ] || fail "the parked codex task was not absorbed onto the pause cadence"
  wakes=$(count_window_stale_wakes "$state" "$window")
  [ "$wakes" -eq 0 ] || fail "a fresh parked codex task cost $wakes stale wakes across four quiet rounds"
  pass "a parked codex task whose dead process left an open turn bracket is absorbed as paused and never wedge-escalated"
}

test_live_captain_held_park_stays_quiet_across_cycles() {
  local dir state fakebin out capture_file statusf window key sig pid round text wakes
  dir=$(make_case live-captain-held-park); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/parked.status"
  window="test:fm-parked"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/parked.meta"
  printf 'needs-decision: pick a release route\ncaptain-held [key=route]: parked at the release-route decision\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "parked.status")"
  key=$(fm_supervision_marker_key "$window")

  # Four consecutive cycles, each with a different idle footer, so every one of
  # them reaches the stale path as a first sighting - the exact shape that made
  # the live pane re-surface. The agent stays up throughout (the pane's current
  # command is the recorded harness).
  round=1
  while [ "$round" -le 4 ]; do
    text="parked at the release-route gate - idle footer $round"
    printf '%s\n' "$text" > "$capture_file"
    printf '%s' "$(hash_text "$text")" > "$state/.hash-$key"
    printf '1\n' > "$state/.count-$key"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=grok \
      FM_FAKE_CREW_STATE='state: unknown · source: pane · idle at the decision gate' \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
      FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
    pid=$!; await_watcher_loop "$state" "$pid"
    if wait_live "$pid" 25; then reap "$pid"; else wait "$pid" 2>/dev/null || true; fi
    ack_stopped_cycle "$state" || fail "could not acknowledge live captain-held watcher cycle $round"
    round=$((round + 1))
  done

  wakes=$(count_window_stale_wakes "$state" "$window")
  [ "$wakes" -eq 0 ] || fail "a live captain-held park spent $wakes supervision turns across four cycles: $(cat "$out")"
  [ ! -s "$out" ] || fail "a live captain-held park printed a wake reason: $(cat "$out")"
  [ -e "$state/.paused-$key" ] || fail "a live captain-held park did not record the bounded pause cadence"
  [ ! -e "$state/.stale-since-$key" ] || fail "a live captain-held park started the wedge timer"
  pass "a live captain-held park is absorbed on the bounded cadence instead of re-surfacing every cycle"
}

# The companion bound: absorbing a live park must never be unbounded. Once the
# park's own status file has been quiet past PAUSE_RESURFACE_SECS it re-surfaces
# once, carrying the declared-park wording so a supervisor can tell a park from a
# wedge without opening the pane - then throttles again for the rest of that
# window, so a forgotten hold reaches a supervisor without nagging.
test_live_captain_held_park_resurfaces_on_the_long_cadence() {
  local dir state fakebin out capture_file statusf window key sig pid back text wakes
  dir=$(make_case live-captain-held-cadence); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/parked.status"
  window="test:fm-parked"
  text='parked at the release-route gate'
  printf '%s\n' "$text" > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/parked.meta"
  printf 'captain-held [key=route]: parked at the release-route decision\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  set_mtime "$back" "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "parked.status")"
  key=$(fm_supervision_marker_key "$window")
  printf '%s' "$(hash_text "$text")" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok \
    FM_FAKE_CREW_STATE='state: unknown · source: pane · idle at the decision gate' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_for_exit "$pid" 100 || fail "a long-quiet live captain-held park never re-surfaced"
  grep -F "stale: $window" "$out" >/dev/null || fail "the long-cadence recheck did not print a stale wake"
  grep -F "declared pause" "$out" >/dev/null \
    || fail "the long-cadence recheck used bare wedge wording instead of the declared-park wording: $(cat "$out")"
  grep -Fx "stale: $window" "$out" >/dev/null && fail "the long-cadence recheck surfaced the bare stale form"
  grep -F "possible wedge" "$out" >/dev/null && fail "a declared park was mislabeled a possible wedge"
  [ -e "$state/.paused-resurfaced-$key" ] || fail "the long-cadence recheck did not record its throttle marker"
  [ ! -e "$state/.stale-since-$key" ] || fail "a long-cadence recheck must not use the wedge timer"
  wakes=$(count_window_stale_wakes "$state" "$window")
  [ "$wakes" -eq 1 ] || fail "a long-quiet live captain-held park surfaced $wakes times instead of once per window"
  ack_stopped_cycle "$state" || fail "could not acknowledge the long-cadence captain-held recheck"

  # Still inside the same recheck window: the throttle marker keeps the next
  # cycle quiet, so the bound is once per window rather than once per poll.
  : > "$out"
  printf '%s' "$(hash_text "$text")" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok \
    FM_FAKE_CREW_STATE='state: unknown · source: pane · idle at the decision gate' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 25; then
    reap "$pid"; fail "the live captain-held park re-surfaced again inside the same recheck window: $(cat "$out")"
  fi
  reap "$pid"
  pass "a live captain-held park still re-surfaces once past the long cadence, with declared-park wording"
}

test_secondmate_paused_resurfaces_in_normal_mode() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid back
  dir=$(make_case secondmate-paused-resurface); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/secondmate-held.status"
  window="test:fm-secondmate-held"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-held.meta"
  printf 'paused: awaiting the upstream release\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "secondmate-held.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting the upstream release'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_for_exit "$pid" 100 || fail "watcher did not re-surface a paused secondmate"
  grep -F "stale: $window" "$out" >/dev/null || fail "paused secondmate did not emit a stale recheck"
  grep -F "awaiting external" "$out" >/dev/null || fail "paused secondmate recheck omitted its external-wait reason"
  grep -F "possible wedge" "$out" >/dev/null && fail "paused secondmate was mislabeled a wedge"
  unset FM_FAKE_CREW_STATE
  pass "a declared paused secondmate re-surfaces on the bounded normal-mode cadence"
}

test_secondmate_nonpaused_stale_remains_suppressed() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid
  dir=$(make_case secondmate-stale-suppressed); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/secondmate-working.status"
  window="test:fm-secondmate-working"
  printf 'idle while the parent supervises\n' > "$capture_file"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-working.meta"
  printf 'working: the parent supervises this secondmate\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "secondmate-working.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "idle while the parent supervises")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher surfaced an ordinary secondmate stale pane: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "ordinary secondmate stale pane printed a wake reason: $(cat "$out")"; }
  reap "$pid"
  pass "a non-paused secondmate retains normal stale suppression"
}

test_secondmate_unpause_clears_pause_tracking() {
  local dir state fakebin out statusf window key pid
  dir=$(make_case secondmate-unpause-clears); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; statusf="$state/secondmate-resumed.status"; window="test:fm-secondmate-resumed"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-resumed.meta"
  printf 'working: upstream landed\n' > "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-$(fm_supervision_marker_key "secondmate-resumed.status")"
  key=$(fm_supervision_marker_key "$window")
  : > "$state/.paused-$key"
  : > "$state/.paused-rechecked-$key"
  : > "$state/.paused-resurfaced-$key"
  : > "$state/.stale-$key"
  : > "$state/.stale-since-$key"
  : > "$state/.wedge-escalations-$key"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_live "$pid" 20 || fail "watcher exited while reconciling a resumed secondmate: $(cat "$out")"
  [ ! -e "$state/.paused-$key" ] || { reap "$pid"; fail "resumed secondmate retained the pause marker"; }
  [ ! -e "$state/.stale-$key" ] || { reap "$pid"; fail "resumed secondmate retained stale tracking"; }
  [ ! -e "$state/.wedge-escalations-$key" ] || { reap "$pid"; fail "resumed secondmate retained wedge tracking"; }
  reap "$pid"
  pass "a resumed secondmate clears pause and stale tracking before stale exemption"
}

test_nonterminal_stale_pause_transitions_reclassify_unchanged_hash() {
  local dir state fakebin out capture_file window key pane_hash sig pid i
  dir=$(make_case nonterminal-stale-pause-transition); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-transition"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/transition.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/transition.status"
  sig=$(seen_sig "$state/transition.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "transition.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting the upstream release'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  i=0
  while [ "$i" -lt 100 ] && kill -0 "$pid" 2>/dev/null; do
    [ -e "$state/.paused-$key" ] && [ ! -e "$state/.stale-since-$key" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  kill -0 "$pid" 2>/dev/null || { reap "$pid"; fail "a stale hash that entered pause was wedge-escalated: $(cat "$out")"; }
  [ -e "$state/.paused-$key" ] || { reap "$pid"; fail "unchanged stale hash did not enter paused mode"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "pause transition retained its wedge timer"; }
  wait_live "$pid" 30 || { reap "$pid"; fail "a stale hash that entered pause was wedge-escalated: $(cat "$out")"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional entered-pause watcher stop"

  printf 'working: upstream landed, resuming\n' > "$state/transition.status"
  sig=$(seen_sig "$state/transition.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "transition.status")"
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  i=0
  while [ "$i" -lt 100 ] && kill -0 "$pid" 2>/dev/null; do
    [ ! -e "$state/.paused-$key" ] && [ -s "$state/.stale-since-$key" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  kill -0 "$pid" 2>/dev/null || { reap "$pid"; fail "a stale hash that left pause did not resume wedge tracking: $(cat "$out")"; }
  [ ! -e "$state/.paused-$key" ] || { reap "$pid"; fail "unchanged stale hash retained paused mode after resume"; }
  [ -s "$state/.stale-since-$key" ] || { reap "$pid"; fail "unchanged stale hash did not restart wedge tracking after resume"; }
  wait_live "$pid" 30 || { reap "$pid"; fail "a stale hash that left pause did not resume wedge tracking: $(cat "$out")"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "unchanged stale hashes reclassify when a crew enters or leaves pause"
}

test_nonterminal_paused_rechecks_authoritative_state() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-paused-recheck); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-pause-recheck"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/pause-recheck.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/pause-recheck.status"
  sig=$(seen_sig "$state/pause-recheck.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "pause-recheck.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$state/.paused-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "an active run behind a declared pause surfaced instead of resuming wedge tracking: $(cat "$out")"
  fi
  [ ! -e "$state/.paused-$key" ] || { reap "$pid"; fail "authoritative active run retained paused mode"; }
  [ -s "$state/.stale-since-$key" ] || { reap "$pid"; fail "authoritative active run did not resume wedge tracking"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a declared pause is periodically rechecked against authoritative active-run state"
}

test_paused_authoritative_working_preserves_wedge_timer() {
  local dir state fakebin out capture_file window key pane_hash sig pid since
  dir=$(make_case paused-working-preserves-wedge-timer); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-paused-working"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/paused-working.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/paused-working.status"
  sig=$(seen_sig "$state/paused-working.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "paused-working.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$state/.paused-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_numeric_file "$state/.stale-since-$key" 30 || { reap "$pid"; fail "authoritative working state did not start wedge tracking"; }
  since=$(cat "$state/.stale-since-$key")
  sleep 2
  [ "$(cat "$state/.stale-since-$key" 2>/dev/null || true)" = "$since" ] \
    || { reap "$pid"; fail "repeat authoritative working recheck reset the wedge timer"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional authoritative-working stop"

  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_for_exit "$pid" 100 || fail "authoritative working state did not wedge-escalate past the threshold"
  grep -F "possible wedge" "$out" >/dev/null || fail "authoritative working wedge escalation omitted its reason"
  [ ! -e "$state/.stale-since-$key" ] || fail "wedge timer remained after authoritative working escalation"
  unset FM_FAKE_CREW_STATE
  pass "a paused status overridden by authoritative working preserves its wedge timer and escalates"
}

# --- consecutive wedge escalations on the same pane demand deep inspection ----
# Root cause of the PR #252 incident's ~20 minutes of unnoticed green: each
# wedge escalation fires, gets classified as "still validating" one poll later
# (the timer restarts, see wedge_timer_check), and repeats forever on a pane
# that never changes. A single escalation reason looks identical every round,
# so nothing in the payload itself signals "this has now happened N times in a
# row" - that judgment call was left entirely to the supervisor noticing the
# repetition on its own. This is the safety-net fix: past
# FM_WEDGE_DEMAND_INSPECT_COUNT consecutive escalations on the SAME pane, the
# wake reason itself carries a "demand-deep-inspection" marker.

test_wedge_escalation_marks_demand_deep_inspection_after_threshold() {
  local dir state fakebin out capture_file window key pane_hash sig pid n
  dir=$(make_case wedge-escalation); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-wedged"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/wedged.meta"
  printf 'working: still monitoring ci\n' > "$state/wedged.status"
  sig=$(seen_sig "$state/wedged.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "wedged.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # The crew's pipeline is actively running: a static pane is normal (waiting on CI).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # Priming round: first sighting of this stale hash classifies and absorbs it
  # (establishing .stale-$key and starting the wedge timer) without going
  # through wedge_timer_check at all - mirrors the existing wedge tests' Phase A.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited on the priming round (should absorb): $(cat "$out")"
  fi
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional wedge priming stop"

  n=1
  while [ "$n" -le 3 ]; do
    # Backdate the wedge timer past the threshold before each round, mirroring
    # the existing wedge-escalation tests' Phase B (the subsequent-sight timer
    # path does not re-read the crew state).
    echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    : > "$out"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
    pid=$!; await_watcher_loop "$state" "$pid"
    wait_for_exit "$pid" 100 || fail "watcher did not escalate on consecutive wedge round $n: $(cat "$out")"
    grep -F "escalation $n" "$out" >/dev/null || fail "round $n did not report escalation count $n: $(cat "$out")"
    if [ "$n" -lt 3 ]; then
      grep -F "demand-deep-inspection" "$out" >/dev/null && fail "round $n escalated to demand-deep-inspection before the threshold: $(cat "$out")"
    else
      grep -F "demand-deep-inspection" "$out" >/dev/null || fail "round $n (threshold) did not demand deep inspection: $(cat "$out")"
    fi
    ack_stopped_cycle "$state" || fail "could not acknowledge wedge escalation round $n"
    n=$((n + 1))
  done
  [ "$(cat "$state/.wedge-escalations-$key" 2>/dev/null || echo 0)" = 3 ] || fail "escalation counter did not persist across consecutive rounds"
  unset FM_FAKE_CREW_STATE
  pass "consecutive wedge escalations on the same pane accumulate and demand deep inspection at the threshold"
}

test_wedge_escalation_resets_when_pane_becomes_active() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case wedge-escalation-reset); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-wedged-reset"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/wedged-reset.meta"
  printf 'working: still monitoring ci\n' > "$state/wedged-reset.status"
  sig=$(seen_sig "$state/wedged-reset.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "wedged-reset.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # Pre-seed one escalation as if a prior wedge round already fired.
  printf '1\n' > "$state/.wedge-escalations-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # The pane content changes (the crew is active again): the hash no longer
  # matches, so the watcher resets escalation bookkeeping instead of escalating.
  printf 'new output, crew active again' > "$capture_file"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited on a fresh (changed) pane hash: $(cat "$out")"
  fi
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a changed pane hash did not reset the wedge-escalation counter"
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a pane becoming active again resets the consecutive wedge-escalation counter"
}

# --- busy pane duration bound: a completed-turn age gate on top of busy -----
# 2026-07 hibit-agent-focus-nonsteal-r1 incident: a busy pane (herdr "working"
# and/or the harness's rendered busy footer) is unconditional, unbounded proof
# of liveness in every existing classifier, so a genuinely hung foreground tool
# call behind a busy signature ran undetected for 25h. BUSY_TURN_MAX_SECS bounds
# how long a busy pane may run with no completed turn (state/<id>.turn-ended, or
# the task's spawn record before any turn completes); past the bound the SAME
# wedge_timer_check already used for a provably-working non-busy stale takes
# over, so escalation reuses the identical stale reason, escalation counter, and
# demand-deep-inspection marker - never an automatic interrupt or restart.

test_busy_pane_below_turn_age_bound_is_absorbed() {
  local dir state fakebin out capture_file window key sig pid
  dir=$(make_case busy-below-turn-age); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-fresh"
  printf 'Working... (12.3s)' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/busy-fresh.meta"
  record_pi_busy "$state" busy-fresh
  printf 'working: setup complete\n' > "$state/busy-fresh.status"
  sig=$(seen_sig "$state/busy-fresh.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "busy-fresh.status")"
  key=$(fm_supervision_marker_key "$window")
  touch "$state/busy-fresh.turn-ended"
  prime_turnend_seen "$state/busy-fresh.turn-ended"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=999 FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a busy pane below the turn-age bound was escalated: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a busy pane below the turn-age bound printed a wake reason"
  [ ! -e "$state/.stale-since-$key" ] || fail "a busy pane below the turn-age bound started a wedge timer"
  reap "$pid"
  pass "a busy worker below the turn-age bound remains working with no escalation"
}

test_busy_pane_stable_hash_escalates_past_turn_age_bound() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case busy-stable-hash-turn-age); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-stable"
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/busy-stable.meta"
  record_pi_busy "$state" busy-stable
  printf 'working: setup complete\n' > "$state/busy-stable.status"
  sig=$(seen_sig "$state/busy-stable.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "busy-stable.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "Working...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # No completed turn ever recorded for this task: age the spawn record itself.
  touch -t 200001010000 "$state/busy-stable.meta"

  # Phase A: past the bound, the stable-hash busy pane is absorbed but starts
  # the wedge timer (mirrors the existing provably-working-stale Phase A/B).
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a stable-hash busy pane past the turn-age bound escalated before the wedge threshold: $(cat "$out")"
  fi
  [ -s "$state/.stale-since-$key" ] || fail "a stable-hash busy pane past the turn-age bound did not start a wedge timer"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional stable-hash phase-A stop"

  # Phase B: backdate the wedge timer past the threshold; the next poll escalates.
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_for_exit "$pid" 100 || fail "a stable-hash busy pane did not wedge-escalate past the turn-age bound"
  grep -F "stale: $window" "$out" >/dev/null || fail "busy turn-age escalation did not print the stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "busy turn-age escalation did not flag a possible wedge"
  pass "a busy worker with a stable pane hash still escalates once its completed-turn age reaches the bound"
}

# Regression fixture for the incident's actual masking condition: Pi's rendered
# elapsed-time footer changes every poll, so the pane hash never repeats and the
# watcher always takes the "new hash" branch, never the stable-hash one above.
test_busy_pane_changing_hash_escalates_past_turn_age_bound() {
  local dir state fakebin out capture_file window key pid
  dir=$(make_case busy-changing-hash-turn-age); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-ticking"
  printf 'Working... (3600.1s)' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/busy-ticking.meta"
  record_pi_busy "$state" busy-ticking
  printf 'working: setup complete\n' > "$state/busy-ticking.status"
  sig=$(seen_sig "$state/busy-ticking.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "busy-ticking.status")"
  key=$(fm_supervision_marker_key "$window")
  touch -t 200001010000 "$state/busy-ticking.meta"
  # No pre-seeded .hash-<key>: with a real ticking elapsed footer, every poll
  # lands here (h != prev) - the reproduction's actual masking condition.

  # Phase A: first sight past the bound absorbs and starts the wedge timer,
  # without ever needing the "genuinely stale" hash-match path.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a changing-hash busy pane past the turn-age bound escalated before the wedge threshold: $(cat "$out")"
  fi
  [ -s "$state/.stale-since-$key" ] || fail "a changing-hash busy pane past the turn-age bound did not start a wedge timer"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional changing-hash phase-A stop"

  # Phase B: another tick (still a fresh, never-before-seen hash) plus a
  # backdated wedge timer escalates exactly as the stable-hash case does.
  printf 'Working... (3601.2s)' > "$capture_file"
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_for_exit "$pid" 100 || fail "a changing-hash busy pane did not wedge-escalate past the turn-age bound"
  grep -F "stale: $window" "$out" >/dev/null || fail "busy turn-age escalation (changing hash) did not print the stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "busy turn-age escalation (changing hash) did not flag a possible wedge"
  pass "a busy worker whose pane hash changes every poll still escalates once its completed-turn age reaches the bound"
}

test_busy_pane_turn_end_touch_resets_age() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case busy-turn-end-resets-age); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-reset"
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/busy-reset.meta"
  record_pi_busy "$state" busy-reset
  printf 'working: setup complete\n' > "$state/busy-reset.status"
  sig=$(seen_sig "$state/busy-reset.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "busy-reset.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "Working...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # A wedge is already mid-escalation, as if several over-age polls already ran.
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  printf '1\n' > "$state/.wedge-escalations-$key"
  # The worker's most recent turn just completed: touching turn-ended resets age.
  touch "$state/busy-reset.turn-ended"
  prime_turnend_seen "$state/busy-reset.turn-ended"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=3600 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a freshly completed turn on a busy pane was still escalated: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a freshly completed turn on a busy pane printed a wake reason"
  [ ! -e "$state/.stale-since-$key" ] || fail "a freshly completed turn did not clear the wedge timer"
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a freshly completed turn did not clear the escalation counter"
  reap "$pid"
  pass "touching a busy worker's completed-turn marker resets the age and prevents an old-age escalation"
}

test_busy_pane_repeated_escalation_reaches_demand_deep_inspection() {
  local dir state fakebin out capture_file window key pane_hash sig pid n
  dir=$(make_case busy-turn-age-demand-inspect); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-demand-inspect"
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/busy-demand.meta"
  record_pi_busy "$state" busy-demand
  printf 'working: setup complete\n' > "$state/busy-demand.status"
  sig=$(seen_sig "$state/busy-demand.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "busy-demand.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "Working...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  touch -t 200001010000 "$state/busy-demand.turn-ended"
  prime_turnend_seen "$state/busy-demand.turn-ended"

  # Priming round: first sighting past the turn-age bound absorbs and starts
  # the wedge timer, mirroring the existing provably-working wedge tests.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "priming round for busy turn-age escalation was not absorbed: $(cat "$out")"
  fi
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional busy-wedge priming stop"

  n=1
  while [ "$n" -le 3 ]; do
    echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    : > "$out"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
    pid=$!; await_watcher_loop "$state" "$pid"
    wait_for_exit "$pid" 100 || fail "busy turn-age escalation round $n did not escalate: $(cat "$out")"
    grep -F "escalation $n" "$out" >/dev/null || fail "busy turn-age round $n did not report escalation count $n: $(cat "$out")"
    if [ "$n" -lt 3 ]; then
      grep -F "demand-deep-inspection" "$out" >/dev/null && fail "busy turn-age round $n escalated to demand-deep-inspection before the threshold: $(cat "$out")"
    else
      grep -F "demand-deep-inspection" "$out" >/dev/null || fail "busy turn-age round $n (threshold) did not demand deep inspection: $(cat "$out")"
    fi
    ack_stopped_cycle "$state" || fail "could not acknowledge busy turn-age escalation round $n"
    n=$((n + 1))
  done
  [ "$(cat "$state/.wedge-escalations-$key" 2>/dev/null || echo 0)" = 3 ] || fail "busy turn-age escalation counter did not persist across consecutive rounds"
  pass "repeated busy turn-age escalations reuse the existing escalation counter and demand deep inspection at the threshold"
}

# Behavioral proof that the production default (no FM_BUSY_TURN_MAX_SECS override
# anywhere in this env) is 3600s: a completed turn 5 minutes old must not start a
# wedge timer, while one 66 minutes old must - bracketing the default around 3600
# without waiting a literal hour.
test_busy_pane_default_turn_age_bound_is_3600s() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case busy-default-turn-age); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-default"
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/busy-default.meta"
  record_pi_busy "$state" busy-default
  printf 'working: setup complete\n' > "$state/busy-default.status"
  sig=$(seen_sig "$state/busy-default.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "busy-default.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "Working...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"

  set_mtime $(( $(date +%s) - 300 )) "$state/busy-default.turn-ended"
  prime_turnend_seen "$state/busy-default.turn-ended"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a 5-minute-old completed turn tripped the default busy-turn-age bound: $(cat "$out")"
  fi
  [ ! -e "$state/.stale-since-$key" ] || fail "a 5-minute-old completed turn started a wedge timer under the default bound"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional five-minute-bound stop"

  set_mtime $(( $(date +%s) - 4000 )) "$state/busy-default.turn-ended"
  prime_turnend_seen "$state/busy-default.turn-ended"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a 66-minute-old completed turn escalated before the wedge threshold under the default bound: $(cat "$out")"
  fi
  [ -s "$state/.stale-since-$key" ] || fail "a 66-minute-old completed turn did not start a wedge timer under the default bound (default is not 3600s)"
  reap "$pid"
  pass "the production default busy-turn-age bound is 3600s (5min under does not wedge, 66min over does)"
}

# --- declared long foreground job: artifact-backed relief from the turn-age bound
# A worker running a long foreground job whose output goes to a file (a full
# test suite, a long build) sits on a quiet busy pane for hours, so once its
# completed-turn age crosses BUSY_TURN_MAX_SECS the bound above escalates it
# every STALE_ESCALATE_SECS against healthy work. The worker can name the file
# its job keeps writing with a whole-word long-run=<path> token on its latest
# working: line; the bound then relaxes only while that file is actually still
# changing (modified within STALE_ESCALATE_SECS). The declaration alone proves
# nothing: a missing or quiet artifact escalates exactly as before, so a
# genuinely wedged job is detected no later than an undeclared one.

test_status_long_run_artifact_classifier() {
  local got
  got=$(status_long_run_artifact 'working: full suite under way, ~2h long-run=/tmp/suite.log') \
    || fail "long-run token on a working line not recognized"
  [ "$got" = /tmp/suite.log ] || fail "long-run artifact path not extracted: $got"
  got=$(status_long_run_artifact 'working [key=suite]: long-run=/var/log/run.log started') \
    || fail "long-run token after a keyed working verb not recognized"
  [ "$got" = /var/log/run.log ] || fail "keyed long-run artifact path not extracted: $got"
  got=$(status_long_run_artifact 'working: suite running long-run=/tmp/suite.log, ~2h') \
    || fail "long-run token followed by a comma not recognized"
  [ "$got" = /tmp/suite.log ] || fail "trailing comma was not stripped from the artifact path: $got"
  got=$(status_long_run_artifact 'working: suite running; log at long-run=/tmp/suite.log.') \
    || fail "long-run token ending a sentence not recognized"
  [ "$got" = /tmp/suite.log ] || fail "trailing period was not stripped from the artifact path: $got"
  got=$(status_long_run_artifact 'working: long-run=/tmp/suite.log; ETA 2h') \
    || fail "long-run token followed by a semicolon not recognized"
  [ "$got" = /tmp/suite.log ] || fail "trailing semicolon was not stripped from the artifact path: $got"
  status_long_run_artifact 'working: long-run=/. hmm' \
    && fail "a token whose path is only punctuation yielded an artifact"
  status_long_run_artifact 'working: see xlong-run=/tmp/x for the run' \
    && fail "token embedded in a longer word false-matched"
  status_long_run_artifact 'working: long-run=relative/path.log' \
    && fail "a relative artifact path was accepted"
  status_long_run_artifact 'paused: long-run=/tmp/suite.log' \
    && fail "a paused line carried a long-run declaration"
  status_long_run_artifact 'blocked: long-run=/tmp/suite.log hung' \
    && fail "a blocked line carried a long-run declaration"
  status_long_run_artifact 'working: no declaration here' \
    && fail "a plain working line yielded an artifact"
  status_long_run_artifact '' && fail "empty line yielded an artifact"
  status_is_captain_relevant 'working: full suite under way long-run=/tmp/suite.log' \
    && fail "a long-run working line became captain-relevant"
  pass "status_long_run_artifact: only a whole-word long-run=<absolute path> token on a working line declares an artifact"
}

# Common fixture: a pi busy pane whose completed-turn marker is already past the
# bound, with a wedge already mid-escalation so the test can see it collapse.
long_run_case() {  # <name> <id> <window> <status-line>  -> sets LR_DIR
  local name=$1 id=$2 window=$3 status_line=$4 dir state key sig
  dir=$(make_case "$name"); state="$dir/state"; LR_DIR=$dir
  printf 'Working...' > "$dir/pane.txt"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/$id.meta"
  record_pi_busy "$state" "$id"
  printf '%s\n' "$status_line" > "$state/$id.status"
  sig=$(seen_sig "$state/$id.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "${id}.status")"
  key=$(fm_supervision_marker_key "$window")
  printf '%s' "$(hash_text 'Working...')" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  touch -t 200001010000 "$state/$id.turn-ended"
  prime_turnend_seen "$state/$id.turn-ended"
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  printf '2\n' > "$state/.wedge-escalations-$key"
}

test_busy_pane_declared_long_run_with_live_artifact_collapses_wedge_ladder() {
  local dir state fakebin out window key artifact pid
  window="test:fm-busy-long-run-live"
  artifact="$TMP_ROOT/long-run-live.log"
  printf 'ok - 1\n' > "$artifact"
  long_run_case busy-long-run-live busy-long-run-live "$window" \
    "working: full suite under way, ~2h; long-run=$artifact"
  dir=$LR_DIR
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  key=$(fm_supervision_marker_key "$window")

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  # The stable-hash count advances at the START of each poll's scan of this pane,
  # so waiting for the second advance proves the first scan's triage completed and
  # the assertions below read a post-triage state, not a mid-poll one.
  if ! wait_count_at_least "$state/.count-$key" 3 150; then
    if kill -0 "$pid" 2>/dev/null; then
      reap "$pid"; fail "watcher never completed a poll of the busy long-run pane: $(cat "$out")"
    fi
    wait "$pid" 2>/dev/null || true
    fail "a busy pane with a live declared long-run artifact was escalated: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a busy pane with a live declared long-run artifact printed a wake reason"
  [ ! -e "$state/.stale-since-$key" ] || fail "a live declared long-run artifact did not clear the wedge timer"
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a live declared long-run artifact did not clear the escalation counter"
  [ "$(count_window_stale_wakes "$state" "$window")" = 0 ] || fail "a live declared long-run artifact still queued a stale wake"
  reap "$pid"
  pass "a busy worker past the turn-age bound whose declared long-run artifact is still being written is absorbed and its wedge ladder collapses"
}

# Priming round shared by the no-relief cases: with the wedge timer absent, the
# first poll past the bound starts it and records the triage label explaining
# why the declaration gave no relief (mirroring the ladder tests above), then
# the watcher is stopped and its interrupted cycle acknowledged.
long_run_prime_no_relief() {  # <dir> <window> <key>
  local dir=$1 window=$2 key=$3 state pid
  state="$dir/state"
  rm -f "$state/.stale-since-$key"
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$dir/prime.out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_numeric_file "$state/.stale-since-$key" 100; then
    reap "$pid"; fail "the no-relief long-run priming round did not start the wedge timer: $(cat "$dir/prime.out")"
  fi
  # The watcher writes the timer first and names the declaration in the triage
  # log only afterwards, so a reap on the timer alone can cut the line short.
  if ! wait_file_contains "$state/.watch-triage.log" "timer reset: $window" 100; then
    reap "$pid"; fail "the no-relief long-run priming round did not name its declaration in the triage log: $(cat "$state/.watch-triage.log" 2>/dev/null)"
  fi
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional long-run priming stop"
  [ ! -s "$dir/prime.out" ] || fail "the no-relief long-run priming round printed a wake reason: $(cat "$dir/prime.out")"
}

test_busy_pane_declared_long_run_with_quiet_artifact_still_escalates() {
  local dir state fakebin out window key artifact pid triage
  window="test:fm-busy-long-run-quiet"
  artifact="$TMP_ROOT/long-run-quiet.log"
  printf 'ok - 1\n' > "$artifact"
  # The artifact exists but stopped changing longer ago than the wedge threshold.
  set_mtime $(( $(date +%s) - 500 )) "$artifact"
  long_run_case busy-long-run-quiet busy-long-run-quiet "$window" \
    "working: full suite under way, ~2h; long-run=$artifact"
  dir=$LR_DIR
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  key=$(fm_supervision_marker_key "$window")
  triage="$state/.watch-triage.log"

  long_run_prime_no_relief "$dir" "$window" "$key"
  grep -F "declared long-run artifact $artifact quiet" "$triage" >/dev/null \
    || fail "the triage log does not name the quiet declared artifact: $(cat "$triage" 2>/dev/null)"
  grep -E "declared long-run artifact [^ ]+ quiet [0-9]+s" "$triage" >/dev/null \
    || fail "the triage log does not record how long the declared artifact has been quiet: $(cat "$triage" 2>/dev/null)"

  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_for_exit "$pid" 100 || fail "a declared long-run artifact that stopped changing suppressed the wedge escalation: $(cat "$out")"
  grep -F "stale: $window" "$out" >/dev/null || fail "quiet-artifact escalation did not print the stale wake"
  grep -F "escalation 3" "$out" >/dev/null || fail "quiet-artifact escalation did not continue the existing ladder: $(cat "$out")"
  grep -F "declared long-run artifact" "$out" >/dev/null && fail "the declared artifact leaked into the wake reason: $(cat "$out")"
  pass "a declared long-run artifact that stopped changing gives no relief: the busy turn-age bound escalates exactly as before and the triage log names the quiet artifact"
}

test_busy_pane_declared_long_run_with_missing_artifact_still_escalates() {
  local dir state fakebin out window key pid
  window="test:fm-busy-long-run-missing"
  long_run_case busy-long-run-missing busy-long-run-missing "$window" \
    "working: full suite under way; long-run=$TMP_ROOT/never-created.log"
  dir=$LR_DIR
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  key=$(fm_supervision_marker_key "$window")

  long_run_prime_no_relief "$dir" "$window" "$key"
  grep -F "declared long-run artifact $TMP_ROOT/never-created.log missing" "$state/.watch-triage.log" >/dev/null \
    || fail "the triage log does not name the missing declared artifact: $(cat "$state/.watch-triage.log" 2>/dev/null)"

  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_for_exit "$pid" 100 || fail "a declared long-run artifact that does not exist suppressed the wedge escalation: $(cat "$out")"
  grep -F "possible wedge" "$out" >/dev/null || fail "missing-artifact escalation did not flag a possible wedge"
  pass "a long-run declaration naming a file that was never written is an assertion without evidence and gives no relief, and the triage log names it as missing"
}

test_busy_pane_long_run_declaration_superseded_by_later_status_line() {
  local dir state fakebin out window artifact pid
  window="test:fm-busy-long-run-superseded"
  artifact="$TMP_ROOT/long-run-superseded.log"
  printf 'ok - 1\n' > "$artifact"
  long_run_case busy-long-run-superseded busy-long-run-superseded "$window" \
    "working: full suite under way; long-run=$artifact"
  dir=$LR_DIR
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  # A later working: note without the token is the current event: the earlier
  # declaration no longer describes what the worker is doing.
  printf 'working: suite finished, now fixing failures\n' >> "$state/busy-long-run-superseded.status"
  printf '%s' "$(seen_sig "$state/busy-long-run-superseded.status")" > "$state/.seen-$(fm_supervision_marker_key "busy-long-run-superseded.status")"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_for_exit "$pid" 100 || fail "a superseded long-run declaration kept suppressing the wedge escalation: $(cat "$out")"
  grep -F "possible wedge" "$out" >/dev/null || fail "superseded-declaration escalation did not flag a possible wedge"
  pass "only the latest status line can declare a long run: a later working: note without the token restores the ordinary bound"
}

# --- busy-turn bound: Claude tool-boundary progress and declared parks --------
#
# A Claude worker keeps one turn open for hours by design, so its completed-turn
# marker ages past the bound while it is healthy. These cases reproduce that
# shape - a real claude-hook busy record, a stable busy pane, no completed turn
# for over an hour, and a wedge ladder already mid-escalation - at the
# production thresholds, and pin which evidence keeps it off the wedge ladder.

record_claude_busy() {  # <state-dir> <id>
  local state=$1 id=$2 gen
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" "$id")
  "$ROOT/bin/fm-busy-event.sh" apply "$state" "$id" busy --gen "$gen" \
    --source claude-hook --event user-prompt-submit
}

# Set <id>'s status file to <status-line>, <age> seconds old, and prime its
# signal suppressor so the per-poll scan does not fire on the fixture itself.
claude_busy_status() {  # <state-dir> <id> <status-line> <age-secs>
  local state=$1 id=$2 line=$3 age=$4
  printf '%s\n' "$line" > "$state/$id.status"
  set_mtime $(( $(date +%s) - age )) "$state/$id.status"
  printf '%s' "$(seen_sig "$state/$id.status")" > "$state/.seen-$(fm_supervision_marker_key "${id}.status")"
}

# <turn-ended>: old (completed turn 2h ago), fresh (just completed), or none
# (no turn ever completed; the spawn record is 2h old - the ui-t100 shape).
# <progress>: fresh, old (last tool boundary 2h ago), or none.
claude_busy_case() {  # <name> <id> <window> <status-line> <status-age> <turn-ended> <progress>  -> sets CB_DIR
  local name=$1 id=$2 window=$3 status_line=$4 status_age=$5 te=$6 prog=$7 dir state key old
  dir=$(make_case "$name"); state="$dir/state"; CB_DIR=$dir
  old=$(( $(date +%s) - 7200 ))
  printf '* Incubating... (7h 21m 9s)' > "$dir/pane.txt"
  printf 'window=%s\nkind=ship\nharness=claude\n' "$window" > "$state/$id.meta"
  record_claude_busy "$state" "$id"
  claude_busy_status "$state" "$id" "$status_line" "$status_age"
  key=$(fm_supervision_marker_key "$window")
  printf '%s' "$(hash_text '* Incubating... (7h 21m 9s)')" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  case "$te" in
    old)   touch "$state/$id.turn-ended"; set_mtime "$old" "$state/$id.turn-ended"; prime_turnend_seen "$state/$id.turn-ended" ;;
    fresh) touch "$state/$id.turn-ended"; prime_turnend_seen "$state/$id.turn-ended" ;;
    none)  set_mtime "$old" "$state/$id.meta" ;;
  esac
  case "$prog" in
    fresh) touch "$state/$id.turn-progress" ;;
    old)   touch "$state/$id.turn-progress"; set_mtime "$old" "$state/$id.turn-progress" ;;
  esac
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  printf '2\n' > "$state/.wedge-escalations-$key"
}

claude_busy_watch() {  # <dir> <window> <out>  -> background watcher pid in CB_PID
  local dir=$1 window=$2 out=$3
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_STATE_OVERRIDE="$dir/state" FM_BUSY_TURN_MAX_SECS=3600 FM_STALE_ESCALATE_SECS=240 \
    FM_PAUSE_RESURFACE_SECS=3600 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
  CB_PID=$!
  await_watcher_loop "$dir/state" "$CB_PID"
}

# Two further stable-hash polls of the pane must finish triage with the watcher
# still running and silent; fails with <what> otherwise. The count advances at the
# START of each poll's scan, and the starting read may land on either side of the
# first poll, so waiting for three advances proves two complete triage passes.
claude_busy_expect_quiet() {  # <dir> <window> <pid> <out> <what>
  local dir=$1 window=$2 pid=$3 out=$4 what=$5 key count
  key=$(fm_supervision_marker_key "$window")
  count=$(cat "$dir/state/.count-$key" 2>/dev/null || echo 0)
  if ! wait_count_at_least "$dir/state/.count-$key" $(( count + 3 )) 150; then
    if kill -0 "$pid" 2>/dev/null; then
      reap "$pid"; fail "$what: the watcher never completed two polls of the pane: $(cat "$out")"
    fi
    wait "$pid" 2>/dev/null || true
    fail "$what: surfaced a wake: $(cat "$out")"
  fi
  kill -0 "$pid" 2>/dev/null || fail "$what: surfaced a wake: $(cat "$out")"
  [ ! -s "$out" ] || { reap "$pid"; fail "$what: printed a wake reason: $(cat "$out")"; }
  [ "$(count_window_stale_wakes "$dir/state" "$window")" = 0 ] || { reap "$pid"; fail "$what: queued a stale wake"; }
}

# The same check for a pane whose rendered elapsed counter changes every poll, so
# every poll takes the new-hash branch and the stable-hash count never advances:
# each poll of a busy park logs one absorbed-pause triage line, so three new
# lines prove two complete triage passes stayed silent.
claude_busy_expect_quiet_ticking() {  # <dir> <window> <pid> <out> <what>
  local dir=$1 window=$2 pid=$3 out=$4 what=$5 log start i=0
  log="$dir/state/.watch-triage.log"
  start=$(grep -cF "absorbed stale (paused, awaiting external" "$log" 2>/dev/null || true)
  while [ "$(grep -cF "absorbed stale (paused, awaiting external" "$log" 2>/dev/null || true)" -lt $(( ${start:-0} + 3 )) ]; do
    kill -0 "$pid" 2>/dev/null || { wait "$pid" 2>/dev/null || true; fail "$what: surfaced a wake: $(cat "$out")"; }
    [ "$i" -lt 150 ] || { reap "$pid"; fail "$what: the watcher never completed two polls of the pane: $(cat "$out")"; }
    sleep 0.1
    i=$((i + 1))
  done
  [ ! -s "$out" ] || { reap "$pid"; fail "$what: printed a wake reason: $(cat "$out")"; }
}

test_claude_busy_fresh_tool_progress_absorbed_past_turn_age_bound() {
  local label status_line te dir state out window key
  for label in working-no-turn-yet working-poll done-final-turn; do
    case "$label" in
      working-no-turn-yet) status_line='working: polling desert rerun with memory guard'; te=none ;;
      working-poll)        status_line='working: gate running; output reaches its log only at the end'; te=old ;;
      done-final-turn)     status_line='done: ready in branch fm/x, tests pass, tree clean'; te=old ;;
    esac
    window="test:fm-cl-progress-$label"
    claude_busy_case "cl-progress-$label" "cl-progress-$label" "$window" "$status_line" 600 "$te" fresh
    dir=$CB_DIR; state="$dir/state"; out="$dir/watch.out"
    key=$(fm_supervision_marker_key "$window")
    claude_busy_watch "$dir" "$window" "$out"
    claude_busy_expect_quiet "$dir" "$window" "$CB_PID" "$out" "a Claude worker ($label) with a fresh tool boundary"
    [ ! -e "$state/.stale-since-$key" ] || { reap "$CB_PID"; fail "a fresh tool boundary ($label) did not clear the wedge timer"; }
    [ ! -e "$state/.wedge-escalations-$key" ] || { reap "$CB_PID"; fail "a fresh tool boundary ($label) did not clear the escalation counter"; }
    reap "$CB_PID"
  done
  pass "a busy Claude worker past the turn-age bound with a fresh tool boundary is alive: no wake, and its wedge ladder collapses"
}

test_claude_busy_hung_tool_call_still_escalates() {
  local dir state out window
  window="test:fm-cl-hung"
  claude_busy_case cl-hung cl-hung "$window" 'working: polling desert rerun with memory guard' 600 old old
  dir=$CB_DIR; state="$dir/state"; out="$dir/watch.out"
  claude_busy_watch "$dir" "$window" "$out"
  wait_for_exit "$CB_PID" 100 || fail "a Claude worker with no tool boundary for two hours was not wedge-escalated"
  grep -F "stale: $window" "$out" >/dev/null || fail "hung-call escalation did not print the stale wake"
  grep -F "possible wedge, escalation 3" "$out" >/dev/null \
    || fail "hung-call escalation did not continue the wedge ladder: $(cat "$out")"
  pass "a busy Claude worker whose last tool boundary and last completed turn are both past the bound still escalates as a possible wedge"
}

test_claude_busy_newest_turn_marker_wins() {
  local dir state out window key
  # A fresh completed turn is newer than an old tool boundary: absorbed.
  window="test:fm-cl-newest-turn"
  claude_busy_case cl-newest-turn cl-newest-turn "$window" 'working: next phase' 600 fresh old
  dir=$CB_DIR; state="$dir/state"; out="$dir/watch.out"
  claude_busy_watch "$dir" "$window" "$out"
  claude_busy_expect_quiet "$dir" "$window" "$CB_PID" "$out" "a fresh completed turn hidden behind an old tool boundary"
  reap "$CB_PID"
  # No tool-boundary marker at all keeps today's completed-turn rule.
  window="test:fm-cl-no-marker"
  claude_busy_case cl-no-marker cl-no-marker "$window" 'working: next phase' 600 old none
  dir=$CB_DIR; out="$dir/watch.out"
  claude_busy_watch "$dir" "$window" "$out"
  wait_for_exit "$CB_PID" 100 || fail "a Claude worker with no tool-boundary marker lost the completed-turn bound"
  grep -F "possible wedge" "$out" >/dev/null || fail "missing-marker escalation did not flag a possible wedge: $(cat "$out")"
  pass "the busy bound ages the newest of the completed-turn and tool-boundary markers, and a missing marker keeps the completed-turn rule"
}

test_busy_declared_park_past_turn_age_bound_is_absorbed() {
  local label status_line dir state out window key
  for label in paused captain-held; do
    case "$label" in
      paused)       status_line='paused: [key=b100-cutoff] waiting for the handoff until 18:00Z' ;;
      captain-held) status_line="captain-held: waiting on the captain's call" ;;
    esac
    window="test:fm-busy-park-$label"
    claude_busy_case "busy-park-$label" "busy-park-$label" "$window" "$status_line" 600 old none
    dir=$CB_DIR; state="$dir/state"; out="$dir/watch.out"
    key=$(fm_supervision_marker_key "$window")
    claude_busy_watch "$dir" "$window" "$out"
    claude_busy_expect_quiet "$dir" "$window" "$CB_PID" "$out" "a busy $label park inside its recheck window"
    [ ! -e "$state/.stale-since-$key" ] || { reap "$CB_PID"; fail "a busy $label park kept a wedge timer"; }
    [ ! -e "$state/.wedge-escalations-$key" ] || { reap "$CB_PID"; fail "a busy $label park kept the wedge escalation counter"; }
    [ -e "$state/.paused-$key" ] || { reap "$CB_PID"; fail "a busy $label park did not use the declared-pause cadence"; }
    reap "$CB_PID"
  done
  pass "a busy worker past the turn-age bound under a declared paused: or captain-held: park is absorbed with no wedge ladder"
}

test_busy_declared_park_resurfaces_once_per_long_cadence() {
  local label status_line dir state out window key ticker rc
  for label in paused captain-held; do
    case "$label" in
      paused)       status_line='paused: [key=b100-cutoff] waiting for the handoff until 18:00Z' ;;
      captain-held) status_line="captain-held: waiting on the captain's call" ;;
    esac
    window="test:fm-busy-park-old-$label"
    claude_busy_case "busy-park-old-$label" "busy-park-old-$label" "$window" "$status_line" 4000 old none
    dir=$CB_DIR; state="$dir/state"; out="$dir/watch.out"
    key=$(fm_supervision_marker_key "$window")
    claude_busy_watch "$dir" "$window" "$out"
    wait_for_exit "$CB_PID" 100 || fail "a busy $label park older than the recheck cadence never re-surfaced"
    grep -F "stale: $window (paused " "$out" >/dev/null || fail "the busy $label recheck did not use the declared-pause wording: $(cat "$out")"
    grep -F "possible wedge" "$out" >/dev/null && fail "a busy $label park was escalated as a possible wedge: $(cat "$out")"
    [ -e "$state/.paused-resurfaced-$key" ] || fail "the busy $label recheck did not record its throttle"
    [ "$(count_window_stale_wakes "$state" "$window")" -eq 1 ] || fail "the busy $label recheck queued more than one wake"
    ack_stopped_cycle "$state" || fail "could not acknowledge the busy $label recheck"

    # Still inside the same recheck window: the busy branch must not clear the
    # throttle, so later polls stay quiet rather than re-surfacing every poll.
    : > "$out"
    claude_busy_watch "$dir" "$window" "$out"
    claude_busy_expect_quiet "$dir" "$window" "$CB_PID" "$out" "a busy $label park already rechecked in this window"
    reap "$CB_PID"
    ack_stopped_cycle "$state" || fail "could not acknowledge the intentional stable-pane stop"

    # A ticking busy pane takes the new-hash branch every poll, which must keep
    # the throttle too.
    ( i=0; while :; do printf '* Incubating... (%ss)' "$i" > "$dir/pane.txt"; i=$((i + 1)); sleep 0.3; done ) &
    ticker=$!
    claude_busy_watch "$dir" "$window" "$out"
    ( claude_busy_expect_quiet_ticking "$dir" "$window" "$CB_PID" "$out" "a ticking busy $label park already rechecked in this window" )
    rc=$?
    reap "$CB_PID"; reap "$ticker"
    [ "$rc" -eq 0 ] || exit "$rc"
  done
  pass "a busy declared park re-surfaces once per long cadence with declared-pause wording, never as a possible wedge, on a stable or ticking pane"
}

test_busy_declared_park_ended_by_working_line_resumes_bound() {
  local dir state out window key since
  window="test:fm-busy-park-ended"
  claude_busy_case busy-park-ended busy-park-ended "$window" \
    'paused: waiting for the handoff' 600 old none
  dir=$CB_DIR; state="$dir/state"; out="$dir/watch.out"
  key=$(fm_supervision_marker_key "$window")
  : > "$state/.paused-$key"
  date +%s > "$state/.paused-resurfaced-$key"
  printf 'working: handoff arrived, resuming the rerun\n' >> "$state/busy-park-ended.status"
  printf '%s' "$(seen_sig "$state/busy-park-ended.status")" > "$state/.seen-$(fm_supervision_marker_key "busy-park-ended.status")"
  claude_busy_watch "$dir" "$window" "$out"
  claude_busy_expect_quiet "$dir" "$window" "$CB_PID" "$out" "a park just ended by a working: line"
  [ ! -e "$state/.paused-$key" ] || { reap "$CB_PID"; fail "a later working: line did not end the park's pause tracking"; }
  [ ! -e "$state/.paused-resurfaced-$key" ] || { reap "$CB_PID"; fail "a later working: line left the park's recheck throttle"; }
  since=$(cat "$state/.stale-since-$key" 2>/dev/null || true)
  case "$since" in ''|*[!0-9]*) reap "$CB_PID"; fail "the busy bound did not resume its wedge timer after the park ended" ;; esac
  reap "$CB_PID"
  pass "a later working: line ends a busy park and the ordinary busy bound resumes"
}

test_afk_busy_declared_park_hands_off_plain_stale_on_long_cadence() {
  local dir state out window key
  window="test:fm-afk-busy-park"
  claude_busy_case afk-busy-park afk-busy-park "$window" \
    'paused: [key=b100-cutoff] waiting for the handoff until 18:00Z' 4000 old none
  dir=$CB_DIR; state="$dir/state"; out="$dir/watch.out"
  key=$(fm_supervision_marker_key "$window")
  date '+%s' > "$state/.afk"
  claude_busy_watch "$dir" "$window" "$out"
  wait_for_exit "$CB_PID" 100 || fail "an away-mode busy park older than the recheck cadence was never handed off"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "the away-mode busy park was not handed off with its plain identity: $(cat "$out")"
  grep -F "possible wedge" "$out" >/dev/null && fail "an away-mode busy park was escalated as a possible wedge"
  [ ! -e "$state/.paused-$key" ] || fail "the away-mode watcher recorded normal-mode pause tracking instead of handing off"
  [ ! -e "$state/.stale-since-$key" ] || fail "an away-mode busy park kept a wedge timer"
  ack_stopped_cycle "$state" || fail "could not acknowledge the away-mode busy park handoff"
  : > "$out"
  claude_busy_watch "$dir" "$window" "$out"
  claude_busy_expect_quiet "$dir" "$window" "$CB_PID" "$out" "an away-mode busy park already handed off in this window"
  reap "$CB_PID"
  pass "in away mode a busy declared park hands its plain identity to the daemon once per long cadence, never as a possible wedge"
}

test_nonterminal_stale_repairs_missing_or_corrupt_timer() {
  local dir state fakebin out capture_file window key pane_hash sig pid since
  dir=$(make_case nonterminal-stale-timer-repair); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-quiet-timer"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/quiet-timer.meta"
  printf 'working: still compiling\n' > "$state/quiet-timer.status"
  sig=$(seen_sig "$state/quiet-timer.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "quiet-timer.status")"
  key=$(fm_supervision_marker_key "$window")
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_numeric_file "$state/.stale-since-$key" 30 || { reap "$pid"; fail "matching stale suppressor with missing timer did not initialize stale-since"; }
  if ! kill -0 "$pid" 2>/dev/null; then
    wait "$pid" 2>/dev/null || true
    fail "watcher exited while repairing a missing stale-since timer: $(cat "$out")"
  fi
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "missing stale-since repair enqueued a wake"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional missing-timer repair stop"

  printf 'corrupt\n' > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_numeric_file "$state/.stale-since-$key" 30 || { reap "$pid"; fail "matching stale suppressor with corrupt timer did not repair stale-since"; }
  since=$(cat "$state/.stale-since-$key" 2>/dev/null || true)
  [ "$since" != "corrupt" ] || { reap "$pid"; fail "corrupt stale-since value was left in place"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "corrupt stale-since repair enqueued a wake"; }
  reap "$pid"
  pass "matching non-terminal stale suppressors repair missing or corrupt stale-since timers"
}

# --- triage debug log stays size capped -------------------------------------

test_triage_log_size_cap_accepts_spaced_wc_counts() {
  local dir state fakebin out status_file pid lines i
  dir=$(make_case triage-log-spaced-wc); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  i=1
  while [ "$i" -le 3000 ]; do
    printf 'old line %04d\n' "$i" >> "$state/.watch-triage.log"
    i=$((i + 1))
  done
  cat > "$fakebin/wc" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = "-c" ]; then
  printf '   999999\n'
  exit 0
fi
exit 127
SH
  chmod +x "$fakebin/wc"
  status_file="$state/task.status"
  printf 'working: compiling step 2\n' > "$status_file"
  # Provably working so the no-verb signal is absorbed (which is what writes the
  # triage log line under test).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_WATCH_TRIAGE_LOG_MAX_BYTES=1 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a benign signal while testing log capping: $(cat "$out")"
  fi
  i=0
  while [ "$i" -lt 30 ]; do
    lines=$(awk 'END { print NR + 0 }' "$state/.watch-triage.log")
    [ "$lines" -le 2000 ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$lines" -le 2000 ] || { reap "$pid"; fail "triage log was not capped when wc emitted a spaced byte count (lines=$lines)"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "benign signal enqueued a wake while testing log capping"; }
  reap "$pid"
  pass "triage log capping handles wc byte counts with leading spaces"
}

# --- process-event delivery -------------------------------------------------
# A durably captured process-event result publishes an ordinary `check` wake on
# the durable queue. The watcher must deliver that queued wake proactively -
# print an actionable reason and exit into the same rewake path every other
# actionable wake uses - rather than leaving it to be found by a manual drain.

# Run the runner against a case home. FM_ROOT_OVERRIDE (exported by the shared
# wake harness to keep the drain's tangle check inert) would otherwise point the
# runner at a root with no installed adapters, and the claim root must stay
# inside the case so nothing here can observe a real home's source ownership.
pe_case() {  # <dir> <command>...
  local dir=$1
  shift
  (unset FM_ROOT_OVERRIDE
   FM_PROCEVENT_CLAIM_ROOT="$dir/claims" FM_HOME="$dir" "$ROOT/bin/fm-procevent.sh" "$@")
}

# Capture one real process-event result into <dir>'s home, then retire the
# source so the fixture holds exactly the reported end state: one durably
# captured, unhandled, queued result and no remaining poll work.
seed_captured_procevent_result() {  # <dir>
  local dir=$1 i=0
  pe_case "$dir" register lavish delivery-src -- \
    /bin/sh -c 'printf "session:\n  file: /a.html\n  status: waiting\n"' >/dev/null || return 1
  pe_case "$dir" reconcile >/dev/null || return 1
  while [ "$i" -lt 100 ]; do
    [ -s "$dir/state/.wake-queue" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  pe_case "$dir" retire delivery-src >/dev/null || return 1
  [ -s "$dir/state/.wake-queue" ]
}

# The watcher, scoped by FM_HOME rather than FM_STATE_OVERRIDE, so the
# per-cycle reconcile it launches resolves the same home's state.
procevent_watch_bg() {  # <dir> <out>
  local dir=$1 out=$2
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_PROCEVENT_CLAIM_ROOT="$dir/claims" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
}

test_procevent_captured_result_surfaces_proactively() {
  local dir state out drain_out pid beacon_age
  dir=$(make_case procevent-delivery); state="$dir/state"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  seed_captured_procevent_result "$dir" || fail "the fixture captured no process-event result"
  grep -F "procevent lavish delivery-src 1" "$state/.wake-queue" >/dev/null \
    || fail "the captured result was never published to the durable queue"

  procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 100 \
    || fail "a healthy watcher never surfaced a durably captured process-event result: $(cat "$out")"
  grep -F "check:" "$out" >/dev/null \
    || fail "the process-event wake was not reported as an actionable check: $(cat "$out")"
  grep -F "procevent:delivery-src:1" "$out" >/dev/null \
    || fail "the actionable reason did not name the queued result: $(cat "$out")"
  beacon_age=$(FM_STATE_OVERRIDE="$state" bash -c \
    '. "$1/bin/fm-wake-lib.sh"; fm_path_age "$2"' _ "$ROOT" "$state/.last-watcher-beat")
  [ "$beacon_age" -lt 60 ] || fail "the surfacing watcher was not a healthy one (beacon age ${beacon_age}s)"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the process-event wake failed"
  grep "$(printf '\tcheck\t')" "$drain_out" | grep -F "procevent lavish delivery-src 1" >/dev/null \
    || fail "the process-event result was not queued for the drain that follows the wake"
  pass "a captured process-event result wakes a healthy watcher proactively, with no manual drain"
}

test_procevent_unacknowledged_result_redrains_until_handled() {
  local dir state out replay_out replay_err pid before after sequence generation
  dir=$(make_case procevent-redrain); state="$dir/state"
  out="$dir/watch.out"; replay_out="$dir/replay.out"; replay_err="$dir/replay.err"
  seed_captured_procevent_result "$dir" || fail "the fixture captured no process-event result"

  procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "the first proactive wake never happened: $(cat "$out")"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>&1 || fail "drain after the first process-event wake failed"

  # An interrupted handler leaves the captured result durable. The successor
  # must re-surface it through recovery, then its drain must print the same row.
  : > "$out"
  procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 100 \
    || fail "an unacknowledged process-event result was not re-surfaced on re-arm: $(cat "$out")"
  grep -F 'check: rearm-resurface' "$out" >/dev/null \
    || fail "the successor did not report recovery for the unacknowledged result: $(cat "$out")"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$replay_out" 2> "$replay_err" \
    || fail "the successor could not re-drain the unacknowledged process-event result"
  grep "$(printf '\tcheck\t')" "$replay_out" | grep -F 'procevent lavish delivery-src 1' >/dev/null \
    || fail "the successor drain did not re-print the durable process-event row"

  pe_case "$dir" handled delivery-src 1 >/dev/null || fail "could not acknowledge the captured result"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$replay_err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$replay_err")
  [ -n "$sequence" ] && [ -n "$generation" ] \
    || fail "the replay drain omitted its post-handling acknowledgement boundary"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "completed process-event handling could not acknowledge the replay"
  [ ! -s "$state/.wake-queue" ] || fail "acknowledged process-event replay remained durable"

  before=$(awk 'END { print NR + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  : > "$out"
  procevent_watch_bg "$dir" "$out"
  pid=$!
  if ! wait_live "$pid" 40; then
    fail "a handled process-event result woke the watcher: $(cat "$out")"
  fi
  reap "$pid"
  after=$(awk 'END { print NR + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$after" = "$before" ] || fail "a handled result was announced again ($before -> $after queued records)"
  pass "an unacknowledged process-event result re-drains until handling is acknowledged"
}

test_procevent_marker_keys_are_injective() {
  local dir state out pid marker_count
  dir=$(make_case procevent-marker-identity); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:a.b:1" "check: procevent fixture a.b 1"
  append_wake "$state" check "procevent:a_b:1" "check: procevent fixture a_b 1"
  procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "colliding-looking process-event keys were not surfaced"
  grep -F "procevent:a.b:1" "$out" >/dev/null || fail "the dotted queue key was suppressed"
  grep -F "procevent:a_b:1" "$out" >/dev/null || fail "the underscored queue key was suppressed"
  marker_count=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | awk 'END { print NR + 0 }')
  [ "$marker_count" = 2 ] || fail "distinct queue keys produced $marker_count seen markers"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>&1 || fail "marker identity fixture drain failed"
  pass "complete process-event queue keys map to distinct seen markers"
}

install_marker_mv_fault() {  # <dir>
  local dir=$1
  REAL_MV=$(command -v mv)
  export REAL_MV
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
dest=${!#}
case "$dest" in
  */.seen-procevent-*)
    case "${FM_MARKER_MV_MODE:-}" in
      pause)
        printf '1\n' > "$FM_MARKER_MV_READY"
        while [ ! -e "$FM_MARKER_MV_RELEASE" ]; do sleep 0.02; done
        ;;
      kill-before) kill -KILL "$PPID"; exit 1 ;;
      kill-after) "$REAL_MV" "$@" || exit; kill -KILL "$PPID"; exit 1 ;;
      fail) exit 1 ;;
    esac
    ;;
esac
exec "$REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
}

test_procevent_surface_serializes_with_drain() {
  local dir state out drain_out ready release pid drain_pid
  dir=$(make_case procevent-drain-race); state="$dir/state"; out="$dir/watch.out"
  drain_out="$dir/drain.out"; ready="$dir/marker-ready"; release="$dir/marker-release"
  append_wake "$state" check "procevent:drain-race:1" "check: procevent fixture drain-race 1"
  install_marker_mv_fault "$dir"
  FM_MARKER_MV_MODE=pause FM_MARKER_MV_READY="$ready" FM_MARKER_MV_RELEASE="$release" \
    procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_numeric_file "$ready" 100 || fail "the watcher never reached its marker commit boundary"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" &
  drain_pid=$!
  wait_live "$drain_pid" 10 || fail "a concurrent drain split the surfacing transition"
  [ -s "$state/.wake-queue" ] || fail "the concurrent drain consumed the record before marker commit"
  touch "$release"
  wait "$pid" || fail "the paused watcher did not finish surfacing"
  wait "$drain_pid" || fail "the concurrent drain failed after surfacing committed"
  grep -F "procevent:drain-race:1" "$drain_out" >/dev/null \
    || fail "the serialized drain lost the process-event record"
  pass "queue revalidation, proactive output, and marker commit serialize with drain"
}

test_procevent_surface_crash_boundaries() {
  local dir state out fifo pid reader marker exit_status replay_err sequence generation
  dir=$(make_case procevent-output-fail); state="$dir/state"; out="$dir/watch.out"; fifo="$dir/output.fifo"
  append_wake "$state" check "procevent:output-fail:1" "check: procevent fixture output-fail 1"
  mkfifo "$fifo"
  sh -c ': < "$1"' _ "$fifo" & reader=$!
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_PROCEVENT_CLAIM_ROOT="$dir/claims" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_POLL=0.2 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$fifo" &
  pid=$!
  wait "$reader" || true
  wait_for_exit "$pid" 100
  exit_status=$?
  [ "$exit_status" -ne 124 ] || fail "the watcher survived a failed actionable output write"
  marker=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | head -1)
  [ -z "$marker" ] || fail "failed output committed a suppression marker"
  [ -s "$state/.wake-queue" ] || fail "failed output consumed the durable queue record"
  procevent_watch_bg "$dir" "$out"; pid=$!
  wait_for_exit "$pid" 100 || fail "the record was not replayable after output failure"
  grep -F "procevent:output-fail:1" "$out" >/dev/null || fail "output failure lost proactive replay"

  dir=$(make_case procevent-before-marker); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:before-marker:1" "check: procevent fixture before-marker 1"
  install_marker_mv_fault "$dir"
  FM_MARKER_MV_MODE=kill-before procevent_watch_bg "$dir" "$out"; pid=$!
  wait_for_exit "$pid" 100
  exit_status=$?
  [ "$exit_status" -ne 124 ] || fail "the watcher survived the injected pre-marker crash"
  grep -F "procevent:before-marker:1" "$out" >/dev/null || fail "the pre-marker crash happened before output"
  marker=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | head -1)
  [ -z "$marker" ] || fail "a pre-marker crash committed suppression"
  procevent_watch_bg "$dir" "$out.replay"; pid=$!
  wait_for_exit "$pid" 100 || fail "a pre-marker crash was not replayable"

  dir=$(make_case procevent-after-marker); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:after-marker:1" "check: procevent fixture after-marker 1"
  install_marker_mv_fault "$dir"
  FM_MARKER_MV_MODE=kill-after procevent_watch_bg "$dir" "$out"; pid=$!
  wait_for_exit "$pid" 100
  exit_status=$?
  [ "$exit_status" -ne 124 ] || fail "the watcher survived the injected post-marker crash"
  grep -F "procevent:after-marker:1" "$out" >/dev/null || fail "the post-marker crash lost actionable output"
  marker=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | head -1)
  [ -n "$marker" ] || fail "the post-marker crash did not reach marker commit"
  : > "$out.replay"
  procevent_watch_bg "$dir" "$out.replay"; pid=$!
  wait_for_exit "$pid" 100 \
    || fail "an unacknowledged delivered record was not re-surfaced on re-arm: $(cat "$out.replay")"
  grep -F 'check: rearm-resurface' "$out.replay" >/dev/null \
    || fail "the successor did not recover the delivered-but-unacknowledged record: $(cat "$out.replay")"
  replay_err="$out.replay.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out.replay.drain" 2> "$replay_err" \
    || fail "post-marker successor drain failed"
  grep "$(printf '\tcheck\t')" "$out.replay.drain" | grep -F 'procevent fixture after-marker 1' >/dev/null \
    || fail "post-marker successor did not re-drain the durable record"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$replay_err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$replay_err")
  [ -n "$sequence" ] && [ -n "$generation" ] \
    || fail "post-marker replay omitted its post-handling acknowledgement boundary"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "post-marker replay acknowledgement failed"
  [ ! -s "$state/.wake-queue" ] || fail "post-marker acknowledgement left the durable record queued"
  pass "surfacing failures replay until post-handling acknowledgement"
}

test_procevent_marker_failure_exits_and_replays() {
  local dir state out pid marker output_count
  dir=$(make_case procevent-marker-failure); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:marker-failure:1" "check: procevent fixture marker-failure 1"
  install_marker_mv_fault "$dir"
  FM_MARKER_MV_MODE=fail procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "marker failure did not end the actionable watcher cycle successfully"
  output_count=$(grep -Fc "procevent:marker-failure:1" "$out" || true)
  [ "$output_count" = 1 ] || fail "marker failure printed the actionable reason $output_count times"
  marker=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | head -1)
  [ -z "$marker" ] || fail "marker failure committed suppression"
  [ ! -e "$state/.wake-queue.lock" ] && [ ! -L "$state/.wake-queue.lock" ] \
    || fail "marker failure left the queue lock held"
  procevent_watch_bg "$dir" "$out.replay"
  pid=$!
  wait_for_exit "$pid" 100 || fail "marker failure did not leave the durable record replayable"
  grep -F "procevent:marker-failure:1" "$out.replay" >/dev/null \
    || fail "marker failure lost the later proactive replay"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>&1 || fail "marker-failure fixture drain failed"
  pass "marker failure exits through the shared wake owner, releases its lock, and replays later"
}

# --- heartbeat: no-change absorbed, backstop surfaces a missed status --------

test_heartbeat_no_change_absorbed() {
  local dir state fakebin out pid
  dir=$(make_case heartbeat-absorb); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  # A truly quiet fleet (no windows, no statuses) with a fast heartbeat cadence.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a no-change heartbeat (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "no-change heartbeat printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "no-change heartbeat enqueued a durable wake record"
  [ "$(cat "$state/.heartbeat-streak" 2>/dev/null || echo 0)" -ge 1 ] || fail "heartbeat backoff streak did not advance while absorbing"
  reap "$pid"
  pass "a heartbeat with no captain-relevant change is absorbed and backs off the cadence"
}

test_heartbeat_backstop_surfaces_unsurfaced_status() {
  local dir state fakebin out drain_out sig pid
  dir=$(make_case heartbeat-backstop); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  # A captain-relevant status whose .seen-* signature ALREADY matches (so the
  # per-poll signal scan stays quiet) but which was never surfaced (no
  # .hb-surfaced-* marker). This stands in for a per-wake-path miss; the heartbeat
  # fleet-scan backstop must catch it and wake firstmate.
  printf 'done: PR https://example.test/pr/5\n' > "$state/miss.status"
  sig=$(seen_sig "$state/miss.status"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "miss.status")"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_for_exit "$pid" 100 || fail "heartbeat backstop did not surface an unsurfaced captain-relevant status"
  grep -Fx "heartbeat" "$out" >/dev/null || fail "backstop did not exit with a heartbeat wake"
  [ "$(cat "$state/.hb-surfaced-$(fm_supervision_marker_key "miss")" 2>/dev/null || true)" = "done: PR https://example.test/pr/5" ] \
    || fail "backstop did not record the status as surfaced (would re-fire next heartbeat)"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the backstop heartbeat failed"
  grep "$(printf '\theartbeat\t')" "$drain_out" >/dev/null || fail "backstop heartbeat was not queued"
  pass "heartbeat backstop fail-safe surfaces a captain-relevant status the per-wake path missed"
}

# --- beacon stays fresh while absorbing -------------------------------------

test_beacon_stays_fresh_while_absorbing() {
  local dir state fakebin out status_file pid m1 m2 now
  dir=$(make_case beacon-fresh); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: a\n' > "$status_file"
  # Provably working so the working: notes are absorbed (the path that must keep the
  # beacon fresh).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_live "$pid" 15 || { reap "$pid"; fail "watcher exited while absorbing the first benign signal"; }
  m1=$(file_mtime "$state/.last-watcher-beat")
  # A second benign signal keeps it absorbing; the beacon must keep advancing.
  printf 'working: b\n' >> "$status_file"
  wait_live "$pid" 20 || { reap "$pid"; fail "watcher exited while absorbing a second benign signal"; }
  m2=$(file_mtime "$state/.last-watcher-beat")
  now=$(date +%s)
  if [ -z "$m1" ] || [ -z "$m2" ]; then
    reap "$pid"
    fail "watcher beacon missing while absorbing"
  fi
  [ "$m2" -ge "$m1" ] || { reap "$pid"; fail "beacon mtime regressed while absorbing"; }
  [ "$(( now - m2 ))" -lt 10 ] || { reap "$pid"; fail "beacon went stale while absorbing (age $(( now - m2 ))s)"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "absorbing benign signals enqueued a wake"; }
  reap "$pid"
  pass "the liveness beacon stays fresh while the watcher absorbs benign wakes (fm-guard never false-alarms)"
}

# --- afk coherence: the daemon owns triage; the watcher does not double-triage ---

test_afk_present_reverts_watcher_to_one_shot() {
  local dir state fakebin out drain_out status_file pid
  dir=$(make_case afk-coherence); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  printf 'working: routine note\n' > "$status_file"
  date '+%s' > "$state/.afk"   # away mode: the supervise-daemon owns triage
  # Set a PROVABLY-WORKING verdict: if afk failed to bypass the provably-working
  # check, this no-verb signal would be absorbed (not surfaced). The test asserting
  # a surface therefore also proves afk reverts to one-shot and skips the costly read.
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "with .afk present the watcher did not exit one-shot for a benign signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "afk-mode watcher did not surface the signal for the daemon"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the afk-mode signal failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null \
    || fail "afk-mode benign signal was not queued for the daemon to classify"
  pass "with .afk present the watcher reverts to one-shot so the daemon owns triage (no double-triage)"
}

# A paused pane can first appear as a changed hash. In AFK mode that initial path
# must still hand off the plain window identity to the daemon, rather than running
# the normal-mode pause re-surface and decorating the stale identity.
test_afk_paused_changed_pane_hands_off_plain_stale() {
  local dir state fakebin out drain_out capture_file statusf window key sig pid back
  dir=$(make_case afk-paused-changed-pane); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-afk-held"
  printf 'idle, awaiting upstream\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/afk-held.meta"
  statusf="$state/afk-held.status"
  printf 'paused: awaiting the upstream tool release\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-$(fm_supervision_marker_key "afk-held.status")"
  date '+%s' > "$state/.afk"
  key=$(fm_supervision_marker_key "$window")

  # Deliberately do not seed .hash-*: this is the changed-pane path that used to
  # call handle_paused_stale before AFK's one-shot daemon handoff.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting the upstream tool release' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=0.2 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!; await_watcher_loop "$state" "$pid"
  wait_for_exit "$pid" 100 || fail "AFK paused changed pane did not hand off a stale wake"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "AFK paused stale did not preserve its plain window identity: $(cat "$out")"
  grep -F "awaiting external" "$out" >/dev/null && fail "AFK watcher decorated a stale identity instead of handing it to the daemon"
  [ ! -e "$state/.paused-$key" ] || fail "AFK watcher recorded normal-mode pause tracking instead of handing off"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after AFK paused stale failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "stale: $window" >/dev/null \
    || fail "AFK paused stale was not queued with the plain window identity"
  pass "AFK changed paused panes hand off plain stale identities for daemon-owned pause triage"
}

# Failed capture must not erase an ordinary task from supervision. Keep the
# endpoint inventory independent of capture so an API error cannot prove loss.
capture_failure_case() {  # <name> -> sets CF_DIR, CF_WINDOW
  local name=$1 state
  CF_DIR=$(make_case "$name"); state="$CF_DIR/state"
  CF_WINDOW="test:fm-$name"
  printf 'window=%s\nkind=scout\nharness=claude\n' "$CF_WINDOW" > "$state/$name.meta"
  printf 'working: investigating\n' > "$state/$name.status"
  prime_status_seen "$state" "$state/$name.status"
  append_wake "$state" signal "${name}_status" "signal: $name.status" || fail "could not seed the working event"
  ack_stopped_cycle "$state" || fail "could not acknowledge the working event"
  printf 'readable\n' > "$CF_DIR/mode"
  printf 'investigating\n' > "$CF_DIR/pane.txt"
  mv "$CF_DIR/fakebin/tmux" "$CF_DIR/fakebin/tmux-base"
  cat > "$CF_DIR/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
mode=$(cat "$FM_CAPTURE_MODE")
case "$1:$mode" in
  capture-pane:missing|capture-pane:unavailable) exit 1 ;;
  list-windows:missing) exit 0 ;;
  list-windows:unavailable) echo 'inventory temporarily unavailable' >&2; exit 1 ;;
esac
exec "$(dirname "$0")/tmux-base" "$@"
SH
  chmod +x "$CF_DIR/fakebin/tmux"
}

capture_failure_watch() {  # <dir> <window> [current-state] -> sets CF_PID
  local dir=$1 window=$2 current=${3:-state: working · source: run-step · investigating}
  PATH="$dir/fakebin:$PATH" FM_CAPTURE_MODE="$dir/mode" \
    FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_FAKE_CREW_STATE="$current" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_STATE_OVERRIDE="$dir/state" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_STALE_ESCALATE_SECS=240 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$dir/watch.out" &
  CF_PID=$!
  await_watcher_loop "$dir/state" "$CF_PID"
}

test_missing_scout_capture_reconciles_once() {
  local dir state window key
  capture_failure_case missing-scout
  dir=$CF_DIR; state="$dir/state"; window=$CF_WINDOW
  key=$(fm_supervision_marker_key "$window")
  capture_failure_watch "$dir" "$window"
  printf 'missing\n' > "$dir/mode"
  wait_for_exit "$CF_PID" 150 || fail "an acknowledged working scout vanished without a reconciliation wake"
  grep -F 'endpoint missing' "$dir/watch.out" >/dev/null || fail "confirmed endpoint loss was not identified"
  grep -Fx 'working: investigating' "$state/missing-scout.status" >/dev/null || fail "capture failure rewrote task status"
  [ "$(count_window_stale_wakes "$state" "$window")" -eq 1 ] || fail "missing scout reconciliation was not durable"
  ack_stopped_cycle "$state" || fail "could not acknowledge missing scout reconciliation"
  : > "$dir/watch.out"
  capture_failure_watch "$dir" "$window"
  wait_live "$CF_PID" 30 || fail "unchanged endpoint loss woke again after acknowledgement"
  [ ! -s "$dir/watch.out" ] || { reap "$CF_PID"; fail "unchanged endpoint loss was not deduplicated"; }
  # Recovery ends the episode; another disappearance must be visible again.
  printf 'readable\n' > "$dir/mode"
  wait_count_at_least "$state/.count-$key" 2 150 || { reap "$CF_PID"; fail "capture did not recover"; }
  printf 'missing\n' > "$dir/mode"
  wait_for_exit "$CF_PID" 150 || fail "a new endpoint loss was suppressed by the old episode"
  pass "a vanished scout with an acknowledged working event gets one durable review per disappearance"
}

test_unavailable_capture_has_bounded_uncertainty() {
  local dir state window key since
  capture_failure_case unavailable-capture
  dir=$CF_DIR; state="$dir/state"; window=$CF_WINDOW
  key=$(fm_supervision_marker_key "$window"); since="$state/.capture-since-$key"
  printf 'unavailable\n' > "$dir/mode"
  capture_failure_watch "$dir" "$window"
  wait_numeric_file "$since" 150 || { reap "$CF_PID"; fail "failed capture was skipped instead of starting bounded reconciliation"; }
  [ ! -s "$dir/watch.out" ] || { reap "$CF_PID"; fail "temporary capture failure immediately claimed endpoint loss"; }
  printf 'readable\n' > "$dir/mode"
  wait_count_at_least "$state/.count-$key" 2 150 || { reap "$CF_PID"; fail "temporary capture failure did not recover"; }
  [ ! -e "$since" ] || { reap "$CF_PID"; fail "successful capture retained the old uncertainty timer"; }
  printf 'unavailable\n' > "$dir/mode"
  wait_numeric_file "$since" 150 || { reap "$CF_PID"; fail "a new capture failure did not start a new uncertainty timer"; }
  [ ! -s "$dir/watch.out" ] || { reap "$CF_PID"; fail "a new temporary failure reused an expired uncertainty timer"; }
  printf '%s\n' "$(( $(date +%s) - 300 ))" > "$since"
  wait_for_exit "$CF_PID" 150 || fail "unavailable capture never reached bounded review"
  grep -F 'capture unavailable' "$dir/watch.out" >/dev/null || fail "uncertain capture was not distinguished from disappearance"
  grep -F 'endpoint missing' "$dir/watch.out" >/dev/null && fail "inventory failure was treated as confirmed disappearance"
  ack_stopped_cycle "$state" || fail "could not acknowledge unavailable capture"
  : > "$dir/watch.out"
  capture_failure_watch "$dir" "$window"
  wait_live "$CF_PID" 30 || fail "unchanged unavailable capture woke again"
  reap "$CF_PID"
  pass "capture and inventory failures receive bounded, deduplicated review without claiming confirmed loss"
}

test_capture_failure_preserves_pause_and_secondmate_ownership() {
  local dir state window id current key
  for id in secondmate-capture paused-capture afk-capture; do
    capture_failure_case "$id"
    dir=$CF_DIR; state="$dir/state"; window=$CF_WINDOW
    key=$(fm_supervision_marker_key "$window")
    printf 'missing\n' > "$dir/mode"
    current='state: paused · source: status-log · waiting for upstream'
    case "$id" in
      secondmate-capture)
        printf 'window=%s\nkind=secondmate\nharness=claude\n' "$window" > "$state/$id.meta"
        claude_busy_status "$state" "$id" 'paused: waiting for routed work' 4000 ;;
      paused-capture)
        claude_busy_status "$state" "$id" 'paused: waiting for upstream' 4000
        date +%s > "$state/.paused-resurfaced-$key" ;;
      afk-capture) : > "$state/.afk"; current='state: working · source: run-step · investigating' ;;
    esac
    capture_failure_watch "$dir" "$window" "$current"
    case "$id" in
      secondmate-capture)
        wait_live "$CF_PID" 30 || fail "a secondmate capture failure bypassed its supervision owner"
        reap "$CF_PID" ;;
      paused-capture)
        wait_live "$CF_PID" 30 || fail "an ordinary declared wait lost its long review cadence on failed capture"
        # Advance the review deadline without rewriting a live status file:
        # status/seen priming is not atomic with the watcher's signal scan.
        rm -f "$state/.paused-resurfaced-$key"
        wait_for_exit "$CF_PID" 150 || fail "a declared wait with failed capture never received its due review"
        grep -F "stale: $window (paused " "$dir/watch.out" >/dev/null || fail "failed capture bypassed declared-wait review: $(cat "$dir/watch.out")" ;;
      afk-capture)
        wait_for_exit "$CF_PID" 150 || fail "missing endpoint was not handed to the away supervisor"
        grep -Fx "stale: $window" "$dir/watch.out" >/dev/null || fail "away supervision lost the plain endpoint identity" ;;
    esac
  done
  pass "capture failures preserve secondmate ownership, declared-wait cadence, and away supervision"
}

test_busy_progress_park_review() {  # stable|ticking
  local shape=$1 state_reader=${2:-stub} dir state out window key ticker='' rc verdict id
  local FM_CREW_STATE_BIN=${FM_CREW_STATE_BIN:-$ROOT/bin/fm-crew-state.sh}
  export FM_CREW_STATE_BIN
  id="progress-park-$shape-$state_reader"
  window="test:fm-$id"
  claude_busy_case "$id" "$id" "$window" \
    'paused: waiting for an upstream release' 4000 old fresh
  dir=$CB_DIR; state="$dir/state"; out="$dir/watch.out"
  key=$(fm_supervision_marker_key "$window")
  if [ "$state_reader" = real ]; then
    mkdir -p "$dir/wt"
    git -C "$dir/wt" init -q
    git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid \
      commit -q --allow-empty -m init
    printf 'worktree=%s\nbackend=tmux\n' "$dir/wt" >> "$state/$id.meta"
    cat > "$dir/fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
exit 0
SH
    cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows) printf '%s\n' "${FM_FAKE_TMUX_WINDOW#*:}" ;;
  capture-pane) cat "$FM_FAKE_TMUX_CAPTURE" ;;
  display-message)
    case "$*" in
      *pane_current_command*) printf 'claude\n' ;;
      *pane_tty*) exit 1 ;;
      *) printf '%%1\n' ;;
    esac ;;
  *) exit 1 ;;
esac
SH
    chmod +x "$dir/fakebin/no-mistakes" "$dir/fakebin/tmux"
    record_claude_busy "$state" "$id"
    FM_CREW_STATE_BIN="$ROOT/bin/fm-crew-state.sh"
    verdict=$(PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" \
      FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
      "$FM_CREW_STATE_BIN" "$id")
    assert_contains "$verdict" 'state: working · source: pane' \
      'a polling turn must exercise the real busy worker-state verdict'
  fi
  if [ "$shape" = ticking ]; then
    ( i=0; while :; do printf '* Incubating... (%ss)' "$i" > "$dir/pane.txt"; touch "$state/$id.turn-progress"; i=$((i + 1)); sleep 0.3; done ) &
    ticker=$!
  fi
  claude_busy_watch "$dir" "$window" "$out"
  wait_for_exit "$CB_PID" 150; rc=$?
  [ -z "$ticker" ] || reap "$ticker"
  [ "$rc" -eq 0 ] || { reap "$CB_PID"; fail "fresh tool progress suppressed the old declared wait on a $shape pane"; }
  grep -F "stale: $window (paused " "$out" >/dev/null || fail "declared wait review lost its pause wording"
  grep -F 'possible wedge' "$out" >/dev/null && fail "fresh-progress declared wait used the wedge ladder"
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "declared wait retained a wedge ladder"
  ack_stopped_cycle "$state" || fail "could not acknowledge declared wait review"
  : > "$out"
  claude_busy_watch "$dir" "$window" "$out"
  claude_busy_expect_quiet "$dir" "$window" "$CB_PID" "$out" "fresh progress inside the declared wait recheck interval"
  reap "$CB_PID"
  ack_stopped_cycle "$state" || fail "could not acknowledge intentional declared wait stop"
  set_mtime $(( $(date +%s) - 4000 )) "$state/.paused-resurfaced-$key"
  touch "$state/$id.turn-progress"
  claude_busy_watch "$dir" "$window" "$out"
  wait_for_exit "$CB_PID" 150 || { reap "$CB_PID"; fail "fresh progress suppressed the next declared wait interval"; }
  grep -F 'possible wedge' "$out" >/dev/null && fail "next declared wait interval used the wedge ladder"
  pass "a $shape busy pane with fresh tool progress reviews its declared wait once per interval"
}

test_busy_real_state_declared_wait_review() {
  local shape failed=0
  for shape in stable ticking; do
    (test_busy_progress_park_review "$shape" real) || failed=1
  done
  (test_busy_declared_wait_keeps_working_bound) || failed=1
  return "$failed"
}

test_busy_declared_wait_keeps_working_bound() {
  local dir state out window
  window='test:fm-busy-wait-working-bound'
  claude_busy_case busy-wait-working-bound busy-wait-working-bound "$window" \
    'paused: waiting for an upstream release' 600 old old
  dir=$CB_DIR; state="$dir/state"; out="$dir/watch.out"
  FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_FAKE_CREW_STATE='state: working · source: pane · harness busy' \
    claude_busy_watch "$dir" "$window" "$out"
  wait_for_exit "$CB_PID" 150 || { reap "$CB_PID"; fail 'a declared wait suppressed the genuine working busy-turn bound'; }
  grep -F 'possible wedge' "$out" >/dev/null \
    || fail "a genuine working busy turn lost its bound under a declared wait: $(cat "$out")"
  pass 'a declared wait does not remove the ordinary bound from a genuinely working busy turn'
}

# Marker identities must preserve punctuation across status, pane and heartbeat paths.
test_marker_status_identity() {
  local dir state out f sig
  dir=$(make_case marker-status); state="$dir/state"
  export FM_STATE_OVERRIDE="$state"
  # shellcheck source=/dev/null
  . "$WATCH"
  printf 'done: ready\n' > "$state/a.b.status"
  cp -p "$state/a.b.status" "$state/a_b.status"
  sig=$(fm_wake_signal_sig "$state/a.b.status")
  [ "$sig" = "$(fm_wake_signal_sig "$state/a_b.status")" ] || fail "status signatures differ"
  # Old ambiguous evidence must trigger a conservative replay, not a migration.
  printf '%s' "$sig" > "$state/.seen-a_b_status"
  out=$(scan_signals)
  for f in a.b a_b; do
    assert_contains "$out" "$state/$f.status" "legacy marker hid $f status"
  done
  printf '%s' "$sig" > "$(fm_wake_signal_seen_path "$state" "$state/a.b.status")"
  out=$(scan_signals)
  assert_contains "$out" "$state/a_b.status" "one status marker hid its peer"
  assert_not_contains "$out" "$state/a.b.status" "announced status replayed"
  printf '%s' "$sig" > "$(fm_wake_signal_seen_path "$state" "$state/a_b.status")"
  [ -z "$(scan_signals)" ] || fail "encoded evidence did not suppress the replay"
  pass "status markers distinguish equal-size same-second dotted and underscored identities"
}

test_marker_heartbeat_identity() {
  local dir state
  dir=$(make_case marker-heartbeat); state="$dir/state"
  export FM_STATE_OVERRIDE="$state"
  # shellcheck source=/dev/null
  . "$WATCH"
  printf 'done: ready\n' > "$state/a.b.status"
  cp -p "$state/a.b.status" "$state/a_b.status"
  printf 'done: ready' > "$state/.hb-surfaced-a_b"
  heartbeat_scan_finds_actionable || fail "legacy heartbeat marker hid both tasks"
  mark_surfaced "$state/a.b.status"
  heartbeat_scan_finds_actionable || fail "surfacing dotted task hid underscored peer"
  mark_surfaced "$state/a_b.status"
  heartbeat_scan_finds_actionable && fail "surfaced tasks replayed indefinitely"
  pass "heartbeat markers surface each identity once despite identical status text"
}

test_marker_pane_stability_identity() {
  local dir state fakebin out pid counts
  dir=$(make_case marker-stability); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$1" in
  capture-pane) printf '%s\n' "$*" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fakebin/tmux"
  fm_write_meta "$state/a.b.meta" "window=sess:fm-a.b" "backend=tmux"
  fm_write_meta "$state/a_b.meta" "window=sess:fm-a_b" "backend=tmux"
  watch_bg "$state" "$fakebin" "$out" env \
    FM_FAKE_CREW_STATE='state: working · source: run-step · active' FM_STALE_ESCALATE_SECS=999999
  pid=$!
  # Both static panes must accumulate their own consecutive observations.
  counts=0
  for _ in $(seq 1 150); do
    counts=$(find "$state" -name '.count-*' -type f -exec cat {} \; | awk '$1 >= 2 { n++ } END { print n+0 }')
    [ "$counts" -eq 2 ] && break
    sleep 0.1
  done
  reap "$pid"
  [ "$counts" -eq 2 ] || fail "distinct panes never accumulated independent stability counts (got $counts)"
  pass "distinct panes accumulate independent stability counts"
}

test_marker_pause_cleanup_identity() {
  local dir state peer count
  dir=$(make_case marker-pause-cleanup); state="$dir/state"
  export FM_STATE_OVERRIDE="$state"
  # shellcheck source=/dev/null
  . "$WATCH"
  printf 'paused: external\n' > "$state/a.b.status"
  cp -p "$state/a.b.status" "$state/a_b.status"
  handle_paused_stale sess:fm-a.b a.b hash-dot
  handle_paused_stale sess:fm-a_b a_b hash-under
  count=$(find "$state" -name '.paused-*' -type f | wc -l | tr -d ' ')
  [ "$count" -eq 2 ] || fail "pause evidence conflated distinct panes"
  peer=$(find "$state" -name '.stale-*' -type f -exec grep -l '^hash-under$' {} \;)
  [ -n "$peer" ] || fail "peer pause evidence absent"
  clear_pause_tracking sess:fm-a.b
  [ -f "$peer" ] || fail "pause cleanup erased peer evidence"
  [ "$(cat "$peer")" = hash-under ] || fail "pause cleanup modified peer evidence"
  pass "pause cleanup preserves the other pane's evidence"
}

# Optional function names select focused regressions without executing the full suite.
if [ "$#" -gt 0 ]; then
  marker_failed=0
  for marker_test in "$@"; do
    ("$marker_test") || marker_failed=1
  done
  exit "$marker_failed"
fi
test_signal_reason_is_actionable_classifier
(test_marker_status_identity) || exit 1
(test_marker_heartbeat_identity) || exit 1
(test_marker_pane_stability_identity) || exit 1
(test_marker_pause_cleanup_identity) || exit 1

# Run each independent counterexample even when another one fails.
u09_failed=0
(test_missing_scout_capture_reconciles_once) || u09_failed=1
(test_unavailable_capture_has_bounded_uncertainty) || u09_failed=1
(test_capture_failure_preserves_pause_and_secondmate_ownership) || u09_failed=1
(test_busy_progress_park_review stable) || u09_failed=1
(test_busy_progress_park_review ticking) || u09_failed=1
(test_busy_real_state_declared_wait_review) || u09_failed=1
[ "$u09_failed" -eq 0 ] || exit 1

test_stale_is_terminal_classifier
test_scan_captain_relevant_statuses_classifier
test_classifier_primitives
test_crew_is_provably_working_classifier
test_status_is_paused_classifier
test_crew_absorb_class_classifier
test_signal_crew_provably_working_classifier
test_secondmate_status_signal_never_absorbed_classifier
test_provably_working_signal_absorbed
test_turn_ended_provably_working_absorbed
test_turn_ended_not_working_surfaced
test_working_note_not_working_surfaced
test_secondmate_status_note_surfaced_despite_busy_agent
test_self_announced_close_does_not_rewake_but_next_note_does
test_actionable_signal_surfaced
test_terminal_stale_surfaced
test_stale_terminal_status_overridden_by_active_run
test_nonterminal_stale_provably_working_absorbed_then_escalated
test_wedge_escalation_marks_demand_deep_inspection_after_threshold
test_wedge_escalation_resets_when_pane_becomes_active
test_busy_pane_below_turn_age_bound_is_absorbed
test_busy_pane_stable_hash_escalates_past_turn_age_bound
test_busy_pane_changing_hash_escalates_past_turn_age_bound
test_busy_pane_turn_end_touch_resets_age
test_busy_pane_repeated_escalation_reaches_demand_deep_inspection
test_busy_pane_default_turn_age_bound_is_3600s
test_status_long_run_artifact_classifier
test_busy_pane_declared_long_run_with_live_artifact_collapses_wedge_ladder
test_busy_pane_declared_long_run_with_quiet_artifact_still_escalates
test_busy_pane_declared_long_run_with_missing_artifact_still_escalates
test_busy_pane_long_run_declaration_superseded_by_later_status_line
test_claude_busy_fresh_tool_progress_absorbed_past_turn_age_bound
test_claude_busy_hung_tool_call_still_escalates
test_claude_busy_newest_turn_marker_wins
test_busy_declared_park_past_turn_age_bound_is_absorbed
test_busy_declared_park_resurfaces_once_per_long_cadence
test_busy_declared_park_ended_by_working_line_resumes_bound
test_afk_busy_declared_park_hands_off_plain_stale_on_long_cadence
test_nonterminal_stale_not_working_surfaced
test_nonterminal_stale_paused_absorbed_then_resurfaced
test_declared_pause_is_bounded_whether_or_not_the_agent_exited
test_parked_codex_open_turn_from_dead_process_never_wedge_escalates
test_live_captain_held_park_stays_quiet_across_cycles
test_live_captain_held_park_resurfaces_on_the_long_cadence
test_secondmate_paused_resurfaces_in_normal_mode
test_secondmate_nonpaused_stale_remains_suppressed
test_secondmate_unpause_clears_pause_tracking
test_nonterminal_stale_pause_transitions_reclassify_unchanged_hash
test_nonterminal_paused_rechecks_authoritative_state
test_paused_authoritative_working_preserves_wedge_timer
test_nonterminal_stale_repairs_missing_or_corrupt_timer
test_triage_log_size_cap_accepts_spaced_wc_counts
test_procevent_captured_result_surfaces_proactively
test_procevent_unacknowledged_result_redrains_until_handled
test_procevent_marker_keys_are_injective
test_procevent_surface_serializes_with_drain
test_procevent_surface_crash_boundaries
test_procevent_marker_failure_exits_and_replays
test_heartbeat_no_change_absorbed
test_heartbeat_backstop_surfaces_unsurfaced_status
test_beacon_stays_fresh_while_absorbing
test_afk_present_reverts_watcher_to_one_shot
test_afk_paused_changed_pane_hands_off_plain_stale

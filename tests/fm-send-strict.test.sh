#!/usr/bin/env bash
# fm-send strict target resolution and key delivery reporting.
#
# A send that cannot be tied to a recorded task/lane or to an explicit
# well-formed backend target must fail loudly. These tests pin the historical
# silent-fallback failures: missing FM_HOME, unresolved selectors, prefixless
# herdr pane ids, dead explicit endpoints, and the healthy exact/fm-id paths.
# They also verify that a key send reports whether delivery actually succeeded.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SEND="$ROOT/bin/fm-send.sh"
TMP_ROOT=$(fm_test_tmproot fm-send-strict)

make_stubs() {  # <dir> -> echoes fakebin dir
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  list-panes)
    if [ "${FM_FAKE_TMUX_DEAD_TARGET:-}" = sess:missing ]; then exit 1; fi
    printf '%%1\n%%1\n'; exit 0 ;;
  send-keys)
    shift
    literal=0
    target=
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) target=$2; shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    printf 'send-keys target=%s literal=%s arg=%s\n' "$target" "$literal" "${1:-}" >> "$FM_TMUX_LOG"
    # FM_FAKE_TMUX_SEND_KEY_FAIL names one key whose delivery fails, so the
    # --key exit contract can be driven both ways from the same stub.
    if [ "$literal" = 0 ] && [ -n "${FM_FAKE_TMUX_SEND_KEY_FAIL:-}" ] \
      && [ "${1:-}" = "$FM_FAKE_TMUX_SEND_KEY_FAIL" ]; then
      exit 1
    fi
    exit 0 ;;
  display-message)
    target=
    cursor=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) target=$2; shift 2 ;;
        *cursor_y*) cursor=1; shift ;;
        *) shift ;;
      esac
    done
    if [ -n "${FM_FAKE_TMUX_DEAD_TARGET:-}" ] && [ "$target" = "$FM_FAKE_TMUX_DEAD_TARGET" ]; then
      exit 1
    fi
    [ "$cursor" = 1 ] && { printf '1\n'; exit 0; }
    printf '%%1\n'
    exit 0 ;;
  capture-pane)
    printf '╭────╮\n│    │\n╰────╯\n'
    exit 0 ;;
  list-windows)
    printf 'foreign:%s\n' "${FM_FAKE_TMUX_WINDOW:-fm-lost}"
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat > "$fb/herdr" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "$FM_HERDR_LOG"
case "${1:-} ${2:-}" in
  "status --json") printf '{"client":{"version":"0.7.5","protocol":16},"server":{"running":true}}\n' ;;
  "pane get") printf '{"result":{"pane":{"pane_id":"%s"}}}\n' "${3:-}" ;;
  "pane send-keys") : ;;
esac
SH
  chmod +x "$fb/herdr"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fb/sleep"
  printf '%s\n' "$fb"
}

setup_home() {  # <name> -> echoes home dir
  local home="$TMP_ROOT/$1-$RANDOM"
  mkdir -p "$home/state"
  printf '%s\n' "$home"
}

test_exact_lane_id_send_still_works() {
  local dir fb home err log rc got
  dir="$TMP_ROOT/exact"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); home=$(setup_home exact); err="$dir/send.err"; log="$dir/tmux.log"; : > "$log"
  fm_write_meta "$home/state/mpf-lane-m8.meta" "window=sess:fm-mpf-lane-m8" "kind=ship"

  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" mpf-lane-m8 "lost dispatch" >/dev/null 2>"$err"; rc=$?
  expect_code 0 "$rc" "exact task id send should succeed when metadata exists"
  got=$(cat "$log")
  assert_contains "$got" "target=%1 literal=1 arg=lost dispatch" "exact id should type literal text to the meta target"
  assert_contains "$got" "target=%1 literal=0 arg=Enter" "exact id should submit with Enter"
  pass "fm-send strict: exact task/lane ids resolve through home metadata"
}

test_unset_fm_home_fails() {
  local dir fb err log rc
  dir="$TMP_ROOT/nohome"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); err="$dir/send.err"; log="$dir/tmux.log"; : > "$log"

  env -u FM_HOME PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$dir" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" sess:win "hello" >/dev/null 2>"$err"; rc=$?
  [ "$rc" -ne 0 ] || fail "unset FM_HOME should fail"
  assert_contains "$(cat "$err")" "FM_HOME is not set" "unset FM_HOME diagnostic should be explicit"
  [ ! -s "$log" ] || fail "unset FM_HOME still attempted a send"$'\n'"$(cat "$log")"
  pass "fm-send strict: unset FM_HOME fails before target resolution"
}

test_unresolvable_target_does_not_tmux_fallback() {
  local dir fb home err log rc
  dir="$TMP_ROOT/unresolved"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); home=$(setup_home unresolved); err="$dir/send.err"; log="$dir/tmux.log"; : > "$log"

  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_FAKE_TMUX_WINDOW=lost-target FM_SEND_SETTLE=0 \
    "$SEND" lost-target "hello" >/dev/null 2>"$err"; rc=$?
  [ "$rc" -ne 0 ] || fail "unresolvable target should fail"
  assert_contains "$(cat "$err")" "not resolvable" "unresolvable diagnostic should be loud"
  assert_contains "$(cat "$err")" "metadata window/terminal lookup" "unresolvable diagnostic should name the attempted lookup"
  assert_contains "$(cat "$err")" "backend=none" "unresolvable diagnostic should name that no backend was assumed"
  [ ! -s "$log" ] || fail "unresolvable target fell through to tmux send"$'\n'"$(cat "$log")"
  pass "fm-send strict: unresolvable selectors do not fall back to tmux"
}

test_prefixless_herdr_pane_id_fails() {
  local dir fb home err log rc
  dir="$TMP_ROOT/herdr-pane"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); home=$(setup_home herdr); err="$dir/send.err"; log="$dir/tmux.log"; : > "$log"
  fm_write_meta "$home/state/nudge.meta" \
    "window=default:wB:p2" "backend=herdr" "herdr_session=default" "herdr_pane_id=wB:p2" "kind=ship"

  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" wB:p2 "nudge" >/dev/null 2>"$err"; rc=$?
  [ "$rc" -ne 0 ] || fail "prefixless herdr pane id should fail"
  assert_contains "$(cat "$err")" "matches herdr_pane_id" "herdr pane diagnostic should name the meta match"
  assert_contains "$(cat "$err")" "expected <herdr-session>:<pane-id>" "herdr pane diagnostic should show expected shape"
  assert_contains "$(cat "$err")" "default:wB:p2" "herdr pane diagnostic should show the canonical target"
  [ ! -s "$log" ] || fail "prefixless herdr pane id fell through to tmux send"$'\n'"$(cat "$log")"
  pass "fm-send strict: prefixless herdr pane ids are rejected before tmux fallback"
}

test_unmatched_single_colon_target_must_exist() {
  local dir fb home err log rc
  dir="$TMP_ROOT/dead-explicit"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); home=$(setup_home deadexplicit); err="$dir/send.err"; log="$dir/tmux.log"; : > "$log"

  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_FAKE_TMUX_DEAD_TARGET=sess:missing FM_SEND_SETTLE=0 \
    "$SEND" sess:missing "hello" >/dev/null 2>"$err"; rc=$?
  [ "$rc" -ne 0 ] || fail "dead explicit tmux-shaped target should fail"
  assert_contains "$(cat "$err")" "not a live tmux endpoint" "dead explicit target diagnostic should name the assumed backend"
  assert_contains "$(cat "$err")" "backend=tmux" "dead explicit target diagnostic should name the tried backend"
  [ ! -s "$log" ] || fail "dead explicit target still attempted a send"$'\n'"$(cat "$log")"
  pass "fm-send strict: unmatched single-colon explicit targets must verify live before sending"
}

test_fm_prefixed_herdr_session_is_an_explicit_target() {
  local dir fb home err log herdr_log rc
  dir="$TMP_ROOT/fm-remote-explicit"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); home=$(setup_home fmremote); err="$dir/send.err"; log="$dir/tmux.log"; herdr_log="$dir/herdr.log"
  : > "$log"
  : > "$herdr_log"

  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_HERDR_LOG="$herdr_log" FM_SEND_SETTLE=0 \
    "$SEND" fm-remote:w1:p2 --key Enter >/dev/null 2>"$err"; rc=$?
  expect_code 0 "$rc" "an fm-prefixed Herdr session target should be accepted as explicit"
  assert_grep 'pane get w1:p2 --session fm-remote' "$herdr_log" "fm-prefixed Herdr target was not verified in its session"
  assert_grep 'pane send-keys w1:p2 enter --session fm-remote' "$herdr_log" "fm-prefixed Herdr target was not sent its key in its session"
  assert_no_grep '--session default' "$herdr_log" "fm-prefixed Herdr target fell back to the default session"
  pass "fm-send strict: fm-prefixed Herdr sessions remain explicit backend targets"
}

test_healthy_fm_id_send_still_works() {
  local dir fb home err log rc got
  dir="$TMP_ROOT/healthy"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); home=$(setup_home healthy); err="$dir/send.err"; log="$dir/tmux.log"; : > "$log"
  fm_write_meta "$home/state/lane-ok.meta" "window=sess:fm-lane-ok" "kind=ship" "harness=codex"

  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" fm-lane-ok "hello captain" >/dev/null 2>"$err"; rc=$?
  expect_code 0 "$rc" "healthy fm-id send should succeed"
  got=$(cat "$log")
  assert_contains "$got" "target=%1 literal=1 arg=hello captain" "healthy send should type literal text to the meta target"
  assert_contains "$got" "target=%1 literal=0 arg=Enter" "healthy send should submit with Enter"
  assert_contains "$(cat "$err")" "requested message WILL still be sent" "fm-send guard banner should keep send-specific continuation wording"
  pass "fm-send strict: healthy fm-<id> sends still type once and submit"
}

# A --key send is how firstmate interrupts a worker, so its exit status is the
# only signal that the interrupt actually landed.
# Reporting success for a key that was never delivered would leave supervision
# believing a runaway worker had been stopped, so the failing case must exit
# nonzero and name the key.
# Both directions are asserted from one stub so the failing case cannot go
# quietly vacuous if the key ever stops being delivered at all.
test_key_send_exit_status_follows_delivery() {
  local dir fb home err log rc
  dir="$TMP_ROOT/key-exit"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); home=$(setup_home keyexit); err="$dir/send.err"; log="$dir/tmux.log"; : > "$log"
  fm_write_meta "$home/state/lane-key.meta" "window=sess:fm-lane-key" "kind=ship"

  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" lane-key --key Escape >/dev/null 2>"$err"; rc=$?
  expect_code 0 "$rc" "a delivered --key interrupt should report success"
  assert_contains "$(cat "$log")" "target=%1 literal=0 arg=Escape" "the delivered case should send the named key"

  : > "$log"
  PATH="$fb:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_TMUX_LOG="$log" FM_SEND_SETTLE=0 \
    FM_FAKE_TMUX_SEND_KEY_FAIL=Escape \
    "$SEND" lane-key --key Escape >/dev/null 2>"$err"; rc=$?
  [ "$rc" -ne 0 ] || fail "an undelivered --key interrupt reported success"
  assert_contains "$(cat "$err")" "key 'Escape' not sent" "the undelivered case should name the key that failed"
  assert_contains "$(cat "$log")" "target=%1 literal=0 arg=Escape" "the undelivered case should still have attempted the send"
  pass "fm-send --key: exit status follows delivery, and an undelivered key never reports success"
}

# Exercise tmux's actual selector semantics on a private server. Only the
# composer rendering is synthetic; endpoint resolution, sends and captures
# execute against real panes running cat, never a worker or command shell.
setup_real_tmux() {
  if [ -n "${REAL_TMUX:-}" ]; then
    "$REAL_TMUX" -L "$FM_REAL_SOCKET" kill-server 2>/dev/null || true
  fi
  command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found"; exit 0; }
  REAL_TMUX=$(command -v tmux)
  REAL_CASE="$TMP_ROOT/real-${FM_SEND_EXACT_CASE:-all}"
  mkdir -p "$REAL_CASE/fakebin" "$REAL_CASE/home/state"
  export REAL_TMUX FM_REAL_SOCKET="fm-send-exact-$$" FM_REAL_LOG="$REAL_CASE/tmux.log"
  export FM_REAL_REPLACED="$REAL_CASE/replaced"
  trap '"$REAL_TMUX" -L "$FM_REAL_SOCKET" kill-server 2>/dev/null || true; fm_test_cleanup' EXIT
  "$REAL_TMUX" -L "$FM_REAL_SOCKET" -f /dev/null new-session -d -s sess -n anchor 'exec cat'
  cat > "$REAL_CASE/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "$FM_REAL_LOG"
case "$1" in
  list-panes|display-message)
    output=$("$REAL_TMUX" -L "$FM_REAL_SOCKET" "$@") || exit $?
    # Recreate only the task endpoint, after the identity read completes.
    # Both an old display-message preflight and the fixed resolver hit this.
    if [ "${FM_REAL_REPLACE:-0}" = 1 ] && [ ! -e "$FM_REAL_REPLACED" ]; then
      : > "$FM_REAL_REPLACED"
      "$REAL_TMUX" -L "$FM_REAL_SOCKET" kill-window -t '=sess:=fm-a'
      "$REAL_TMUX" -L "$FM_REAL_SOCKET" new-window -d -t '=sess:' -n fm-a 'exec cat'
    fi
    printf '%s\n' "$output"
    ;;
  capture-pane)
    "$REAL_TMUX" -L "$FM_REAL_SOCKET" "$@" >/dev/null || exit $?
    printf '╭────╮\n│    │\n╰────╯\n'
    ;;
  *) exec "$REAL_TMUX" -L "$FM_REAL_SOCKET" "$@" ;;
esac
SH
  chmod +x "$REAL_CASE/fakebin/tmux"
  fm_write_meta "$REAL_CASE/home/state/a.meta" "window=sess:fm-a" "kind=ship"
  printf 'needs-decision [key=choice]: choose\n' > "$REAL_CASE/home/state/a.status"
}

real_send() {
  env PATH="$REAL_CASE/fakebin:$PATH" FM_HOME="$REAL_CASE/home" \
    FM_ROOT_OVERRIDE="$REAL_CASE/home" FM_SEND_SETTLE=0 FM_SEND_SLEEP=0 \
    "$SEND" "$@" > "$REAL_CASE/out" 2> "$REAL_CASE/err"
}

assert_no_real_send() {
  local description=$1
  if rg -q '^send-keys ' "$FM_REAL_LOG"; then
    fail "$description attempted a send: $(cat "$FM_REAL_LOG")"
  fi
  assert_no_grep 'resolved [key=' "$REAL_CASE/home/state/a.status" "$description closed a decision"
}

test_missing_exact_window_never_reaches_prefix_neighbor() {
  local selector rc
  setup_real_tmux
  "$REAL_TMUX" -L "$FM_REAL_SOCKET" new-window -d -t '=sess:' -n fm-a2 'exec cat'
  for selector in a fm-a sess:fm-a ses:fm-a2; do
    : > "$FM_REAL_LOG"
    real_send "$selector" 'wrong-worker-text'; rc=$?
    [ "$rc" -ne 0 ] || fail "missing exact $selector text send reported success with live fm-a2"
    assert_no_real_send "missing $selector text"
    : > "$FM_REAL_LOG"
    real_send "$selector" --key Escape; rc=$?
    [ "$rc" -ne 0 ] || fail "missing exact $selector key send reported success with live fm-a2"
    assert_no_real_send "missing $selector key"
  done
  : > "$FM_REAL_LOG"
  real_send a --resolve-key choice 'wrong-answer'; rc=$?
  [ "$rc" -ne 0 ] || fail "missing exact task reported delivered decision answer"
  assert_no_real_send 'missing decision destination'
  pass "fm-send: missing exact names never send text/keys to a prefix neighbor or close decisions"
}

test_replacement_after_resolution_never_receives_send() {
  local mode rc capture
  setup_real_tmux
  for mode in key text answer; do
    "$REAL_TMUX" -L "$FM_REAL_SOCKET" new-window -d -t '=sess:' -n fm-a 'exec cat'
    rm -f "$FM_REAL_REPLACED"
    : > "$FM_REAL_LOG"
    case "$mode" in
      key) FM_REAL_REPLACE=1 real_send a --key Escape; rc=$? ;;
      text) FM_REAL_REPLACE=1 real_send sess:fm-a 'replacement-text'; rc=$? ;;
      answer) FM_REAL_REPLACE=1 real_send a --resolve-key choice 'replacement-answer'; rc=$? ;;
    esac
    [ -e "$FM_REAL_REPLACED" ] || fail "$mode race did not replace the resolved endpoint"
    [ "$rc" -ne 0 ] || fail "$mode send reached a same-named replacement after resolution"
    assert_no_grep 'resolved [key=' "$REAL_CASE/home/state/a.status" 'replacement closed a decision'
    # Stable-ID sends may be attempted and fail; no successful send may reach
    # the newly created pane. The real server must show no supplied text.
    capture=$("$REAL_TMUX" -L "$FM_REAL_SOCKET" capture-pane -p -t '=sess:=fm-a')
    [ -z "${capture//[[:space:]]/}" ] || fail "$mode replacement received input: $capture"
    "$REAL_TMUX" -L "$FM_REAL_SOCKET" kill-window -t '=sess:=fm-a'
  done
  pass "fm-send: replacing the exact endpoint after resolution never redirects text, keys or answers"
}

test_exact_real_target_retains_one_pane() {
  local rc pane capture
  setup_real_tmux
  "$REAL_TMUX" -L "$FM_REAL_SOCKET" new-window -d -t '=sess:' -n fm-a 'exec cat'
  pane=$("$REAL_TMUX" -L "$FM_REAL_SOCKET" display-message -p -t '=sess:=fm-a' '#{pane_id}')
  real_send a --resolve-key choice 'exact-delivery'; rc=$?
  expect_code 0 "$rc" "live exact target must accept text"
  assert_grep 'resolved [key=choice]' "$REAL_CASE/home/state/a.status" 'confirmed exact delivery must close its decision'
  assert_grep "send-keys -t $pane -l exact-delivery" "$FM_REAL_LOG" 'literal text must use the resolved pane ID'
  assert_grep "send-keys -t $pane Enter" "$FM_REAL_LOG" 'Enter must use the same resolved pane ID'
  rg -q "^capture-pane .* -t $pane " "$FM_REAL_LOG" || fail 'confirmation must read the same pane ID'
  real_send sess:fm-a --key C-l; rc=$?
  expect_code 0 "$rc" "live explicit target must accept keys"
  assert_grep "send-keys -t $pane C-l" "$FM_REAL_LOG" 'key must use the resolved pane ID'
  capture=$("$REAL_TMUX" -L "$FM_REAL_SOCKET" capture-pane -p -t "$pane")
  assert_contains "$capture" exact-delivery 'text must actually arrive at the real exact pane'
  pass "fm-send: exact legacy task and explicit targets deliver through one stable pane ID"
}

case "${FM_SEND_EXACT_CASE:-}" in
  missing) test_missing_exact_window_never_reaches_prefix_neighbor; exit ;;
  replacement) test_replacement_after_resolution_never_receives_send; exit ;;
  positive) test_exact_real_target_retains_one_pane; exit ;;
esac

test_exact_lane_id_send_still_works
test_key_send_exit_status_follows_delivery
test_unset_fm_home_fails
test_unresolvable_target_does_not_tmux_fallback
test_prefixless_herdr_pane_id_fails
test_unmatched_single_colon_target_must_exist
test_fm_prefixed_herdr_session_is_an_explicit_target
test_healthy_fm_id_send_still_works

test_missing_exact_window_never_reaches_prefix_neighbor
test_replacement_after_resolution_never_receives_send
test_exact_real_target_retains_one_pane

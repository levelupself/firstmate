#!/usr/bin/env bash
# Behavior tests for the Claude primary's turn-suspending interactive tools
# (AskUserQuestion, ExitPlanMode, EnterPlanMode).
#
# Claude supervision is Stop-owned: the watcher arms only when a turn ends.
# An interactive question or plan dialog suspends the turn until a human
# answers, so while it is open no Stop fires and no watcher runs. The fleet
# went unsupervised for hours that way. The tracked PreToolUse chain must refuse
# those tools in a genuine primary home that needs supervision, and stay inert
# everywhere else.
#
# The chain cases drive the REAL tracked registration: every PreToolUse entry
# whose matcher matches the tool name as a whole-name regex runs exactly as
# Claude would run it, with the payload on stdin. They therefore fail until a
# registered hook actually denies, whichever script owns the refusal.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SETTINGS="$ROOT/.claude/settings.json"
CHECK="$ROOT/bin/fm-interactive-pretool-check.sh"
TMP_ROOT=$(fm_test_tmproot fm-interactive-pretool-tests)
PRIMARY="$TMP_ROOT/primary"
STATE="$PRIMARY/state"
OUT="$TMP_ROOT/out"
ERR="$TMP_ROOT/err"

mkdir -p "$PRIMARY/bin" "$STATE"
printf '# fixture\n' > "$PRIMARY/AGENTS.md"
git -C "$PRIMARY" init -q
git -C "$PRIMARY" config user.name fixture
git -C "$PRIMARY" config user.email fixture@example.test
git -C "$PRIMARY" add AGENTS.md
git -C "$PRIMARY" commit -qm fixture

INTERACTIVE_TOOLS='AskUserQuestion ExitPlanMode EnterPlanMode'

matching_commands() {
  jq -r --arg t "$1" '
    .hooks.PreToolUse[]
    | select((.matcher // "") as $m | ($m == "" or ($t | test("^(" + $m + ")$"))))
    | .hooks[].command' "$SETTINGS"
}

# Prints deny when any registered hook for $1 denies with Claude's shape, else
# allow. Extra jq object fields in $4 are merged into the payload.
chain_decision() {
  local tool=$1 root=$2 state=$3 extra=${4:-'{}'} cmd rc payload decision=allow
  payload=$(jq -cn --arg t "$tool" --argjson x "$extra" \
    '{tool_name: $t, tool_input: {questions: []}, hook_event_name: "PreToolUse"} + $x')
  while IFS= read -r cmd; do
    [ -n "$cmd" ] || continue
    : > "$OUT"; : > "$ERR"; rc=0
    printf '%s' "$payload" \
      | env -u GROK_AGENT -u GROK_HOOK_EVENT -u FM_ALLOW_SUBAGENT \
          CLAUDE_PROJECT_DIR="$ROOT" FM_ROOT_OVERRIDE="$root" FM_HOME="$root" \
          FM_STATE_OVERRIDE="$state" bash -c "$cmd" > "$OUT" 2> "$ERR" || rc=$?
    if [ "$rc" -eq 2 ] && jq -e '.hookSpecificOutput.permissionDecision == "deny"' "$ERR" >/dev/null 2>&1; then
      decision=deny
      [ ! -s "$OUT" ] || fail "$tool deny wrote stdout, which makes Claude ignore the deny: $(cat "$OUT")"
    fi
  done < <(matching_commands "$tool")
  printf '%s\n' "$decision"
}

test_primary_with_work_in_flight_refuses_interactive_tools() {
  local tool got
  fm_write_meta "$STATE/demo-task.meta" "window=default:w1:p1" "harness=codex" "kind=ship"
  for tool in $INTERACTIVE_TOOLS; do
    got=$(chain_decision "$tool" "$PRIMARY" "$STATE")
    [ "$got" = deny ] || fail "primary with in-flight work: tracked PreToolUse chain must deny $tool (it suspends the turn, so the Stop-owned watcher never re-arms); got $got"
  done
  rm -f "$STATE/demo-task.meta"
  pass "primary with work in flight refuses turn-suspending interactive tools"
}

test_event_source_alone_needs_supervision() {
  local got
  mkdir -p "$STATE/procevent"
  : > "$STATE/procevent/demo.source"
  got=$(chain_decision AskUserQuestion "$PRIMARY" "$STATE")
  rm -rf "$STATE/procevent"
  [ "$got" = deny ] || fail "a registered event source needs supervision, so AskUserQuestion must be denied; got $got"
  pass "a registered event source alone makes the interactive tools refused"
}

test_idle_primary_keeps_interactive_tools() {
  local tool got
  for tool in $INTERACTIVE_TOOLS; do
    got=$(chain_decision "$tool" "$PRIMARY" "$STATE")
    [ "$got" = allow ] || fail "an idle primary needs no watcher, so $tool must stay available; got $got"
  done
  pass "an idle primary keeps the interactive tools"
}

test_ordinary_tools_are_not_refused() {
  local tool got
  fm_write_meta "$STATE/demo-task.meta" "window=default:w1:p1"
  for tool in Read Edit Skill ToolSearch; do
    got=$(chain_decision "$tool" "$PRIMARY" "$STATE")
    [ "$got" = allow ] || fail "ordinary tool $tool must stay allowed with work in flight; got $got"
  done
  rm -f "$STATE/demo-task.meta"
  pass "ordinary tools are untouched with work in flight"
}

test_task_worktree_stays_inert() {
  local wt="$TMP_ROOT/task-wt" tool got
  git -C "$PRIMARY" worktree add -q -b fixture-task "$wt"
  mkdir -p "$wt/bin" "$wt/state"
  printf '# fixture\n' > "$wt/AGENTS.md"
  fm_write_meta "$wt/state/demo-task.meta" "window=default:w1:p1"
  for tool in $INTERACTIVE_TOOLS; do
    got=$(chain_decision "$tool" "$wt" "$wt/state")
    [ "$got" = allow ] || fail "task worktree must stay inert for $tool; got $got"
  done
  pass "task worktree stays inert"
}

test_non_firstmate_repo_stays_inert() {
  local plain="$TMP_ROOT/plain" got
  mkdir -p "$plain/state"
  git -C "$plain" init -q
  fm_write_meta "$plain/state/demo-task.meta" "window=default:w1:p1"
  got=$(chain_decision AskUserQuestion "$plain" "$plain/state")
  [ "$got" = allow ] || fail "a non-firstmate repo must stay inert; got $got"
  pass "a non-firstmate repo stays inert"
}

test_secondmate_home_is_in_scope() {
  local second="$TMP_ROOT/second" got
  git -C "$PRIMARY" worktree add -q -b fixture-second "$second"
  mkdir -p "$second/bin" "$second/state"
  printf '# fixture\n' > "$second/AGENTS.md"
  printf 'sm-fixture\n' > "$second/.fm-secondmate-home"
  fm_write_meta "$second/state/demo-task.meta" "window=default:w1:p1"
  got=$(chain_decision AskUserQuestion "$second" "$second/state")
  [ "$got" = deny ] || fail "a marked secondmate home with work in flight must be guarded; got $got"
  pass "a marked secondmate home with work in flight is guarded"
}

test_cursor_payload_stands_down() {
  local got
  fm_write_meta "$STATE/demo-task.meta" "window=default:w1:p1"
  got=$(chain_decision AskUserQuestion "$PRIMARY" "$STATE" '{"cursor_version":"2026.08.11-e8db854"}')
  rm -f "$STATE/demo-task.meta"
  [ "$got" = allow ] || fail "a Cursor-delivered payload must stand down; Cursor owns its own turn boundary; got $got"
  pass "a Cursor-delivered payload stands down"
}

test_deny_message_routes_to_plain_chat() {
  local rc=0
  fm_write_meta "$STATE/demo-task.meta" "window=default:w1:p1"
  : > "$OUT"; : > "$ERR"
  printf '%s' '{"tool_name":"AskUserQuestion","tool_input":{"questions":[]}}' \
    | FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
      "$CHECK" > "$OUT" 2> "$ERR" || rc=$?
  rm -f "$STATE/demo-task.meta"
  [ "$rc" -eq 2 ] || fail "direct deny must exit 2, got $rc"
  [ ! -s "$OUT" ] || fail "deny wrote stdout: $(cat "$OUT")"
  jq -e '.hookSpecificOutput.hookEventName == "PreToolUse" and .hookSpecificOutput.permissionDecision == "deny"' "$ERR" >/dev/null 2>&1 \
    || fail "deny omitted Claude's permission decision: $(cat "$ERR")"
  jq -e '.systemMessage | startswith("[interactive-turn-hold]") and contains("AskUserQuestion") and contains("plain chat")' "$ERR" >/dev/null 2>&1 \
    || fail "deny message lost its code, tool name, or plain-chat route: $(jq -r '.systemMessage' "$ERR")"
  pass "the deny names the tool and routes the question to plain chat"
}

test_malformed_transport_passes_through() {
  local rc payload
  fm_write_meta "$STATE/demo-task.meta" "window=default:w1:p1"
  for payload in '{not-json' '' '{}' '{"tool_name":null}'; do
    rc=0
    : > "$OUT"; : > "$ERR"
    printf '%s' "$payload" \
      | FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
        "$CHECK" > "$OUT" 2> "$ERR" || rc=$?
    [ "$rc" -eq 0 ] || fail "malformed transport must pass through, payload '$payload' gave exit $rc"
    [ ! -s "$OUT" ] && [ ! -s "$ERR" ] || fail "pass-through wrote output for payload '$payload'"
  done
  rm -f "$STATE/demo-task.meta"
  pass "malformed, empty, and tool-name-less payloads pass through"
}

test_missing_jq_passes_through() {
  local fakebin="$TMP_ROOT/no-jq-bin" bin rc=0
  mkdir -p "$fakebin"
  for bin in bash cat; do
    ln -sf "$(command -v "$bin")" "$fakebin/$bin"
  done
  fm_write_meta "$STATE/demo-task.meta" "window=default:w1:p1"
  : > "$OUT"; : > "$ERR"
  printf '%s' '{"tool_name":"AskUserQuestion"}' \
    | env PATH="$fakebin" FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
      "$CHECK" > "$OUT" 2> "$ERR" || rc=$?
  rm -f "$STATE/demo-task.meta"
  [ "$rc" -eq 0 ] || fail "missing jq must pass through, got exit $rc: $(cat "$ERR")"
  [ ! -s "$OUT" ] && [ ! -s "$ERR" ] || fail "missing-jq pass-through wrote output"
  pass "missing jq passes through rather than blocking"
}

test_primary_with_work_in_flight_refuses_interactive_tools
test_event_source_alone_needs_supervision
test_idle_primary_keeps_interactive_tools
test_ordinary_tools_are_not_refused
test_task_worktree_stays_inert
test_non_firstmate_repo_stays_inert
test_secondmate_home_is_in_scope
test_cursor_payload_stands_down
test_deny_message_routes_to_plain_chat
test_malformed_transport_passes_through
test_missing_jq_passes_through

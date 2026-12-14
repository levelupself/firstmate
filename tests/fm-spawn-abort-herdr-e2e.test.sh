#!/usr/bin/env bash
# Exercise prepublication abort against real, helper-isolated Herdr endpoints.
# The shim models a stale reported cwd and failed pool entry while preserving
# real creation, pane-shell answers, exact cleanup, and the repaired retry.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
command -v herdr >/dev/null 2>&1 || { echo 'skip: herdr not found'; exit 0; }
command -v jq >/dev/null 2>&1 || { echo 'skip: jq not found'; exit 0; }

HERDR_LAB_HELPER=${FM_HERDR_LAB_HELPER:-"$ROOT/bin/fm-herdr-lab.sh"}
HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name fm-fix-u20) || exit 1
cleanup() {
  local rc=$?
  "$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION" || rc=1
  fm_test_cleanup
  return "$rc"
}
trap cleanup EXIT
"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION" || exit 1
lab() { "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "$@"; }

TMP_ROOT=$(fm_test_tmproot fm-spawn-abort-herdr)
HOME_DIR="$TMP_ROOT/home"
PROJ="$TMP_ROOT/project"
WT="$TMP_ROOT/wt"
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
fm_git_worktree "$PROJ" "$WT" task-copy
mkdir -p "$HOME_DIR/data/u20-herdr" "$HOME_DIR/state" "$HOME_DIR/config"
printf 'codex\n' > "$HOME_DIR/config/crew-harness"
printf 'off\n' > "$HOME_DIR/config/herdr-presentation"
printf 'test instructions\n' > "$HOME_DIR/data/u20-herdr/brief.md"
fm_test_backlog_queue "$HOME_DIR" u20-herdr
fm_fake_treehouse_lease "$FAKEBIN" "$WT"
cat > "$FAKEBIN/herdr" <<'FAKE'
#!/usr/bin/env bash
set -eu
args=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --session)
      [ "$2" = "$HERDR_LAB_SESSION" ] || exit 1
      shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
printf '%q ' "${args[@]}" >> "$FM_U20_CALLS"
printf '\n' >> "$FM_U20_CALLS"
if [ "${args[0]} ${args[1]:-}" = 'pane run' ]; then
  case "${args[3]:-}" in
    'treehouse enter '*)
      if [ -f "$FM_U20_REPAIRED" ]; then
        printf -v entry 'cd %q' "$FM_FAKE_LEASE_PATH"
        exec "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" pane run "${args[2]}" "$entry"
      fi
      exit 0 ;;
  esac
fi
if [ "${args[0]} ${args[1]:-}" = 'pane get' ]; then
  "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "${args[@]}" \
    | jq --arg path "$FM_FAKE_LEASE_PATH" \
      'if .result.pane then .result.pane.foreground_cwd = $path else . end'
elif [ "${args[0]} ${args[1]:-}" = 'tab create' ]; then
  out=$("$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "${args[@]}")
  printf '%s' "$out" | jq -r '.result.root_pane.pane_id' >> "$FM_U20_CREATED"
  printf '%s\n' "$out"
else
  exec "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "${args[@]}"
fi
FAKE
chmod +x "$FAKEBIN/herdr"

spawn() {
  (
    unset HERDR_ENV HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID HERDR_SOCKET_PATH
    export HERDR_LAB_HELPER HERDR_LAB_SESSION
    export HERDR_SESSION=$HERDR_LAB_SESSION
    export FM_U20_CALLS="$TMP_ROOT/calls" FM_U20_CREATED="$TMP_ROOT/created" FM_U20_REPAIRED="$TMP_ROOT/repaired"
    export FM_FAKE_LEASE_PATH=$WT
    FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
      FM_DATA_OVERRIDE="$HOME_DIR/data" FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" \
      FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_SPAWN_NO_GUARD=1 \
      FM_SPAWN_CWD_PROOF_ATTEMPTS=2 FM_SPAWN_CWD_PROOF_POLLS=5 FM_SPAWN_CWD_PROOF_INTERVAL=0.1 \
      PATH="$FAKEBIN:$PATH" "$ROOT/bin/fm-spawn.sh" u20-herdr "$PROJ" \
        'printf U20_AGENT_LAUNCH' --backend herdr --mode no-mistakes --yolo off
  )
}

out=$(spawn 2>&1); rc=$?
[ "$rc" -ne 0 ] || fail "spawn accepted the unentered copy: $out"
assert_contains "$out" 'not an isolated worktree' "spawn failed before the intended cwd proof: $out"
assert_absent "$HOME_DIR/state/u20-herdr.meta" 'failed spawn published metadata'
assert_no_grep U20_AGENT_LAUNCH "$TMP_ROOT/calls" 'failed spawn submitted a launch'
pane=$(head -1 "$TMP_ROOT/created")
[ -n "$pane" ] || fail 'test created no real endpoint'
presence=$(lab pane get "$pane" 2>&1 || true)
printf '%s' "$presence" | jq -e '.error.code == "pane_not_found"' >/dev/null \
  || fail "failed fresh spawn left its exact real Herdr pane behind: $presence"
pass 'real Herdr: cwd refusal removes the exact fresh pane without metadata or launch'

: > "$TMP_ROOT/repaired"
out=$(spawn 2>&1); rc=$?
expect_code 0 "$rc" "repaired identical Herdr retry failed: $out"
assert_grep "worktree=$WT" "$HOME_DIR/state/u20-herdr.meta" 'retry recorded the wrong copy'
pane=$(sed -n 's/^herdr_pane_id=//p' "$HOME_DIR/state/u20-herdr.meta")
lab pane get "$pane" >/dev/null || fail 'successful publication removed its pane'
pass 'real Herdr: repaired identical retry publishes and retains its new endpoint'

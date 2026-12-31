#!/usr/bin/env bash
# Contract tests for bin/fm-test-run.sh - the single owner of behavior suite
# selection, portable lane composition, proven-isolated --jobs, timing markers,
# JSON artifacts, coverage guard, and aggregate exit status.
#
# These tests intentionally exercise the runner with fixtures, --list, and
# focused scheduler checks, not the complete Firstmate suite.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RUNNER="$ROOT/bin/fm-test-run.sh"

assert_present "$RUNNER" "bin/fm-test-run.sh is missing"
[ -x "$RUNNER" ] || fail "bin/fm-test-run.sh must be executable"

test_list_all_exact_suite_coverage() {
  local listed expected missing extra f
  listed=$("$RUNNER" --list --all | LC_ALL=C sort)
  expected=$(
    for f in "$ROOT"/tests/*.test.sh; do
      [ -f "$f" ] || continue
      printf 'tests/%s\n' "$(basename "$f")"
    done | LC_ALL=C sort
  )
  [ -n "$listed" ] || fail "--list --all printed nothing"
  missing=$(comm -23 <(printf '%s\n' "$expected") <(printf '%s\n' "$listed") || true)
  extra=$(comm -13 <(printf '%s\n' "$expected") <(printf '%s\n' "$listed") || true)
  [ -z "$missing" ] || fail "--list --all missing scripts: $missing"
  [ -z "$extra" ] || fail "--list --all unexpected scripts: $extra"
  # No duplicates.
  [ "$(printf '%s\n' "$listed" | uniq | wc -l | tr -d ' ')" = \
    "$(printf '%s\n' "$listed" | wc -l | tr -d ' ')" ] \
    || fail "--list --all must not duplicate scripts"
  pass "exact suite coverage: --all lists every tests/*.test.sh once"
}

test_family_selection() {
  local listed line
  listed=$("$RUNNER" --list --family pure-contract-unit)
  [ -n "$listed" ] || fail "--family pure-contract-unit selected nothing"
  printf '%s\n' "$listed" | grep -Fq 'tests/fm-test-run.test.sh' \
    || fail "pure-contract-unit must include fm-test-run.test.sh"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      tests/*.test.sh) ;;
      *) fail "family selection produced non-test path: $line" ;;
    esac
  done <<<"$listed"
  # Family mode must not equal the complete suite for a narrow family.
  local all_count fam_count
  all_count=$("$RUNNER" --list --all | wc -l | tr -d ' ')
  fam_count=$(printf '%s\n' "$listed" | wc -l | tr -d ' ')
  [ "$fam_count" -lt "$all_count" ] \
    || fail "pure-contract-unit must be a proper subset of --all"
  pass "family selection returns a proper subset of the suite"
}

test_optional_gate_family_declarations() {
  local tmp pi_types calm claude out
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-optional-gates.XXXXXX")
  pi_types="$tmp/fm-pi-primary-types.test.sh"
  calm="$tmp/fm-calm-pi-extension.test.sh"
  claude="$tmp/fm-claude-stop-autoarm-live-e2e.test.sh"
  for fixture in "$pi_types" "$calm" "$claude"; do
    cat >"$fixture" <<'SH'
#!/usr/bin/env bash
echo "skip: fixture gate"
exit 0
SH
    chmod +x "$fixture"
  done

  out=$(
    "$RUNNER" "$pi_types" "$calm" "$claude" 2>"$tmp/err"
  ) || { rm -rf "$tmp"; fail "declared optional gate fixtures must remain successful"; }
  [ "$(grep -Ec '^FM_TEST_BEGIN .+ family=pi expected_gate_skip=optional-binary$' <<<"$out")" -eq 2 ] \
    || { rm -rf "$tmp"; fail "both Pi-dependent tests must declare optional-binary: $out"; }
  grep -Eq '^FM_TEST_BEGIN .+ family=live-harness-optin expected_gate_skip=optin-env$' <<<"$out" \
    || { rm -rf "$tmp"; fail "Claude live auto-arm must declare optin-env: $out"; }
  rm -rf "$tmp"
  pass "Pi binary gates and Claude live opt-in gate are explicitly declared"
}

test_single_script_selection() {
  local listed
  listed=$("$RUNNER" --list tests/fm-lint.test.sh)
  [ "$listed" = "tests/fm-lint.test.sh" ] \
    || fail "single-script list expected tests/fm-lint.test.sh, got: $listed"
  pass "single-script selection lists exactly that path"
}

test_changed_file_selection_is_conservative() {
  local listed all_count fam_count listed_count
  # A path-mapped pure unit should not expand to --all.
  listed=$("$RUNNER" --list --family pure-contract-unit)
  all_count=$("$RUNNER" --list --all | wc -l | tr -d ' ')
  fam_count=$(printf '%s\n' "$listed" | wc -l | tr -d ' ')
  [ "$fam_count" -lt "$all_count" ] || fail "changed-informed pure family still full suite"
  # Directly exercise --changed: empty or partial selection is ok; must not
  # exceed the suite and must never silently become --all by accident.
  listed=$("$RUNNER" --list --changed --base HEAD 2>/dev/null || true)
  if [ -n "$listed" ]; then
    listed_count=$(printf '%s\n' "$listed" | wc -l | tr -d ' ')
    [ "$listed_count" -le "$all_count" ] || fail "changed selection larger than suite"
  fi
  # A single test path selects only that script (same contract as a
  # tests/*.test.sh change entry in the map).
  listed=$("$RUNNER" --list tests/fm-brief.test.sh)
  [ "$listed" = "tests/fm-brief.test.sh" ] \
    || fail "test-file-only change contract should select one script"
  pass "changed-file selection stays conservative (never silent full suite)"
}

init_changed_fixture_repo() {
  local repo=$1 script
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  chmod +x "$repo/bin/fm-test-run.sh"
  for script in \
    fm-brief.test.sh \
    fm-ask-user-authority.test.sh \
    fm-cd-pretool-check.test.sh \
    fm-daemon.test.sh \
    fm-watch-checkpoint.test.sh \
    fm-pr-check-security.test.sh \
    fm-backend-herdr-smoke.test.sh \
    fm-secondmate-safety.test.sh \
    fm-session-start.test.sh \
    fm-afk-pi-herdr-return-e2e.test.sh \
    fm-backend.test.sh \
    fm-spawn-capacity.test.sh \
    fm-gotmp.test.sh \
    fm-remote-secondmate-lifecycle-e2e.test.sh \
    fm-pr-merge.test.sh \
    fm-pi-watch-extension.test.sh \
    fm-afk-return.test.sh \
    fm-bearings-snapshot.test.sh \
    fm-fleet-snapshot-view.test.sh \
    fm-crew-state.test.sh \
    fm-teardown.test.sh \
    fm-backend-cmux.test.sh \
    fm-backend-zellij.test.sh \
    fm-backend-orca.test.sh \
    fm-classify-decision-key.test.sh \
    fm-classify-corr-token.test.sh \
    fm-watch-triage.test.sh \
    fm-teardown-endpoint-safety.test.sh; do
    printf '#!/usr/bin/env bash\n# tests/lib.sh\n' >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  : >"$repo/tests/lib.sh"
  : >"$repo/tests/fm-backend-herdr-eventwait.test.py"
  : >"$repo/bin/fm-supervisor-target-lib.sh"
  : >"$repo/bin/fm-crew-state.sh"
  : >"$repo/bin/fm-nm-run-lib.sh"
  : >"$repo/bin/fm-task-tmp-lib.sh"
  : >"$repo/bin/fm-classify-lib.sh"
  : >"$repo/bin/fm-teardown.sh"
  : >"$repo/bin/fm-bearings-snapshot.sh"
  : >"$repo/bin/unmapped-source.sh"
  printf '# .claude/settings.json\n# .pi/extensions/fm-primary-turnend-guard.ts\n' \
    >>"$repo/tests/fm-cd-pretool-check.test.sh"
  printf '# .pi/extensions/fm-primary-pi-watch.ts\n' >>"$repo/tests/fm-pi-watch-extension.test.sh"
  mkdir -p "$repo/.agents/skills/example" "$repo/.claude" "$repo/.pi/extensions" "$repo/src"
  : >"$repo/.agents/skills/example/SKILL.md"
  : >"$repo/.claude/settings.json"
  : >"$repo/.pi/extensions/fm-primary-pi-watch.ts"
  : >"$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  : >"$repo/src/unmapped.ts"
  git -C "$repo" init -q
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
}

test_changed_dependency_selection_and_unmapped_failure() {
  local tmp repo listed rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-changed.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  printf '\n' >>"$repo/tests/lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-pr-merge.test.sh" "shared helper selects pr-forge dependents"
  assert_contains "$listed" "tests/fm-secondmate-safety.test.sh" "shared helper selects secondmate dependents"
  assert_contains "$listed" "tests/fm-bearings-snapshot.test.sh" "shared helper selects snapshot dependents"
  git -C "$repo" add tests/lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm helper-change

  printf '\n' >>"$repo/tests/fm-backend-herdr-eventwait.test.py"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-backend-herdr-smoke.test.sh" "eventwait test selects Herdr coverage"
  assert_contains "$listed" "tests/fm-backend.test.sh" "eventwait test selects backend coverage"
  git -C "$repo" add tests/fm-backend-herdr-eventwait.test.py
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm eventwait-change

  printf '\n' >>"$repo/bin/fm-supervisor-target-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-daemon.test.sh" "supervisor target selects daemon coverage"
  assert_contains "$listed" "tests/fm-afk-return.test.sh" "supervisor target selects afk coverage"
  git -C "$repo" add bin/fm-supervisor-target-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm supervisor-change

  # The per-crew current-state read and the attribution primitives it sources
  # decide what every in-flight fleet row shows, so a change to either must
  # re-run the rendered snapshot/view coverage as well as its own unit family.
  printf '\n' >>"$repo/bin/fm-crew-state.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-crew-state.test.sh" "crew-state source selects its own contract coverage"
  assert_contains "$listed" "tests/fm-fleet-snapshot-view.test.sh" "crew-state source selects the rendered fleet coverage"
  git -C "$repo" add bin/fm-crew-state.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm crew-state-change

  printf '\n' >>"$repo/bin/fm-nm-run-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-crew-state.test.sh" "run attribution selects crew-state coverage"
  assert_contains "$listed" "tests/fm-teardown.test.sh" "run attribution selects teardown coverage"
  assert_contains "$listed" "tests/fm-fleet-snapshot-view.test.sh" "run attribution selects the rendered fleet coverage"
  git -C "$repo" add bin/fm-nm-run-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm nm-run-lib-change

  printf '\n' >>"$repo/bin/fm-task-tmp-lib.sh"
  if listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD 2>&1); then
    :
  else
    fail "owned temp helper changes must select their consumers: $listed"
  fi
  local consumer
  for consumer in fm-spawn-capacity fm-gotmp fm-teardown fm-secondmate-safety \
    fm-remote-secondmate-lifecycle-e2e fm-backend-herdr-smoke fm-backend-cmux \
    fm-backend-zellij fm-backend-orca fm-brief; do
    assert_contains "$listed" "tests/$consumer.test.sh" "owned temp helper must select $consumer"
  done
  git -C "$repo" add bin/fm-task-tmp-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm task-tmp-change

  # The checkpoint and production check capture share the owned Perl runner.
  # A helper-only edit must still select both callers' behavioral suites.
  printf '\n' >>"$repo/bin/fm-timeout-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-watch-checkpoint.test.sh" "timeout helper selects checkpoint coverage"
  assert_contains "$listed" "tests/fm-pr-check-security.test.sh" "timeout helper selects custom check coverage"
  git -C "$repo" add bin/fm-timeout-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm timeout-helper-change

  printf '\n' >>"$repo/.agents/skills/example/SKILL.md"
  printf '\n' >>"$repo/.claude/settings.json"
  printf '\n' >>"$repo/.pi/extensions/fm-primary-pi-watch.ts"
  printf '\n' >>"$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-ask-user-authority.test.sh" "skill source selects pure contract coverage"
  assert_contains "$listed" "tests/fm-cd-pretool-check.test.sh" "Claude and Pi source selects hook coverage"
  assert_contains "$listed" "tests/fm-pi-watch-extension.test.sh" "Pi source selects watcher coverage"
  git -C "$repo" add .agents .claude .pi
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm non-bin-source-change

  printf '\n' >>"$repo/src/unmapped.ts"
  set +e
  (cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "unmapped changed source must fail with exit 2, got $rc"
  grep -Fq 'no changed-test mapping for source path: src/unmapped.ts' "$tmp/err" \
    || fail "unmapped changed source failure is not actionable: $(cat "$tmp/err")"
  rm -rf "$tmp"
  pass "changed selection covers dependents and fails closed for unmapped source"
}

assert_not_listed() {
  local listed=$1 script=$2 msg=$3
  if printf '%s\n' "$listed" | grep -Fxq "$script"; then
    fail "$msg: $script was selected"
  fi
}

test_changed_helper_selects_its_direct_regressions() {
  local tmp repo listed rc direct
  # The real direct regressions this selection names must exist, or the
  # explicit selection below would silently pick nothing in the real tree.
  for direct in fm-classify-decision-key fm-classify-corr-token fm-teardown-endpoint-safety; do
    assert_present "$ROOT/tests/$direct.test.sh" "direct regression tests/$direct.test.sh is missing"
  done
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-direct.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  # A classifier-only edit keeps its watcher group and adds the suites that
  # source the classifier directly, without pulling in unrelated groups.
  printf '\n' >>"$repo/bin/fm-classify-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-classify-decision-key.test.sh" "classifier selects its decision-key regression"
  assert_contains "$listed" "tests/fm-classify-corr-token.test.sh" "classifier selects its correlation-token regression"
  assert_contains "$listed" "tests/fm-watch-triage.test.sh" "classifier keeps its watcher group"
  assert_contains "$listed" "tests/fm-daemon.test.sh" "classifier keeps its watcher group"
  assert_not_listed "$listed" "tests/fm-teardown-endpoint-safety.test.sh" "classifier stays narrow"
  assert_not_listed "$listed" "tests/fm-brief.test.sh" "classifier does not add the whole unit group"
  git -C "$repo" add bin/fm-classify-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm classifier-change

  # A cleanup-only edit keeps its forge group and adds its endpoint-safety
  # regression, not the whole dispatch group that regression is filed under.
  printf '\n' >>"$repo/bin/fm-teardown.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-teardown-endpoint-safety.test.sh" "cleanup selects its endpoint-safety regression"
  assert_contains "$listed" "tests/fm-teardown.test.sh" "cleanup keeps its forge group"
  assert_contains "$listed" "tests/fm-pr-merge.test.sh" "cleanup keeps its forge group"
  assert_not_listed "$listed" "tests/fm-backend.test.sh" "cleanup does not add the whole dispatch group"
  assert_not_listed "$listed" "tests/fm-classify-decision-key.test.sh" "cleanup stays narrow"
  git -C "$repo" add bin/fm-teardown.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm cleanup-change

  # An unrelated helper edit keeps its own group and selects no direct
  # regression of the classifier or cleanup.
  printf '\n' >>"$repo/bin/fm-bearings-snapshot.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-bearings-snapshot.test.sh" "unrelated edit keeps its own group"
  assert_not_listed "$listed" "tests/fm-classify-decision-key.test.sh" "unrelated edit stays narrow"
  assert_not_listed "$listed" "tests/fm-classify-corr-token.test.sh" "unrelated edit stays narrow"
  assert_not_listed "$listed" "tests/fm-teardown-endpoint-safety.test.sh" "unrelated edit stays narrow"
  git -C "$repo" add bin/fm-bearings-snapshot.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm unrelated-change

  # A mapped helper beside an unknown source still refuses the whole selection.
  printf '\n' >>"$repo/bin/fm-classify-lib.sh"
  printf '\n' >>"$repo/src/unmapped.ts"
  set +e
  (cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "unknown source beside a mapped helper must fail with exit 2, got $rc"
  grep -Fq 'no changed-test mapping for source path: src/unmapped.ts' "$tmp/err" \
    || fail "unknown source refusal is not actionable: $(cat "$tmp/err")"
  rm -rf "$tmp"
  pass "changed helpers select their direct regressions and stay narrow"
}

test_no_selector_refuses_and_runs_nothing() {
  local tmp rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-noselector.XXXXXX")
  # A no-op invocation must never be indistinguishable from a green suite.
  set +e
  "$RUNNER" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || { rm -rf "$tmp"; fail "no selector must exit non-zero, got $rc"; }
  grep -Fq 'select with --all' "$tmp/err" \
    || { rm -rf "$tmp"; fail "no-selector refusal is not actionable: $(cat "$tmp/err")"; }
  grep -q '^FM_TEST_SUMMARY ' "$tmp/out" \
    && { rm -rf "$tmp"; fail "no-selector invocation must not print a run summary"; }
  # --list without a selector is the same no-op and must refuse identically.
  set +e
  "$RUNNER" --list >"$tmp/out2" 2>"$tmp/err2"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || { rm -rf "$tmp"; fail "--list without a selector must exit non-zero, got $rc"; }
  rm -rf "$tmp"
  pass "no selector refuses instead of reporting an empty success"
}

test_empty_selection_is_an_error() {
  local tmp repo rc json
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-empty.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  printf 'documentation only\n' >"$repo/README.md"
  set +e
  (cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --json "$tmp/artifacts/timing.json") \
    >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] \
    || { rm -rf "$tmp"; fail "a selection that matches no test must exit 2, got $rc"; }
  grep -Fq 'no test script was selected' "$tmp/err" \
    || { rm -rf "$tmp"; fail "empty-selection refusal is not actionable: $(cat "$tmp/err")"; }
  grep -q '^FM_TEST_SUMMARY ' "$tmp/out" \
    && { rm -rf "$tmp"; fail "empty selection must not print a run summary"; }
  # The timing artifact stays deterministic so a CI lane still uploads one.
  json="$tmp/artifacts/timing.json"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["summary"] == {"duration_ms": 0, "failed": 0, "skipped_gate": 0, "total": 0}
assert doc["scripts"] == []
assert doc["families"] == []
' "$json" || { rm -rf "$tmp"; fail "empty selection JSON summary is wrong"; }
  rm -rf "$tmp"
  pass "empty changed selection is an error, not an empty pass"
}

test_exclusion_emptied_selection_is_an_error() {
  local tmp rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-excluded.XXXXXX")
  # Excluding every selected script leaves nothing to run: same empty pass.
  set +e
  "$RUNNER" --family pure-contract-unit --exclude-family pure-contract-unit \
    >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] \
    || { rm -rf "$tmp"; fail "exclusion-emptied selection must exit 2, got $rc"; }
  grep -Fq 'no test script was selected' "$tmp/err" \
    || { rm -rf "$tmp"; fail "exclusion-emptied refusal is not actionable: $(cat "$tmp/err")"; }
  rm -rf "$tmp"
  pass "exclusion that empties a selection is an error, not an empty pass"
}

test_timing_markers_and_json() {
  local tmp fixture out json begin_n end_n summary
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-timing.XXXXXX")
  fixture="$tmp/ok.test.sh"
  out="$tmp/out.txt"
  json="$tmp/timing.json"
  cat >"$fixture" <<'SH'
#!/usr/bin/env bash
echo "ok - fixture"
exit 0
SH
  chmod +x "$fixture"
  "$RUNNER" --json "$json" "$fixture" >"$out" 2>"$tmp/err.txt" \
    || { rm -rf "$tmp"; fail "runner should pass on a green fixture"; }
  begin_n=$(grep -c '^FM_TEST_BEGIN ' "$out" || true)
  end_n=$(grep -c '^FM_TEST_END ' "$out" || true)
  [ "$begin_n" -eq 1 ] || fail "expected one FM_TEST_BEGIN, got $begin_n"
  [ "$end_n" -eq 1 ] || fail "expected one FM_TEST_END, got $end_n"
  grep -Eq '^FM_TEST_BEGIN .+ family=unclassified expected_gate_skip=none$' "$out" \
    || fail "BEGIN line missing family/expected_gate_skip: $(grep '^FM_TEST_BEGIN' "$out")"
  grep -Eq '^FM_TEST_END .+ exit=0 duration_ms=[0-9]+ gate_skip=false$' "$out" \
    || fail "END line missing exit/duration/gate_skip: $(grep '^FM_TEST_END' "$out")"
  summary=$(grep '^FM_TEST_SUMMARY ' "$out" || true)
  assert_contains "$summary" "ran=1" "summary states how many test files ran"
  assert_contains "$summary" "failed=0" "summary failed"
  assert_contains "$summary" "skipped_gate=0" "summary skipped_gate"
  grep -q '^FM_TEST_SLOWEST rank=1 ' "$out" \
    || fail "expected FM_TEST_SLOWEST rank=1"
  [ -f "$json" ] || fail "JSON timing artifact was not written"
  python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$json" \
    || fail "JSON timing artifact is not valid JSON"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
assert "scripts" in doc and len(doc["scripts"]) == 1, doc
assert doc["scripts"][0]["exit"] == 0
assert doc["scripts"][0]["gate_skip"] is False
assert doc["summary"]["total"] == 1
assert doc["summary"]["failed"] == 0
assert "duration_ms" in doc["scripts"][0]
assert "family" in doc["scripts"][0]
' "$json" || { rm -rf "$tmp"; fail "JSON timing artifact missing required fields"; }
  rm -rf "$tmp"
  pass "timing markers and JSON artifact are valid"
}

test_scripts_receive_dedicated_eof_instead_of_runner_stdin() {
  local tmp fixture input probe release producer_pid runner_pid event fixture_pid rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-stdin.XXXXXX")
  fixture="$tmp/stdin-reader.test.sh"
  input="$tmp/runner-input"
  probe="$tmp/reader-probe"
  release="$tmp/producer-release"
  mkfifo "$input" "$probe" "$release"
  cat >"$fixture" <<'SH'
#!/usr/bin/env bash
if IFS= read -r -n 1 _; then
  printf 'inherited %s\n' "$$" >"$FM_STDIN_PROBE"
  exec head -c 1048577 >/dev/null
fi
printf 'eof %s\n' "$$" >"$FM_STDIN_PROBE"
printf 'ok - fixture received EOF-only stdin\n'
SH
  chmod +x "$fixture"

  (
    exec 3>"$input"
    printf 'short-input' >&3
    IFS= read -r _ <"$release"
  ) &
  producer_pid=$!
  FM_STDIN_PROBE="$probe" "$RUNNER" "$fixture" <"$input" >"$tmp/out" 2>"$tmp/err" &
  runner_pid=$!

  IFS= read -r event <"$probe"
  case "$event" in
    inherited\ *)
      fixture_pid=${event#inherited }
      kill "$fixture_pid" 2>/dev/null || true
      printf 'release\n' >"$release"
      wait "$producer_pid" 2>/dev/null || true
      wait "$runner_pid" 2>/dev/null || true
      rm -rf "$tmp"
      fail "runner exposed its still-open stdin to a bounded test reader"
      ;;
    eof\ *) ;;
    *)
      kill "$producer_pid" "$runner_pid" 2>/dev/null || true
      wait "$producer_pid" 2>/dev/null || true
      wait "$runner_pid" 2>/dev/null || true
      rm -rf "$tmp"
      fail "stdin reader reported an unexpected event: $event"
      ;;
  esac

  set +e
  wait "$runner_pid"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || {
    kill "$producer_pid" 2>/dev/null || true
    wait "$producer_pid" 2>/dev/null || true
    cat "$tmp/out" "$tmp/err"
    rm -rf "$tmp"
    fail "runner failed after giving the fixture EOF-only stdin"
  }
  kill -0 "$producer_pid" 2>/dev/null || {
    rm -rf "$tmp"
    fail "short-input producer closed before the bounded reader completed"
  }
  printf 'release\n' >"$release"
  wait "$producer_pid" 2>/dev/null || true
  grep -q 'FM_TEST_SUMMARY ran=1 failed=0' "$tmp/out" \
    || { rm -rf "$tmp"; fail "stdin-isolated fixture was not recorded as passing"; }
  rm -rf "$tmp"
  pass "test scripts receive dedicated EOF while a short inherited producer remains open"
}

test_aggregate_exit_behavior() {
  local tmp pass_f fail_f rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-agg.XXXXXX")
  pass_f="$tmp/pass.test.sh"
  fail_f="$tmp/fail.test.sh"
  cat >"$pass_f" <<'SH'
#!/usr/bin/env bash
echo "ok - pass"
exit 0
SH
  cat >"$fail_f" <<'SH'
#!/usr/bin/env bash
echo "not ok - fail"
exit 1
SH
  chmod +x "$pass_f" "$fail_f"
  set +e
  "$RUNNER" "$pass_f" "$fail_f" >"$tmp/out.txt" 2>"$tmp/err.txt"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "aggregate exit must be non-zero when any script fails"
  grep -q 'FM_TEST_SUMMARY ran=2 failed=1' "$tmp/out.txt" \
    || fail "summary should report ran=2 failed=1: $(grep FM_TEST_SUMMARY "$tmp/out.txt")"
  # All-green stays 0.
  set +e
  "$RUNNER" "$pass_f" >"$tmp/out2.txt" 2>"$tmp/err2.txt"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || { rm -rf "$tmp"; fail "aggregate exit must be 0 when every script passes"; }
  rm -rf "$tmp"
  pass "aggregate exit reflects any script failure"
}

test_undeclared_gate_skip_fails() {
  local tmp skip_f out json rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-skip.XXXXXX")
  skip_f="$tmp/fm-operational-input.test.sh"
  out="$tmp/out.txt"
  json="$tmp/timing.json"
  cat >"$skip_f" <<'SH'
#!/usr/bin/env bash
echo "skip: herdr not found"
exit 0
SH
  chmod +x "$skip_f"
  set +e
  "$RUNNER" --json "$json" "$skip_f" >"$out" 2>"$tmp/err.txt"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "undeclared gate skip must fail when its family declares expected_gate_skip=none"
  grep -Eq '^FM_TEST_BEGIN .+ family=pure-contract-unit expected_gate_skip=none$' "$out" \
    || fail "BEGIN must record the existing pure-contract-unit no-skip declaration"
  grep -Eq '^FM_TEST_END .+ exit=1 duration_ms=[0-9]+ gate_skip=true$' "$out" \
    || fail "END must retain gate_skip=true and report exit=1: $(grep '^FM_TEST_END' "$out")"
  grep -q 'FM_TEST_SUMMARY ran=1 failed=1 skipped_gate=1' "$out" \
    || fail "summary must count the undeclared gate skip as failed: $(grep FM_TEST_SUMMARY "$out")"
  grep -Fq "undeclared gate skip in $skip_f: family pure-contract-unit declares expected_gate_skip=none; reason: skip: herdr not found" "$tmp/err.txt" \
    || fail "runner must explain the undeclared gate skip and preserve its reason: $(cat "$tmp/err.txt")"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["scripts"][0]["gate_skip"] is True
assert doc["scripts"][0]["expected_gate_skip"] == "none"
assert doc["scripts"][0]["exit"] == 1
assert doc["summary"]["skipped_gate"] == 1
assert doc["summary"]["failed"] == 1
' "$json" || { rm -rf "$tmp"; fail "JSON gate_skip accounting is wrong"; }
  rm -rf "$tmp"
  pass "undeclared gate skip fails and remains honestly recorded"
}

test_declared_gate_skip_stays_successful() {
  local tmp skip_f out json
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-declared-skip.XXXXXX")
  skip_f="$tmp/fm-backend-cmux.test.sh"
  out="$tmp/out.txt"
  json="$tmp/timing.json"
  cat >"$skip_f" <<'SH'
#!/usr/bin/env bash
echo "skip: cmux not found"
exit 0
SH
  chmod +x "$skip_f"
  "$RUNNER" --json "$json" "$skip_f" >"$out" 2>"$tmp/err.txt" \
    || fail "declared optional-binary gate skip must remain successful"
  grep -Eq '^FM_TEST_BEGIN .+ family=cmux expected_gate_skip=optional-binary$' "$out" \
    || fail "BEGIN must record the declared optional-binary skip class"
  grep -Eq '^FM_TEST_END .+ exit=0 duration_ms=[0-9]+ gate_skip=true$' "$out" \
    || fail "declared gate skip must remain successful: $(grep '^FM_TEST_END' "$out")"
  grep -q 'FM_TEST_SUMMARY ran=1 failed=0 skipped_gate=1' "$out" \
    || fail "summary must retain a successful declared gate skip: $(grep FM_TEST_SUMMARY "$out")"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["scripts"][0]["family"] == "cmux"
assert doc["scripts"][0]["expected_gate_skip"] == "optional-binary"
assert doc["scripts"][0]["gate_skip"] is True
assert doc["scripts"][0]["exit"] == 0
assert doc["summary"]["skipped_gate"] == 1
assert doc["summary"]["failed"] == 0
' "$json" || { rm -rf "$tmp"; fail "declared gate-skip JSON accounting is wrong"; }
  rm -rf "$tmp"
  pass "declared optional-binary gate skip stays successful"
}

test_fail_on_gate_skip_token() {
  local tmp skip_f out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-fail-skip.XXXXXX")
  skip_f="$tmp/skip.test.sh"
  out="$tmp/out.txt"
  cat >"$skip_f" <<'SH'
#!/usr/bin/env bash
echo "skip: herdr not found"
exit 0
SH
  chmod +x "$skip_f"
  set +e
  "$RUNNER" --fail-on-gate-skip 'herdr not found' "$skip_f" >"$out" 2>"$tmp/err.txt"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "fail-on-gate-skip must make herdr-not-found a hard failure"
  grep -q 'FM_TEST_SUMMARY ran=1 failed=1' "$out" \
    || fail "summary must report failed=1 under fail-on-gate-skip: $(grep FM_TEST_SUMMARY "$out")"
  grep -q 'required gate skip token' "$tmp/err.txt" \
    || fail "runner must log the required gate skip token"
  rm -rf "$tmp"
  pass "fail-on-gate-skip converts herdr-not-found into a hard failure"
}

test_exclude_family() {
  local listed
  listed=$("$RUNNER" --list --all --exclude-family real-herdr-gated)
  printf '%s\n' "$listed" | grep -Fq 'tests/fm-backend-herdr-smoke.test.sh' \
    && fail "exclude-family real-herdr-gated left a real-herdr script"
  printf '%s\n' "$listed" | grep -Fq 'tests/fm-lint.test.sh' \
    || fail "exclude-family must retain pure-contract-unit scripts"
  # Explicit family mode still works; exclude of a different family is a no-op.
  listed=$("$RUNNER" --list --family real-herdr-gated)
  printf '%s\n' "$listed" | grep -Fq 'tests/fm-backend-herdr-smoke.test.sh' \
    || fail "family real-herdr-gated must list smoke test"
  printf '%s\n' "$listed" | grep -Fq 'tests/fm-cockpit-herdr-e2e.test.sh' \
    || fail "family real-herdr-gated must list cockpit end-to-end test"
  pass "exclude-family drops the named primary family after selection"
}

test_portable_shard_union_and_coverage_guard() {
  local s1 s2 proven serial herdr all_count union_count overlap out first
  s1=$("$RUNNER" --list --lane portable-parallel-1)
  s2=$("$RUNNER" --list --lane portable-parallel-2)
  proven=$("$RUNNER" --list --proven-isolated)
  serial=$("$RUNNER" --list --lane portable-serial)
  herdr=$("$RUNNER" --list --family real-herdr-gated)
  [ -n "$s1" ] && [ -n "$s2" ] || fail "portable parallel shards must be non-empty"
  # Shards disjoint.
  overlap=$(comm -12 <(printf '%s\n' "$s1" | LC_ALL=C sort) <(printf '%s\n' "$s2" | LC_ALL=C sort) || true)
  [ -z "$overlap" ] || fail "portable parallel shards overlap: $overlap"
  # Union of shards equals proven-isolated.
  [ "$(printf '%s\n' "$s1" "$s2" | LC_ALL=C sort -u)" = \
    "$(printf '%s\n' "$proven" | LC_ALL=C sort -u)" ] \
    || fail "shard union must equal proven-isolated set"
  # No herdr in portable lanes.
  printf '%s\n' "$s1" "$s2" "$serial" | grep -Fq 'tests/fm-backend-herdr-smoke.test.sh' \
    && fail "portable lanes must not include real-herdr-gated smoke"
  printf '%s\n' "$herdr" | grep -Fq 'tests/fm-backend-herdr-smoke.test.sh' \
    || fail "herdr family must include smoke"
  printf '%s\n' "$s1" "$s2" "$serial" | grep -Fq 'tests/fm-cockpit-herdr-e2e.test.sh' \
    && fail "portable lanes must not include cockpit end-to-end test"
  printf '%s\n' "$herdr" | grep -Fq 'tests/fm-cockpit-herdr-e2e.test.sh' \
    || fail "herdr family must include cockpit end-to-end test"
  out=$("$RUNNER" --check-coverage)
  assert_contains "$out" "FM_TEST_COVERAGE ok" "coverage guard success marker"
  all_count=$("$RUNNER" --list --all | wc -l | tr -d ' ')
  union_count=$(printf '%s\n' "$s1" "$s2" "$serial" "$herdr" | LC_ALL=C sort -u | wc -l | tr -d ' ')
  [ "$union_count" = "$all_count" ] \
    || fail "union of lanes ($union_count) must equal --all ($all_count)"
  # No duplicates across the four partitions.
  [ "$(printf '%s\n' "$s1" "$s2" "$serial" "$herdr" | LC_ALL=C sort | uniq -d | wc -l | tr -d ' ')" = "0" ] \
    || fail "lanes must not duplicate scripts"
  # LPT order: first script of shard 1 is the longest proven script.
  first=$(printf '%s\n' "$s1" | head -n 1)
  [ "$first" = "tests/fm-x-mode.test.sh" ] \
    || fail "shard 1 must start with the longest proven script, got $first"
  pass "portable shard union, disjointness, and coverage guard hold"
}

# A disposable copy of the runner whose tests/ directory carries an empty stub
# for every script in the real inventory, so the coverage guard can be driven
# against healthy, incomplete, and fault-injected inventories offline.
init_coverage_fixture_repo() {
  local repo=$1 script
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  chmod +x "$repo/bin/fm-test-run.sh"
  while IFS= read -r script; do
    [ -n "$script" ] || continue
    : >"$repo/$script"
  done < <("$RUNNER" --list --all)
}

# A fixture isolation-proof producer that prints the embedded proven set and
# then exits with the given status.
write_coverage_proof_fixture() {
  local repo=$1 status=$2
  "$RUNNER" --list --proven-isolated >"$repo/proven.list"
  cat >"$repo/bin/fm-test-isolation-proof.sh" <<EOF
#!/usr/bin/env bash
[ "\${1:-}" = --list ] && cat "$repo/proven.list"
exit $status
EOF
  chmod +x "$repo/bin/fm-test-isolation-proof.sh"
}

test_coverage_guard_refuses_failed_comparisons_and_producers() {
  local tmp repo rc real_comm
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-covfail.XXXXXX")
  repo="$tmp/repo"
  init_coverage_fixture_repo "$repo"

  # The fixture is healthy before any fault is injected.
  write_coverage_proof_fixture "$repo" 0
  "$repo/bin/fm-test-run.sh" --check-coverage >"$tmp/out" 2>"$tmp/err" \
    || fail "healthy coverage fixture must pass: $(cat "$tmp/err")"
  grep -q '^FM_TEST_COVERAGE ok ' "$tmp/out" || fail "healthy coverage fixture printed no certificate"

  # A set difference that cannot complete leaves an empty stdout; that must
  # never read as an empty difference.
  real_comm=$(command -v comm)
  mkdir -p "$tmp/fakebin"
  cat >"$tmp/fakebin/comm" <<EOF
#!/usr/bin/env bash
case " \$* " in
  *" -23 "*|*" -13 "*) exit 1 ;;
esac
exec "$real_comm" "\$@"
EOF
  chmod +x "$tmp/fakebin/comm"
  set +e
  PATH="$tmp/fakebin:$PATH" "$repo/bin/fm-test-run.sh" --check-coverage >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a failed set difference must fail the coverage guard"
  grep -q 'FM_TEST_COVERAGE ok' "$tmp/out" \
    && fail "a failed set difference must not print a coverage certificate"

  # An inventory producer that printed its list but did not complete is not a
  # trustworthy inventory, even when its partial output happens to match.
  write_coverage_proof_fixture "$repo" 3
  set +e
  "$repo/bin/fm-test-run.sh" --check-coverage >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a failed inventory producer must fail the coverage guard"
  grep -q 'FM_TEST_COVERAGE ok' "$tmp/out" \
    && fail "a failed inventory producer must not print a coverage certificate"
  rm -rf "$tmp"
  pass "coverage guard refuses failed comparisons and failed inventory producers"
}

test_coverage_guard_results_hold_under_available_locales() {
  local tmp healthy incomplete loc out rc tested=0
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-covloc.XXXXXX")
  healthy="$tmp/healthy"
  incomplete="$tmp/incomplete"
  init_coverage_fixture_repo "$healthy"
  init_coverage_fixture_repo "$incomplete"
  # A proven-isolated script missing from the directory inventory leaves the
  # lane union larger than tests/*.test.sh.
  rm -f "$incomplete/tests/fm-brief.test.sh"
  while IFS= read -r loc; do
    [ -n "$loc" ] || continue
    tested=$((tested + 1))
    out=$(LC_ALL="$loc" LANG="$loc" "$healthy/bin/fm-test-run.sh" --check-coverage 2>"$tmp/err") \
      || fail "healthy coverage fixture must pass under LC_ALL=$loc: $(cat "$tmp/err")"
    assert_contains "$out" "FM_TEST_COVERAGE ok total=$("$RUNNER" --list --all | wc -l | tr -d ' ') " \
      "healthy coverage certificate under LC_ALL=$loc"
    set +e
    LC_ALL="$loc" LANG="$loc" "$incomplete/bin/fm-test-run.sh" --check-coverage >"$tmp/out" 2>"$tmp/err"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "incomplete inventory must fail under LC_ALL=$loc"
    grep -q 'FM_TEST_COVERAGE ok' "$tmp/out" \
      && fail "incomplete inventory must not certify under LC_ALL=$loc"
    grep -Fq 'tests/fm-brief.test.sh' "$tmp/err" \
      || fail "incomplete inventory refusal must name the missing script under LC_ALL=$loc: $(cat "$tmp/err")"
  done < <(
    {
      printf '%s\n' C
      locale -a 2>/dev/null | grep -Ei '^(C\.utf-?8|en_US\.utf-?8|de_DE\.utf-?8|POSIX)$' || true
    } | awk '!seen[$0]++'
  )
  [ "$tested" -gt 0 ] || fail "no locale was exercised"
  rm -rf "$tmp"
  pass "coverage guard keeps healthy and incomplete results under $tested available locales"
}

test_real_cockpit_e2e_is_owned_by_required_herdr_lane() {
  local portable herdr
  portable=$(
    {
      "$RUNNER" --list --lane portable-parallel-1
      "$RUNNER" --list --lane portable-parallel-2
      "$RUNNER" --list --lane portable-serial
    } | LC_ALL=C sort -u
  )
  herdr=$("$RUNNER" --list --lane real-herdr-gated)
  printf '%s\n' "$portable" | grep -Fxq 'tests/fm-cockpit-herdr-e2e.test.sh' \
    && fail "real cockpit end-to-end test must not run in a portable lane that can skip Herdr"
  printf '%s\n' "$herdr" | grep -Fxq 'tests/fm-cockpit-herdr-e2e.test.sh' \
    || fail "required Herdr lane does not own the real cockpit end-to-end test"
  pass "required Herdr lane exclusively owns the real cockpit end-to-end test"
}

test_portable_serial_shards_partition_the_serial_lane() {
  local lanes count serial shard listed union dups shard_lane total cap
  lanes=$("$RUNNER" --list-lanes)
  count=$(printf '%s\n' "$lanes" | grep -c '^portable-serial-[0-9]*of[0-9]*$')
  [ "$count" -ge 2 ] || fail "expected at least two portable serial shard lanes, got $count"
  printf '%s\n' "$lanes" | grep -q "^portable-serial-1of${count}\$" \
    || fail "shard lane names must carry the shard count ${count}: $lanes"

  serial=$("$RUNNER" --list --lane portable-serial | LC_ALL=C sort)
  union=""
  shard=1
  while [ "$shard" -le "$count" ]; do
    shard_lane="portable-serial-${shard}of${count}"
    listed=$("$RUNNER" --list --lane "$shard_lane")
    [ -n "$listed" ] || fail "$shard_lane selected no tests"
    union=$(printf '%s\n%s' "$union" "$listed")
    shard=$((shard + 1))
  done
  union=$(printf '%s\n' "$union" | grep -v '^$' || true)

  dups=$(printf '%s\n' "$union" | LC_ALL=C sort | uniq -d || true)
  [ -z "$dups" ] || fail "portable serial shards run the same script twice: $dups"
  [ "$(printf '%s\n' "$union" | LC_ALL=C sort)" = "$serial" ] \
    || fail "portable serial shards must exactly cover the portable serial lane"

  # Every shard carries a real share of the lane, so no degenerate partition
  # leaves one runner doing nearly all of the work the split exists to spread.
  total=$(printf '%s\n' "$serial" | wc -l | tr -d ' ')
  cap=$((total * 6 / 10))
  shard=1
  while [ "$shard" -le "$count" ]; do
    listed=$("$RUNNER" --list --lane "portable-serial-${shard}of${count}" | wc -l | tr -d ' ')
    [ "$listed" -ge 2 ] \
      || fail "portable-serial-${shard}of${count} holds only $listed script(s)"
    [ "$listed" -le "$cap" ] \
      || fail "portable-serial-${shard}of${count} holds $listed of $total scripts"
    shard=$((shard + 1))
  done

  # Assignment is deterministic across invocations.
  [ "$("$RUNNER" --list --lane "portable-serial-1of${count}")" = \
    "$("$RUNNER" --list --lane "portable-serial-1of${count}")" ] \
    || fail "portable serial shard membership must be deterministic"
  pass "portable serial shards are a deterministic disjoint cover of the serial lane"
}

test_portable_serial_shard_lane_refusals() {
  local tmp count rc other
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-shard-lane.XXXXXX")
  count=$("$RUNNER" --list-lanes | grep -c '^portable-serial-[0-9]*of[0-9]*$')
  other=$((count + 1))

  # A lane built for a different shard count must refuse rather than run a
  # partial suite: this is what keeps a CI matrix from silently dropping tests.
  set +e
  "$RUNNER" --list --lane "portable-serial-1of${other}" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "mismatched shard count must refuse (exit 2), got $rc"
  [ ! -s "$tmp/out" ] || fail "mismatched shard count must not list tests"
  grep -Fq "configured for $count" "$tmp/err" \
    || fail "mismatch refusal must name the configured count: $(cat "$tmp/err")"

  set +e
  "$RUNNER" --list --lane "portable-serial-$((count + 1))of${count}" >"$tmp/out2" 2>"$tmp/err2"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "out-of-range shard index must refuse (exit 2), got $rc"
  grep -Fq "outside 1..$count" "$tmp/err2" \
    || fail "range refusal message missing: $(cat "$tmp/err2")"

  set +e
  "$RUNNER" --list --lane portable-serial-1 >"$tmp/out3" 2>"$tmp/err3"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "shard lane without a count must refuse (exit 2), got $rc"
  rm -rf "$tmp"
  pass "portable serial shard lanes refuse mismatched, out-of-range, and countless names"
}

test_jobs_requires_proven_isolated() {
  local tmp rc shard_lane
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-jobs.XXXXXX")
  set +e
  "$RUNNER" --jobs 2 --lane portable-serial >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "--jobs with portable-serial must refuse (exit 2), got $rc"
  grep -Fq 'not in the proven-isolated set' "$tmp/err" \
    || fail "--jobs refusal message missing: $(cat "$tmp/err")"
  set +e
  "$RUNNER" --jobs 2 tests/fm-watcher-lock.test.sh >"$tmp/out2" 2>"$tmp/err2"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "--jobs on watcher-lock must refuse, got $rc"
  # Sharding across runners never relaxes the serial rule inside one shard.
  shard_lane=$("$RUNNER" --list-lanes | grep -m1 '^portable-serial-[0-9]*of[0-9]*$')
  set +e
  "$RUNNER" --jobs 2 --lane "$shard_lane" >"$tmp/out3" 2>"$tmp/err3"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "--jobs with a portable serial shard must refuse, got $rc"
  grep -Fq 'not in the proven-isolated set' "$tmp/err3" \
    || fail "shard --jobs refusal message missing: $(cat "$tmp/err3")"
  rm -rf "$tmp"
  pass "--jobs refuses non-proven / stateful selections"
}

test_jobs_parallel_scheduler_and_failure_propagation() {
  local tmp repo runner evidence fake_bin a b c d rc begin_n end_n
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-jobs-sched.XXXXXX")
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  evidence="$tmp/evidence"
  fake_bin="$tmp/fake-bin"
  a=tests/fm-brief.test.sh
  b=tests/fm-composer-lib.test.sh
  c=tests/fm-lint.test.sh
  d=tests/fm-supervision-instructions.test.sh
  mkdir -p "$repo/bin" "$repo/tests" "$evidence" "$fake_bin"
  cp "$RUNNER" "$runner"
  cat >"$fake_bin/stat" <<'SH'
#!/usr/bin/env bash
if [ "$1" = "-c" ] && [ "$2" = "%a" ]; then
  printf '700\n'
  exit 0
fi
if [ "$1" = "-f" ] && [ "$2" = "%Lp" ]; then
  printf '  File: "%s"\n    ID: fake Namelen: 255 Type: ext2/ext3\n700\n' "$3"
  exit 0
fi
exit 1
SH
  # The slow fixture blocks on the replacement fixture's own signal rather than
  # a wall-clock sleep, so a loaded machine cannot let it finish first and turn
  # a correct scheduler into a failure. The bounded deadline is only there so a
  # scheduler that really does wait for the oldest worker still reports instead
  # of hanging.
  cat >"$repo/$a" <<'SH'
#!/usr/bin/env bash
if [ -n "${SCHED_WAIT_FOR_REPLACEMENT:-}" ]; then
  waited=0
  while [ ! -e "$SCHED_EVIDENCE/replacement-started" ] && [ "$waited" -lt 600 ]; do
    sleep 0.05
    waited=$((waited + 1))
  done
fi
touch "$SCHED_EVIDENCE/slow-done"
echo "ok - slow fixture"
SH
  cat >"$repo/$b" <<'SH'
#!/usr/bin/env bash
echo "ok - fast fixture"
SH
  cat >"$repo/$c" <<'SH'
#!/usr/bin/env bash
# Read the evidence before releasing the slow fixture, so the release can never
# race ahead of the check it is being used to make.
if [ -e "$SCHED_EVIDENCE/slow-done" ]; then
  touch "$SCHED_EVIDENCE/replacement-started"
  echo "not ok - scheduler waited for oldest worker"
  exit 1
fi
touch "$SCHED_EVIDENCE/replacement-started"
echo "ok - replacement fixture started before slow fixture finished"
SH
  chmod +x "$runner" "$repo/$a" "$repo/$b" "$repo/$c" "$fake_bin/stat"
  set +e
  PATH="$fake_bin:$PATH" SCHED_EVIDENCE="$evidence" SCHED_WAIT_FOR_REPLACEMENT=1 \
    "$runner" --jobs 2 --json "$tmp/timing.json" \
    "$a" "$b" "$c" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || { cat "$tmp/out" "$tmp/err"; rm -rf "$tmp"; fail "jobs=2 must refill the first completed slot"; }
  begin_n=$(grep -c '^FM_TEST_BEGIN ' "$tmp/out" || true)
  end_n=$(grep -c '^FM_TEST_END ' "$tmp/out" || true)
  [ "$begin_n" -eq 3 ] || fail "expected 3 BEGIN markers, got $begin_n"
  [ "$end_n" -eq 3 ] || fail "expected 3 END markers, got $end_n"
  grep -q 'FM_TEST_SUMMARY ran=3 failed=0' "$tmp/out" \
    || fail "summary missing for jobs run: $(grep FM_TEST_SUMMARY "$tmp/out")"
  python3 -c '
import json,sys
doc=json.load(open(sys.argv[1]))
assert doc["summary"]["total"]==3
assert doc["summary"]["failed"]==0
assert "jobs=2" in doc["selection"]
' "$tmp/timing.json" || { rm -rf "$tmp"; fail "jobs JSON artifact wrong"; }

  # Non-proven path is refused before any worker starts (no race masking).
  cat >"$tmp/fail.test.sh" <<'SH'
#!/usr/bin/env bash
echo "not ok - deliberate fail"
exit 1
SH
  chmod +x "$tmp/fail.test.sh"
  set +e
  "$runner" --jobs 2 "$a" "$tmp/fail.test.sh" >"$tmp/out3" 2>"$tmp/err3"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "jobs with non-proven fail fixture must refuse before run, got $rc"

  # Parallel failure propagation stays inside the private runner fixture.
  cat >"$repo/$b" <<'SH'
#!/usr/bin/env bash
echo "not ok - deliberate proven-set fail"
exit 1
SH
  chmod +x "$repo/$b"
  set +e
  SCHED_EVIDENCE="$evidence" "$runner" --jobs 2 "$a" "$b" >"$tmp/out4" 2>"$tmp/err4"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || { rm -rf "$tmp"; fail "jobs aggregate must be non-zero when a proven worker fails"; }
  grep -q 'FM_TEST_SUMMARY ran=2 failed=1' "$tmp/out4" \
    || { rm -rf "$tmp"; fail "jobs failure summary wrong: $(grep FM_TEST_SUMMARY "$tmp/out4")"; }

  cat >"$repo/$d" <<'SH'
#!/usr/bin/env bash
echo "skip: herdr not found" >&2
exit 0
SH
  chmod +x "$repo/$d"
  set +e
  "$runner" --jobs 2 --fail-on-gate-skip 'herdr not found' "$d" >"$tmp/out5" 2>"$tmp/err5"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || { rm -rf "$tmp"; fail "parallel stderr gate skip must hard-fail"; }
  grep -q 'FM_TEST_SUMMARY ran=1 failed=1' "$tmp/out5" \
    || { rm -rf "$tmp"; fail "parallel stderr hard-fail summary wrong: $(grep FM_TEST_SUMMARY "$tmp/out5")"; }

  set +e
  "$runner" --jobs 2 "$d" >"$tmp/out6" 2>"$tmp/err6"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] \
    || { rm -rf "$tmp"; fail "parallel undeclared gate skip must fail"; }
  grep -Eq '^FM_TEST_END .+ exit=1 duration_ms=[0-9]+ gate_skip=true$' "$tmp/out6" \
    || { rm -rf "$tmp"; fail "parallel stderr gate skip was not recorded"; }
  grep -q 'FM_TEST_SUMMARY ran=1 failed=1 skipped_gate=1' "$tmp/out6" \
    || { rm -rf "$tmp"; fail "parallel stderr skip summary wrong: $(grep FM_TEST_SUMMARY "$tmp/out6")"; }
  grep -Fq 'undeclared gate skip' "$tmp/err6" \
    || { rm -rf "$tmp"; fail "parallel undeclared gate skip explanation missing"; }

  rm -rf "$tmp"
  pass "jobs scheduler runs proven scripts; failure propagates; non-proven refused"
}

test_herdr_ci_family_run_has_a_step_timeout() {
  # The required Herdr lane's hang tripwire is the family-run *step* bound, not
  # the 75-minute job cap. The checker parses YAML structure so nested keys
  # cannot masquerade as the named step contract.
  "$ROOT/bin/fm-herdr-ci-timeout-check.mjs" "$ROOT/.github/workflows/ci.yml" \
    || fail "could not verify tests-herdr timeouts from ci.yml"
  pass "Herdr CI family-run step times out at 20 min under a 75 min job backstop"
}

test_herdr_ci_nested_with_name_is_not_a_step() {
  local tmp workflow out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-herdr-timeout.XXXXXX")
  workflow="$tmp/ci.yml"
  out="$tmp/out"
  cat > "$workflow" <<'YAML'
jobs:
  tests-herdr:
    timeout-minutes: 75
    steps:
      - uses: actions/upload-artifact@v4
        with:
          name: Run real-Herdr family (serial, required)
          timeout-minutes: 20
YAML
  set +e
  "$ROOT/bin/fm-herdr-ci-timeout-check.mjs" "$workflow" >"$out" 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] \
    || { rm -rf "$tmp"; fail "nested with.name must not satisfy the family-run step contract"; }
  grep -Fq 'missing step named Run real-Herdr family (serial, required)' "$out" \
    || { rm -rf "$tmp"; fail "nested with.name refusal was not explicit: $(cat "$out")"; }
  rm -rf "$tmp"
  pass "nested with.name cannot masquerade as the Herdr family-run step"
}

test_aggregate_json() {
  local tmp a b
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-aggjson.XXXXXX")
  cat >"$tmp/a.json" <<'JSON'
{
  "run_id": "a",
  "selection": "lane=portable-parallel-1",
  "started_at": "2026-07-22T00:00:00Z",
  "finished_at": "2026-07-22T00:01:00Z",
  "summary": {"total": 1, "failed": 0, "skipped_gate": 0, "duration_ms": 1000},
  "scripts": [{"path": "tests/a.test.sh", "family": "pure-contract-unit", "duration_ms": 1000, "exit": 0, "gate_skip": false}]
}
JSON
  cat >"$tmp/b.json" <<'JSON'
{
  "run_id": "b",
  "selection": "lane=portable-serial",
  "started_at": "2026-07-22T00:00:00Z",
  "finished_at": "2026-07-22T00:02:00Z",
  "summary": {"total": 2, "failed": 1, "skipped_gate": 0, "duration_ms": 2000},
  "scripts": [
    {"path": "tests/b.test.sh", "family": "afk", "duration_ms": 1500, "exit": 1, "gate_skip": false},
    {"path": "tests/c.test.sh", "family": "afk", "duration_ms": 500, "exit": 0, "gate_skip": false}
  ]
}
JSON
  out=$("$RUNNER" --aggregate-json "$tmp/out.json" "$tmp/a.json" "$tmp/b.json")
  assert_contains "$out" "FM_TEST_AGGREGATE lanes=2 total=3 failed=1" "aggregate summary line"
  python3 -c '
import json,sys
doc=json.load(open(sys.argv[1]))
assert doc["kind"]=="aggregate"
assert doc["summary"]["lanes"]==2
assert doc["summary"]["total"]==3
assert doc["summary"]["failed"]==1
assert doc["summary"]["critical_path_duration_ms"]==2000
assert len(doc["scripts"])==3
' "$tmp/out.json" || { rm -rf "$tmp"; fail "aggregate JSON shape wrong"; }
  rm -rf "$tmp"
  pass "aggregate-json merges lane timing artifacts"
}

test_aggregate_refuses_a_lane_that_ran_nothing() {
  local tmp rc err
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-aggempty.XXXXXX")
  cat >"$tmp/ran.json" <<'JSON'
{
  "run_id": "ran",
  "selection": "lane=portable-parallel-1",
  "started_at": "2026-07-22T00:00:00Z",
  "finished_at": "2026-07-22T00:01:00Z",
  "summary": {"total": 1, "failed": 0, "skipped_gate": 0, "duration_ms": 1000},
  "scripts": [{"path": "tests/a.test.sh", "family": "pure-contract-unit", "duration_ms": 1000, "exit": 0, "gate_skip": false}]
}
JSON
  # A refused lane still uploads its deterministic empty artifact; summing it
  # would report "0 failed" for a lane that executed no test.
  cat >"$tmp/empty.json" <<'JSON'
{
  "run_id": "empty",
  "selection": "lane=portable-serial",
  "started_at": "2026-07-22T00:00:00Z",
  "finished_at": "2026-07-22T00:00:00Z",
  "summary": {"total": 0, "failed": 0, "skipped_gate": 0, "duration_ms": 0},
  "scripts": []
}
JSON
  set +e
  "$RUNNER" --aggregate-json "$tmp/out.json" "$tmp/ran.json" "$tmp/empty.json" \
    >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] \
    || { rm -rf "$tmp"; fail "aggregating a lane that ran nothing must exit 2, got $rc"; }
  err=$(cat "$tmp/err")
  assert_contains "$err" "$tmp/empty.json" "aggregate refusal names the offending input"
  assert_contains "$err" "executed no test" "aggregate refusal says the lane executed no test"
  assert_contains "$err" "Rerun that lane" "aggregate refusal remediates by rerunning the lane"
  # Dropping the artifact is the laundering this refusal exists to prevent.
  printf '%s' "$err" | grep -Eqi 'drop|omit|remove|exclude' \
    && { rm -rf "$tmp"; fail "aggregate refusal must not offer hiding the lane: $err"; }
  grep -q '^FM_TEST_AGGREGATE ' "$tmp/out" \
    && { rm -rf "$tmp"; fail "refused aggregate must not print a combined summary"; }
  [ ! -e "$tmp/out.json" ] \
    || { rm -rf "$tmp"; fail "refused aggregate must not write a combined artifact"; }
  rm -rf "$tmp"
  pass "aggregate refuses a lane artifact whose summary.total is 0"
}

# Emit a minimal one-script lane timing artifact so aggregate-set assertions can
# be exercised without running a real lane.
write_lane_timing_fixture() {
  cat >"$1" <<JSON
{
  "run_id": "$2",
  "selection": "$2",
  "started_at": "2026-09-06T00:00:00Z",
  "finished_at": "2026-09-06T00:00:01Z",
  "summary": {"total": 1, "failed": 0, "skipped_gate": 0, "duration_ms": 1000},
  "scripts": [{"path": "tests/a.test.sh", "family": "pure-contract-unit", "duration_ms": 1000, "exit": 0, "gate_skip": false}]
}
JSON
}

test_ci_timing_artifact_inventory_tracks_the_lane_set() {
  local listed lanes name expected_serial got_serial i
  listed=$("$RUNNER" --list-ci-timing-artifacts) \
    || fail "--list-ci-timing-artifacts must print the CI timing artifact inventory"
  [ -n "$listed" ] || fail "--list-ci-timing-artifacts printed nothing"
  [ "$(printf '%s\n' "$listed" | sort | uniq | wc -l | tr -d ' ')" = \
    "$(printf '%s\n' "$listed" | wc -l | tr -d ' ')" ] \
    || fail "--list-ci-timing-artifacts must not repeat an artifact: $listed"
  while IFS= read -r name; do
    case "$name" in
      fm-test-timing-*.json) ;;
      *) fail "not a lane timing artifact basename: $name" ;;
    esac
  done <<EOF
$listed
EOF
  lanes=$("$RUNNER" --list-lanes)
  # The unsharded convenience lane has no CI job, so it must not be required.
  printf '%s\n' "$listed" | grep -Fxq 'fm-test-timing-portable-serial.json' \
    && fail "the unsharded portable-serial lane is not a CI job and must not be required"
  # One required artifact per CI lane job: both parallel shards, every serial
  # shard this runner configures, and the required Herdr lane.
  printf '%s\n' "$listed" | grep -Fxq 'fm-test-timing-portable-parallel-1.json' \
    || fail "portable parallel shard 1 is not required by the aggregate"
  printf '%s\n' "$listed" | grep -Fxq 'fm-test-timing-portable-parallel-2.json' \
    || fail "portable parallel shard 2 is not required by the aggregate"
  printf '%s\n' "$listed" | grep -Fxq 'fm-test-timing-herdr.json' \
    || fail "the required Herdr lane is not required by the aggregate"
  expected_serial=$(printf '%s\n' "$lanes" | grep -c '^portable-serial-[0-9]*of[0-9]*$')
  got_serial=$(printf '%s\n' "$listed" | grep -c '^fm-test-timing-portable-serial-[0-9]*\.json$')
  [ "$expected_serial" -gt 0 ] || fail "--list-lanes advertises no portable serial shards"
  [ "$got_serial" -eq "$expected_serial" ] \
    || fail "aggregate requires $got_serial serial shard artifacts but $expected_serial shard lanes exist"
  i=1
  while [ "$i" -le "$expected_serial" ]; do
    printf '%s\n' "$listed" | grep -Fxq "fm-test-timing-portable-serial-$i.json" \
      || fail "serial shard $i has a CI lane but no required timing artifact"
    i=$((i + 1))
  done
  pass "CI timing artifact inventory names one artifact per CI lane job"
}

test_aggregate_require_ci_lanes_refuses_an_incomplete_set() {
  local tmp listed name first rc err out count
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-agglanes.XXXXXX")
  listed=$("$RUNNER" --list-ci-timing-artifacts) \
    || { rm -rf "$tmp"; fail "--list-ci-timing-artifacts must print the CI timing artifact inventory"; }
  [ -n "$listed" ] || { rm -rf "$tmp"; fail "--list-ci-timing-artifacts printed nothing"; }
  mkdir -p "$tmp/all"
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    write_lane_timing_fixture "$tmp/all/$name" "${name%.json}"
  done <<EOF
$listed
EOF
  first=$(printf '%s\n' "$listed" | head -1)

  # Zero downloaded lanes is the case that used to short-circuit as success:
  # an aggregation that consumed nothing must never report a green summary.
  set +e
  "$RUNNER" --aggregate-json "$tmp/none.json" --require-ci-lanes >"$tmp/out0" 2>"$tmp/err0"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] \
    || { rm -rf "$tmp"; fail "aggregating zero CI lanes must fail, got $rc"; }
  err=$(cat "$tmp/err0")
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    assert_contains "$err" "$name" "zero-lane refusal names every missing lane artifact"
  done <<EOF
$listed
EOF
  [ ! -e "$tmp/none.json" ] \
    || { rm -rf "$tmp"; fail "a refused aggregate must not write a combined artifact"; }

  # A partially-missing set is the failure a bare zero-input check cannot see.
  mkdir -p "$tmp/partial"
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    [ "$name" = "$first" ] && continue
    cp "$tmp/all/$name" "$tmp/partial/$name"
  done <<EOF
$listed
EOF
  set +e
  "$RUNNER" --aggregate-json "$tmp/partial.json" --require-ci-lanes "$tmp"/partial/*.json \
    >"$tmp/out1" 2>"$tmp/err1"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] \
    || { rm -rf "$tmp"; fail "aggregating an incomplete CI lane set must fail, got $rc"; }
  err=$(cat "$tmp/err1")
  assert_contains "$err" "$first" "incomplete-set refusal names the missing lane artifact"
  grep -q '^FM_TEST_AGGREGATE ' "$tmp/out1" \
    && { rm -rf "$tmp"; fail "a refused aggregate must not print a combined summary"; }
  [ ! -e "$tmp/partial.json" ] \
    || { rm -rf "$tmp"; fail "a refused aggregate must not write a combined artifact"; }

  # A lane artifact this runner does not know about means the workflow and the
  # composition owner disagree; aggregating it would hide that drift.
  cp "$tmp/all/$first" "$tmp/all/fm-test-timing-not-a-lane.json"
  set +e
  "$RUNNER" --aggregate-json "$tmp/extra.json" --require-ci-lanes "$tmp"/all/*.json \
    >"$tmp/out2" 2>"$tmp/err2"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] \
    || { rm -rf "$tmp"; fail "aggregating an unrecognized lane artifact must fail, got $rc"; }
  assert_contains "$(cat "$tmp/err2")" "fm-test-timing-not-a-lane.json" \
    "unexpected-artifact refusal names the artifact it does not recognize"
  rm -f "$tmp/all/fm-test-timing-not-a-lane.json"

  # The complete set still aggregates, so the guard adds a refusal rather than
  # blocking the healthy path.
  out=$("$RUNNER" --aggregate-json "$tmp/full.json" --require-ci-lanes "$tmp"/all/*.json) \
    || { rm -rf "$tmp"; fail "the complete CI lane set must still aggregate"; }
  count=$(printf '%s\n' "$listed" | grep -c .)
  assert_contains "$out" "FM_TEST_AGGREGATE lanes=$count " "complete aggregate covers every CI lane"
  [ -f "$tmp/full.json" ] \
    || { rm -rf "$tmp"; fail "the complete CI lane set must write a combined artifact"; }
  rm -rf "$tmp"
  pass "aggregate refuses a CI lane set that is empty, incomplete, or unrecognized"
}

test_aggregate_require_ci_lanes_reports_a_renamed_lane_once() {
  local tmp listed name first renamed rc err refusals
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-aggrename.XXXXXX")
  listed=$("$RUNNER" --list-ci-timing-artifacts) \
    || { rm -rf "$tmp"; fail "--list-ci-timing-artifacts must print the CI timing artifact inventory"; }
  [ -n "$listed" ] || { rm -rf "$tmp"; fail "--list-ci-timing-artifacts printed nothing"; }
  mkdir -p "$tmp/renamed"
  first=$(printf '%s\n' "$listed" | head -1)
  renamed="${first%.json}-renamed.json"
  # Renaming a lane artifact on one side only is the likeliest real drift: it
  # makes one artifact missing and one unrecognized at the same time. Reporting
  # the missing name alone advises a rerun that can never fix a rename, so the
  # single refusal must name both halves.
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if [ "$name" = "$first" ]; then
      write_lane_timing_fixture "$tmp/renamed/$renamed" "${renamed%.json}"
    else
      write_lane_timing_fixture "$tmp/renamed/$name" "${name%.json}"
    fi
  done <<EOF
$listed
EOF
  set +e
  "$RUNNER" --aggregate-json "$tmp/renamed.json" --require-ci-lanes "$tmp"/renamed/*.json \
    >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] \
    || { rm -rf "$tmp"; fail "aggregating a renamed CI lane artifact must fail, got $rc"; }
  err=$(cat "$tmp/err")
  assert_contains "$err" "$first" "renamed-lane refusal names the missing lane artifact"
  assert_contains "$err" "$renamed" "renamed-lane refusal names the unrecognized artifact"
  refusals=$(printf '%s\n' "$err" | grep -c -- '--require-ci-lanes refused' || true)
  [ "$refusals" = "1" ] \
    || { rm -rf "$tmp"; fail "a renamed lane must produce one combined refusal, got $refusals"; }
  grep -q '^FM_TEST_AGGREGATE ' "$tmp/out" \
    && { rm -rf "$tmp"; fail "a refused aggregate must not print a combined summary"; }
  [ ! -e "$tmp/renamed.json" ] \
    || { rm -rf "$tmp"; fail "a refused aggregate must not write a combined artifact"; }
  rm -rf "$tmp"
  pass "aggregate reports a renamed CI lane as missing and unrecognized in one refusal"
}

test_aggregate_require_ci_lanes_refuses_a_repeated_lane_artifact() {
  local tmp listed name first rc err
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-aggdup.XXXXXX")
  listed=$("$RUNNER" --list-ci-timing-artifacts) \
    || { rm -rf "$tmp"; fail "--list-ci-timing-artifacts must print the CI timing artifact inventory"; }
  mkdir -p "$tmp/dup/nested"
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    write_lane_timing_fixture "$tmp/dup/$name" "${name%.json}"
  done <<EOF
$listed
EOF
  first=$(printf '%s\n' "$listed" | head -1)
  # The same lane reachable at two depths is what a recursive artifact search
  # can hand over. Collapsing it would satisfy the set check while its totals
  # were counted twice, so the duplicate must be refused, not normalized away.
  cp "$tmp/dup/$first" "$tmp/dup/nested/$first"
  set +e
  "$RUNNER" --aggregate-json "$tmp/dup.json" --require-ci-lanes \
    "$tmp"/dup/*.json "$tmp"/dup/nested/*.json >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] \
    || { rm -rf "$tmp"; fail "aggregating the same lane artifact twice must fail, got $rc"; }
  err=$(cat "$tmp/err")
  assert_contains "$err" "$first" "duplicate refusal names the repeated lane artifact"
  grep -q '^FM_TEST_AGGREGATE ' "$tmp/out" \
    && { rm -rf "$tmp"; fail "a refused aggregate must not print a combined summary"; }
  [ ! -e "$tmp/dup.json" ] \
    || { rm -rf "$tmp"; fail "a refused aggregate must not write a combined artifact"; }
  rm -rf "$tmp"
  pass "aggregate refuses the same CI lane artifact supplied more than once"
}

test_list_all_exact_suite_coverage
test_family_selection
test_optional_gate_family_declarations
test_single_script_selection
test_changed_file_selection_is_conservative
test_changed_dependency_selection_and_unmapped_failure
test_changed_helper_selects_its_direct_regressions
test_no_selector_refuses_and_runs_nothing
test_empty_selection_is_an_error
test_exclusion_emptied_selection_is_an_error
test_timing_markers_and_json
test_scripts_receive_dedicated_eof_instead_of_runner_stdin
test_aggregate_exit_behavior
test_undeclared_gate_skip_fails
test_declared_gate_skip_stays_successful
test_fail_on_gate_skip_token
test_exclude_family
test_portable_shard_union_and_coverage_guard
test_coverage_guard_refuses_failed_comparisons_and_producers
test_coverage_guard_results_hold_under_available_locales
test_real_cockpit_e2e_is_owned_by_required_herdr_lane
test_portable_serial_shards_partition_the_serial_lane
test_portable_serial_shard_lane_refusals
test_jobs_requires_proven_isolated
test_jobs_parallel_scheduler_and_failure_propagation
test_herdr_ci_family_run_has_a_step_timeout
test_herdr_ci_nested_with_name_is_not_a_step
test_aggregate_json
test_aggregate_refuses_a_lane_that_ran_nothing
test_ci_timing_artifact_inventory_tracks_the_lane_set
test_aggregate_require_ci_lanes_refuses_an_incomplete_set
test_aggregate_require_ci_lanes_reports_a_renamed_lane_once
test_aggregate_require_ci_lanes_refuses_a_repeated_lane_artifact

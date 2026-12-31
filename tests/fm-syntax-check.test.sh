#!/usr/bin/env bash
# Behavior tests for bin/fm-syntax-check.sh - the cheap parse-only precheck for
# tracked Node (.mjs/.cjs/.js) and Python (.py) files - and for the suite-mode
# stage in bin/fm-test-run.sh that runs it before any behavior test starts.
#
# Every case builds a throwaway git repository holding a copy of the checker,
# so fixtures never touch this tree, except the one case that proves this
# healthy tree passes.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHECKER="$ROOT/bin/fm-syntax-check.sh"
assert_present "$CHECKER" "bin/fm-syntax-check.sh is missing"
[ -x "$CHECKER" ] || fail "bin/fm-syntax-check.sh must be executable"

TMP_ROOT=$(fm_test_tmproot fm-syntax-check) || fail "could not create temp root"

# new_fixture <name>: print the path of a fresh git repository carrying a copy
# of the checker under bin/.
new_fixture() {
  local dir="$TMP_ROOT/$1"
  fm_git_init_commit "$dir" >/dev/null
  mkdir -p "$dir/bin"
  cp "$CHECKER" "$dir/bin/fm-syntax-check.sh"
  printf '%s\n' "$dir"
}

# track <repo> <path>...: stage paths so they count as tracked.
track() {
  local repo=$1
  shift
  git -C "$repo" add -- "$@"
}

# run_checker <repo>: run the fixture's checker, capturing combined output in
# OUT and the exit status in RC.
run_checker() {
  set +e
  OUT=$("$1/bin/fm-syntax-check.sh" 2>&1)
  RC=$?
  set -e
}

test_healthy_fixture_passes_without_executing() {
  local repo
  repo=$(new_fixture healthy)
  mkdir -p "$repo/esm" "$repo/py"
  printf '{ "type": "module" }\n' >"$repo/esm/package.json"
  # Each valid file would leave a marker if parsing ever executed it.
  cat >"$repo/top.mjs" <<'JS'
import { writeFileSync } from "node:fs";
writeFileSync(new URL("./ran-mjs", import.meta.url), "x");
export const value = 1;
JS
  cat >"$repo/esm/plugin.js" <<'JS'
import { writeFileSync } from "node:fs";
writeFileSync(new URL("../ran-esm-js", import.meta.url), "x");
export default async function plugin() { return await Promise.resolve(1); }
JS
  cat >"$repo/legacy.js" <<'JS'
#!/usr/bin/env node
require("fs").writeFileSync(__dirname + "/ran-cjs-js", "x");
if (process.argv.length > 99) return;
module.exports = 1;
JS
  cat >"$repo/tool.cjs" <<'JS'
require("fs").writeFileSync(__dirname + "/ran-cjs", "x");
JS
  cat >"$repo/py/helper.py" <<'PY'
import pathlib
pathlib.Path(__file__).with_name("ran-py").write_text("x")
def f():
    return 1
PY
  track "$repo" top.mjs esm/package.json esm/plugin.js legacy.js tool.cjs py/helper.py

  run_checker "$repo"
  expect_code 0 "$RC" "healthy fixture must pass: $OUT"
  assert_contains "$OUT" "node=4 python=1" "checker must report every checked file"
  for marker in ran-mjs ran-esm-js ran-cjs-js ran-cjs py/ran-py; do
    assert_absent "$repo/$marker" "parsing must not execute application code ($marker)"
  done
  assert_absent "$repo/py/__pycache__" "Python parsing must not write a bytecode cache"
  pass "healthy fixture passes and parsing executes nothing"
}

test_node_module_error_reports_file_line() {
  local repo
  repo=$(new_fixture bad-mjs)
  printf 'export const a = 1;\nconst b = ;\n' >"$repo/bad.mjs"
  track "$repo" bad.mjs
  run_checker "$repo"
  expect_code 1 "$RC" "a broken .mjs must fail"
  assert_contains "$OUT" "bad.mjs:2: SyntaxError: Unexpected token ';'" \
    "a broken .mjs must be reported as file:line"
  pass "broken .mjs fails with file:line"
}

test_esm_js_error_is_not_masked_by_module_detection() {
  # Plain `node --check` exits 0 on this file on Node 22 because module-syntax
  # detection swallows the module-goal parse error.
  local repo
  repo=$(new_fixture bad-esm-js)
  mkdir -p "$repo/plugins"
  printf '{ "private": true, "type": "module" }\n' >"$repo/plugins/package.json"
  printf 'import { x } from "node:fs";\n\nconst b = ;\n' >"$repo/plugins/bad.js"
  track "$repo" plugins/package.json plugins/bad.js
  run_checker "$repo"
  expect_code 1 "$RC" "a broken ESM .js must fail"
  assert_contains "$OUT" "plugins/bad.js:3: SyntaxError:" \
    "a broken ESM .js must be reported as file:line"
  pass "broken ESM .js under a module package fails with file:line"
}

test_undeclared_js_error_reports_file_line() {
  local repo
  repo=$(new_fixture bad-plain-js)
  printf 'import { x } from "node:fs";\nconst b = ;\n' >"$repo/esm-like.js"
  printf 'const ok = 1;\nfunction (\n' >"$repo/cjs-like.js"
  track "$repo" esm-like.js cjs-like.js
  run_checker "$repo"
  expect_code 1 "$RC" "broken .js without a declared package type must fail"
  assert_contains "$OUT" "esm-like.js:2: SyntaxError:" "module-syntax .js must report file:line"
  assert_contains "$OUT" "cjs-like.js:2: SyntaxError:" "script-syntax .js must report file:line"
  pass "broken .js without a declared package type fails with file:line"
}

test_python_error_reports_file_line() {
  local repo
  repo=$(new_fixture bad-py)
  printf 'def ok():\n    return 1\n\ndef broken(:\n    pass\n' >"$repo/bad.py"
  track "$repo" bad.py
  run_checker "$repo"
  expect_code 1 "$RC" "a broken .py must fail"
  assert_contains "$OUT" "bad.py:4: SyntaxError:" "a broken .py must be reported as file:line"
  assert_absent "$repo/__pycache__" "Python parsing must not write a bytecode cache"
  pass "broken .py fails with file:line"
}

test_file_set_is_tracked_plus_unignored() {
  local repo
  repo=$(new_fixture file-set)
  printf 'ignored/\n' >"$repo/.gitignore"
  mkdir -p "$repo/ignored"
  printf 'def broken(:\n' >"$repo/ignored/scratch.py"
  printf 'export const ok = 1;\n' >"$repo/ok.mjs"
  track "$repo" .gitignore ok.mjs
  run_checker "$repo"
  expect_code 0 "$RC" "an ignored broken file must not be checked: $OUT"
  printf 'const b = ;\n' >"$repo/new.mjs"
  run_checker "$repo"
  expect_code 1 "$RC" "a new unignored file must be checked before it is staged"
  assert_contains "$OUT" "new.mjs:1: SyntaxError:" "the new file must be reported as file:line"
  pass "checks tracked and unignored new files, skips ignored ones"
}

test_this_tree_passes() {
  local started finished
  started=$(date +%s)
  run_checker "$ROOT"
  finished=$(date +%s)
  expect_code 0 "$RC" "this tree must pass the syntax precheck: $OUT"
  assert_contains "$OUT" "fm-syntax-check: ok" "a healthy tree must report ok"
  pass "this tree passes the syntax precheck in $((finished - started))s"
}

# The runner stage: a suite-mode run stops before any behavior test when the
# precheck fails, and runs normally once the tree parses.
test_runner_stops_before_suite_on_syntax_error() {
  local repo out rc
  repo=$(new_fixture runner)
  cp "$ROOT/bin/fm-test-run.sh" "$repo/bin/fm-test-run.sh"
  mkdir -p "$repo/tests"
  cat >"$repo/tests/fm-marker.test.sh" <<'SH'
#!/usr/bin/env bash
: >"$(dirname "$0")/../suite-ran"
echo "ok - marker"
SH
  chmod +x "$repo/tests/fm-marker.test.sh"
  printf 'export const a = 1;\nconst b = ;\n' >"$repo/bin/broken.mjs"
  track "$repo" bin tests

  set +e
  out=$("$repo/bin/fm-test-run.sh" --all 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "suite run must fail on a syntax error: $out"
  assert_contains "$out" "bin/broken.mjs:2: SyntaxError:" "runner must surface file:line"
  assert_not_contains "$out" "FM_TEST_BEGIN" "no behavior test may start after a failed precheck"
  assert_absent "$repo/suite-ran" "the suite must not run after a failed precheck"

  printf 'export const a = 1;\n' >"$repo/bin/broken.mjs"
  set +e
  out=$("$repo/bin/fm-test-run.sh" --all 2>&1)
  rc=$?
  set -e
  expect_code 0 "$rc" "suite run must proceed once the tree parses: $out"
  assert_present "$repo/suite-ran" "the suite must run after a passing precheck"
  pass "suite-mode runner stops before any test on a syntax error"
}

set -e
test_healthy_fixture_passes_without_executing
test_node_module_error_reports_file_line
test_esm_js_error_is_not_masked_by_module_detection
test_undeclared_js_error_reports_file_line
test_python_error_reports_file_line
test_file_set_is_tracked_plus_unignored
test_this_tree_passes
test_runner_stops_before_suite_on_syntax_error

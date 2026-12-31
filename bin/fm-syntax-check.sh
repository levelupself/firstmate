#!/usr/bin/env bash
# fm-syntax-check.sh - cheap parse-only precheck for firstmate's Node and
# Python files, run before any expensive behavior suite starts.
#
# Usage:
#   bin/fm-syntax-check.sh
#
# File set: every tracked or new unignored *.mjs, *.cjs, *.js, and *.py file in
# this repository (`git ls-files --cached --others --exclude-standard`).
# Shell files stay with bin/fm-lint.sh, and .pi/extensions TypeScript stays
# with the Pi typecheck test.
#
# Nothing is executed or imported: Node parses each file through
# `node --check` on stdin with NODE_OPTIONS cleared, and one isolated
# `python3 -I -S -B` process compiles every Python file in memory without
# writing a bytecode cache.
# JavaScript is parsed with the goal Node would load it under: .mjs as a module,
# .cjs as CommonJS, and .js by its nearest package.json "type", falling back to
# Node's own detection rule (valid under either goal) when no type is declared.
# Explicit goals matter because plain `node --check` on Node 22 exits 0 for a
# broken module-syntax .js file.
#
# Output: one `<path>:<line>: <Error>: <message>` line per unparseable file on
# stderr, then exit 1.
# A clean tree prints `fm-syntax-check: ok node=<n> python=<n>` and exits 0.
# Exit 2 means the check could not run (not a git tree, or a required
# interpreter is missing for files that need it).
#
# bin/fm-test-run.sh runs this before every suite-mode selection; explicit
# script runs skip it.
set -eu

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

case "${1:-}" in
  -h|--help)
    sed -n '2,/^set -eu$/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  "") ;;
  *)
    printf 'fm-syntax-check: unknown argument: %s (see --help)\n' "$1" >&2
    exit 2
    ;;
esac

js_files=()
py_files=()
listing=$(mktemp "${TMPDIR:-/tmp}/fm-syntax-check.XXXXXX")
trap 'rm -f "$listing"' EXIT
if ! git ls-files -z --cached --others --exclude-standard -- \
  '*.mjs' '*.cjs' '*.js' '*.py' >"$listing" 2>/dev/null; then
  printf 'fm-syntax-check: %s is not a git work tree, so no file set could be listed\n' "$ROOT" >&2
  exit 2
fi
while IFS= read -r -d '' path; do
  # A tracked file deleted in the work tree has nothing left to parse.
  [ -f "$path" ] || continue
  case "$path" in
    *.py) py_files+=("$path") ;;
    *) js_files+=("$path") ;;
  esac
done <"$listing"

failures=0

require_tool() {
  command -v "$1" >/dev/null 2>&1 && return 0
  printf 'fm-syntax-check: %s is required to parse %s %s file(s), and it is not on PATH\n' \
    "$1" "$2" "$3" >&2
  exit 2
}

# js_goal <path>: set JS_GOAL to module, commonjs, or detect. The last
# package.json type read is cached, since sibling files share one.
cached_pkg=
cached_type=
js_goal() {
  local path=$1 dir pkg
  case "$path" in
    *.mjs) JS_GOAL=module; return ;;
    *.cjs) JS_GOAL=commonjs; return ;;
  esac
  JS_GOAL=detect
  dir=$(dirname "$path")
  while :; do
    pkg="$dir/package.json"
    if [ -f "$pkg" ]; then
      if [ "$pkg" != "$cached_pkg" ]; then
        cached_pkg=$pkg
        cached_type=$(env -u NODE_OPTIONS node -e '
          try {
            const t = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).type;
            process.stdout.write(typeof t === "string" ? t : "");
          } catch { /* a malformed package.json declares no type */ }
        ' "$pkg")
      fi
      case "$cached_type" in
        module|commonjs) JS_GOAL=$cached_type ;;
      esac
      return
    fi
    [ "$dir" = . ] && return
    dir=$(dirname "$dir")
  done
}

# node_parse <goal> <path>: parse one file; on failure set PARSE_ERROR to
# `<line>: <Error>: <message>` (or just the message when Node names no line).
node_parse() {
  local goal=$1 path=$2 out line message
  PARSE_ERROR=
  if out=$(env -u NODE_OPTIONS node --input-type="$goal" --check <"$path" 2>&1 >/dev/null); then
    return 0
  fi
  line=$(printf '%s\n' "$out" | sed -n 's/^\[stdin\]:\([0-9][0-9]*\).*/\1/p' | head -n 1)
  message=$(printf '%s\n' "$out" | grep -E '^[A-Za-z]*Error: ' | head -n 1 || true)
  [ -n "$message" ] || message=$(printf '%s\n' "$out" | awk 'NF { print; exit }')
  [ -n "$message" ] || message="node --check exited non-zero"
  if [ -n "$line" ]; then
    PARSE_ERROR="$line: $message"
  else
    PARSE_ERROR="$message"
  fi
  return 1
}

# Errors CommonJS parsing raises for module syntax; Node's detection reloads
# such a file as a module, so the module-goal error is the real one.
module_syntax_error() {
  case "$1" in
    *"Cannot use import statement outside a module"*|\
    *"Unexpected token 'export'"*|\
    *"Cannot use 'import.meta' outside a module"*|\
    *"await is only valid in async functions and the top level bodies of modules"*)
      return 0 ;;
  esac
  return 1
}

if [ "${#js_files[@]}" -gt 0 ]; then
  require_tool node "${#js_files[@]}" JavaScript
  for path in "${js_files[@]}"; do
    js_goal "$path"
    if [ "$JS_GOAL" = detect ]; then
      node_parse commonjs "$path" && continue
      cjs_error=$PARSE_ERROR
      node_parse module "$path" && continue
      module_syntax_error "$cjs_error" || PARSE_ERROR=$cjs_error
    else
      node_parse "$JS_GOAL" "$path" && continue
    fi
    printf '%s:%s\n' "$path" "$PARSE_ERROR" >&2
    failures=$((failures + 1))
  done
fi

if [ "${#py_files[@]}" -gt 0 ]; then
  require_tool python3 "${#py_files[@]}" Python
  set +e
  py_out=$(python3 -I -S -B -c '
import sys

bad = 0
for path in sys.argv[1:]:
    try:
        with open(path, "rb") as handle:
            compile(handle.read(), path, "exec", dont_inherit=True)
    except SyntaxError as exc:
        bad += 1
        print(f"{path}:{exc.lineno or 1}: {type(exc).__name__}: {exc.msg}")
    except ValueError as exc:
        bad += 1
        print(f"{path}:1: ValueError: {exc}")
print(bad)
' "${py_files[@]}" 2>&1)
  py_rc=$?
  set -e
  py_bad=$(printf '%s\n' "$py_out" | tail -n 1)
  case "$py_bad" in
    ''|*[!0-9]*)
      printf 'fm-syntax-check: python3 could not run the parse pass (exit %s):\n%s\n' "$py_rc" "$py_out" >&2
      exit 2
      ;;
  esac
  if [ "$py_bad" -gt 0 ]; then
    printf '%s\n' "$py_out" | sed '$d' >&2
    failures=$((failures + py_bad))
  fi
fi

if [ "$failures" -gt 0 ]; then
  printf 'fm-syntax-check: %s file(s) failed to parse; fix the file:line above\n' "$failures" >&2
  exit 1
fi
printf 'fm-syntax-check: ok node=%s python=%s\n' "${#js_files[@]}" "${#py_files[@]}"

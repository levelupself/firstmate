#!/usr/bin/env bash
# tests/lib.sh - shared primitives for firstmate behavior tests.
#
# Source this from a test file:
#   # shellcheck source=tests/lib.sh
#   . "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
#
# It provides the boilerplate every test file used to re-roll: ok/not-ok
# reporters, a self-cleaning temp root, fakebin/PATH-shim helpers, deterministic
# git identity and fixture builders, state/<id>.meta writers, and the common
# string/exit-code/file assertions. It deliberately does NOT bundle the
# behavior-specific fake tmux/treehouse/no-mistakes mocks: those encode terminal
# and lifecycle assumptions that differ per suite and belong with the tests that
# own them.
#
# ROOT is exported as the firstmate repo root (this file lives in tests/), so a
# sourcing test can use "$ROOT/bin/..." without recomputing it.

# Idempotent guard: behavior-area helper files (secondmate-helpers.sh,
# wake-helpers.sh) source this library for ROOT/fail/pass, and the test that
# includes them may also source it directly. Re-sourcing must not wipe the
# registered-cleanup array or reset state.
if [ -n "${FM_TEST_LIB_SOURCED:-}" ]; then
  return 0
fi
FM_TEST_LIB_SOURCED=1

# Exempt firstmate's own test suite from the gate-lifecycle refusal
# (bin/fm-gate-refuse-lib.sh). The no-mistakes gate runs this suite FROM a gate
# worktree - the exact environment that guard refuses - so without this every
# test that drives the real fm-spawn/fm-send/fm-teardown would be refused during
# firstmate's own validation. A confused gate agent never sources this helper, so
# the boundary against the real hazard is unaffected. tests/fm-gate-refuse.test.sh
# strips this to verify real refusal.
export FM_GATE_REFUSE_BYPASS=1

# Spawns driven by this suite start no real agent, so the load and memory of
# the machine running the suite are no evidence about them: pin fm-spawn.sh's
# host capacity guard thresholds far outside any real reading. The guard's own
# suite, tests/fm-spawn-capacity.test.sh, unsets both and reads a fake /proc.
export FM_SPAWN_MAX_LOAD=${FM_SPAWN_MAX_LOAD:-1000000}
export FM_SPAWN_MIN_MEM_GB=${FM_SPAWN_MIN_MEM_GB:-0.001}

# Resolve the repo root from this library's own location. Consumed by sourcing
# test files, not by this library, so it reads as "unused" here.
# shellcheck disable=SC2034
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# --- reporters --------------------------------------------------------------

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

pass() {
  printf 'ok - %s\n' "$1"
}

# --- self-cleaning temp root ------------------------------------------------
#
# fm_test_tmproot <prefix> echoes a fresh temp dir and registers it for removal
# on EXIT/INT/TERM. A test file that needs extra teardown (e.g. killing a
# daemon) should define its own EXIT trap and call fm_test_cleanup from inside
# it so registered dirs are still removed.
#
# The call site is almost always `TMP_ROOT=$(fm_test_tmproot prefix)`, which
# forks a subshell to capture stdout. Anything that function does to the
# current shell's state - an array append, a trap - dies with that subshell
# and never reaches the real caller, so registration cannot go through
# in-process state. `$$` is the one thing bash keeps stable across that
# boundary (it always resolves to the invoking shell's PID, not the
# subshell's - see `man bash` on `$$`), so fm_test_tmproot records the
# directory in a `$$`-keyed registry file instead, and the trap that reaps
# that file is armed once, here, at source time - which always runs in the
# real caller, never a subshell.

FM_TEST_CLEANUP_DIRS=()
FM_TEST_CLEANUP_REGISTRY=$(mktemp "${TMPDIR:-/tmp}/.fm-test-cleanup.$$.XXXXXX") || return 1

fm_test_pid_identity() {
  local pid=$1
  FM_STATE_OVERRIDE="${TMPDIR:-/tmp}" bash -c \
    '. "$1"; fm_pid_identity "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$pid"
}

FM_TEST_OWNER_IDENTITY=$(fm_test_pid_identity "$$") || {
  rm -f "$FM_TEST_CLEANUP_REGISTRY"
  return 1
}

fm_test_cleanup() {
  local d
  fm_test_stop_postgres
  for d in "${FM_TEST_CLEANUP_DIRS[@]:-}"; do
    [ -n "$d" ] && rm -rf "$d"
  done
  if [ -f "$FM_TEST_CLEANUP_REGISTRY" ]; then
    while IFS= read -r d; do
      [ -n "$d" ] && rm -rf "$d"
    done < "$FM_TEST_CLEANUP_REGISTRY"
    rm -f "$FM_TEST_CLEANUP_REGISTRY"
  fi
}

fm_test_tmproot() {
  local prefix=${1:-fm-test} root
  root=$(mktemp -d "${TMPDIR:-/tmp}/${prefix}.XXXXXX") || return 1
  if ! printf '%s\n%s\n' "$$" "$FM_TEST_OWNER_IDENTITY" > "$root/.fm-test-fixture" ||
    ! printf '%s\n' "$root" >> "$FM_TEST_CLEANUP_REGISTRY"; then
    rm -rf "$root"
    return 1
  fi
  printf '%s\n' "$root"
}

trap fm_test_cleanup EXIT
trap 'fm_test_cleanup; exit 130' INT
trap 'fm_test_cleanup; exit 143' TERM

# Usage reads in this suite run stub codeburn binaries, so they must never share
# the host-wide scan cache or its lock (bin/fm-codeburn-sessions.mjs), and each
# read scans fresh unless a test opts into reuse with FM_CODEBURN_CACHE_TTL.
if [ -z "${FM_CODEBURN_CACHE_DIR:-}" ]; then
  FM_CODEBURN_CACHE_DIR=$(fm_test_tmproot fm-codeburn-cache) || return 1
  export FM_CODEBURN_CACHE_DIR
fi
export FM_CODEBURN_CACHE_TTL=${FM_CODEBURN_CACHE_TTL:-0}
# Usage reads must never ingest fixture rows into the operator's real usage
# database, so the default store is unreachable until a test opts into a
# throwaway cluster with fm_test_postgres.
export FM_USAGE_PG_DSN="postgresql:///fm_test_unconfigured?host=/nonexistent-fm-test-usage-store"

# --- throwaway Postgres usage store -----------------------------------------
#
# fm_test_postgres starts a private socket-only cluster, exports
# FM_USAGE_PG_DSN at its database, and stops it from fm_test_cleanup. Call it
# directly, never inside $(...), so the export reaches the test shell. It
# returns 1 when no Postgres server binaries are installed; callers print a
# `skip:` line for that gate. fm_test_postgres_db <name> creates and selects a
# fresh database in the same cluster.
FM_TEST_PG_REGISTRY="$FM_TEST_CLEANUP_REGISTRY.pg"

fm_test_postgres_bindir() {
  local dir
  if command -v initdb >/dev/null 2>&1 && command -v pg_ctl >/dev/null 2>&1; then
    dirname "$(command -v initdb)"
    return 0
  fi
  # Debian-family layouts keep server binaries off PATH; take the newest major.
  local found=
  for dir in /usr/lib/postgresql/*/bin; do
    [ -x "$dir/initdb" ] && [ -x "$dir/pg_ctl" ] && found=$dir
  done
  [ -n "$found" ] && printf '%s\n' "$found"
}

fm_test_postgres() {
  local bindir base root
  command -v psql >/dev/null 2>&1 || return 1
  bindir=$(fm_test_postgres_bindir) || return 1
  # Unix socket paths are limited to about 100 bytes.
  base=${TMPDIR:-/tmp}
  [ "${#base}" -le 60 ] || base=/tmp
  root=$(mktemp -d "$base/fmpg.XXXXXX") || return 1
  printf '%s\n' "$root" >> "$FM_TEST_CLEANUP_REGISTRY"
  "$bindir/initdb" -D "$root/data" -A trust -E UTF8 --locale=C --no-sync >"$root/initdb.log" 2>&1 \
    || { cat "$root/initdb.log" >&2; return 1; }
  printf '%s %s\n' "$bindir" "$root/data" >> "$FM_TEST_PG_REGISTRY"
  "$bindir/pg_ctl" -D "$root/data" -l "$root/server.log" -w -s \
    -o "-k $root -c listen_addresses='' -c fsync=off" start >/dev/null \
    || { cat "$root/server.log" >&2; return 1; }
  FM_TEST_PG_HOST=$root
  export FM_USAGE_PG_DSN="postgresql:///postgres?host=$root"
}

fm_test_postgres_db() {
  psql -X -q -d "postgresql:///postgres?host=$FM_TEST_PG_HOST" -c "CREATE DATABASE \"$1\"" >/dev/null || return 1
  export FM_USAGE_PG_DSN="postgresql:///$1?host=$FM_TEST_PG_HOST"
}

fm_test_stop_postgres() {
  local bindir data
  [ -f "$FM_TEST_PG_REGISTRY" ] || return 0
  while read -r bindir data; do
    [ -n "$data" ] && "$bindir/pg_ctl" -D "$data" -m immediate -w -s stop >/dev/null 2>&1
  done < "$FM_TEST_PG_REGISTRY"
  rm -f "$FM_TEST_PG_REGISTRY"
}

# fm_fake_codeburn <path>: writes a codeburn stub from the body on stdin, whose
# fixtures model only usage in the open (recent) window. An ingest asks for
# sealed history windows ending before today; the stub answers those with
# FM_USAGE_SEALED_FIXTURE when set, otherwise with no rows, appending each to
# CODEBURN_SEALED_LOG when set, and runs the body for every other query.
fm_fake_codeburn() {
  {
    cat <<'STUB'
#!/usr/bin/env bash
prev=
for arg in "$@"; do
  if [ "$prev" = --to ] && [[ "$arg" < "$(date -u +%F)" ]]; then
    [ -z "${CODEBURN_SEALED_LOG:-}" ] || echo "sealed $*" >> "$CODEBURN_SEALED_LOG"
    if [ -n "${FM_USAGE_SEALED_FIXTURE:-}" ]; then cat "$FM_USAGE_SEALED_FIXTURE"; else echo '[]'; fi
    exit 0
  fi
  prev=$arg
done
STUB
    cat
  } > "$1"
  chmod +x "$1"
}

# fm_test_reap_orphans: best-effort sweep for fixture roots left behind by a
# prior run that was killed hard enough to skip the traps above (e.g. a
# SIGKILL timeout). Only removes directories carrying the .fm-test-fixture
# marker fm_test_tmproot writes, so it never touches unrelated fm-* tmp dirs
# from real (non-test) firstmate commands. The marker identifies the owning
# shell across PID reuse, so the same live owner always wins over the age
# fallback for dead or unowned roots.
FM_TEST_ORPHAN_MAX_AGE_SECONDS=${FM_TEST_ORPHAN_MAX_AGE_SECONDS:-3600}

fm_test_reap_orphans() {
  local marker dir mtime now owner_pid owner_identity current_identity
  now=$(date +%s)
  for marker in "${TMPDIR:-/tmp}"/fm-*/.fm-test-fixture; do
    [ -e "$marker" ] || continue
    owner_pid=$(sed -n '1p' "$marker" 2>/dev/null) || owner_pid=
    owner_identity=$(sed -n '2,$p' "$marker" 2>/dev/null) || owner_identity=
    case "$owner_pid" in
      '' | *[!0-9]*) ;;
      *)
        current_identity=$(fm_test_pid_identity "$owner_pid" 2>/dev/null) || current_identity=
        if [ -n "$owner_identity" ] && [ "$current_identity" = "$owner_identity" ]; then
          continue
        fi
        ;;
    esac
    mtime=$(stat -c %Y "$marker" 2>/dev/null || stat -f %m "$marker" 2>/dev/null) || continue
    [ $((now - mtime)) -ge "$FM_TEST_ORPHAN_MAX_AGE_SECONDS" ] || continue
    dir=$(dirname "$marker")
    rm -rf "$dir"
  done
}

fm_test_reap_orphans

# --- fakebin / PATH shims ---------------------------------------------------
#
# fm_fakebin <dir> creates <dir>/fakebin and echoes it; prepend it to PATH to
# shadow real tools with stubs. fm_fake_exit0 drops trivial exit-0 stubs for the
# named tools into a fakebin dir. fm_fake_version_tool drops a stub for a tool
# whose installed version bootstrap gates, so a fixture cannot be reported as an
# unparseable build simply for answering `--version` with nothing.

# fm_fake_pane_shell <fake-tmux-path> [default-cwd]: give an already-written
# fake tmux a pane shell of its own.
#
# fm-spawn.sh proves a task worktree by asking the pane's shell for its physical
# cwd rather than trusting the terminal's reported pane path (bin/fm-spawn.sh,
# confirm_spawn_shell_cwd), so a fake that models a pane must also model that
# shell or every spawn it drives refuses. This inserts one clause after the
# fake's shebang: `pwd` lines arriving through send-keys run in
# FM_FAKE_SHELL_CWD, falling back to <default-cwd> when given and otherwise to
# the FM_FAKE_PANE_PATH the fake already reports as the pane's - so a fixture
# sets FM_FAKE_SHELL_CWD only when it deliberately drives the reported path and
# the shell's real location apart. Every other sent line falls through to the
# fake's own dispatch, unexecuted.
# The live shell also has a stable pane ID for exact send resolution; its
# inventory and selected ID are returned together for the resolver's tmux batch.
fm_fake_pane_shell() {
  local fake=$1 default=${2:-} fallback tmp
  if [ -n "$default" ]; then
    fallback="\${FM_FAKE_SHELL_CWD:-$default}"
  else
    # shellcheck disable=SC2016  # literal text for the generated fake, not this shell
    fallback='${FM_FAKE_SHELL_CWD:-${FM_FAKE_PANE_PATH:-.}}'
  fi
  tmp="$fake.pane-shell"
  {
    head -n 1 "$fake"
    cat <<SH
if [ "\${1:-}" = list-panes ] && [ "\${5:-}" = '#{pane_id}' ]; then
  printf '%%1\\n%%1\\n'; exit 0
fi
if [ "\${1:-}" = display-message ] && [ "\${5:-}" = '#{pane_id}' ]; then
  printf '%%1\\n'; exit 0
fi
if [ "\${1:-}" = send-keys ] && [ "\${2:-}" = -t ]; then
  case "\${4:-}" in
    pwd|pwd\ *) ( cd "$fallback" && eval "\$4" ) || true ;;
  esac
fi
SH
    tail -n +2 "$fake"
  } > "$tmp"
  mv -f "$tmp" "$fake"
  chmod +x "$fake"
}

fm_fakebin() {
  local dir=$1 fakebin="$1/fakebin"
  mkdir -p "$fakebin"
  printf '%s\n' "$fakebin"
}

fm_fake_exit0() {
  local fakebin=$1 tool
  shift
  for tool in "$@"; do
    cat > "$fakebin/$tool" <<'SH'
#!/usr/bin/env bash
exit 0
SH
    chmod +x "$fakebin/$tool"
  done
}

# fm_fake_treehouse_lease <fakebin> [<copy-path>]: a fixed-copy treehouse stub
# for spawn fixtures whose pane fake already reports the copy's path. It leases
# one fixed copy: `get --lease --lease-holder <holder> --json` answers with
# that path under the fixed lease id fakelease0001 and the given holder,
# `status --json` lists it as pool copy 1 held under that same lease (so a
# teardown of the spawned record finds its lease in place), `get --help`
# advertises --lease, and every other command (return included) exits 0. The path is FM_FAKE_LEASE_PATH when set, else
# FM_FAKE_SHELL_CWD, else FM_FAKE_PANE_PATH, else <copy-path>, so the same
# variables that steer a pane fake steer the pool answer. Fixtures that need
# pool state across calls use tests/pool-helpers.sh instead.
fm_fake_treehouse_lease() {
  local fakebin=$1 default=${2:-}
  cat > "$fakebin/treehouse" <<SH
#!/usr/bin/env bash
set -u
last=\$(cat "\$0.leased" 2>/dev/null || true)
holder=\$(cat "\$0.holder" 2>/dev/null || printf '%s' task)
path=\${FM_FAKE_LEASE_PATH:-\${FM_FAKE_SHELL_CWD:-\${FM_FAKE_PANE_PATH:-\${last:-$default}}}}
[ -z "\${FM_FAKE_TREEHOUSE_LOG:-}" ] || printf '%s\n' "\$*" >> "\$FM_FAKE_TREEHOUSE_LOG"
case "\${1:-} \${2:-}" in
  "get --help") printf '%s\n' 'Usage: treehouse get [--lease] [--lease-holder <holder>] [--json]'; exit 0 ;;
  "status --json")
    printf '[{"name":"1","path":"%s","status":"leased","lease_id":"fakelease0001","lease_holder":"%s","leased_at":"2026-09-19T00:00:00Z","processes":[]}]\n' "\$path" "\$holder"
    exit 0
    ;;
  "get --lease")
    holder=
    while [ \$# -gt 0 ]; do
      case "\$1" in --lease-holder) holder=\${2:-}; shift 2 ;; *) shift ;; esac
    done
    printf '%s\n' "\$path" > "\$0.leased"
    printf '%s\n' "\$holder" > "\$0.holder"
    printf '{"path":"%s","lease_id":"fakelease0001","lease_holder":"%s","leased_at":"2026-09-19T00:00:00Z"}\n' "\$path" "\$holder"
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/treehouse"
}

# fm_fake_version_tool <fakebin> <tool> <override-env-var> <default-version>
# The stub answers `--version` with <override-env-var> when that variable is set
# and non-empty, and with <default-version> otherwise; every other invocation
# exits 0. A case that needs to drive a version floor exports the variable.
fm_fake_version_tool() {
  local fakebin=$1 tool=$2 override=$3 default=$4
  cat > "$fakebin/$tool" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --version ]; then
  printf '%s\n' "\${$override:-$default}"
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/$tool"
}

# Seed the queued backlog input required by dispatch-oriented fixtures.
fm_test_backlog_queue() {
  local home=$1
  shift
  fm_test_backlog_queue_at "$home/data" "$@"
}

fm_test_backlog_queue_at() {
  local data=$1 id
  shift
  mkdir -p "$data"
  {
    printf '%s\n\n' '# Backlog' '## In flight'
    printf '%s\n\n' '## Queued'
    for id in "$@"; do
      printf -- '- [ ] %s - Test fixture work (repo: fixture) (kind: ship)\n' "$id"
    done
    printf '\n%s\n' '## Done'
  } > "$data/backlog.md"
}

fm_test_backlog_add_queue() {
  local home=$1 id=$2 backlog="$1/data/backlog.md" tmp
  tmp=$(mktemp "$home/data/.backlog.XXXXXX") || return 1
  awk -v id="$id" '
    /^## Done/ { printf "- [ ] %s - Test fixture work (repo: fixture) (kind: ship)\n\n", id }
    { print }
  ' "$backlog" > "$tmp" && mv "$tmp" "$backlog"
}

fm_test_backlog_ensure_queue() {
  local home=$1 id=$2
  if [ -f "$home/data/backlog.md" ] \
    && "$ROOT/bin/fm-backlog-tsv.sh" "$home/data/backlog.md" \
      | awk -F '\t' -v id="$id" '$2 == id { found = 1 } END { exit(found ? 0 : 1) }'; then
    return 0
  fi
  if [ -f "$home/data/backlog.md" ]; then
    fm_test_backlog_add_queue "$home" "$id"
  else
    fm_test_backlog_queue "$home" "$id"
  fi
}

# --- deterministic git identity and fixtures --------------------------------

# fm_git_identity [name] [email]: export a fixed author/committer identity so
# fixture commits never depend on the host git config.
fm_git_identity() {
  export GIT_AUTHOR_NAME=${1:-fmtest} GIT_AUTHOR_EMAIL=${2:-fmtest@example.invalid}
  export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
}

# fm_git_init_commit <dir>: create a git repo at <dir> with a README and one
# commit. Uses an inline identity so it works whether or not fm_git_identity was
# called.
fm_git_init_commit() {
  local dir=$1
  mkdir -p "$dir"
  git -C "$dir" init -q
  printf '# %s\n' "$(basename "$dir")" > "$dir/README.md"
  git -C "$dir" add README.md
  git -C "$dir" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
}

# fm_git_add_origin <repo> <bare>: clone <repo> bare into <bare> and register it
# as <repo>'s origin via a file:// URL (so later clones resolve an absolute path).
fm_git_add_origin() {
  local repo=$1 remote=$2 remote_abs
  git clone --quiet --bare "$repo" "$remote"
  remote_abs=$(cd "$remote" && pwd)
  git -C "$repo" remote add origin "file://$remote_abs"
}

# fm_git_worktree <repo> <worktree> <branch>: initialize <repo> with one commit
# and a local bare origin, then add a worktree on a fresh branch.
fm_git_worktree() {
  local repo=$1 worktree=$2 branch=$3
  fm_git_init_commit "$repo"
  fm_git_add_origin "$repo" "$repo.origin.git"
  git -C "$repo" worktree add --quiet -b "$branch" "$worktree"
}

# --- state/<id>.meta writers ------------------------------------------------

# fm_write_meta <file> <key=val> ...: write the given key=val lines to a meta
# file (truncating any prior content).
fm_write_meta() {
  local file=$1 kv
  shift
  : > "$file"
  for kv in "$@"; do
    printf '%s\n' "$kv" >> "$file"
  done
}

# fm_write_secondmate_meta <file> <home> [window] [projects] [harness]: write the
# standard kind=secondmate meta block used across the secondmate suites. Window
# defaults to firstmate:fm-<id>, projects defaults to alpha, and harness defaults
# to echo to match the common case.
fm_write_secondmate_meta() {
  local file=$1 home=$2 id window projects=${4:-alpha} harness=${5:-echo}
  id=$(basename "$file" .meta)
  window=${3:-firstmate:fm-$id}
  fm_write_meta "$file" \
    "window=$window" \
    "endpoint_task_id=$id" \
    "worktree=$home" \
    "project=$home" \
    "harness=$harness" \
    "kind=secondmate" \
    "mode=secondmate" \
    "yolo=off" \
    "home=$home" \
    "projects=$projects"
}

# --- common assertions ------------------------------------------------------

# assert_contains <haystack> <needle> <msg>
assert_contains() {
  case "$1" in
    *"$2"*) : ;;
    *) fail "$3 (missing: '$2')"$'\n'"--- output ---"$'\n'"$1" ;;
  esac
}

# assert_not_contains <haystack> <needle> <msg>
assert_not_contains() {
  case "$1" in
    *"$2"*) fail "$3 (unexpected: '$2')"$'\n'"--- output ---"$'\n'"$1" ;;
    *) : ;;
  esac
}

# expect_code <expected> <actual> <label>
expect_code() {
  local expected=$1 actual=$2 label=$3
  [ "$actual" = "$expected" ] || fail "$label: expected exit $expected, got $actual"
}

# assert_grep <pattern> <file> <msg>: fixed-string grep must match in <file>.
# `--` guards patterns that begin with '-' (e.g. backlog/registry lines).
assert_grep() {
  grep -F -- "$1" "$2" >/dev/null || fail "$3"
}

# assert_no_grep <pattern> <file> <msg>: fixed-string grep must NOT match.
assert_no_grep() {
  ! grep -F -- "$1" "$2" >/dev/null || fail "$3"
}

# assert_absent <path> <msg>: path must not exist.
assert_absent() {
  [ ! -e "$1" ] || fail "$2"
}

# assert_present <path> <msg>: path must exist.
assert_present() {
  [ -e "$1" ] || fail "$2"
}

# --- generated hook files ---------------------------------------------------

# fm_test_generated_hook_paths: print the worktree-relative generated hook
# names every teardown route removes, as bin/fm-control-lib.sh owns them. The
# library is sourced in a subshell so a suite need not load it.
fm_test_generated_hook_paths() {
  ( . "$ROOT/bin/fm-control-lib.sh" && fm_control_generated_hook_paths )
}

# fm_assert_spawn_files_in_cleanup_set <worktree> <label>: every file a real
# spawn left outside git's tracked set in a clean fixture copy must be one of
# those generated hook names, and spawn must change no tracked file there.
fm_assert_spawn_files_in_cleanup_set() {
  local wt=$1 label=$2 names status line rel
  names=$(fm_test_generated_hook_paths) && [ -n "$names" ] \
    || fail "$label: the generated hook cleanup set did not resolve"
  status=$(git -C "$wt" status --porcelain --ignored --untracked-files=all) \
    || fail "$label: could not list the copy's files outside git's tracked set"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      '?? '*|'!! '*) rel=${line#?? } ;;
      *) fail "$label: spawn changed a tracked file in the copy: $line" ;;
    esac
    case $'\n'"$names"$'\n' in
      *$'\n'"$rel"$'\n'*) : ;;
      *) fail "$label: spawn left '$rel' in the copy, outside the generated hook cleanup set" ;;
    esac
  done <<EOF
$status
EOF
}

#!/usr/bin/env bash
# Tests for bin/fm-teardown.sh's landed-work safety and stale-lock recovery.
#
# The check refuses to tear down a worktree whose work has not LANDED, because
# treehouse return hard-resets the worktree. "Landed" means reachable from a remote
# OR - for a normal ship task whose commits are not so reachable - its PR is merged
# and GitHub reports a PR head that contains the current local work, or its content
# is already in the up-to-date default branch.
#
# Covers three fixes:
#   - local-only fork-remote: a fork IS a remote, so fork-pushed upstream-
#     contribution PRs are teardown-eligible (the pre-fix code false-refused them).
#   - squash-merge-then-delete-branch: the branch's own commits live nowhere on a
#     remote after a squash merge deletes the head branch, yet the change is fully in
#     main. Reachability alone false-refused this common GitHub flow; the check now
#     recognizes a merged PR head containing the local work (or the content already
#     in main) as landed.
#   - teardown-lock-race: a killed crew process can leave a transient worktree
#     git index.lock that blocks teardown. The return path retries on the lock
#     error signature (even if the lock self-clears mid-check), then only removes a
#     provably stale lock before re-running safety checks.
#
# Matrix:
#   (a) local-only + HEAD on a fork remote-tracking branch     -> ALLOW  (fork fix)
#   (b) local-only + truly unpushed work (no remote, not main) -> REFUSE (safety)
#   (c) local-only + merged into local main, no remote         -> ALLOW  (no regression)
#   (d) no-mistakes + HEAD on origin remote-tracking branch    -> ALLOW  (no regression)
#   (e) no-mistakes + unpushed, no PR, content not in default  -> REFUSE (safety)
#   (f) local-only + truly unpushed + --force                  -> ALLOW  (escape hatch)
#   (g) no-mistakes + squash-merged PR, exact PR head          -> ALLOW  (squash fix)
#   (h) no-mistakes + no PR but content already in default     -> ALLOW  (content fallback)
#   (i) no-mistakes + dirty worktree, even when work landed     -> REFUSE (dirty wins)
#   (j) no-mistakes + gh lookup errors + content not in default -> REFUSE (fail-safe)
#   (k) no-mistakes + merged PR but HEAD moved afterward        -> REFUSE (stale PR)
#   (l) no-mistakes + stale origin/main but fetched content     -> ALLOW  (fresh fetch)
#   (m) no-mistakes + local HEAD ancestor of merged PR head     -> ALLOW  (lagging local)
#   (n) no-mistakes + replayed unpushed patch in merged PR head -> ALLOW  (replayed local)
#   (o) fm-pr-check rerun after HEAD moved                      -> no stale pr_head
#   (p) fm-pr-check when local HEAD lags                        -> record remote PR head
#   (q) no-mistakes + NO pr= recorded, PR discovered by branch  -> ALLOW  (yolo/no-CI merge)
#
# Also covers backlog teardown-lock-race: a git index.lock left in the worktree by a
# killed crew process (bin/fm-teardown.sh's teardown_treehouse_return).
#   (r) provably-stale index.lock (old mtime, no live holder) -> lock removed, ALLOW
#   (s) index.lock with a live holder, any age                -> lock kept, REFUSE
#   (t) lsof error while checking index.lock                  -> lock kept, REFUSE
#   (u) dirty worktree after stale lock cleanup               -> lock removed, REFUSE
#   (v) non-linked repo index.lock                            -> lock removed, ALLOW
#   (w) index.lock mtime read failure                         -> lock kept, REFUSE
#   (x) transient lock cleared after first failed return      -> retry ALLOW
#   (y) persistent lock (never clears, not provably stale)    -> REFUSE loudly
#   (z) skip-worktree or assume-unchanged tracked path        -> REFUSE with path + flag
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-supervision-marker-lib.sh
. "$ROOT/bin/fm-supervision-marker-lib.sh"
# shellcheck source=tests/pool-helpers.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/pool-helpers.sh"
fm_git_identity fmtest fmtest@example.invalid

TEARDOWN="$ROOT/bin/fm-teardown.sh"
PR_CHECK="$ROOT/bin/fm-pr-check.sh"
TMP_ROOT=$(fm_test_tmproot fm-teardown-tests)
REAL_GIT_FOR_TEST=$(command -v git)
export REAL_GIT_FOR_TEST
REAL_PS_FOR_TEST=$(command -v ps)
export REAL_PS_FOR_TEST
REAL_LSOF_FOR_TEST=$(command -v lsof)
export REAL_LSOF_FOR_TEST

# Build a fresh sandbox for one test case. Sets up:
#   $CASE/state/        - firstmate state dir (with a fresh watcher beacon)
#   $CASE/fakebin/      - mocks for treehouse, tmux (PATH-prepended by caller)
#   $CASE/origin.git/   - bare upstream repo (so the project clone has origin)
#   $CASE/project/      - clone of origin; acts as the firstmate project dir
#   $CASE/wt/           - a worktree of the project (the task worktree)
# Echoes the case dir.
make_case() {
  local name=$1 case_dir fakebin
  case_dir="$TMP_ROOT/$name"
  fakebin="$case_dir/fakebin"
  mkdir -p "$case_dir/state" "$case_dir/config" "$fakebin"

  # Mocks for the post-check teardown steps. Refuse logic exits before these
  # run; the ALLOW cases need them so the script can complete cleanly.
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
# `treehouse return --force <wt>`: succeed silently.
exit 0
SH
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
# tmux kill-window etc.: succeed silently.
exit 0
SH
  # Default gh-axi mock: no PR is associated with the branch, and viewing any PR
  # number fails. This keeps the landed-work check hermetic (never reaching the real
  # gh-axi) and represents the common "no GitHub PR" baseline. Tests that need a
  # merged PR or a lookup error override this file with the helpers below.
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = api ]; then
  case "${4:-}" in
    '{base_ref: .base.ref}') printf '%s\n' 'base_ref: main'; exit 0 ;;
    '{default_branch: .default_branch}') printf '%s\n' 'default_branch: main'; exit 0 ;;
  esac
fi
case "${1:-} ${2:-}" in
  "pr list") printf '%s\n' "count: 0 (showing first 0)" "pull_requests[]: []" ; exit 0 ;;
  "pr view") echo "error: pull request not found" >&2 ; exit 1 ;;
esac
exit 0
SH
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr view") echo "error: pull request not found" >&2 ; exit 1 ;;
esac
exit 0
SH
  # Default hermetic no-mistakes stub: `axi status` answers FM_FAKE_AXI_STATUS
  # verbatim (empty by default, i.e. no active run - the pre-teardown run-abort
  # step is then a no-op), and `axi abort` appends one line to
  # FM_FAKE_NM_ABORT_LOG when set. This keeps every case hermetic - without it,
  # `command -v no-mistakes` would fall through to whatever real binary
  # happens to be on the test runner's own PATH. Tests exercising the run-abort
  # path override FM_FAKE_AXI_STATUS/FM_FAKE_NM_ABORT_LOG before run_teardown.
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  axi)
    shift
    case "${1:-}" in
      status)
        shift
        run_id=""
        if [ "${1:-}" = --run ]; then run_id=${2:-}; fi
        if [ -n "${FM_FAKE_NM_ABORT_LOG:-}" ] \
           && grep -Fxq "abort --run $run_id" "$FM_FAKE_NM_ABORT_LOG" 2>/dev/null \
           && [ "${FM_FAKE_NM_ABORT_NOOP:-0}" != 1 ]; then
          if [ "${FM_FAKE_NM_NOT_FOUND_AFTER_ABORT:-0}" = 1 ]; then
            printf 'error: "run \\"%s\\" not found"\n' "$run_id" >&2
            exit 1
          elif [ "${FM_FAKE_NM_EMPTY_AFTER_ABORT:-0}" = 1 ]; then
            exit 0
          elif [ -n "${FM_FAKE_AXI_STATUS_AFTER_ABORT:-}" ]; then
            printf '%s\n' "$FM_FAKE_AXI_STATUS_AFTER_ABORT"
          else
            printf 'run:\n  id: "%s"\n  outcome: cancelled\n' "$run_id"
          fi
        else
          printf '%s\n' "${FM_FAKE_AXI_STATUS:-}"
        fi
        ;;
      abort)
        shift
        [ -z "${FM_FAKE_NM_ABORT_LOG:-}" ] || printf 'abort %s\n' "$*" >> "$FM_FAKE_NM_ABORT_LOG"
        exit 0 ;;
    esac
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/treehouse" "$fakebin/tmux" "$fakebin/gh-axi" "$fakebin/gh" "$fakebin/no-mistakes"

  # Bare origin so the clone has an `origin` remote and origin/HEAD.
  git init -q --bare "$case_dir/origin.git"
  git -C "$case_dir/origin.git" symbolic-ref HEAD refs/heads/main
  # Seed origin with one commit BEFORE cloning so the clone is not empty.
  git clone -q "$case_dir/origin.git" "$case_dir/_seed" 2>/dev/null
  git -C "$case_dir/_seed" -c user.email=t@t -c user.name=t \
    commit -q --allow-empty -m "origin baseline"
  git -C "$case_dir/_seed" push -q origin main
  rm -rf "$case_dir/_seed"
  # Clone as the project; give it a `main` branch and an origin/HEAD.
  git clone -q "$case_dir/origin.git" "$case_dir/project"
  git -C "$case_dir/project" remote set-head origin main 2>/dev/null || true
  # Add a worktree on a fresh task branch; that branch is where the crewmate commits.
  git -C "$case_dir/project" worktree add -q -b fm/task-x1 "$case_dir/wt" main

  # Fresh watcher beacon so fm-guard stays quiet.
  touch "$case_dir/state/.last-watcher-beat"

  printf '%s\n' "$case_dir"
}

add_compatible_tasks_axi() {
  local case_dir=$1
  cat > "$case_dir/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
[ -z "${FM_FAKE_TASKS_LOG:-}" ] || printf '%s\n' "$*" >> "$FM_FAKE_TASKS_LOG"
if [ "${1:-}" = --version ]; then
  printf '%s\n' '0.2.4'
  exit 0
fi
if [ "${1:-}" = show ]; then
  if [ "${FM_FAKE_TASKS_SHOW_MISSING:-0}" = 1 ]; then
    printf '%s\n' 'error: task not found' >&2
    exit 1
  fi
  printf '  state: %s\n' "${FM_FAKE_TASKS_SHOW_STATE:-in_flight}"
  exit 0
fi
if [ "${1:-}" = update ] && [ "${2:-}" = --help ]; then
  printf '%s\n' 'usage: tasks-axi update <id> [flags]'
  printf '%s\n' '  --body-file <path>'
  printf '%s\n' '  --archive-body'
  exit 0
fi
if [ "${1:-}" = mv ] && [ "${2:-}" = --help ]; then
  printf '%s\n' 'usage: tasks-axi mv <id> [<id>...] --to <path-or-dir>'
  exit 0
fi
exit 0
SH
  chmod +x "$case_dir/fakebin/tasks-axi"
}

# Write a meta file for the task. Args: case_dir mode kind
write_meta() {
  local case_dir=$1 mode=$2 kind=$3
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=firstmate:fm-task-x1" \
    "endpoint_task_id=task-x1" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=$kind" \
    "mode=$mode"
}

# Commit something on the worktree's task branch. Args: case_dir [message]
wt_commit() {
  local case_dir=$1 msg=${2:-wt work}
  git -C "$case_dir/wt" -c user.email=t@t -c user.name=t \
    commit -q --allow-empty -m "$msg"
}

# Add a fork bare repo and register it as a remote on the project, then push
# the worktree's task branch to it and fetch into the project so the worktree
# sees the remote-tracking ref. Args: case_dir
add_fork_with_pushed_branch() {
  local case_dir=$1
  git init -q --bare "$case_dir/fork.git"
  git -C "$case_dir/project" remote add fork "$case_dir/fork.git"
  # Push the task branch from the worktree to the fork, then fetch into project
  # so refs/remotes/fork/fm-task-x1 is visible from the worktree (shared object db).
  git -C "$case_dir/wt" push -q fork fm/task-x1
  git -C "$case_dir/project" fetch -q fork
}

# Commit a real file change on the worktree's task branch (unlike wt_commit, which
# makes an empty commit). A non-empty tree is what the content-in-default check
# inspects. Args: case_dir file content [message]
wt_commit_file() {
  local case_dir=$1 file=$2 content=$3 msg=${4:-add $2}
  printf '%s\n' "$content" > "$case_dir/wt/$file"
  git -C "$case_dir/wt" add -- "$file"
  git -C "$case_dir/wt" -c user.email=t@t -c user.name=t commit -q -m "$msg"
}

# Land <file>=<content> as a single commit on origin's default branch, simulating a
# squash merge whose net change matches the task branch but whose commit differs.
# After this, the branch's content is in origin/main even though the branch's own
# commits are not reachable from it. Args: case_dir file content
land_on_origin_main() {
  local case_dir=$1 file=$2 content=$3 tmp
  tmp="$case_dir/_land"
  git clone -q "$case_dir/origin.git" "$tmp"
  printf '%s\n' "$content" > "$tmp/$file"
  git -C "$tmp" add -- "$file"
  git -C "$tmp" -c user.email=t@t -c user.name=t commit -q -m "squash $file"
  git -C "$tmp" push -q origin HEAD:main
  rm -rf "$tmp"
}

# Override GitHub lookups to report PR 7 as merged with the supplied head.
add_gh_pr_merged_for_head() {
  local case_dir=$1 head=$2
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = api ]; then
  case "${4:-}" in
    '{base_ref: .base.ref}') printf '%s\n' 'base_ref: main'; exit 0 ;;
    '{default_branch: .default_branch}') printf '%s\n' 'default_branch: main'; exit 0 ;;
  esac
fi
case "${1:-} ${2:-}" in
  "pr list")
    printf '%s\n' "count: 1 (showing first 1)" "pull_requests[1]{number,state}:" "  7,merged" ; exit 0 ;;
  "pr view")
    printf '%s\n' "pull_request:" "  number: 7" "  state: merged" '  merged: "2026-06-26T00:00:00Z"' ; exit 0 ;;
esac
exit 0
SH
  cat > "$case_dir/fakebin/gh" <<SH
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "pr view")
    case " \$* " in
      *"state,headRefOid"*) printf '%s\t%s\n' 'MERGED' '$head' ; exit 0 ;;
      *" state "*) printf '%s\n' 'MERGED' ; exit 0 ;;
      *"headRefOid"*) printf '%s\n' '$head' ; exit 0 ;;
    esac
    ;;
esac
echo "error: pull request not found" >&2
exit 1
SH
  chmod +x "$case_dir/fakebin/gh-axi" "$case_dir/fakebin/gh"
}

append_pr_meta_for_current_head() {
  local case_dir=$1 head
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  printf '%s\n' \
    'pr=https://github.com/example/repo/pull/7' \
    "pr_head=$head" >> "$case_dir/state/task-x1.meta"
}

append_pr_meta_url() {
  local case_dir=$1
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
}

commit_tree_from_wt_head() {
  local case_dir=$1 parent=$2 msg=$3 tree
  tree=$(git -C "$case_dir/wt" rev-parse "$parent^{tree}") || return 1
  printf '%s\n' "$msg" | git -C "$case_dir/wt" commit-tree "$tree" -p "$parent"
}

land_equivalent_patch_on_origin_branch() {
  local case_dir=$1 branch=$2 file=$3 content=$4 msg=$5 tmp
  tmp="$case_dir/_equiv"
  git clone -q "$case_dir/origin.git" "$tmp"
  printf '%s\n' "$content" > "$tmp/$file"
  git -C "$tmp" add -- "$file"
  git -C "$tmp" -c user.email=t@t -c user.name=t commit -q -m "$msg"
  git -C "$tmp" push -q origin "HEAD:refs/heads/$branch"
  git -C "$case_dir/project" fetch -q origin "$branch"
  rm -rf "$tmp"
  git -C "$case_dir/project" rev-parse "refs/remotes/origin/$branch"
}

# Override gh-axi so every call fails, simulating an API/network error.
add_gh_axi_error() {
  local case_dir=$1
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = api ]; then
  case "${4:-}" in
    '{base_ref: .base.ref}') printf '%s\n' 'base_ref: main'; exit 0 ;;
    '{default_branch: .default_branch}') printf '%s\n' 'default_branch: main'; exit 0 ;;
  esac
fi
echo "error: gh-axi unavailable" >&2
exit 1
SH
  cat > "$case_dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
echo "error: gh unavailable" >&2
exit 1
SH
  chmod +x "$case_dir/fakebin/gh-axi" "$case_dir/fakebin/gh"
}

# Override fakebin/treehouse so `treehouse return --force <wt>` fails with a
# git "file exists" lock error whenever the worktree's real index.lock is
# present, and succeeds once it is gone. This drives the lock through
# fm-teardown.sh's own retry-then-stale-cleanup logic (teardown_treehouse_return
# in bin/fm-teardown.sh) rather than hand-simulating that logic in the test.
add_lock_aware_treehouse() {
  local case_dir=$1
  cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = return ]; then
  shift
  wt=""
  for a in "$@"; do
    case "$a" in
      --force) ;;
      *) wt=$a ;;
    esac
  done
  lock=$(git -C "$wt" rev-parse --git-path index.lock 2>/dev/null || true)
  case "$lock" in
    /*|'') ;;
    *) lock="$wt/$lock" ;;
  esac
  if [ -n "$lock" ] && [ -e "$lock" ]; then
    echo "fatal: Unable to create '$lock': File exists." >&2
    exit 128
  fi
  exit 0
fi
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
}

# treehouse return fails once with the index.lock signature, then clears the lock
# (simulating a dying crew git process finishing) so the next retry succeeds.
# The first failure always reports the lock path even if the file is removed in
# the same attempt - matching the production race where the lock self-clears
# between the failed return and the supervisor's existence check.
add_transient_lock_treehouse() {
  local case_dir=$1
  cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = return ]; then
  shift
  wt=""
  for a in "$@"; do
    case "$a" in
      --force) ;;
      *) wt=$a ;;
    esac
  done
  lock=$(git -C "$wt" rev-parse --git-path index.lock 2>/dev/null || true)
  case "$lock" in
    /*|'') ;;
    *) lock="$wt/$lock" ;;
  esac
  count_file="${TREEHOUSE_ATTEMPT_FILE:?}"
  count=0
  if [ -f "$count_file" ]; then
    count=$(cat "$count_file")
  fi
  count=$(( count + 1 ))
  printf '%s\n' "$count" > "$count_file"
  if [ "$count" -eq 1 ]; then
    # Emit the real git signature, then drop the lock so a lock-existence-only
    # recovery path would wrongly abort without retrying.
    if [ -n "$lock" ]; then
      echo "fatal: Unable to create '$lock': File exists." >&2
      rm -f "$lock"
    else
      echo "fatal: Unable to create 'index.lock': File exists." >&2
    fi
    exit 128
  fi
  exit 0
fi
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
}

# treehouse return always fails with the lock signature while the lock file
# remains; used to assert exhausted retries still refuse loudly.
add_persistent_lock_treehouse() {
  local case_dir=$1
  cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = return ]; then
  shift
  wt=""
  for a in "$@"; do
    case "$a" in
      --force) ;;
      *) wt=$a ;;
    esac
  done
  lock=$(git -C "$wt" rev-parse --git-path index.lock 2>/dev/null || true)
  case "$lock" in
    /*|'') ;;
    *) lock="$wt/$lock" ;;
  esac
  if [ -z "$lock" ]; then
    lock="index.lock"
  fi
  echo "fatal: Unable to create '$lock': File exists." >&2
  exit 128
fi
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
}

git_index_lock_path() {
  local dir=$1 lock abs_dir
  lock=$(git -C "$dir" rev-parse --git-path index.lock)
  case "$lock" in
    /*) printf '%s\n' "$lock" ;;
    *)
      abs_dir=$(cd "$dir" && pwd -P)
      printf '%s/%s\n' "$abs_dir" "$lock"
      ;;
  esac
}

# fakebin/lsof stub: no process ever holds anything open (lsof's not-found exit
# code), so a lock's staleness is decided by age alone. The cwd scan is a
# separate successful empty query.
add_lsof_no_holder() {
  local case_dir=$1
  cat > "$case_dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" -d cwd "*) exit 0 ;;
esac
exit 1
SH
  chmod +x "$case_dir/fakebin/lsof"
}

# fakebin/lsof stub: a live process holds every queried path open, so a lock is
# never judged stale regardless of its age.
add_lsof_live_holder() {
  local case_dir=$1
  cat > "$case_dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$case_dir/fakebin/lsof"
}

add_lsof_error() {
  local case_dir=$1
  cat > "$case_dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
echo "lsof: simulated failure for ${1:-unknown}" >&2
exit 2
SH
  chmod +x "$case_dir/fakebin/lsof"
}

add_stat_error() {
  local case_dir=$1
  cat > "$case_dir/fakebin/stat" <<'SH'
#!/usr/bin/env bash
echo "stat: simulated failure" >&2
exit 1
SH
  chmod +x "$case_dir/fakebin/stat"
}

add_git_status_lock_failure() {
  local case_dir=$1
  cat > "$case_dir/fakebin/git" <<'SH'
#!/usr/bin/env bash
real=${REAL_GIT_FOR_TEST:?}
dir=
args=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    -C)
      dir=$2
      args+=("$1" "$2")
      shift 2
      ;;
    *)
      args+=("$1")
      shift
      ;;
  esac
done
if [ -n "$dir" ] && [ "${args[2]:-}" = status ] && [ "${args[3]:-}" = --porcelain ]; then
  lock=$("$real" -C "$dir" rev-parse --git-path index.lock 2>/dev/null || true)
  case "$lock" in
    /*|'') ;;
    *) lock="$dir/$lock" ;;
  esac
  if [ -n "$lock" ] && [ -e "$lock" ]; then
    echo "fatal: Unable to create '$lock': File exists." >&2
    exit 128
  fi
fi
exec "$real" "${args[@]}"
SH
  chmod +x "$case_dir/fakebin/git"
}

# Run teardown with PATH mocking. Args: case_dir [extra args...]
run_teardown() {
  local case_dir=$1; shift
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_DATA_OVERRIDE="$case_dir/data" \
  FM_CONFIG_OVERRIDE="$case_dir/config" \
  PATH="$case_dir/fakebin:${FM_TEARDOWN_TEST_PATH:-$PATH}" \
    "$TEARDOWN" task-x1 "$@"
}

# Build the teardown test's executable search path without lsof, regardless of
# whether the host installs it in /usr/bin, /usr/sbin, or a package-manager bin.
make_path_without_lsof() {  # <case-dir>
  local case_dir=$1 path_dir="$1/path-without-lsof" cmd resolved
  mkdir -p "$path_dir"
  for cmd in awk bash basename cat chmod cp cut date dirname env find git grep head hostname id ln \
    mkdir mktemp mv node od perl ps readlink realpath rm sed sh sleep sort stat tail timeout tr uname wc xargs; do
    resolved=$(command -v "$cmd" 2>/dev/null) || continue
    case "$resolved" in /*) ln -sf "$resolved" "$path_dir/$cmd" ;; esac
  done
  printf '%s\n' "$path_dir"
}

test_build_output_pruning() {
  local case_dir flavor rc
  for flavor in rust non-rust refused reacquired; do
    case_dir=$(make_case "build-$flavor")
    write_meta "$case_dir" local-only ship
    printf 'target/\n' > "$case_dir/wt/.gitignore"
    [ "$flavor" = non-rust ] || touch "$case_dir/wt/Cargo.toml"
    git -C "$case_dir/wt" add .
    git -C "$case_dir/wt" commit -qm 'project manifest'
    if [ "$flavor" != refused ]; then add_fork_with_pushed_branch "$case_dir"; fi
    mkdir "$case_dir/wt/target"
    echo binary > "$case_dir/wt/target/test-binary"
    if [ "$flavor" = reacquired ]; then
      cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = return ]; then
  wt=${@: -1}
  [ ! -e "$wt/target" ] || exit 91
  mkdir "$wt/target"
  printf 'new-owner-output\n' > "$wt/target/new-owner"
fi
SH
    fi
    rc=0
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    case "$flavor" in
      rust)
        expect_code 0 "$rc" 'Rust teardown succeeds'
        [ ! -e "$case_dir/wt/target" ] || fail 'returned Rust copy retains target'
        ;;
      non-rust)
        expect_code 0 "$rc" 'non-Rust teardown succeeds'
        [ -f "$case_dir/wt/target/test-binary" ] || fail 'non-Rust target was deleted'
        ;;
      reacquired)
        expect_code 0 "$rc" 'acquisition after return does not interrupt teardown'
        [ ! -e "$case_dir/state/task-x1.meta" ] || fail 'old task metadata survives return'
        [ "$(cat "$case_dir/wt/target/new-owner")" = new-owner-output ] \
          || fail 'new owner output changed after return'
        ;;
      refused)
        [ "$rc" -ne 0 ] || fail 'unlanded work was accepted'
        [ -f "$case_dir/wt/target/test-binary" ] || fail 'refused teardown pruned output'
        ;;
    esac
    pass "build output: $flavor"
  done
}

# Footprint post-condition: after the return prune, a copy whose ignored
# footprint still exceeds FM_POOL_COPY_BUDGET_GB is neither returned to the
# pool nor retired; the refusal names the largest paths and leaves every
# record intact. --footprint-override --reason <text> proceeds and logs why.
make_footprint_case() {  # <name> <ignored-blob-bytes> [cargo]
  local name=$1 bytes=$2 cargo=${3:-} case_dir
  case_dir=$(make_case "footprint-$name")
  write_meta "$case_dir" local-only ship
  printf 'target/\nscratch/\n' > "$case_dir/wt/.gitignore"
  [ -z "$cargo" ] || touch "$case_dir/wt/Cargo.toml"
  git -C "$case_dir/wt" add .
  git -C "$case_dir/wt" commit -qm 'project manifest'
  add_fork_with_pushed_branch "$case_dir"
  if [ -n "$cargo" ]; then
    mkdir "$case_dir/wt/target"
    head -c "$bytes" /dev/zero | tr '\0' x > "$case_dir/wt/target/build-blob"
  else
    mkdir "$case_dir/wt/scratch"
    head -c "$bytes" /dev/zero | tr '\0' x > "$case_dir/wt/scratch/blob"
  fi
  cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_TREEHOUSE_LOG"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
  : > "$case_dir/treehouse.log"
  printf '%s\n' "$case_dir"
}

run_footprint_teardown() {  # <case-dir> [args...]
  local case_dir=$1; shift
  FM_FAKE_TREEHOUSE_LOG="$case_dir/treehouse.log" FM_POOL_COPY_BUDGET_GB=0.00001 \
    run_teardown "$case_dir" "$@" > "$case_dir/stdout" 2> "$case_dir/stderr"
}

test_footprint_gate_refuses_over_budget_copy() {
  local case_dir rc=0 err
  case_dir=$(make_footprint_case over 65536)
  run_footprint_teardown "$case_dir" || rc=$?
  err=$(cat "$case_dir/stderr")
  [ "$rc" -ne 0 ] || fail "an over-budget copy was returned to the pool"$'\n'"$err"
  assert_contains "$err" 'REFUSED: copy over footprint budget' 'refusal shape missing'
  assert_contains "$err" "$case_dir/wt/scratch/blob" 'refusal did not name the offending path'
  assert_present "$case_dir/wt/scratch/blob" 'refused teardown removed ignored scratch'
  assert_present "$case_dir/state/task-x1.meta" 'refused teardown retired the task record'
  assert_no_grep '^teardown_at=' "$case_dir/state/task-x1.meta" \
    'refused teardown stamped teardown_at on a copy it kept out of the pool'
  assert_no_grep 'return' "$case_dir/treehouse.log" 'refused teardown still returned the copy'
  pass 'footprint gate: an over-budget copy is refused with its largest paths and every record intact'
}

test_footprint_gate_retires_under_budget_copy() {
  local case_dir rc=0
  case_dir=$(make_footprint_case under 1024)
  run_footprint_teardown "$case_dir" || rc=$?
  expect_code 0 "$rc" "an under-budget copy must be returned"$'\n'"$(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" 'under-budget teardown left the task record'
  assert_grep 'return --force' "$case_dir/treehouse.log" 'under-budget copy was not returned'
  pass 'footprint gate: an under-budget copy is returned and its record retired'
}

test_footprint_gate_measures_after_return_prune() {
  local case_dir rc=0
  case_dir=$(make_footprint_case pruned 65536 cargo)
  run_footprint_teardown "$case_dir" || rc=$?
  expect_code 0 "$rc" "prunable build output must not count against the budget"$'\n'"$(cat "$case_dir/stderr")"
  assert_absent "$case_dir/wt/target" 'return prune did not run before the footprint measurement'
  assert_absent "$case_dir/state/task-x1.meta" 'pruned copy was not retired'
  pass 'footprint gate: the return prune runs before the measurement'
}

test_footprint_override_proceeds_and_logs_reason() {
  local case_dir rc=0
  case_dir=$(make_footprint_case override 65536)
  run_footprint_teardown "$case_dir" --footprint-override --reason 'captain keeps the warm cache' || rc=$?
  expect_code 0 "$rc" "the override must return the copy"$'\n'"$(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" 'override did not retire the task record'
  assert_grep 'return --force' "$case_dir/treehouse.log" 'override did not return the copy'
  assert_grep 'footprint-override' "$case_dir/state/teardown.log" 'override was not logged'
  assert_grep 'captain keeps the warm cache' "$case_dir/state/teardown.log" 'override reason was not logged'
  assert_grep 'task=task-x1' "$case_dir/state/teardown.log" 'override log does not name the task'
  pass 'footprint gate: --footprint-override --reason proceeds and records the reason'

  case_dir=$(make_footprint_case override-noreason 65536)
  rc=0
  run_footprint_teardown "$case_dir" --footprint-override || rc=$?
  [ "$rc" -ne 0 ] || fail 'an override without a reason was accepted'
  assert_present "$case_dir/state/task-x1.meta" 'a rejected override retired the task record'
  assert_no_grep 'return' "$case_dir/treehouse.log" 'a rejected override returned the copy'
  pass 'footprint gate: --footprint-override without --reason is rejected before any change'
}

test_footprint_failed_listing_refuses() {
  local case_dir index rc=0 output
  case_dir=$(make_footprint_case failed-listing 1024)
  index=$(git -C "$case_dir/wt" rev-parse --git-path index)
  printf 'broken index\n' > "$index"
  output=$("$ROOT/bin/fm-pool-footprint.sh" measure "$case_dir/wt" 2> "$case_dir/measure.err") || rc=$?
  [ "$rc" -ne 0 ] && [ -z "$output" ] || fail 'failed listing was accepted as a zero footprint'
  rc=0
  "$ROOT/bin/fm-pool-footprint.sh" report "$case_dir/wt" > "$case_dir/report" 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail 'report accepted a failed listing'
  rc=0
  touch "$index.lock"
  run_footprint_teardown "$case_dir" --force || rc=$?
  [ "$rc" -ne 0 ] || fail 'forced teardown accepted a corrupt index'
  assert_contains "$(cat "$case_dir/stderr")" 'cannot measure' 'measurement failure did not reach teardown'
  assert_present "$case_dir/state/task-x1.meta" 'measurement failure retired the record'
  assert_no_grep 'return' "$case_dir/treehouse.log" 'measurement failure returned the copy'
  pass 'failed ignored listing refuses measurement, reporting, and forced teardown'
}

test_footprint_literal_paths() {
  local case_dir path output expected total baseline escaped link_size rc=0
  case_dir=$(make_footprint_case literal-paths 1024)
  baseline=$("$ROOT/bin/fm-pool-footprint.sh" measure "$case_dir/wt")
  path=$'scratch/é "quote"\tback\\slash\n9999999'
  mv "$case_dir/wt/scratch/blob" "$case_dir/wt/$path"
  total=$("$ROOT/bin/fm-pool-footprint.sh" measure "$case_dir/wt") || fail 'literal child path could not be measured'
  [ "$baseline" = "$total" ] || fail 'newline in a filename changed its measured size'
  output=$("$ROOT/bin/fm-pool-footprint.sh" report "$case_dir/wt") || fail 'literal child path could not be reported'
  printf -v escaped '%q' "$case_dir/wt/$path"
  assert_contains "$output" "$escaped" 'report lost the literal child path'
  path=$'scratch-é\t"quoted"\n7777777'
  mv "$case_dir/wt/scratch" "$case_dir/wt/$path"
  printf 'scratch*/\n' >> "$case_dir/wt/.gitignore"
  git -C "$case_dir/wt" add .gitignore
  git -C "$case_dir/wt" commit -qm 'ignore literal scratch names'
  expected=$(du -sk "$case_dir/wt/$path")
  expected=${expected%%$'\t'*}
  total=$("$ROOT/bin/fm-pool-footprint.sh" measure "$case_dir/wt") || fail 'literal Git entry could not be measured'
  [ "$total" -eq "$((expected * 1024))" ] || fail 'literal Git entry has the wrong footprint'
  ln -s "$case_dir/wt/$path" "$case_dir/wt/scratch-link"
  printf 'scratch-link\n' >> "$case_dir/wt/.gitignore"
  link_size=$(du -sk "$case_dir/wt/scratch-link")
  link_size=${link_size%%$'\t'*}
  total=$("$ROOT/bin/fm-pool-footprint.sh" measure "$case_dir/wt") || fail 'symlink entry could not be measured'
  [ "$total" -eq "$(((expected + link_size) * 1024))" ] || fail 'measurement followed a symlink'
  rm "$case_dir/wt/scratch-link"
  run_footprint_teardown "$case_dir" --force || rc=$?
  expect_code 0 "$rc" "literal under-budget paths blocked teardown: $(cat "$case_dir/stderr")"
  pass 'measurement and reports preserve literal Git and child paths without following symlinks'
}

test_footprint_forced_descendants() {
  local case_dir home child_state child_wt nested rc
  for nested in no yes; do
    case_dir=$(make_footprint_case "child-$nested" 1024)
    write_meta "$case_dir" local-only secondmate
    configure_secondmate_with_tmux_children "$case_dir"
    home="$case_dir/secondmate-home"
    child_state="$home/state"
    child_wt="$case_dir/child-a-wt"
    if [ "$nested" = yes ]; then
      mkdir -p "$home/nested/state" "$home/nested/data" "$home/nested/config" "$home/nested/projects"
      printf '%s\n' nested-sm > "$home/nested/.fm-secondmate-home"
      mv "$home/state/child-a.meta" "$home/state/child-a.status" "$home/nested/state/"
      child_state="$home/nested/state"
      fm_write_meta "$home/state/nested-sm.meta" \
        "window=firstmate:fm-nested-sm" "endpoint_task_id=nested-sm" \
        "worktree=$case_dir/wt" "project=$case_dir/project" \
        "kind=secondmate" "mode=local-only" "home=$home/nested"
    fi
    printf 'scratch/\n' > "$child_wt/.gitignore"
    mkdir -p "$child_wt/scratch"
    head -c 65536 /dev/zero > "$child_wt/scratch/blob"
    rc=0
    run_footprint_teardown "$case_dir" --force || rc=$?
    [ "$rc" -ne 0 ] || fail 'forced retirement returned an over-budget descendant'
    assert_contains "$(cat "$case_dir/stderr")" 'REFUSED: copy over footprint budget' 'descendant bypassed footprint gate'
    assert_present "$child_wt/scratch/blob" 'refusal fell through to child deletion'
    assert_present "$child_state/child-a.meta" 'refusal retired child metadata'
    assert_present "$child_state/child-a.status" 'refusal retired child status'
    assert_present "$case_dir/state/task-x1.meta" 'refusal retired parent metadata'
    assert_no_grep "return --force $child_wt" "$case_dir/treehouse.log" 'refused child was returned'
    if [ "$nested" = yes ]; then
      assert_present "$home/state/nested-sm.meta" 'refusal retired nested parent metadata'
    fi
    rc=0
    run_footprint_teardown "$case_dir" --force --footprint-override --reason 'retain descendant cache' || rc=$?
    expect_code 0 "$rc" "descendant override failed: $(cat "$case_dir/stderr")"
    assert_grep "return --force $child_wt" "$case_dir/treehouse.log" 'override did not return descendant'
    assert_grep 'retain descendant cache' "$case_dir/state/teardown.log" 'descendant override reason was not logged'
  done
  pass 'forced retirement gates direct and nested descendants and preserves records on refusal'
}

test_local_only_fork_remote_allows() {
  local case_dir rc
  case_dir=$(make_case fork-allow)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "fix the thing"
  add_fork_with_pushed_branch "$case_dir"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "fork-allow: teardown should succeed when HEAD is on a fork remote"
  ! grep -q REFUSED "$case_dir/stderr" || fail "fork-allow: teardown printed a REFUSED line"
  pass "local-only worktree with HEAD on a fork remote is torn down (fix holds)"
}

test_teardown_preserves_open_pr_poll_when_compatible() {
  local case_dir out
  case_dir=$(make_case tasks-axi-reminder)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  mkdir -p "$case_dir/data"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$case_dir/data/backlog.md"
  FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" \
    PATH="$case_dir/fakebin:$PATH" "$PR_CHECK" task-x1 https://github.com/example/repo/pull/7 >/dev/null \
    || fail "could not arm open PR poll fixture"
  add_compatible_tasks_axi "$case_dir"

  out=$(FM_FAKE_TASKS_LOG="$case_dir/tasks.log" run_teardown "$case_dir") || fail "teardown failed with compatible tasks-axi"
  grep -E '^(done|reopen) task-x1' "$case_dir/tasks.log" >/dev/null \
    && fail "teardown changed the open PR backlog outcome: $(cat "$case_dir/tasks.log")"
  [ -f "$case_dir/state/task-x1.meta" ] \
    && [ -f "$case_dir/state/task-x1.check.sh" ] \
    && [ -f "$case_dir/state/task-x1.pr-poll" ] \
    && [ -f "$case_dir/state/task-x1.pr-poll-registration" ] \
    || fail "teardown orphaned the open PR from its durable poll pair"
  printf '%s\n' "$out" | grep -F 'remains In flight under its armed merge poll' >/dev/null \
    || fail "teardown did not report the preserved open PR lifecycle: $out"
  printf '%s\n' "$out" > "$case_dir/output"
  assert_no_grep 'teardown task-x1 complete' "$case_dir/output" "partial cleanup falsely reported task completion"
  assert_grep 'cleanup deferred with task records retained' "$case_dir/output" "partial cleanup did not explain retained records"
  pass "teardown preserves an open PR as poll-owned in-flight work"
}

test_teardown_without_backlog_reports_and_proceeds() {
  local case_dir out
  case_dir=$(make_case no-backlog-present)
  write_meta "$case_dir" local-only ship
  add_compatible_tasks_axi "$case_dir"

  out=$(run_teardown "$case_dir") || fail "teardown refused a home with no backlog"
  printf '%s\n' "$out" | grep -F 'cleanup for task-x1 proceeded with no backlog present' >/dev/null \
    || fail "teardown did not explicitly report row-less cleanup: $out"
  [ ! -f "$case_dir/state/task-x1.meta" ] \
    || fail "teardown did not retire task state after reporting the absent backlog"
  pass "teardown reports and proceeds when the home has no backlog"
}

test_teardown_refuses_when_backlog_row_is_missing() {
  local case_dir rc=0
  case_dir=$(make_case missing-backlog-row)
  write_meta "$case_dir" local-only ship
  mkdir -p "$case_dir/data"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$case_dir/data/backlog.md"
  add_compatible_tasks_axi "$case_dir"
  # No worktree left to inspect, so no landed-work proof runs and no durable
  # landing receipt exists: the missing row is backed by no evidence at all.
  rm -rf "$case_dir/wt"

  FM_FAKE_TASKS_SHOW_MISSING=1 run_teardown "$case_dir" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "teardown tolerated a missing row backed by no landed evidence"
  assert_grep 'task task-x1 is absent from the backlog and no durable evidence proves its work landed' \
    "$case_dir/stderr" "teardown did not identify the unevidenced missing record"
  [ -f "$case_dir/state/task-x1.meta" ] \
    || fail "teardown retired task state after the lifecycle write failed"
  pass "teardown refuses a missing row that no landed evidence backs"
}

# Give the case its own real tasks-axi backlog whose completed-history retention
# keeps exactly one Done entry, so the tests below prune a finished record by
# driving retention instead of depending on how many entries happen to exist.
add_retention_backlog() {  # <case-dir>
  local case_dir=$1
  mkdir -p "$case_dir/data"
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\narchive = "data/done-archive.md"\ndone_keep = 1\n' \
    > "$case_dir/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$case_dir/data/backlog.md"
}

# Add <id> and close it Done against <pr>, in the case's own backlog.
complete_task_with_pr() {  # <case-dir> <id> <pr-url>
  ( cd "$1" && tasks-axi add "$2" "$2 fixture" >/dev/null && tasks-axi "done" "$2" --pr "$3" >/dev/null )
}

# Run teardown with the case dir as the firstmate home, so the real tasks-axi
# reads the case's own .tasks.toml and backlog instead of the repo's.
run_teardown_in_home() {  # <case-dir> [extra args...]
  local case_dir=$1
  shift
  ( export FM_HOME="$case_dir"; run_teardown "$case_dir" "$@" )
}

# Complete task-x1, then complete a second task so retention prunes task-x1's
# Done entry, and confirm the record really is gone before teardown runs.
prune_completed_task_x1() {  # <case-dir>
  local case_dir=$1
  complete_task_with_pr "$case_dir" task-x1 https://github.com/example/repo/pull/7
  complete_task_with_pr "$case_dir" task-x2 https://github.com/example/repo/pull/8
  ( cd "$case_dir" && tasks-axi show task-x1 >/dev/null 2>&1 ) \
    && fail "completed-history retention did not prune the task-x1 record"
  return 0
}

test_pruned_backlog_record_with_landed_work_is_torn_down() {
  local case_dir out
  command -v tasks-axi >/dev/null 2>&1 || {
    echo "skip: tasks-axi not found (pruned-record cleanup)"
    return 0
  }
  case_dir=$(make_case pruned-record-landed)
  write_meta "$case_dir" no-mistakes ship
  add_retention_backlog "$case_dir"
  wt_commit_file "$case_dir" landed.txt "landed work"
  land_on_origin_main "$case_dir" landed.txt "landed work"
  prune_completed_task_x1 "$case_dir"

  out=$(run_teardown_in_home "$case_dir") \
    || fail "cleanup refused a landed task whose Done record retention had pruned"
  printf '%s\n' "$out" | grep -F 'no backlog record' >/dev/null \
    || fail "cleanup did not report the pruned record: $out"
  printf '%s\n' "$out" | grep -F 'verified-landed-worktree' >/dev/null \
    || fail "cleanup did not name the landed-work evidence it proceeded on: $out"
  [ ! -f "$case_dir/state/task-x1.meta" ] \
    || fail "cleanup left the finished task's state stranded after the pruned record"
  pass "a finished task whose record retention pruned is cleaned up without hand recovery"
}

test_pruned_backlog_record_with_stale_receipt_refuses_pushed_work() {
  local case_dir pr_head merge_commit evidence rc=0
  command -v tasks-axi >/dev/null 2>&1 || {
    echo "skip: tasks-axi not found (pruned-record stale receipt)"
    return 0
  }
  case_dir=$(make_case pruned-record-stale-receipt)
  write_meta "$case_dir" no-mistakes ship
  add_retention_backlog "$case_dir"
  wt_commit_file "$case_dir" landed.txt "landed work"
  pr_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  append_pr_meta_for_current_head "$case_dir"
  land_on_origin_main "$case_dir" landed.txt "landed work"
  merge_commit=$(git -C "$case_dir/origin.git" rev-parse main)
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"
  printf '%s\n' 'schema=fm-task-launch.v1' 'task_id=task-x1' \
    'spawned_at=2026-09-02T12:00:00Z' > "$case_dir/state/task-x1.launch-receipt"
  mkdir -p "$case_dir/data/pr-merges"
  printf '%s\n' 'schema=fm-pr-merge.v3' 'task_id=task-x1' \
    'pr=https://github.com/example/repo/pull/7' 'repository=example/repo' \
    'default_branch=main' "merge_commit=$merge_commit" \
    'spawned_at=2026-09-02T12:00:00Z' 'phase=merged' 'authorization=live-meta' \
    'prepared_epoch=1' 'merged_at=2026-09-02T12:01:00Z' \
    > "$case_dir/data/pr-merges/task-x1.receipt"
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = api ]; then
  case "${4:-}" in
    '{base_ref: .base.ref}') printf '%s\n' 'base_ref: main'; exit 0 ;;
    '{default_branch: .default_branch}') printf '%s\n' 'default_branch: main'; exit 0 ;;
  esac
fi
case "${2:-}" in
  */compare/*) printf '%s\n' 'status: ahead' ;;
  */repos/*) printf '%s\n' 'default_branch: main' ;;
  *) exit 1 ;;
esac
SH
  prune_completed_task_x1 "$case_dir"
  wt_commit_file "$case_dir" pending.txt "additional unmerged work"
  git -C "$case_dir/wt" push -q origin HEAD:refs/heads/fm/task-x1
  git -C "$case_dir/project" fetch -q origin fm/task-x1
  evidence=$(FM_HOME="$case_dir" PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-backlog-integrity.sh" landed-evidence task-x1) \
    || fail "stale receipt fixture did not retain valid launch-bound evidence"
  [ "$evidence" = merged-pr ] || fail "stale receipt fixture lacks merged-PR evidence"

  run_teardown_in_home "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "stale merge receipt authorized cleanup of subsequently pushed work"
  assert_grep 'no durable evidence proves its work landed' "$case_dir/stderr" \
    "cleanup did not refuse current unlanded work at the absent-row boundary"
  [ -d "$case_dir/wt" ] && [ -f "$case_dir/state/task-x1.meta" ] \
    && [ -f "$case_dir/state/task-x1.launch-receipt" ] \
    || fail "cleanup lost the worktree or task state despite current unlanded work"
  [ "$(cat "$case_dir/wt/pending.txt")" = "additional unmerged work" ] \
    || fail "cleanup changed the preserved unlanded work"
  pass "stale launch-bound receipt cannot authorize pushed work after retention"
}

test_pruned_backlog_record_with_replayed_patch_refuses_pushed_parent() {
  local case_dir parent_head pr_head rc=0
  command -v tasks-axi >/dev/null 2>&1 || {
    echo "skip: tasks-axi not found (pruned-record replayed patch)"
    return 0
  }
  case_dir=$(make_case pruned-record-replayed-patch)
  write_meta "$case_dir" no-mistakes ship
  add_retention_backlog "$case_dir"
  wt_commit_file "$case_dir" local-parent.txt parent "local parent"
  parent_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/wt" push -q origin "$parent_head:refs/heads/fm/task-x1"
  git -C "$case_dir/project" fetch -q origin fm/task-x1
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  append_pr_meta_url "$case_dir"
  pr_head=$(land_equivalent_patch_on_origin_branch "$case_dir" pr-head feature.txt hello "add feature")
  land_on_origin_main "$case_dir" feature.txt hello
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"
  prune_completed_task_x1 "$case_dir"

  run_teardown_in_home "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "replayed patch concealed pushed unmerged parent after retention"
  assert_grep 'no durable evidence proves its work landed' "$case_dir/stderr" \
    "replayed patch did not reach the stricter absent-row proof"
  [ -d "$case_dir/wt" ] && [ -f "$case_dir/state/task-x1.meta" ] \
    || fail "cleanup lost the worktree or task state with a pushed unmerged parent"
  [ "$(cat "$case_dir/wt/local-parent.txt")" = parent ] \
    || fail "cleanup changed the preserved parent work"
  pass "pruned record requires proof covering the pushed parent of a replayed patch"
}

test_pruned_backlog_record_with_pushed_open_pr_preserves_poll() {
  local case_dir rc=0
  command -v tasks-axi >/dev/null 2>&1 || {
    echo "skip: tasks-axi not found (pruned-record open PR)"
    return 0
  }
  case_dir=$(make_case pruned-record-open-pr)
  write_meta "$case_dir" no-mistakes ship
  add_retention_backlog "$case_dir"
  wt_commit_file "$case_dir" pending.txt "unmerged work"
  add_fork_with_pushed_branch "$case_dir"
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  cat > "$case_dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf 'OPEN\t%s\n' "$(git rev-parse HEAD)"
SH
  FM_HOME="$case_dir" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" \
    PATH="$case_dir/fakebin:$PATH" "$PR_CHECK" task-x1 https://github.com/example/repo/pull/7 >/dev/null \
    || fail "could not arm pruned open PR poll fixture"
  prune_completed_task_x1 "$case_dir"

  run_teardown_in_home "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "cleanup accepted a pushed open PR after retention"
  assert_grep 'remains under its armed merge poll' "$case_dir/stderr" \
    "cleanup did not report the preserved merge poll"
  [ -d "$case_dir/wt" ] && [ -f "$case_dir/state/task-x1.meta" ] \
    && [ -f "$case_dir/state/task-x1.check.sh" ] \
    && [ -f "$case_dir/state/task-x1.pr-poll" ] \
    && [ -f "$case_dir/state/task-x1.pr-poll-registration" ] \
    || fail "cleanup lost the unmerged task or its poll pair"
  rm "$case_dir/state/task-x1.check.sh"
  rc=0
  run_teardown_in_home "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "remote reachability alone authorized absent-row cleanup"
  assert_grep 'no durable evidence proves its work landed' "$case_dir/stderr" \
    "cleanup accepted pushed work without landing evidence"
  [ -d "$case_dir/wt" ] && [ -f "$case_dir/state/task-x1.meta" ] \
    || fail "cleanup lost unmerged work without an armed poll"
  pass "pruned open PR retains its worktree and merge poll despite remote reachability"
}

test_pruned_backlog_record_with_unlanded_work_still_refuses() {
  local case_dir rc=0
  command -v tasks-axi >/dev/null 2>&1 || {
    echo "skip: tasks-axi not found (pruned-record refusal)"
    return 0
  }
  case_dir=$(make_case pruned-record-unlanded)
  write_meta "$case_dir" local-only ship
  add_retention_backlog "$case_dir"
  # Committed but on no remote, not in the default branch, and with no landing
  # receipt: the work is genuinely unlanded.
  wt_commit "$case_dir" "unlanded work"
  prune_completed_task_x1 "$case_dir"

  run_teardown_in_home "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "cleanup discarded unlanded work once the record was pruned"
  assert_grep 'REFUSED' "$case_dir/stderr" \
    "cleanup did not refuse unlanded work whose record retention had pruned"
  [ -f "$case_dir/state/task-x1.meta" ] \
    || fail "cleanup retired task state despite refusing unlanded work"
  [ -d "$case_dir/wt" ] || fail "cleanup removed the worktree holding unlanded work"
  pass "unlanded work still refuses cleanup after retention prunes its record"
}

test_teardown_manual_backend_prompts_hand_edit_even_when_tasks_axi_present() {
  local case_dir out
  case_dir=$(make_case tasks-axi-manual-optout)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  printf '%s\n' manual > "$case_dir/config/backlog-backend"
  mkdir -p "$case_dir/data"
  printf '## In flight\n- **task-x1** - Manual lifecycle fixture\n\n## Queued\n\n## Done\n' \
    > "$case_dir/data/backlog.md"
  add_compatible_tasks_axi "$case_dir"

  out=$(run_teardown "$case_dir") || fail "teardown failed with manual backlog backend"
  printf '%s\n' "$out" | grep -F 'Update data/backlog.md - move task-x1 to Done' >/dev/null \
    || fail "teardown did not prompt manual backlog update under opt-out: $out"
  printf '%s\n' "$out" | grep -F 'tasks-axi done' >/dev/null \
    && fail "teardown prompted tasks-axi despite manual backend opt-out: $out"
  pass "teardown honors config/backlog-backend=manual even when tasks-axi is compatible"
}

test_manual_teardown_refuses_missing_backlog_row() {
  local case_dir rc=0
  case_dir=$(make_case manual-missing-backlog-row)
  write_meta "$case_dir" local-only ship
  printf '%s\n' manual > "$case_dir/config/backlog-backend"
  mkdir -p "$case_dir/data"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$case_dir/data/backlog.md"
  rm -rf "$case_dir/wt"

  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "manual cleanup tolerated a missing backlog row"
  assert_grep 'task task-x1 is absent from the backlog and no durable evidence proves its work landed' \
    "$case_dir/stderr" "manual cleanup did not identify the unevidenced missing row"
  [ -f "$case_dir/state/task-x1.meta" ] \
    || fail "manual cleanup retired task state after missing-row refusal"
  pass "manual cleanup refuses an existing backlog without its task row"
}

test_manual_teardown_refuses_unverifiable_backlog() {
  local case_dir rc=0
  case_dir=$(make_case manual-unverifiable-backlog)
  write_meta "$case_dir" local-only ship
  printf '%s\n' manual > "$case_dir/config/backlog-backend"
  mkdir -p "$case_dir/data/backlog.md"

  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "manual cleanup treated unverifiable backlog data as absent"
  assert_grep 'could not verify the backlog record for task-x1' "$case_dir/stderr" \
    "manual cleanup did not report unverifiable backlog data"
  [ -f "$case_dir/state/task-x1.meta" ] \
    || fail "manual cleanup retired task state after verification refusal"
  pass "manual cleanup refuses unverifiable backlog data"
}

test_local_only_truly_unpushed_refuses() {
  local case_dir rc
  case_dir=$(make_case truly-unpushed)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "unpushed work"
  # No fork, no push to origin, not merged into main.

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "truly-unpushed: teardown should refuse"
  grep -q REFUSED "$case_dir/stderr" || fail "truly-unpushed: no REFUSED line in stderr"
  pass "local-only worktree with truly unpushed work is refused (safety preserved)"
}

test_local_only_merged_to_local_main_allows() {
  local case_dir rc
  case_dir=$(make_case merged-main)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "merged work"
  # Fast-forward the project's main to the worktree's HEAD commit so HEAD is
  # reachable from main. update-ref works whether or not main is checked out,
  # and the worktree shares the project's object db so the commit is visible.
  local wt_head
  wt_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/project" update-ref refs/heads/main "$wt_head"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "merged-main: teardown should succeed when work is merged into local main"
  ! grep -q REFUSED "$case_dir/stderr" || fail "merged-main: teardown printed a REFUSED line"
  pass "local-only worktree with work merged into local main is torn down (no regression)"
}

test_no_mistakes_origin_remote_allows() {
  local case_dir rc
  case_dir=$(make_case nm-origin)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  # Push the task branch to origin and fetch so the worktree sees it.
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "nm-origin: teardown should succeed when HEAD is on origin"
  ! grep -q REFUSED "$case_dir/stderr" || fail "nm-origin: teardown printed a REFUSED line"
  grep -F 'cleanup for task-x1 proceeded with no backlog present' "$case_dir/stdout" >/dev/null \
    || fail "nm-origin: teardown did not report the absent backlog"
  pass "no-mistakes worktree with HEAD on origin is torn down (no regression)"
}

test_no_mistakes_truly_unpushed_refuses() {
  local case_dir rc
  case_dir=$(make_case nm-unpushed)
  write_meta "$case_dir" no-mistakes ship
  # Real content that is not pushed, has no PR (default gh-axi mock), and never
  # landed on origin/main: genuinely unlanded work that must still refuse.
  wt_commit_file "$case_dir" feature.txt hello "unpushed work"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "nm-unpushed: teardown should refuse"
  grep -q REFUSED "$case_dir/stderr" || fail "nm-unpushed: no REFUSED line in stderr"
  pass "no-mistakes worktree with genuinely unlanded work is refused (safety preserved)"
}

test_squash_merged_branch_deleted_allows() {
  local case_dir rc pr_head
  case_dir=$(make_case squash-merged)
  write_meta "$case_dir" no-mistakes ship
  # Real branch content that is NOT pushed and NOT on origin/main: a squash merge
  # rewrote it into a different commit on main and auto-deleted the head branch, so
  # HEAD is unreachable from every remote-tracking branch. The matching merged PR is
  # the only signal that the work landed.
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  append_pr_meta_for_current_head "$case_dir"
  pr_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "squash-merged: teardown should succeed when the PR is merged"
  ! grep -q REFUSED "$case_dir/stderr" || fail "squash-merged: teardown printed a REFUSED line"
  pass "squash-merged + deleted-branch worktree (PR merged) is torn down (the fix)"
}

test_squash_merged_pr_allows_when_head_ancestor_of_pr_head() {
  local case_dir rc local_head pr_head
  case_dir=$(make_case squash-ancestor)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  append_pr_meta_url "$case_dir"
  local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  pr_head=$(commit_tree_from_wt_head "$case_dir" "$local_head" "no-mistakes follow-up")
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "squash-ancestor: teardown should succeed when local HEAD is in the merged PR head"
  ! grep -q REFUSED "$case_dir/stderr" || fail "squash-ancestor: teardown printed a REFUSED line"
  pass "squash-merged PR accepts a local HEAD that is an ancestor of the final PR head"
}

test_no_pr_recorded_discovers_merged_pr_by_branch_allows() {
  local case_dir rc local_head pr_head
  case_dir=$(make_case no-pr-branch-discovery)
  write_meta "$case_dir" no-mistakes ship
  # Reproduces the real false-refusal report exactly, with NO pr=/pr_head=
  # recorded in meta at all (fm-pr-check.sh was never run, e.g. a yolo merge on
  # a repo with no PR CI so the "checks green" trigger that fires it never
  # happened): a branch with a commit, a no-mistakes auto-fix commit pushed on
  # top that never made it back into the local worktree, a squash merge onto
  # main under a brand-new SHA, and the head branch deleted (simulated here by
  # never pushing fm/task-x1 at all, so no refs/remotes/origin/fm/task-x1
  # exists to make HEAD "reachable").
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  pr_head=$(commit_tree_from_wt_head "$case_dir" "$local_head" "no-mistakes auto-fix")
  land_on_origin_main "$case_dir" feature.txt hello
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"
  # No append_pr_meta_* call: state/task-x1.meta has no pr= or pr_head= line.

  ! grep -qE '^(pr|pr_head)=' "$case_dir/state/task-x1.meta" \
    || fail "no-pr-branch-discovery: test setup bug, meta unexpectedly has a pr= line"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "no-pr-branch-discovery: teardown should succeed by discovering the merged PR from the branch name"
  ! grep -q REFUSED "$case_dir/stderr" || fail "no-pr-branch-discovery: teardown printed a REFUSED line"
  pass "teardown discovers a merged PR by branch name and tears down when no pr= was ever recorded"
}

test_squash_merged_pr_allows_replayed_unpushed_patch() {
  local case_dir rc parent_head pr_head
  case_dir=$(make_case squash-replayed-patch)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" local-parent.txt parent "local parent"
  parent_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/wt" push -q origin "$parent_head:refs/heads/fm/task-x1"
  git -C "$case_dir/project" fetch -q origin fm/task-x1
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  append_pr_meta_url "$case_dir"
  pr_head=$(land_equivalent_patch_on_origin_branch "$case_dir" pr-head feature.txt hello "add feature")
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "squash-replayed-patch: teardown should succeed when unpushed local patch is in the merged PR head"
  ! grep -q REFUSED "$case_dir/stderr" || fail "squash-replayed-patch: teardown printed a REFUSED line"
  pass "squash-merged PR accepts replayed unpushed local patches contained in the PR head"
}

test_merged_pr_with_later_local_commit_refuses() {
  local case_dir rc pr_head
  case_dir=$(make_case stale-pr-head)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  append_pr_meta_for_current_head "$case_dir"
  pr_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  wt_commit_file "$case_dir" later.txt local-only "local follow-up"
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "stale-pr-head: teardown should refuse when HEAD moved after PR recording"
  grep -q REFUSED "$case_dir/stderr" || fail "stale-pr-head: no REFUSED line in stderr"
  pass "merged PR does not allow teardown after a later local commit"
}

test_pr_check_does_not_refresh_stale_pr_head() {
  local case_dir rc pr_head new_head count
  case_dir=$(make_case pr-check-stale)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  pr_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  PATH="$case_dir/fakebin:$PATH" \
    "$PR_CHECK" task-x1 https://github.com/example/repo/pull/7 >/dev/null

  wt_commit_file "$case_dir" later.txt local-only "local follow-up"
  new_head=$(git -C "$case_dir/wt" rev-parse HEAD)

  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  PATH="$case_dir/fakebin:$PATH" \
    "$PR_CHECK" task-x1 https://github.com/example/repo/pull/7 >/dev/null

  count=$(grep -c '^pr_head=' "$case_dir/state/task-x1.meta" || true)
  expect_code 1 "$count" "pr-check-stale: stale rerun should not append a second pr_head"
  ! grep -qxF "pr_head=$new_head" "$case_dir/state/task-x1.meta" \
    || fail "pr-check-stale: stale rerun recorded the later local HEAD"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "pr-check-stale: teardown should refuse after a later local commit"
  grep -q REFUSED "$case_dir/stderr" || fail "pr-check-stale: no REFUSED line in stderr"
  pass "fm-pr-check does not refresh PR head after HEAD moves"
}

test_pr_check_records_remote_head_when_local_lags() {
  local case_dir local_head pr_head
  case_dir=$(make_case pr-check-local-lags)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  pr_head=$(commit_tree_from_wt_head "$case_dir" "$local_head" "no-mistakes follow-up")
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  PATH="$case_dir/fakebin:$PATH" \
    "$PR_CHECK" task-x1 https://github.com/example/repo/pull/7 >/dev/null

  grep -qxF "pr_head=$pr_head" "$case_dir/state/task-x1.meta" \
    || fail "pr-check-local-lags: did not record GitHub PR head"
  ! grep -qxF "pr_head=$local_head" "$case_dir/state/task-x1.meta" \
    || fail "pr-check-local-lags: recorded local HEAD instead of remote PR head"
  pass "fm-pr-check records the remote PR head when the local worktree lags"
}

test_content_in_default_fallback_allows() {
  local case_dir rc
  case_dir=$(make_case content-landed)
  write_meta "$case_dir" no-mistakes ship
  # No pr= recorded and the default gh-axi mock reports no PR, so the merged-PR path
  # cannot fire and the content check must carry it. The branch adds feature.txt, and
  # the same net change has independently landed on origin/main via a squash commit.
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  land_on_origin_main "$case_dir" feature.txt hello

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "content-landed: teardown should succeed when content is already in the default branch"
  ! grep -q REFUSED "$case_dir/stderr" || fail "content-landed: teardown printed a REFUSED line"
  pass "worktree whose content already landed in the default branch is torn down (content fallback)"
}

test_content_fallback_refreshes_stale_origin_ref() {
  local case_dir rc
  case_dir=$(make_case content-stale-ref)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  git -C "$case_dir/project" config --unset-all remote.origin.fetch
  git -C "$case_dir/project" config --add remote.origin.fetch '+refs/heads/not-main:refs/remotes/origin/not-main'
  land_on_origin_main "$case_dir" feature.txt hello

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "content-stale-ref: teardown should use the freshly fetched default branch"
  ! grep -q REFUSED "$case_dir/stderr" || fail "content-stale-ref: teardown printed a REFUSED line"
  pass "content fallback refreshes origin default before comparing trees"
}

test_dirty_worktree_refuses() {
  local case_dir rc pr_head
  case_dir=$(make_case dirty-wt)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  # The committed work has fully landed (merged PR + content in default), but an
  # uncommitted edit remains. Dirtiness must refuse regardless: the reset would
  # discard those changes.
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  land_on_origin_main "$case_dir" feature.txt hello
  pr_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"
  printf '%s\n' "uncommitted edit" > "$case_dir/wt/feature.txt"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "dirty-wt: teardown should refuse a dirty worktree even when the committed work has landed"
  grep -q REFUSED "$case_dir/stderr" || fail "dirty-wt: no REFUSED line in stderr"
  grep -q "uncommitted changes" "$case_dir/stderr" || fail "dirty-wt: refusal did not cite uncommitted changes"
  pass "dirty worktree is refused even when its committed work has landed (dirty always wins)"
}

# A saved command is real work even when porcelain collapses its directory.
test_untracked_claude_command_refuses() {
  local case_dir rc
  case_dir=$(make_case untracked-claude-command)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  mkdir -p "$case_dir/wt/.claude/commands"
  printf 'custom command\n' > "$case_dir/wt/.claude/commands/custom.md"
  [ "$(git -C "$case_dir/wt" status --porcelain --untracked-files=normal)" = '?? .claude/' ] \
    || fail "untracked-claude-command: fixture did not collapse the new directory"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "untracked-claude-command: teardown must preserve a custom command"
  assert_grep '.claude/commands/custom.md' "$case_dir/stderr" \
    "untracked-claude-command: refusal must identify the saved command"
  assert_present "$case_dir/wt/.claude/commands/custom.md" "custom command was removed"
  assert_present "$case_dir/state/task-x1.meta" "custom command task record was removed"
  git -C "$case_dir/project" show-ref --verify --quiet refs/heads/fm/task-x1 \
    || fail "untracked-claude-command: task branch was deleted"
  pass "untracked Claude commands refuse cleanup with the individual path"
}

test_return_retry_rechecks_work() {
  local case_dir rc
  case_dir=$(make_case return-retry-work)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt landed 'landed feature'
  git -C "$case_dir/wt" push -q origin fm/task-x1
  add_lsof_no_holder "$case_dir"
  cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = return ]; then
  wt=${*: -1}
  printf 'return\n' >> "$wt/../attempts"
  if [ "$(wc -l < "$wt/../attempts")" -eq 1 ]; then
    printf 'saved during failed return\n' > "$wt/feature.txt"
    printf "fatal: Unable to create '%s': File exists.\n" \
      "$(git -C "$wt" rev-parse --git-path index.lock)" >&2
    exit 128
  fi
  git -C "$wt" reset --hard -q
fi
SH
  chmod +x "$case_dir/fakebin/treehouse"
  rc=0
  FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=0 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "return-retry-work: changed work must refuse the next return attempt"
  assert_grep 'saved during failed return' "$case_dir/wt/feature.txt" "retry discarded saved work"
  [ "$(wc -l < "$case_dir/attempts")" -eq 1 ] || fail "unsafe second return was attempted"
  assert_present "$case_dir/state/task-x1.meta" "return retry removed the task record"
  git -C "$case_dir/project" show-ref --verify --quiet refs/heads/fm/task-x1 \
    || fail "return retry deleted the task branch before success"
  pass "return retries recheck new work and keep the task branch until return succeeds"
}

test_independent_repository_branch_cleanup() {
  local case_dir rc project_tip project_after task_tip
  case_dir=$(make_case independent-repository)
  git -C "$case_dir/project" worktree remove "$case_dir/wt" \
    || fail "independent-repository: could not remove the clean fixture copy"
  git -C "$case_dir/project" checkout -q fm/task-x1 \
    || fail "independent-repository: could not select the project's branch"
  printf 'project-only work\n' > "$case_dir/project/project-only.txt"
  git -C "$case_dir/project" add project-only.txt \
    || fail "independent-repository: could not stage the project's work"
  git -C "$case_dir/project" -c user.name=t -c user.email=t@t commit -qm 'private project work' \
    || fail "independent-repository: could not commit the project's work"
  project_tip=$(git -C "$case_dir/project" rev-parse refs/heads/fm/task-x1)
  git -C "$case_dir/project" checkout -q main \
    || fail "independent-repository: could not leave the project's branch"
  git clone -q "$case_dir/origin.git" "$case_dir/wt" \
    || fail "independent-repository: could not clone the task copy"
  git -C "$case_dir/wt" checkout -qb fm/task-x1 \
    || fail "independent-repository: could not create the task branch"
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt landed 'landed clone work' \
    || fail "independent-repository: could not commit the task's work"
  git -C "$case_dir/wt" push -q origin fm/task-x1 \
    || fail "independent-repository: could not land the task's work"
  task_tip=$(git -C "$case_dir/wt" rev-parse HEAD)
  [ "$task_tip" != "$project_tip" ] || fail "independent-repository: branch tips must differ"
  add_lsof_no_holder "$case_dir"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "independent-repository: clean pushed task cleanup must succeed"
  project_after=$(git -C "$case_dir/project" rev-parse --verify refs/heads/fm/task-x1 2>/dev/null) \
    || fail "independent-repository: cleanup deleted the project's unrelated branch"
  [ "$project_after" = "$project_tip" ] \
    || fail "independent-repository: cleanup changed the project's unrelated branch"
  if git -C "$case_dir/wt" show-ref --verify --quiet refs/heads/fm/task-x1; then
    fail "independent-repository: cleanup left the task clone's branch behind"
  fi
  assert_absent "$case_dir/state/task-x1.meta" "independent-repository: task record was not retired"
  pass "cleanup deletes only the original task repository's branch, preserving an independent project's work"
}

test_tracked_hook_paths_allow() {
  local case_dir rc
  case_dir=$(make_case tracked-hook-paths)
  write_meta "$case_dir" no-mistakes ship
  mkdir -p "$case_dir/wt/.claude" "$case_dir/wt/.opencode/plugins"
  printf '{"project":true}\n' > "$case_dir/wt/.claude/settings.local.json"
  printf '// project plugin\n' > "$case_dir/wt/.opencode/plugins/fm-turn-end.js"
  git -C "$case_dir/wt" add .claude/settings.local.json .opencode/plugins/fm-turn-end.js \
    || fail "tracked-hook-paths: could not stage the project files"
  git -C "$case_dir/wt" -c user.name=t -c user.email=t@t commit -qm 'project-owned hooks' \
    || fail "tracked-hook-paths: could not commit the project files"
  git -C "$case_dir/wt" push -q origin fm/task-x1 \
    || fail "tracked-hook-paths: could not land the project files"
  [ -z "$(git -C "$case_dir/wt" status --porcelain --untracked-files=all)" ] \
    || fail "tracked-hook-paths: the fixture must start clean"
  add_lsof_no_holder "$case_dir"
  cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = return ]; then
  wt=${*: -1}
  [ -f "$wt/.claude/settings.local.json" ] || exit 77
  [ -f "$wt/.opencode/plugins/fm-turn-end.js" ] || exit 77
  : > "$wt/../tracked-at-return"
fi
SH
  chmod +x "$case_dir/fakebin/treehouse"
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "tracked-hook-paths: cleanup must accept clean pushed project hooks"
  assert_present "$case_dir/tracked-at-return" "tracked-hook-paths: tracked files were removed before return"
  assert_present "$case_dir/wt/.claude/settings.local.json" "tracked Claude settings were removed"
  assert_present "$case_dir/wt/.opencode/plugins/fm-turn-end.js" "tracked OpenCode plugin was removed"
  assert_absent "$case_dir/state/task-x1.meta" "tracked-hook-paths: task record was not retired"
  pass "clean pushed project-owned hook files survive until the copy is returned"
}

test_generated_claude_settings_allow() {
  local case_dir rc exclude
  case_dir=$(make_case generated-claude-settings)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  mkdir -p "$case_dir/wt/.claude"
  printf '{}\n' > "$case_dir/wt/.claude/settings.local.json"
  exclude=$(git -C "$case_dir/wt" rev-parse --git-path info/exclude)
  printf '.claude/settings.local.json\n' >> "$exclude"
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "generated-claude-settings: exact spawn exclusion must still allow cleanup"
  assert_absent "$case_dir/wt/.claude/settings.local.json" "generated settings were not removed"
  if git -C "$case_dir/project" show-ref --verify --quiet refs/heads/fm/task-x1; then
    fail "generated-claude-settings: the linked task branch was not removed"
  fi
  pass "the exact generated Claude settings exclusion still allows cleanup"
}

# Every worktree-resident hook file a launch writes, plus the retired OpenCode
# turn-end plugin a copy launched before its replacement may still hold. Written
# out independently of bin/fm-control-lib.sh, so a name dropped from the shared
# set fails here while a name added there is planted through it as well.
INDEPENDENT_GENERATED_HOOKS='.claude/settings.local.json
.opencode/plugins/fm-turn-end.js
.opencode/plugins/fm-busy-state.js
.fm-grok-turnend
.fm-kimi-turnend'

# Set GENERATED_HOOK_NAMES to the union of the independent list and the shared
# set, one name per line. Call it directly, never inside $(...), so a failure
# stops the test instead of yielding an empty list.
load_generated_hook_names() {
  local shared
  shared=$(fm_test_generated_hook_paths) && [ -n "$shared" ] \
    || fail "the shared generated hook set did not resolve"
  GENERATED_HOOK_NAMES=$(printf '%s\n%s\n' "$INDEPENDENT_GENERATED_HOOKS" "$shared" | awk 'NF && !seen[$0]++')
}

# Write each generated hook name into <wt> as a launch does: content git never
# tracks, hidden by the exact info/exclude line spawn writes.
plant_generated_hooks() {  # <wt> <content-prefix>
  local wt=$1 prefix=$2 rel exclude
  load_generated_hook_names
  exclude=$(git -C "$wt" rev-parse --git-path info/exclude) || fail "could not resolve $wt's exclude file"
  mkdir -p "$(dirname "$exclude")"
  while IFS= read -r rel; do
    mkdir -p "$(dirname "$wt/$rel")"
    printf '%s %s\n' "$prefix" "$rel" > "$wt/$rel"
    printf '%s\n' "$rel" >> "$exclude"
  done <<EOF
$GENERATED_HOOK_NAMES
EOF
}

# Exercise artifact retirement through the real direct/recursive cleanup paths;
# pool and Orca fixtures leave the copy in place so removal remains observable.
test_generated_hook_cleanup() {
  local route=$1 case_dir wt meta rc=0 force='' home script rel
  case_dir=$(make_case "generated-hooks-$route")
  load_generated_hook_names
  # Keep effort ingestion outside this artifact-only fixture: its deferred
  # writer could recreate the sandbox while the test's EXIT cleanup removes it.
  mkdir -p "$case_dir/code/bin"
  for script in "$ROOT"/bin/*; do
    ln -s "$script" "$case_dir/code/bin/$(basename "$script")"
  done
  rm "$case_dir/code/bin/fm-effort-store.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$case_dir/code/bin/fm-effort-store.sh"
  chmod +x "$case_dir/code/bin/fm-effort-store.sh"
  case "$route" in
    recursive|recursive-orca)
      write_meta "$case_dir" local-only secondmate
      configure_secondmate_with_tmux_children "$case_dir"
      home="$case_dir/secondmate-home"
      # One child suffices to exercise each recursive removal path.
      rm -f "$home/state/child-b.meta" "$home/state/child-b.status"
      wt="$case_dir/child-a-wt"
      meta="$home/state/child-a.meta"
      force=--force
      ;;
    direct|orca|tracked)
      write_meta "$case_dir" local-only ship
      wt="$case_dir/wt"
      meta="$case_dir/state/task-x1.meta"
      ;;
    *) fail "unknown generated hook route: $route" ;;
  esac
  mkdir -p "$wt/.opencode/plugins"
  printf 'project plugin\n' > "$wt/.opencode/plugins/fm-busy-state-custom.js"
  if [ "$route" = tracked ]; then
    while IFS= read -r rel; do
      mkdir -p "$(dirname "$wt/$rel")"
      printf 'project-owned %s\n' "$rel" > "$wt/$rel"
      git -C "$wt" add -f -- "$rel"
    done <<EOF
$GENERATED_HOOK_NAMES
EOF
  fi
  git -C "$wt" add .opencode
  git -C "$wt" commit -qm 'project-owned plugins'
  git -C "$wt" push -q origin HEAD
  [ "$route" = tracked ] || plant_generated_hooks "$wt" generated
  case "$route" in
    orca|recursive-orca)
      sed 's/^window=firstmate:/window=/' "$meta" > "$meta.tmp"
      mv "$meta.tmp" "$meta"
      printf 'backend=orca\nterminal=term-busy\norca_worktree_id=busy-copy\n' >> "$meta"
      cat > "$case_dir/fakebin/orca" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/orca.log"
case "\${1:-} \${2:-}" in
  'worktree show') printf '%s\n' '{"ok":true,"result":{"worktree":{"path":"$wt"}}}' ;;
  'worktree rm'|'terminal close') printf '%s\n' '{"ok":true,"result":{}}' ;;
  *) exit 1 ;;
esac
SH
      chmod +x "$case_dir/fakebin/orca"
      ;;
  esac
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
  # shellcheck disable=SC2086 # the optional force argument must disappear when empty
  FM_HOME="$case_dir/code" FM_ROOT_OVERRIDE="$case_dir/code" \
    FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    FM_CONFIG_OVERRIDE="$case_dir/config" PATH="$case_dir/fakebin:$PATH" \
    "$TEARDOWN" task-x1 $force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -eq 0 ] || fail "generated-hooks-$route: cleanup failed: $(cat "$case_dir/stderr")"
  while IFS= read -r rel; do
    if [ "$route" = tracked ]; then
      assert_grep "project-owned $rel" "$wt/$rel" \
        "generated-hooks-$route: project-owned $rel was changed"
    else
      assert_absent "$wt/$rel" "generated-hooks-$route: generated $rel survived cleanup"
    fi
  done <<EOF
$GENERATED_HOOK_NAMES
EOF
  assert_grep 'project plugin' "$wt/.opencode/plugins/fm-busy-state-custom.js" \
    "generated-hooks-$route: unrelated project plugin was changed"
  case "$route" in
    orca|recursive-orca)
      assert_grep 'worktree rm --worktree id:busy-copy --force --json' "$case_dir/orca.log" \
        "generated-hooks-$route: cleanup did not remove the owned Orca copy"
      ;;
    *)
      assert_grep "return --force $wt" "$case_dir/treehouse.log" \
        "generated-hooks-$route: cleanup did not return the owned copy"
      ;;
  esac
  assert_absent "$case_dir/state/task-x1.meta" "generated-hooks-$route: task record survived cleanup"
  if [ "$route" = tracked ]; then
    pass "generated-hooks-$route preserves every tracked project hook through cleanup"
  else
    pass "generated-hooks-$route retires every generated hook file and preserves project files"
  fi
}

# Only the recorded child is advertised to teardown's process scan. It really
# handles TERM and finishes its write before exiting; no timing-only injection.
test_shutdown_writer_refuses() (
  local action=$1 case_dir rc pid i head_before
  case_dir=$(make_case "shutdown-$action")
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt landed 'landed feature'
  git -C "$case_dir/wt" push -q origin fm/task-x1
  head_before=$(git -C "$case_dir/wt" rev-parse HEAD)
  cat > "$case_dir/writer.pl" <<'PL'
use strict;
use warnings;
my ($dir, $action, $ready, $finished) = @ARGV;
chdir $dir or die $!;
$SIG{TERM} = sub {
  open my $file, '>', 'feature.txt' or die $!;
  print {$file} "saved on TERM\n";
  close $file or die $!;
  if ($action eq 'commit') {
    system('git', 'add', 'feature.txt') == 0 or die 'git add failed';
    system('git', '-c', 'user.name=test', '-c', 'user.email=test@example.invalid',
      'commit', '-qm', 'final shutdown save') == 0 or die 'git commit failed';
  }
  open my $done, '>', $finished or die $!;
  close $done;
  exit 0;
};
open my $marker, '>', $ready or die $!;
close $marker;
sleep 300;
PL
  perl "$case_dir/writer.pl" "$case_dir/wt" "$action" "$case_dir/ready" "$case_dir/finished" &
  pid=$!
  trap 'kill -KILL "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true' EXIT
  for ((i=0; i<100; i++)); do
    [ ! -f "$case_dir/ready" ] || break
    sleep 0.05
  done
  assert_present "$case_dir/ready" "shutdown-$action: child did not arm TERM handler"
  cat > "$case_dir/fakebin/lsof" <<SH
#!/usr/bin/env bash
if [ ! -f '$case_dir/finished' ]; then
  printf 'p%s\nn%s\n' '$pid' '$case_dir/wt'
fi
SH
  chmod +x "$case_dir/fakebin/lsof"
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  wait "$pid" || true
  trap - EXIT
  assert_present "$case_dir/finished" "shutdown-$action: child did not finish saving"
  expect_code 1 "$rc" "shutdown-$action: teardown must refuse newly saved work"
  assert_grep 'saved on TERM' "$case_dir/wt/feature.txt" "shutdown-$action: saved work lost"
  assert_present "$case_dir/state/task-x1.meta" "shutdown-$action: task record removed"
  [ "$(git -C "$case_dir/wt" symbolic-ref --short HEAD)" = fm/task-x1 ] \
    || fail "shutdown-$action: task branch detached or deleted"
  if [ "$action" = commit ]; then
    [ "$(git -C "$case_dir/wt" rev-parse HEAD)" != "$head_before" ] \
      || fail "shutdown-commit: child did not create the final commit"
    assert_grep 'not on any remote and not landed' "$case_dir/stderr" "final commit not checked"
  else
    assert_grep 'uncommitted changes' "$case_dir/stderr" "shutdown edit not checked"
  fi
  pass "a child saving a final $action on TERM preserves work, branch, and task record"
)

test_skip_worktree_flag_refuses() {
  local case_dir rc
  case_dir=$(make_case skip-worktree-wt)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt landed "add feature"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  printf '%s\n' "hidden edit" > "$case_dir/wt/feature.txt"
  git -C "$case_dir/wt" update-index --skip-worktree -- feature.txt
  [ -z "$(git -C "$case_dir/wt" status --porcelain)" ] \
    || fail "skip-worktree-wt: precondition did not hide the modified tracked file"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "skip-worktree-wt: teardown should refuse a skip-worktree entry"
  assert_grep "REFUSED" "$case_dir/stderr" "skip-worktree-wt: no REFUSED line in stderr"
  assert_grep "skip-worktree" "$case_dir/stderr" "skip-worktree-wt: refusal did not name the flag"
  assert_grep "feature.txt" "$case_dir/stderr" "skip-worktree-wt: refusal did not name the tracked path"
  [ -f "$case_dir/state/task-x1.meta" ] || fail "skip-worktree-wt: teardown erased task metadata"
  pass "skip-worktree entries are refused with the hidden tracked path and flag named"
}

test_assume_unchanged_flag_refuses() {
  local case_dir rc
  case_dir=$(make_case assume-unchanged-wt)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt landed "add feature"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  printf '%s\n' "hidden edit" > "$case_dir/wt/feature.txt"
  git -C "$case_dir/wt" update-index --assume-unchanged -- feature.txt
  [ -z "$(git -C "$case_dir/wt" status --porcelain)" ] \
    || fail "assume-unchanged-wt: precondition did not hide the modified tracked file"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "assume-unchanged-wt: teardown should refuse an assume-unchanged entry"
  assert_grep "REFUSED" "$case_dir/stderr" "assume-unchanged-wt: no REFUSED line in stderr"
  assert_grep "assume-unchanged" "$case_dir/stderr" "assume-unchanged-wt: refusal did not name the flag"
  assert_grep "feature.txt" "$case_dir/stderr" "assume-unchanged-wt: refusal did not name the tracked path"
  [ -f "$case_dir/state/task-x1.meta" ] || fail "assume-unchanged-wt: teardown erased task metadata"
  pass "assume-unchanged entries are refused with the hidden tracked path and flag named"
}

test_gh_error_and_content_absent_refuses() {
  local case_dir rc
  case_dir=$(make_case gh-error)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  # Real content not pushed, the PR lookup errors, and origin/main never gained the
  # content. The fail-safe must refuse rather than allow on a transient gh failure.
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  add_gh_axi_error "$case_dir"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gh-error: teardown should refuse when the PR lookup errors and content is not landed"
  grep -q REFUSED "$case_dir/stderr" || fail "gh-error: no REFUSED line in stderr"
  pass "gh lookup error with content not in default refuses (fail-safe)"
}

test_stale_index_lock_cleared_and_teardown_succeeds() {
  local case_dir rc lock
  case_dir=$(make_case stale-index-lock)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_lock_aware_treehouse "$case_dir"
  add_lsof_no_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  touch -t 200001010000 "$lock"

  set +e
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "stale-index-lock: teardown should succeed after clearing the provably stale lock"
  assert_grep "removed provably-stale git lock" "$case_dir/stderr" \
    "stale-index-lock: teardown did not report clearing the stale lock"
  assert_absent "$lock" "stale-index-lock: stale lock file should have been removed"
  pass "provably-stale worktree index.lock (old, no live holder) is cleared and teardown succeeds"
}

test_live_index_lock_is_never_removed_and_teardown_refuses() {
  local case_dir rc lock
  case_dir=$(make_case live-index-lock)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_lock_aware_treehouse "$case_dir"
  add_lsof_live_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  # Even an old mtime must not be enough on its own: a live holder always wins.
  touch -t 200001010000 "$lock"

  set +e
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "live-index-lock: teardown should refuse when the lock has a live holder"
  assert_grep "not provably stale" "$case_dir/stderr" \
    "live-index-lock: teardown did not explain the refusal"
  assert_not_contains "$(cat "$case_dir/stderr")" "removed provably-stale git lock" \
    "live-index-lock: teardown removed a lock with a live holder"
  [ -e "$lock" ] || fail "live-index-lock: live-held lock file was removed"
  pass "live-held worktree index.lock is never removed and teardown refuses"
}

test_lsof_error_never_clears_index_lock() {
  local case_dir rc lock
  case_dir=$(make_case lsof-error-index-lock)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_lock_aware_treehouse "$case_dir"
  add_lsof_error "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  touch -t 200001010000 "$lock"

  set +e
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "lsof-error-index-lock: teardown should refuse when lsof errors"
  assert_grep "REFUSED: cannot determine leaked processes" "$case_dir/stderr" \
    "lsof-error-index-lock: teardown did not report the lsof failure"
  assert_not_contains "$(cat "$case_dir/stderr")" "removed provably-stale git lock" \
    "lsof-error-index-lock: teardown removed a lock after lsof failed"
  [ -e "$lock" ] || fail "lsof-error-index-lock: lock file was removed after lsof failed"
  pass "lsof errors leave worktree index.lock in place and refuse teardown"
}

test_stale_index_lock_cleanup_rechecks_dirty_worktree() {
  local case_dir rc lock
  case_dir=$(make_case stale-lock-dirty-recheck)
  write_meta "$case_dir" no-mistakes ship
  printf 'target/\n' > "$case_dir/wt/.gitignore"
  touch "$case_dir/wt/Cargo.toml"
  git -C "$case_dir/wt" add .gitignore Cargo.toml
  git -C "$case_dir/wt" commit -qm 'Rust project'
  mkdir "$case_dir/wt/target"
  echo binary > "$case_dir/wt/target/test-binary"
  wt_commit_file "$case_dir" feature.txt landed "landed work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin
  printf '%s\n' dirty > "$case_dir/wt/feature.txt"

  add_lock_aware_treehouse "$case_dir"
  add_lsof_no_holder "$case_dir"
  add_git_status_lock_failure "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  touch -t 200001010000 "$lock"

  set +e
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "stale-lock-dirty-recheck: teardown should refuse dirty work after clearing the stale lock"
  [ -f "$case_dir/wt/target/test-binary" ] \
    || fail "stale-lock-dirty-recheck: refused teardown pruned Rust output"
  assert_grep "removed provably-stale git lock" "$case_dir/stderr" \
    "stale-lock-dirty-recheck: teardown did not report clearing the stale lock"
  assert_grep "uncommitted changes present" "$case_dir/stderr" \
    "stale-lock-dirty-recheck: teardown did not re-run the dirty check"
  assert_absent "$lock" "stale-lock-dirty-recheck: stale lock file should have been removed"
  [ -f "$case_dir/state/task-x1.meta" ] || fail "stale-lock-dirty-recheck: teardown completed despite dirty work"
  pass "stale lock cleanup rechecks and refuses dirty worktree before return"
}

test_non_linked_index_lock_path_is_checked_from_worktree() {
  local case_dir rc lock
  case_dir=$(make_case non-linked-index-lock)
  git -C "$case_dir/project" worktree remove --force "$case_dir/wt"
  git clone -q "$case_dir/origin.git" "$case_dir/wt"
  git -C "$case_dir/wt" checkout -q -b fm/task-x1
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable normal clone work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/wt" fetch -q origin

  add_lock_aware_treehouse "$case_dir"
  add_lsof_no_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  touch -t 200001010000 "$lock"

  set +e
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "non-linked-index-lock: teardown should clear a normal repo index.lock"
  assert_grep "removed provably-stale git lock" "$case_dir/stderr" \
    "non-linked-index-lock: teardown did not report clearing the stale lock"
  assert_absent "$lock" "non-linked-index-lock: stale lock file should have been removed"
  pass "normal repo index.lock is resolved from the worktree and cleared when stale"
}

test_index_lock_mtime_read_failure_refuses() {
  local case_dir rc lock
  case_dir=$(make_case mtime-error-index-lock)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_lock_aware_treehouse "$case_dir"
  add_lsof_no_holder "$case_dir"
  add_stat_error "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  touch -t 200001010000 "$lock"

  set +e
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "mtime-error-index-lock: teardown should refuse when lock mtime cannot be read"
  assert_grep "cannot read mtime for git lock" "$case_dir/stderr" \
    "mtime-error-index-lock: teardown did not report the mtime read failure"
  assert_grep "not provably stale" "$case_dir/stderr" \
    "mtime-error-index-lock: teardown did not explain the refusal"
  assert_not_contains "$(cat "$case_dir/stderr")" "removed provably-stale git lock" \
    "mtime-error-index-lock: teardown removed a lock after mtime read failed"
  [ -e "$lock" ] || fail "mtime-error-index-lock: lock file was removed after mtime read failed"
  pass "lock mtime read failures leave worktree index.lock in place and refuse teardown"
}

test_transient_index_lock_clears_after_first_attempt_and_retry_succeeds() {
  local case_dir rc lock attempt_file
  case_dir=$(make_case transient-index-lock-retry)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_transient_lock_treehouse "$case_dir"
  add_lsof_no_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  # Fresh lock: not old enough for the force-remove path; patience must win.
  touch "$lock"

  attempt_file="$case_dir/treehouse-attempts"
  : > "$attempt_file"

  set +e
  TREEHOUSE_ATTEMPT_FILE="$attempt_file" \
  FM_TREEHOUSE_RETURN_LOCK_RETRIES=2 \
  FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=0 \
  FM_STALE_WORKTREE_LOCK_AGE_SECS=3600 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "transient-index-lock: teardown should succeed on retry after lock self-clears"
  assert_grep "succeeded on retry" "$case_dir/stderr" \
    "transient-index-lock: teardown did not report success on retry"
  assert_not_contains "$(cat "$case_dir/stderr")" "removed provably-stale git lock" \
    "transient-index-lock: teardown force-removed a lock that only needed patience"
  [ "$(cat "$attempt_file")" = 2 ] \
    || fail "transient-index-lock: expected exactly 2 treehouse return attempts, got $(cat "$attempt_file")"
  assert_absent "$lock" "transient-index-lock: lock should remain cleared after success"
  pass "transient index.lock cleared after first failed return is retried successfully without force-remove"
}

test_persistent_index_lock_exhausts_retries_and_refuses_loudly() {
  local case_dir rc lock
  case_dir=$(make_case persistent-index-lock)
  write_meta "$case_dir" no-mistakes ship
  printf 'target/\n' > "$case_dir/wt/.gitignore"
  touch "$case_dir/wt/Cargo.toml"
  git -C "$case_dir/wt" add .gitignore Cargo.toml
  git -C "$case_dir/wt" commit -qm 'Rust project'
  mkdir "$case_dir/wt/target"
  echo binary > "$case_dir/wt/target/test-binary"
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_persistent_lock_treehouse "$case_dir"
  # Fresh lock with a live holder: never provably stale, never force-removed.
  add_lsof_live_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  touch "$lock"

  set +e
  FM_TREEHOUSE_RETURN_LOCK_RETRIES=2 \
  FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=0 \
  FM_STALE_WORKTREE_LOCK_AGE_SECS=3600 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "persistent-index-lock: teardown should refuse when the lock never clears"
  assert_grep "persisted across" "$case_dir/stderr" \
    "persistent-index-lock: teardown did not mention the exhausted retry window"
  assert_grep "not provably stale" "$case_dir/stderr" \
    "persistent-index-lock: teardown did not explain the refusal"
  assert_not_contains "$(cat "$case_dir/stderr")" "removed provably-stale git lock" \
    "persistent-index-lock: teardown removed a non-stale lock"
  [ -e "$lock" ] || fail "persistent-index-lock: lock file was removed"
  [ -f "$case_dir/state/task-x1.meta" ] \
    || fail "persistent-index-lock: teardown completed despite persistent lock"
  [ -f "$case_dir/wt/target/test-binary" ] \
    || fail "persistent-index-lock: refused return pruned Rust output"
  pass "persistent index.lock exhausts retries and refuses without force-removing the lock"
}

test_empty_retry_wait_uses_default_without_aborting() {
  local case_dir rc lock attempt_file
  case_dir=$(make_case empty-retry-wait)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_transient_lock_treehouse "$case_dir"
  add_lsof_no_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"

  attempt_file="$case_dir/treehouse-attempts"
  : > "$attempt_file"

  set +e
  TREEHOUSE_ATTEMPT_FILE="$attempt_file" \
  FM_TREEHOUSE_RETURN_LOCK_RETRIES=1 \
  FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS='' \
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS='' \
  FM_STALE_WORKTREE_LOCK_AGE_SECS=3600 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "empty-retry-wait: teardown should fall back to the default wait"
  assert_grep "waiting 1s and retrying" "$case_dir/stderr" \
    "empty-retry-wait: teardown did not use the default retry wait"
  [ "$(cat "$attempt_file")" = 2 ] \
    || fail "empty-retry-wait: expected exactly 2 treehouse return attempts, got $(cat "$attempt_file")"
  pass "empty retry wait overrides use the default without aborting teardown"
}

test_fractional_legacy_retry_wait_refuses_without_arithmetic_error() {
  local case_dir rc lock
  case_dir=$(make_case fractional-legacy-retry-wait)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_persistent_lock_treehouse "$case_dir"
  add_lsof_live_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"

  set +e
  FM_TREEHOUSE_RETURN_LOCK_RETRIES=1 \
  FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS='' \
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0.1 \
  FM_STALE_WORKTREE_LOCK_AGE_SECS=3600 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "fractional-legacy-retry-wait: teardown should fail only for the persistent lock"
  assert_grep "waiting 0.1s each" "$case_dir/stderr" \
    "fractional-legacy-retry-wait: teardown did not preserve the legacy fractional wait"
  assert_not_contains "$(cat "$case_dir/stderr")" "syntax error" \
    "fractional-legacy-retry-wait: teardown hit an arithmetic error"
  pass "fractional legacy retry wait remains supported without arithmetic"
}

test_local_only_force_overrides_unpushed() {
  local case_dir rc
  case_dir=$(make_case force-override)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "unpushed work"

  set +e
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "force-override: --force should bypass the unpushed-work check"
  ! grep -q REFUSED "$case_dir/stderr" || fail "force-override: REFUSED printed despite --force"
  pass "local-only worktree with unpushed work is torn down under --force (escape hatch)"
}

test_teardown_missing_busy_sidecar_completes() {
  local case_dir gen rc
  case_dir=$(make_case missing-busy-sidecar)
  write_meta "$case_dir" local-only ship
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$case_dir/state" task-x1)
  printf 'busy_gen=%s\n' "$gen" >> "$case_dir/state/task-x1.meta"
  rm -f "$case_dir/state/task-x1.busy-gen"

  set +e
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "missing-busy-sidecar: teardown should treat the incarnation as already retired"
  assert_absent "$case_dir/state/task-x1.busy-state" \
    "missing-busy-sidecar: teardown left the orphan busy record"
  assert_absent "$case_dir/state/task-x1.meta" \
    "missing-busy-sidecar: teardown remained incomplete"
  pass "teardown completes when an exact busy-state sidecar is already absent"
}

test_teardown_retires_turn_markers() {
  local case_dir rc
  case_dir=$(make_case turn-markers)
  write_meta "$case_dir" local-only ship
  : > "$case_dir/state/task-x1.turn-ended"
  : > "$case_dir/state/task-x1.turn-progress"

  set +e
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "turn-markers: teardown should succeed"
  assert_absent "$case_dir/state/task-x1.turn-ended" "turn-markers: teardown left the turn-ended marker"
  assert_absent "$case_dir/state/task-x1.turn-progress" "turn-markers: teardown left the tool-boundary progress marker"
  pass "teardown retires the turn-ended and tool-boundary progress markers"
}

test_herdr_teardown_clears_escalation_marker() {
  local case_dir marker
  case_dir=$(make_case herdr-marker-cleanup)
  write_meta "$case_dir" local-only ship
  sed -i.bak 's/^window=.*/window=default:wG:pQ/' "$case_dir/state/task-x1.meta"
  rm -f "$case_dir/state/task-x1.meta.bak"
  printf '%s\n' \
    'backend=herdr' \
    'herdr_session=default' \
    'herdr_workspace_id=wG' \
    'herdr_tab_id=wG:tQ' \
    'herdr_pane_id=wG:pQ' >> "$case_dir/state/task-x1.meta"
  # A reachable session whose exact pane is already structurally gone: the
  # locked close is a no-op and the record gate sees a confirmed-gone pane.
  cat > "$case_dir/fakebin/herdr" <<SH
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "session list") printf '%s\n' '{"sessions":[{"name":"default","running":true,"socket_path":"$case_dir/herdr.sock"}]}' ;;
  "status --json") printf '%s\n' '{"server":{"running":true}}' ;;
  "pane get") printf '%s\n' '{"error":{"code":"pane_not_found"}}'; exit 1 ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$case_dir/fakebin/herdr"
  marker="$case_dir/state/.herdr-escalated-$(fm_supervision_marker_key default:wG:pQ)"
  : > "$marker"

  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "herdr-marker-cleanup: forced teardown failed: $(cat "$case_dir/stderr")"
  [ ! -e "$marker" ] || fail "herdr-marker-cleanup: teardown left the pane's escalation marker behind"
  pass "herdr teardown removes pane-owned escalation dedupe state"
}

test_teardown_removes_usage_cache_entry() {
  local case_dir rc
  case_dir=$(make_case usage-cache-cleanup)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "merged work"
  local wt_head
  wt_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/project" update-ref refs/heads/main "$wt_head"

  mkdir -p "$case_dir/state/usage-cache"
  printf '%s\n' '{"schema":"fm-task-usage.v1"}' > "$case_dir/state/usage-cache/task-x1.json"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "usage-cache-cleanup: teardown should succeed when work is merged into local main"
  [ ! -e "$case_dir/state/usage-cache/task-x1.json" ] \
    || fail "usage-cache-cleanup: teardown left the volatile usage-cache entry behind"
  pass "teardown removes the task's volatile state/usage-cache entry"
}

test_teardown_captures_effort_before_removing_meta() {
  local case_dir rc first second row db query
  case_dir=$(make_case effort-capture)
  write_meta "$case_dir" local-only ship
  printf '%s\n' \
    'harness=codex' \
    'model=configured-gpt' \
    'effort=xhigh' \
    'spawned_at=2026-08-29T10:00:00Z' >> "$case_dir/state/task-x1.meta"
  wt_commit "$case_dir" 'land task-x1 effort capture'
  local wt_head
  wt_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/project" update-ref refs/heads/main "$wt_head"
  mkdir -p "$case_dir/data/task-x1"
  cat > "$case_dir/fakebin/codeburn" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$case_dir/fakebin/codeburn"
  cat > "$case_dir/data/task-x1/usage.json" <<'JSON'
{"schema":"fm-task-usage.v2","id":"task-x1","harness":"codex","configured_model":"configured-gpt","actual_models":["gpt-5.6-sol"],"models":[{"name":"gpt-5.6-sol","calls":4,"input_tokens":120,"output_tokens":30,"cache_read_tokens":0,"cache_write_tokens":0,"cost_usd":0.75}],"tokens":{"input":120,"output":30,"cache_read":0,"cache_write":0},"cost_usd":0.75,"calls":4,"sessions":1,"spawned_at":"2026-08-29T10:00:00Z","captured_at":"2026-08-29T11:00:00Z","correlation":{"baseline":true}}
JSON

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "effort-capture: teardown should succeed: $(tr '\n' ' ' < "$case_dir/stderr")"
  FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    "$ROOT/bin/fm-effort-store.sh" report --sync >/dev/null || fail "teardown ingestion failed"
  db="$case_dir/data/effort-store.sqlite"
  assert_present "$db" 'effort-capture: teardown did not create the effort store'
  query="$case_dir/query.mjs"
  cat > "$query" <<'NODE'
process.emitWarning = () => {}
const {DatabaseSync} = await import('node:sqlite')
const db = new DatabaseSync(process.argv[2], {readOnly: true})
const row = db.prepare("SELECT tokens_in, tokens_out, notional_cost_usd, outcome, teardown_at FROM task WHERE task_id='task-x1'").get()
process.stdout.write([row?.tokens_in, row?.tokens_out, row?.notional_cost_usd, row?.outcome, row?.teardown_at].join('|') + '\n')
NODE
  row=$(node "$query" "$db")
  case "$row" in
    120\|30\|0.75\|\|????-??-??T??:??:??Z) ;;
    *) fail "effort-capture: teardown store row was incomplete: $row" ;;
  esac
  first=$(FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    "$ROOT/bin/fm-effort-store.sh" fingerprint)
  rm -f "$db"
  FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    "$ROOT/bin/fm-effort-store.sh" rebuild >/dev/null || fail 'effort-capture: rebuild failed after deleting the store'
  second=$(FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    "$ROOT/bin/fm-effort-store.sh" fingerprint)
  [ "$first" = "$second" ] || fail 'effort-capture: delete-and-rebuild changed the store'
  pass 'teardown captures effort before volatile metadata removal and rebuild reproduces it'
}

# Flat (non-projected) Herdr endpoint whose fake pane exists until a locked
# close removes it. The socket path is case-local so the derived presentation
# lock never collides with another test or a real fleet session.
configure_flat_herdr_teardown_case() {  # <case-dir>
  local case_dir=$1
  sed -i.bak 's/^window=.*/window=default:wG:pQ/' "$case_dir/state/task-x1.meta"
  rm -f "$case_dir/state/task-x1.meta.bak"
  printf '%s\n' \
    'backend=herdr' \
    'herdr_session=default' \
    'herdr_workspace_id=wG' \
    'herdr_tab_id=wG:tQ' \
    'herdr_pane_id=wG:pQ' >> "$case_dir/state/task-x1.meta"
  cat > "$case_dir/fakebin/herdr" <<SH
#!/usr/bin/env bash
set -u
printf '%s\n' "\$*" >> "\${FM_FAKE_HERDR_LOG:?}"
case "\${1:-} \${2:-}" in
  "workspace list")
    printf '%s\n' '{"result":{"workspaces":[{"workspace_id":"wH","active_tab_id":"wH:t1","focused":true},{"workspace_id":"wG","active_tab_id":"wG:tQ","focused":false}]}}'
    ;;
  "tab list")
    case "\$*" in
      *"--workspace wH"*) printf '%s\n' '{"result":{"tabs":[{"tab_id":"wH:t1","focused":true}]}}' ;;
      *"--workspace wG"*) printf '%s\n' '{"result":{"tabs":[{"tab_id":"wG:tQ","workspace_id":"wG"}]}}' ;;
      *) printf '%s\n' '{"result":{"tabs":[]}}' ;;
    esac
    ;;
  "pane list")
    printf '%s\n' '{"result":{"panes":[{"pane_id":"wG:pQ","tab_id":"wG:tQ"}]}}'
    ;;
  "status --json")
    printf '%s\n' '{"server":{"running":true}}'
    ;;
  "session list")
    if [ "\${FM_FAKE_HERDR_SESSION_LIST_GARBAGE:-0}" = 1 ]; then
      printf '%s\n' 'not-json'
    else
      printf '%s\n' '{"sessions":[{"name":"default","running":true,"socket_path":"$case_dir/herdr.sock"}]}'
    fi
    ;;
  "pane close")
    : > "\${FM_FAKE_HERDR_CLOSED:?}"
    ;;
  "pane get")
    if [ "\${FM_FAKE_HERDR_PANE_GET_GARBAGE:-0}" = 1 ]; then
      printf '%s\n' 'not-json'
      exit 0
    fi
    if [ -e "\${FM_FAKE_HERDR_CLOSED:?}" ]; then
      printf '%s\n' '{"error":{"code":"pane_not_found"}}' >&2
      exit 1
    fi
    printf '%s\n' '{"result":{"pane":{"pane_id":"wG:pQ","tab_id":"wG:tQ","workspace_id":"wG"}}}'
    ;;
  "agent get")
    printf '%s\n' '{"error":{"code":"agent_not_found"}}' >&2
    exit 1
    ;;
esac
SH
  chmod +x "$case_dir/fakebin/herdr"
}

test_herdr_flat_teardown_refuses_orphaning_records_then_retry_completes() {
  local case_dir log closed lock ready release holder_pid rc thlog
  case_dir=$(make_case herdr-orphan-refusal)
  write_meta "$case_dir" local-only ship
  configure_flat_herdr_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; : > "$log"
  closed="$case_dir/closed"
  : > "$case_dir/state/task-x1.status"
  : > "$case_dir/state/task-x1.turn-ended"
  # Record every treehouse invocation: the contended-lock refusal must fire
  # BEFORE the isolated copy is returned, so phase 1 may not invoke it at all.
  thlog="$case_dir/treehouse.log"; : > "$thlog"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$thlog"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"

  lock=$(FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" PATH="$case_dir/fakebin:$PATH" \
    bash -c '. "$0/bin/backends/herdr.sh"; fm_backend_herdr_presentation_session_lock_path default' "$ROOT") \
    || fail "herdr-orphan-refusal: could not resolve the fixture presentation lock path"
  ready="$case_dir/lock-ready"; release="$case_dir/lock-release"
  ROOT="$ROOT" LOCK="$lock" READY="$ready" RELEASE="$release" bash -c '
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$LOCK" || exit 1
    : > "$READY"
    while [ ! -e "$RELEASE" ]; do sleep 0.1; done
    fm_lock_release "$LOCK"
  ' &
  holder_pid=$!
  local waited=0
  while [ ! -e "$ready" ] && [ "$waited" -lt 50 ]; do sleep 0.1; waited=$((waited + 1)); done
  [ -e "$ready" ] || fail "herdr-orphan-refusal: the contending lock holder never started"

  # This holder never lets go, so the queue budget is cut to a few polls: the
  # case proves the wait is bounded, not how long the shipped budget is.
  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" \
    FM_BACKEND_HERDR_PRESENTATION_LOCK_QUEUE_POLLS=5 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  if [ "$rc" -eq 0 ]; then
    : > "$release"; wait "$holder_pid" 2>/dev/null || true
    fail "herdr-orphan-refusal: teardown reported success while the exact pane still existed under lock contention"
  fi
  [ -e "$case_dir/state/task-x1.meta" ] || { : > "$release"; fail "herdr-orphan-refusal: refusal erased the durable endpoint metadata"; }
  [ -e "$case_dir/state/task-x1.status" ] || { : > "$release"; fail "herdr-orphan-refusal: refusal erased the task status record"; }
  [ -e "$case_dir/state/task-x1.turn-ended" ] || { : > "$release"; fail "herdr-orphan-refusal: refusal erased the turn-end record"; }
  assert_grep "presentation lock is contended" "$case_dir/stderr" \
    "herdr-orphan-refusal: the pre-return refusal was not explained visibly"
  if [ -s "$thlog" ]; then
    : > "$release"; fail "herdr-orphan-refusal: the contended refusal still returned the isolated copy: $(cat "$thlog")"
  fi
  [ -d "$case_dir/wt" ] || { : > "$release"; fail "herdr-orphan-refusal: the contended refusal removed the isolated copy"; }
  if [ "$(git -C "$case_dir/wt" rev-parse --abbrev-ref HEAD 2>/dev/null)" != "fm/task-x1" ]; then
    : > "$release"; fail "herdr-orphan-refusal: the contended refusal dropped the task branch before refusing"
  fi
  if grep -q "teardown task-x1 complete" "$case_dir/stdout"; then
    : > "$release"; fail "herdr-orphan-refusal: refusal still reported cleanup complete"
  fi
  if grep -q "^pane close" "$log"; then
    : > "$release"; fail "herdr-orphan-refusal: an unlocked pane close was attempted under contention"
  fi

  : > "$release"
  wait "$holder_pid" 2>/dev/null || true
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout2" 2> "$case_dir/stderr2" \
    || fail "herdr-orphan-refusal: the retry after lock release failed: $(cat "$case_dir/stderr2")"
  [ -e "$closed" ] || fail "herdr-orphan-refusal: the retry never closed the pane under the lock"
  [ -s "$thlog" ] || fail "herdr-orphan-refusal: the successful retry never returned the isolated copy"
  [ ! -e "$case_dir/state/task-x1.meta" ] || fail "herdr-orphan-refusal: the successful retry left the metadata behind"
  [ ! -e "$case_dir/state/task-x1.status" ] || fail "herdr-orphan-refusal: the successful retry left the status record behind"
  grep -q "teardown task-x1 complete" "$case_dir/stdout2" \
    || fail "herdr-orphan-refusal: the successful retry did not report completion"
  pass "herdr flat teardown refuses before returning the isolated copy under lock contention and the retry completes cleanly"
}

# A teardown holds the shared session presentation lock across its whole
# destructive sequence - the isolated copy return, the exact pane close, and
# durable record removal - so a healthy holder legitimately occupies the lock
# for tens of seconds. A second teardown of the same session must queue behind
# that holder instead of refusing, or ordinary concurrent cleanup of two
# workers that finish together intermittently demands a manual rerun.
test_herdr_flat_teardown_waits_out_a_healthy_lock_holder() {
  local case_dir log closed lock ready holder_pid rc thlog hold=15
  case_dir=$(make_case herdr-lock-handoff)
  write_meta "$case_dir" local-only ship
  configure_flat_herdr_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; : > "$log"
  closed="$case_dir/closed"
  : > "$case_dir/state/task-x1.status"
  : > "$case_dir/state/task-x1.turn-ended"
  thlog="$case_dir/treehouse.log"; : > "$thlog"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$thlog"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"

  lock=$(FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" PATH="$case_dir/fakebin:$PATH" \
    bash -c '. "$0/bin/backends/herdr.sh"; fm_backend_herdr_presentation_session_lock_path default' "$ROOT") \
    || fail "herdr-lock-handoff: could not resolve the fixture presentation lock path"
  ready="$case_dir/lock-ready"
  # A holder that occupies the lock for longer than a quick mutation and then
  # finishes normally, exactly like a concurrent teardown's destructive phase.
  ROOT="$ROOT" LOCK="$lock" READY="$ready" HOLD="$hold" bash -c '
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$LOCK" || exit 1
    : > "$READY"
    sleep "$HOLD"
    fm_lock_release "$LOCK"
  ' &
  holder_pid=$!
  local waited=0
  while [ ! -e "$ready" ] && [ "$waited" -lt 50 ]; do sleep 0.1; waited=$((waited + 1)); done
  [ -e "$ready" ] || fail "herdr-lock-handoff: the contending lock holder never started"

  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  wait "$holder_pid" 2>/dev/null || true
  if [ "$rc" -ne 0 ]; then
    fail "herdr-lock-handoff: teardown refused instead of waiting out a healthy ${hold}s lock holder: $(cat "$case_dir/stderr")"
  fi
  [ -e "$closed" ] || fail "herdr-lock-handoff: the queued teardown never closed the pane under the lock"
  [ -s "$thlog" ] || fail "herdr-lock-handoff: the queued teardown never returned the isolated copy"
  [ ! -e "$case_dir/state/task-x1.meta" ] \
    || fail "herdr-lock-handoff: the queued teardown left the endpoint metadata behind"
  grep -q "teardown task-x1 complete" "$case_dir/stdout" \
    || fail "herdr-lock-handoff: the queued teardown did not report completion"
  pass "herdr teardown queues behind a healthy presentation lock holder instead of refusing"
}

# The queue's poll-count knobs exist for test control, so a misconfigured one
# is a configuration mistake and never lock contention. This case drives the
# real queue against a live holder: a zero budget must not refuse against a
# lock that is merely busy, and a zero notice interval must reach neither the
# notice modulus nor the operator's terminal as arithmetic noise.
test_herdr_flat_teardown_survives_misconfigured_queue_knobs() {
  local case_dir log closed lock ready holder_pid rc thlog
  case_dir=$(make_case herdr-lock-knobs)
  write_meta "$case_dir" local-only ship
  configure_flat_herdr_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; : > "$log"
  closed="$case_dir/closed"
  : > "$case_dir/state/task-x1.status"
  : > "$case_dir/state/task-x1.turn-ended"
  thlog="$case_dir/treehouse.log"; : > "$thlog"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$thlog"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"

  lock=$(FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" PATH="$case_dir/fakebin:$PATH" \
    bash -c '. "$0/bin/backends/herdr.sh"; fm_backend_herdr_presentation_session_lock_path default' "$ROOT") \
    || fail "herdr-lock-knobs: could not resolve the fixture presentation lock path"
  ready="$case_dir/lock-ready"
  : > "$case_dir/stderr"
  # Hold the lock until the queue announces itself, so the notice guard is
  # genuinely evaluated, then release so the teardown completes.
  ROOT="$ROOT" LOCK="$lock" READY="$ready" SEEN="$case_dir/stderr" bash -c '
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$LOCK" || exit 1
    : > "$READY"
    waited=0
    while [ "$waited" -lt 300 ]; do
      if grep -q "waiting for the herdr session presentation lock" "$SEEN" 2>/dev/null; then
        break
      fi
      sleep 0.1
      waited=$((waited + 1))
    done
    fm_lock_release "$LOCK"
  ' &
  holder_pid=$!
  local waited=0
  while [ ! -e "$ready" ] && [ "$waited" -lt 50 ]; do sleep 0.1; waited=$((waited + 1)); done
  [ -e "$ready" ] || fail "herdr-lock-knobs: the contending lock holder never started"

  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 \
    FM_BACKEND_HERDR_PRESENTATION_LOCK_QUEUE_POLLS=0 \
    FM_BACKEND_HERDR_PRESENTATION_LOCK_NOTICE_POLLS=1 \
    FM_BACKEND_HERDR_PRESENTATION_LOCK_NOTICE_INTERVAL_POLLS=0 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  wait "$holder_pid" 2>/dev/null || true
  [ "$rc" -eq 0 ] \
    || fail "herdr-lock-knobs: teardown failed behind a healthy holder with misconfigured queue knobs: $(cat "$case_dir/stderr")"
  if grep -q "presentation lock is contended" "$case_dir/stderr"; then
    fail "herdr-lock-knobs: a misconfigured budget was reported as lock contention"
  fi
  if grep -qi "division by 0" "$case_dir/stderr"; then
    fail "herdr-lock-knobs: the notice interval reached the modulus and divided by zero"
  fi
  assert_grep "waiting for the herdr session presentation lock" "$case_dir/stderr" \
    "herdr-lock-knobs: the queue never announced the wait it actually spent"
  assert_grep "FM_BACKEND_HERDR_PRESENTATION_LOCK_QUEUE_POLLS must be a positive integer" "$case_dir/stderr" \
    "herdr-lock-knobs: the misconfigured budget was not named visibly"
  assert_grep "FM_BACKEND_HERDR_PRESENTATION_LOCK_NOTICE_INTERVAL_POLLS must be a positive integer" "$case_dir/stderr" \
    "herdr-lock-knobs: the misconfigured notice interval was not named visibly"
  if grep -q "FM_BACKEND_HERDR_PRESENTATION_LOCK_NOTICE_POLLS must be a positive integer" "$case_dir/stderr"; then
    fail "herdr-lock-knobs: a usable notice threshold was rejected as misconfigured"
  fi
  [ -e "$closed" ] || fail "herdr-lock-knobs: the teardown never closed the pane under the lock"
  [ ! -e "$case_dir/state/task-x1.meta" ] \
    || fail "herdr-lock-knobs: the teardown left the endpoint metadata behind"
  grep -q "teardown task-x1 complete" "$case_dir/stdout" \
    || fail "herdr-lock-knobs: the teardown did not report completion"
  pass "herdr teardown falls back to the default queue budget when a poll knob is misconfigured"
}

test_herdr_flat_teardown_refuses_records_on_unparseable_presence() {
  local case_dir log closed rc
  case_dir=$(make_case herdr-garbage-presence)
  write_meta "$case_dir" local-only ship
  configure_flat_herdr_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; : > "$log"
  closed="$case_dir/closed"
  : > "$case_dir/state/task-x1.status"
  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_PANE_GET_GARBAGE=1 \
    FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] \
    || fail "herdr-garbage-presence: teardown erased records on an unparseable pane presence"
  [ -e "$case_dir/state/task-x1.meta" ] \
    || fail "herdr-garbage-presence: ambiguous presence erased the durable endpoint metadata"
  [ -e "$case_dir/state/task-x1.status" ] \
    || fail "herdr-garbage-presence: ambiguous presence erased the task status record"
  assert_grep "ambiguous structured presence" "$case_dir/stderr" \
    "herdr-garbage-presence: the ambiguity refusal was not explained visibly"
  pass "herdr flat teardown never erases records when pane presence is unparseable"
}

assert_herdr_teardown_preflight_refuses_before_changes() {
  local mode=$1 case_dir log closed rc thlog teardown_bin
  case_dir=$(make_case "herdr-preflight-$mode")
  write_meta "$case_dir" local-only ship
  configure_flat_herdr_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; : > "$log"
  closed="$case_dir/closed"
  : > "$case_dir/state/task-x1.status"
  : > "$case_dir/state/task-x1.turn-ended"
  thlog="$case_dir/treehouse.log"; : > "$thlog"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$thlog"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"

  teardown_bin=$TEARDOWN
  case "$mode" in
    missing-adapter|missing-parser|missing-explicit-close-helper)
      mkdir -p "$case_dir/test-root"
      cp -R "$ROOT/bin" "$case_dir/test-root/bin"
      if [ "$mode" = missing-adapter ]; then
        rm -f "$case_dir/test-root/bin/backends/herdr.sh"
      elif [ "$mode" = missing-explicit-close-helper ]; then
        sed -i.bak 's/^fm_backend_herdr_explicit_close_pane_confirmed()/fm_backend_herdr_explicit_close_pane_confirmed_unavailable()/' \
          "$case_dir/test-root/bin/backends/herdr.sh"
        rm -f "$case_dir/test-root/bin/backends/herdr.sh.bak"
      else
        sed -i.bak 's/^fm_backend_herdr_parse_target()/fm_backend_herdr_parse_target_unavailable()/' \
          "$case_dir/test-root/bin/backends/herdr.sh"
        rm -f "$case_dir/test-root/bin/backends/herdr.sh.bak"
      fi
      teardown_bin="$case_dir/test-root/bin/fm-teardown.sh"
      ;;
  esac
  rc=0
  FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" FM_CONFIG_OVERRIDE="$case_dir/config" \
    FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" \
    FM_FAKE_HERDR_SESSION_LIST_GARBAGE="$([ "$mode" = unresolvable-lock ] && printf 1 || printf 0)" \
    PATH="$case_dir/fakebin:$PATH" \
    "$teardown_bin" task-x1 --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "herdr-preflight-$mode: teardown continued without its required preflight"
  assert_grep "nothing was changed" "$case_dir/stderr" \
    "herdr-preflight-$mode: the retryable pre-return refusal was not explained visibly"
  [ -d "$case_dir/wt" ] || fail "herdr-preflight-$mode: refusal removed the isolated copy"
  [ "$(git -C "$case_dir/wt" rev-parse --abbrev-ref HEAD 2>/dev/null)" = "fm/task-x1" ] \
    || fail "herdr-preflight-$mode: refusal dropped the task branch"
  [ -e "$case_dir/state/task-x1.meta" ] \
    || fail "herdr-preflight-$mode: refusal erased the durable endpoint metadata"
  [ -e "$case_dir/state/task-x1.status" ] \
    || fail "herdr-preflight-$mode: refusal erased the task status record"
  [ -e "$case_dir/state/task-x1.turn-ended" ] \
    || fail "herdr-preflight-$mode: refusal erased the turn-end record"
  [ ! -s "$thlog" ] || fail "herdr-preflight-$mode: refusal returned the isolated copy"
  [ ! -e "$closed" ] || fail "herdr-preflight-$mode: refusal attempted an unlocked pane close"
}

test_herdr_flat_teardown_preflight_refuses_before_changes() {
  assert_herdr_teardown_preflight_refuses_before_changes unresolvable-lock
  assert_herdr_teardown_preflight_refuses_before_changes missing-adapter
  assert_herdr_teardown_preflight_refuses_before_changes missing-parser
  assert_herdr_teardown_preflight_refuses_before_changes missing-explicit-close-helper
  pass "herdr flat teardown preflight refuses before every destructive change"
}

configure_secondmate_with_herdr_child() {  # <case-dir>
  local case_dir=$1 home="$1/secondmate-home" child_wt="$1/child-herdr-wt"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  # Child preflight must reach the endpoint guard with a genuinely owned copy.
  git -C "$case_dir/project" worktree add -q -b fm/child-herdr "$child_wt" main \
    || fail "could not create the Herdr child's owned copy"
  printf '%s\n' task-x1 > "$home/.fm-secondmate-home"
  printf '%s\n' "home=$home" >> "$case_dir/state/task-x1.meta"
  fm_write_meta "$home/state/child-herdr.meta" \
    "window=childsession:wC:p1" \
    "endpoint_task_id=child-herdr" \
    "worktree=$child_wt" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=local-only" \
    "backend=herdr" \
    "herdr_session=childsession" \
    "herdr_workspace_id=wC" \
    "herdr_tab_id=wC:t1" \
    "herdr_pane_id=wC:p1"
  : > "$home/state/child-herdr.status"
  : > "$home/state/child-herdr.turn-ended"
  cat > "$case_dir/fakebin/herdr" <<SH
#!/usr/bin/env bash
set -u
printf '%s\n' "\$*" >> "\${FM_FAKE_HERDR_LOG:?}"
case "\${1:-} \${2:-}" in
  "session list")
    if [ "\${FM_FAKE_HERDR_SESSION_LIST_GARBAGE:-0}" = 1 ]; then
      printf '%s\n' 'not-json'
    elif [ "\${FM_FAKE_HERDR_SECOND_SESSION:-0}" = 1 ]; then
      printf '%s\n' '{"sessions":[{"name":"childsession","running":true,"socket_path":"$case_dir/child.sock"},{"name":"othersession","running":true,"socket_path":"$case_dir/other.sock"}]}'
    else
      printf '%s\n' '{"sessions":[{"name":"childsession","running":true,"socket_path":"$case_dir/child.sock"}]}'
    fi
    ;;
  "workspace list") exit 1 ;;
  "pane get")
    if [ -e "\${FM_FAKE_HERDR_CLOSED:?}" ]; then
      if [ "\${FM_FAKE_HERDR_PRESENCE_UNKNOWN:-0}" = 1 ]; then
        printf '%s\n' 'not-json'
      else
        printf '%s\n' '{"error":{"code":"pane_not_found"}}' >&2
        exit 1
      fi
    else
      printf '{"result":{"pane":{"pane_id":"%s","tab_id":"wC:t1","workspace_id":"wC"}}}\n' "\$3"
    fi
    ;;
  "pane close") : > "\${FM_FAKE_HERDR_CLOSED:?}" ;;
esac
SH
  chmod +x "$case_dir/fakebin/herdr"
}

test_forced_secondmate_herdr_child_preflight_refuses_before_changes() {
  local case_dir home log closed rc thlog
  case_dir=$(make_case herdr-child-preflight)
  write_meta "$case_dir" local-only secondmate
  configure_secondmate_with_herdr_child "$case_dir"
  home="$case_dir/secondmate-home"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; thlog="$case_dir/treehouse.log"
  : > "$log"; : > "$thlog"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$thlog"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" \
    FM_FAKE_HERDR_SESSION_LIST_GARBAGE=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "herdr-child-preflight: teardown continued through an unresolvable child lock"
  [ -e "$case_dir/state/task-x1.meta" ] || fail "herdr-child-preflight: refusal erased the parent record"
  [ -e "$home/state/child-herdr.meta" ] || fail "herdr-child-preflight: refusal erased the child record"
  [ -e "$home/state/child-herdr.status" ] || fail "herdr-child-preflight: refusal erased child status"
  [ -d "$home" ] || fail "herdr-child-preflight: refusal removed the secondmate home"
  [ ! -s "$thlog" ] || fail "herdr-child-preflight: refusal returned work before child preflight"
  [ ! -e "$closed" ] || fail "herdr-child-preflight: refusal attempted a child close"
  assert_grep "nothing was changed" "$case_dir/stderr" \
    "herdr-child-preflight: refusal did not explain its non-mutating boundary"
  pass "forced secondmate teardown preflights every Herdr child before cleanup mutation"
}

# A forced secondmate cleanup spans one Herdr session per child endpoint, and
# concurrent multi-session cleanups have no common acquisition order, so a
# cleanup that already holds one session's presentation lock must bound every
# further lock by the short held budget rather than the full queue budget.
test_forced_secondmate_teardown_bounds_locks_taken_while_holding_one() {
  local case_dir home log closed thlog other_lock ready release holder_pid rc started elapsed child_other_wt
  case_dir=$(make_case herdr-child-held-bound)
  write_meta "$case_dir" local-only secondmate
  configure_secondmate_with_herdr_child "$case_dir"
  home="$case_dir/secondmate-home"
  child_other_wt="$case_dir/child-other-wt"
  git -C "$case_dir/project" worktree add -q -b fm/child-other "$child_other_wt" main \
    || fail "could not create the second Herdr child's owned copy"
  fm_write_meta "$home/state/child-other.meta" \
    "window=othersession:wD:pD" \
    "endpoint_task_id=child-other" \
    "worktree=$child_other_wt" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=local-only" \
    "backend=herdr" \
    "herdr_session=othersession" \
    "herdr_workspace_id=wD" \
    "herdr_tab_id=wD:t1" \
    "herdr_pane_id=wD:pD"
  : > "$home/state/child-other.status"
  : > "$home/state/child-other.turn-ended"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; thlog="$case_dir/treehouse.log"
  : > "$log"; : > "$thlog"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$thlog"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"

  other_lock=$(FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_SECOND_SESSION=1 \
    PATH="$case_dir/fakebin:$PATH" \
    bash -c '. "$0/bin/backends/herdr.sh"; fm_backend_herdr_presentation_session_lock_path othersession' "$ROOT") \
    || fail "herdr-child-held-bound: could not resolve the second session's presentation lock path"
  ready="$case_dir/lock-ready"; release="$case_dir/lock-release"
  ROOT="$ROOT" LOCK="$other_lock" READY="$ready" RELEASE="$release" bash -c '
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$LOCK" || exit 1
    : > "$READY"
    while [ ! -e "$RELEASE" ]; do sleep 0.1; done
    fm_lock_release "$LOCK"
  ' &
  holder_pid=$!
  local waited=0
  while [ ! -e "$ready" ] && [ "$waited" -lt 50 ]; do sleep 0.1; waited=$((waited + 1)); done
  [ -e "$ready" ] || fail "herdr-child-held-bound: the contending lock holder never started"

  # The first child's lock is free and is taken; the second child's lock is
  # held, so it must spend the short held budget and not the 60s queue budget.
  rc=0
  started=$(date +%s)
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_SECOND_SESSION=1 \
    FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 \
    FM_BACKEND_HERDR_PRESENTATION_LOCK_QUEUE_POLLS=600 \
    FM_BACKEND_HERDR_PRESENTATION_LOCK_HELD_QUEUE_POLLS=5 \
    FM_BACKEND_HERDR_PRESENTATION_LOCK_NOTICE_INTERVAL_POLLS=0 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  elapsed=$(( $(date +%s) - started ))
  : > "$release"
  wait "$holder_pid" 2>/dev/null || true
  [ "$rc" -ne 0 ] \
    || fail "herdr-child-held-bound: forced teardown continued through a contended child session lock"
  [ "$elapsed" -lt 25 ] \
    || fail "herdr-child-held-bound: a lock taken while already holding one waited ${elapsed}s, not the short held bound"
  assert_grep "presentation lock is contended for child-other" "$case_dir/stderr" \
    "herdr-child-held-bound: the bounded refusal did not name the contended child"
  [ -e "$home/state/child-herdr.meta" ] \
    || fail "herdr-child-held-bound: the bounded refusal erased the first child's record"
  [ -e "$home/state/child-other.meta" ] \
    || fail "herdr-child-held-bound: the bounded refusal erased the contended child's record"
  [ ! -e "$closed" ] || fail "herdr-child-held-bound: the bounded refusal still closed a child pane"
  [ ! -s "$thlog" ] || fail "herdr-child-held-bound: the bounded refusal returned work before refusing"
  [ "$(grep -c 'FM_BACKEND_HERDR_PRESENTATION_LOCK_NOTICE_INTERVAL_POLLS must be a positive integer' "$case_dir/stderr")" = 1 ] \
    || fail "herdr-child-held-bound: one misconfigured knob warned once per queued endpoint"
  pass "forced secondmate teardown bounds every session lock taken while already holding one"
}

configure_secondmate_with_tmux_children() {  # <case-dir>
  local case_dir=$1 home="$1/secondmate-home" child child_wt
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  printf '%s\n' task-x1 > "$home/.fm-secondmate-home"
  printf '%s\n' "home=$home" >> "$case_dir/state/task-x1.meta"
  for child in child-a child-b; do
    child_wt="$case_dir/$child-wt"
    git -C "$case_dir/project" worktree add -q -b "fm/$child" "$child_wt" main
    fm_write_meta "$home/state/$child.meta" \
      "window=firstmate:fm-$child" \
      "endpoint_task_id=$child" \
      "worktree=$child_wt" \
      "project=$case_dir/project" \
      "kind=ship" \
      "mode=local-only"
    : > "$home/state/$child.status"
  done
}

# Recursive retirement must consume each child's allocation in its owning home,
# including descendants whose copy was already returned and reused.
test_forced_secondmate_child_tasktmp() {
  local flavor=$1 case_dir home owner_home child meta root pid survived replacement_pid='' replacement_survived=0 rc=0
  case_dir=$(make_case "recursive-tasktmp-$flavor")
  write_meta "$case_dir" local-only secondmate
  configure_secondmate_with_tmux_children "$case_dir"
  home="$case_dir/secondmate-home"
  rm -f "$home/state/child-b.meta" "$home/state/child-b.status"
  owner_home=$home; child='child-a'
  if [ "$flavor" = nested ]; then
    owner_home="$home/nested-home"; child=grandchild
    mkdir -p "$owner_home/state" "$owner_home/data" "$owner_home/config" "$owner_home/projects"
    printf '%s\n' child-a > "$owner_home/.fm-secondmate-home"
    fm_write_meta "$home/state/child-a.meta" \
      'window=firstmate:fm-child-a' 'endpoint_task_id=child-a' 'kind=secondmate' \
      "home=$owner_home" "worktree=$owner_home" "project=$case_dir/project" 'mode=local-only'
    git -C "$case_dir/child-a-wt" branch -m fm/grandchild
    fm_write_meta "$owner_home/state/$child.meta" \
      'window=firstmate:fm-grandchild' 'endpoint_task_id=grandchild' 'kind=ship' \
      "worktree=$case_dir/child-a-wt" "project=$case_dir/project" 'mode=local-only'
  fi
  meta="$owner_home/state/$child.meta"
  # shellcheck source=bin/fm-task-tmp-lib.sh
  . "$ROOT/bin/fm-task-tmp-lib.sh"
  TMPDIR="$case_dir" fm_task_tmp_create "$owner_home" "$owner_home/state" "$child" || fail 'child allocation failed'
  root=$TASK_TMP
  printf 'tasktmp=%s\n' "$root" >> "$meta"
  [ "$flavor" = legacy ] || printf 'tasktmp_owner=%s\n' "$TASK_TMP_OWNER" >> "$meta"
  [ "$flavor" != invalid ] || printf 'wrong owner\n' > "$root/.fm-task-owner"
  if [ "$flavor" = reused ]; then
    printf 'teardown_at=2026-01-01T00:00:00Z\n' >> "$meta"
    FM_HOME="$owner_home" FM_DATA_OVERRIDE="$owner_home/data" FM_STATE_OVERRIDE="$owner_home/state" \
      "$ROOT/bin/fm-worktree-allocation.sh" acquire replacement "$case_dir/project" "$case_dir/child-a-wt" 2026-01-02T00:00:00Z reused \
      || fail 'replacement allocation failed'
    git -C "$case_dir/child-a-wt" branch -m fm/replacement
    printf 'keep replacement\n' > "$case_dir/child-a-wt/replacement-output"
    ( cd "$case_dir/child-a-wt" && exec sleep 300 ) &
    replacement_pid=$!
  fi
  ( cd "$root" && exec sleep 300 ) &
  pid=$!
  sleep 0.1
  kill -0 "$pid" 2>/dev/null || fail 'child temporary-root fixture did not start'
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  survived=0
  if kill -0 "$pid" 2>/dev/null; then
    survived=1
    kill "$pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
  if [ -n "$replacement_pid" ]; then
    if kill -0 "$replacement_pid" 2>/dev/null; then
      replacement_survived=1
      kill "$replacement_pid" 2>/dev/null || true
    fi
    wait "$replacement_pid" 2>/dev/null || true
  fi
  if [ "$flavor" = invalid ]; then
    [ "$rc" -ne 0 ] || fail 'recursive cleanup accepted an invalid temporary owner'
    assert_present "$meta" 'invalid owner lost child metadata'
    assert_present "$root" 'invalid owner lost temporary root'
    [ "$survived" = 1 ] || fail 'invalid owner process was signalled'
    assert_grep 'cannot verify temporary-root ownership' "$case_dir/stderr" 'missing ownership refusal'
  else
    expect_code 0 "$rc" "recursive $flavor cleanup: $(cat "$case_dir/stderr")"
    assert_absent "$home" 'recursive cleanup retained the retired home'
    if [ "$flavor" = legacy ]; then
      assert_present "$root" 'unowned legacy allocation was removed'
      [ "$survived" = 1 ] || fail 'unowned legacy process was signalled'
    else
      assert_absent "$root" 'recursive cleanup orphaned the child temporary allocation'
      [ "$survived" = 0 ] || fail 'recursive cleanup left a temporary-root process alive'
    fi
    if [ "$flavor" = reused ]; then
      [ "$replacement_survived" = 1 ] || fail 'replacement worker was signalled'
      assert_grep 'keep replacement' "$case_dir/child-a-wt/replacement-output" 'replacement copy was changed'
      [ "$(git -C "$case_dir/child-a-wt" branch --show-current)" = fm/replacement ] || fail 'replacement branch changed'
    fi
  fi
  pass "recursive $flavor child temporary allocation ownership and process cleanup"
}

test_forced_secondmate_teardown_holds_descendant_lifecycle_locks() {
  local case_dir home lock ready release holder_pid rc waited=0 child
  case_dir=$(make_case descendant-locks)
  write_meta "$case_dir" local-only secondmate
  configure_secondmate_with_tmux_children "$case_dir"
  home="$case_dir/secondmate-home"
  : > "$case_dir/kill.log"
  : > "$case_dir/treehouse.log"
  cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/kill.log"
exit 0
SH
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux" "$case_dir/fakebin/treehouse"

  lock="$home/state/.control-child-b.lock"
  ready="$case_dir/lock-ready"
  release="$case_dir/lock-release"
  ROOT="$ROOT" LOCK="$lock" READY="$ready" RELEASE="$release" \
    HOME_STATE="$home/state" OWNER_PID="$$" bash -c '
    export FM_STATE_OVERRIDE="$HOME_STATE"
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$LOCK" || exit 1
    : > "$READY"
    while [ ! -e "$RELEASE" ] && kill -0 "$OWNER_PID" 2>/dev/null; do sleep 0.1; done
    fm_lock_release "$LOCK"
  ' &
  holder_pid=$!
  while [ ! -e "$ready" ] && [ "$waited" -lt 50 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  [ -e "$ready" ] || fail "descendant-locks: the contending lifecycle action never acquired its lock"

  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  if [ "$rc" -eq 0 ]; then
    : > "$release"
    wait "$holder_pid" 2>/dev/null || true
    fail "descendant-locks: forced teardown ignored a descendant lifecycle lock"
  fi
  assert_grep "descendant task child-b has a lifecycle action in flight" "$case_dir/stderr" \
    "descendant-locks: refusal did not name the contended descendant"
  [ ! -e "$home/state/.control-child-a.lock" ] \
    && [ ! -e "$home/state/.meta-child-a.lock" ] \
    || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal leaked earlier descendant locks"; }
  [ ! -s "$case_dir/kill.log" ] \
    || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal killed an endpoint"; }
  [ ! -s "$case_dir/treehouse.log" ] \
    || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal returned a worktree"; }
  [ -e "$case_dir/state/task-x1.meta" ] && [ -d "$home" ] \
    || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal removed parent state"; }
  for child in child-a child-b; do
    [ -e "$home/state/$child.meta" ] && [ -d "$case_dir/$child-wt" ] \
      || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal removed $child state or worktree"; }
  done

  : > "$release"
  wait "$holder_pid" 2>/dev/null || true
  rc=0
  run_teardown "$case_dir" --force > "$case_dir/retry.stdout" 2> "$case_dir/retry.stderr" || rc=$?
  expect_code 0 "$rc" "descendant-locks: uncontended retry should complete"
  [ ! -e "$case_dir/state/task-x1.meta" ] && [ ! -d "$home" ] \
    || fail "descendant-locks: uncontended retry retained retired task state"
  [ -s "$case_dir/kill.log" ] && [ -s "$case_dir/treehouse.log" ] \
    || fail "descendant-locks: uncontended retry did not perform endpoint and worktree cleanup"
  pass "forced secondmate teardown holds every descendant lifecycle and metadata lock"
}

test_forced_secondmate_herdr_child_retains_records_when_close_unconfirmed() {
  local case_dir home log closed rc
  case_dir=$(make_case herdr-child-unconfirmed-close)
  write_meta "$case_dir" local-only secondmate
  configure_secondmate_with_herdr_child "$case_dir"
  home="$case_dir/secondmate-home"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; : > "$log"
  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_PRESENCE_UNKNOWN=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "herdr-child-unconfirmed-close: teardown erased records after an ambiguous close"
  [ -e "$closed" ] || fail "herdr-child-unconfirmed-close: fixture did not attempt the child close"
  [ -e "$home/state/child-herdr.meta" ] || fail "herdr-child-unconfirmed-close: ambiguous close erased child metadata"
  [ -e "$home/state/child-herdr.status" ] || fail "herdr-child-unconfirmed-close: ambiguous close erased child status"
  [ -e "$case_dir/state/task-x1.meta" ] || fail "herdr-child-unconfirmed-close: failed child cleanup erased parent metadata"
  [ -d "$home" ] || fail "herdr-child-unconfirmed-close: failed child cleanup removed the secondmate home"
  assert_grep "retaining that child's durable identity records" "$case_dir/stderr" \
    "herdr-child-unconfirmed-close: refusal did not explain child record retention"
  pass "forced secondmate teardown retains Herdr child identity until exact pane disappearance"
}

configure_nested_secondmate_with_herdr_grandchild() {  # <case-dir>
  local case_dir=$1 home="$1/secondmate-home" nested_home="$1/secondmate-home/nested-home" grandchild_wt="$1/grandchild-herdr-wt"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  mkdir -p "$nested_home/state" "$nested_home/data" "$nested_home/config" "$nested_home/projects"
  git -C "$case_dir/project" worktree add -q -b fm/grandchild-herdr "$grandchild_wt" main \
    || fail "could not create the Herdr grandchild's owned copy"
  printf '%s\n' task-x1 > "$home/.fm-secondmate-home"
  printf '%s\n' nested-sm > "$nested_home/.fm-secondmate-home"
  printf '%s\n' "home=$home" >> "$case_dir/state/task-x1.meta"
  fm_write_meta "$home/state/nested-sm.meta" \
    "window=firstmate:fm-nested-sm" \
    "endpoint_task_id=nested-sm" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=secondmate" \
    "mode=local-only" \
    "home=$nested_home"
  fm_write_meta "$nested_home/state/grandchild-herdr.meta" \
    "window=grandchildsession:wG:p1" \
    "endpoint_task_id=grandchild-herdr" \
    "worktree=$grandchild_wt" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=local-only" \
    "backend=herdr" \
    "herdr_session=grandchildsession" \
    "herdr_workspace_id=wG" \
    "herdr_tab_id=wG:t1" \
    "herdr_pane_id=wG:p1"
  : > "$nested_home/state/grandchild-herdr.status"
  : > "$nested_home/state/grandchild-herdr.turn-ended"
  cat > "$case_dir/fakebin/herdr" <<SH
#!/usr/bin/env bash
set -u
printf '%s\n' "\$*" >> "\${FM_FAKE_HERDR_LOG:?}"
case "\${1:-} \${2:-}" in
  "session list")
    printf '%s\n' '{"sessions":[{"name":"grandchildsession","running":true,"socket_path":"$case_dir/grandchild.sock"}]}'
    ;;
  "workspace list") exit 1 ;;
  "pane get")
    if [ -e "\${FM_FAKE_HERDR_CLOSED:?}" ]; then
      printf '%s\n' 'not-json'
    else
      printf '%s\n' '{"result":{"pane":{"pane_id":"wG:p1","tab_id":"wG:t1","workspace_id":"wG"}}}'
    fi
    ;;
  "pane close") : > "\${FM_FAKE_HERDR_CLOSED:?}" ;;
esac
SH
  chmod +x "$case_dir/fakebin/herdr"
}

test_forced_teardown_retains_nested_secondmate_home_when_grandchild_close_unconfirmed() {
  local case_dir home nested_home log closed rc
  case_dir=$(make_case herdr-grandchild-unconfirmed-close)
  write_meta "$case_dir" local-only secondmate
  configure_nested_secondmate_with_herdr_grandchild "$case_dir"
  home="$case_dir/secondmate-home"; nested_home="$home/nested-home"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; : > "$log"
  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] \
    || fail "herdr-grandchild-unconfirmed-close: teardown erased records after an ambiguous grandchild close"
  [ -e "$closed" ] \
    || fail "herdr-grandchild-unconfirmed-close: fixture did not attempt the grandchild close"
  [ -d "$nested_home" ] \
    || fail "herdr-grandchild-unconfirmed-close: the recursive failure still removed the nested secondmate home"
  [ -e "$nested_home/state/grandchild-herdr.meta" ] \
    || fail "herdr-grandchild-unconfirmed-close: ambiguous close erased the grandchild's metadata"
  [ -e "$nested_home/state/grandchild-herdr.status" ] \
    || fail "herdr-grandchild-unconfirmed-close: ambiguous close erased the grandchild's status record"
  [ -e "$home/state/nested-sm.meta" ] \
    || fail "herdr-grandchild-unconfirmed-close: the recursive failure erased the nested secondmate's own record"
  [ -e "$case_dir/state/task-x1.meta" ] \
    || fail "herdr-grandchild-unconfirmed-close: the recursive failure erased the top-level secondmate's record"
  pass "forced teardown retains a nested secondmate home and its grandchild's Herdr identity when the grandchild close is unconfirmed"
}

configure_herdr_projection_teardown_case() {  # <case-dir>
  local case_dir=$1 token=AbCdEfGhIjKlMnOpQrStUv
  sed -i.bak 's/^window=.*/window=fmtest:w1:p2/' "$case_dir/state/task-x1.meta"
  rm -f "$case_dir/state/task-x1.meta.bak"
  printf '%s\n' \
    'backend=herdr' \
    'herdr_session=fmtest' \
    'herdr_workspace_id=w1' \
    'herdr_tab_id=w1:t2' \
    'herdr_pane_id=w1:p2' >> "$case_dir/state/task-x1.meta"
  printf '%s\n' \
    'version=1' \
    'task_id=task-x1' \
    "projection_id=$token" > "$case_dir/state/task-x1.herdr-presentation"
  cat > "$case_dir/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "${FM_FAKE_HERDR_LOG:?}"
case "${1:-} ${2:-}" in
  "workspace list")
    if [ -e "${FM_FAKE_HERDR_RESTORED:?}" ]; then
      printf '%s\n' '{"result":{"workspaces":[{"workspace_id":"w2","active_tab_id":"w2:t2","label":"2ndmate-bravo","focused":true},{"workspace_id":"w3","active_tab_id":"w3:t1","label":"2ndmate-alpha","focused":false}]}}'
    elif [ -e "${FM_FAKE_HERDR_CLOSED:?}" ]; then
      printf '%s\n' '{"result":{"workspaces":[{"workspace_id":"w2","active_tab_id":"w2:t2","label":"2ndmate-bravo","focused":false},{"workspace_id":"w3","active_tab_id":"w3:t1","label":"2ndmate-alpha","focused":true}]}}'
    else
      printf '%s\n' '{"result":{"workspaces":[{"workspace_id":"w1","active_tab_id":"w1:t2","label":"firstmate/task-x1 · p:AbCdEfGhIjKlMnOpQrStUv","focused":false},{"workspace_id":"w2","active_tab_id":"w2:t2","label":"2ndmate-bravo","focused":true},{"workspace_id":"w3","active_tab_id":"w3:t1","label":"2ndmate-alpha","focused":false}]}}'
    fi
    ;;
  "tab list")
    case "$*" in
      *"--workspace w2"*) printf '%s\n' '{"result":{"tabs":[{"tab_id":"w2:t2","focused":true}]}}' ;;
      *"--workspace w3"*) printf '%s\n' '{"result":{"tabs":[{"tab_id":"w3:t1","focused":true}]}}' ;;
      *) printf '%s\n' '{"result":{"tabs":[]}}' ;;
    esac
    ;;
  "status --json")
    printf '%s\n' '{"server":{"running":true}}'
    ;;
  "session list")
    printf '%s\n' '{"sessions":[{"name":"fmtest","running":true,"socket_path":"/tmp/fmtest.sock"}]}'
    ;;
  "pane close")
    if [ "${FM_FAKE_HERDR_CLOSE_FAIL:-0}" = 1 ]; then
      exit 1
    fi
    : > "${FM_FAKE_HERDR_CLOSED:?}"
    ;;
  "pane get")
    if [ -e "${FM_FAKE_HERDR_CLOSED:?}" ]; then
      if [ "${FM_FAKE_HERDR_PRESENCE_UNKNOWN:-0}" = 1 ]; then
        printf '%s\n' '{"error":{"code":"internal"}}' >&2
        exit 1
      fi
      printf '%s\n' '{"error":{"code":"pane_not_found"}}' >&2
      exit 1
    fi
    printf '%s\n' '{"result":{"pane":{"pane_id":"w1:p2","tab_id":"w1:t2","workspace_id":"w1"}}}'
    ;;
  "tab get")
    printf '%s\n' '{"result":{"tab":{"tab_id":"w2:t2","workspace_id":"w2"}}}'
    ;;
  "tab focus")
    if [ "${FM_FAKE_HERDR_RESTORE_FAIL:-0}" = 1 ]; then
      exit 1
    fi
    : > "${FM_FAKE_HERDR_RESTORED:?}"
    printf '%s\n' '{"result":{"tab":{"tab_id":"w2:t2","workspace_id":"w2","focused":true}}}'
    ;;
  "agent get")
    printf '%s\n' '{"error":{"code":"agent_not_found"}}' >&2
    exit 1
    ;;
esac
SH
  chmod +x "$case_dir/fakebin/herdr"
}

test_herdr_projection_teardown_retires_journal_only_after_confirmed_close() {
  local case_dir log closed restored
  case_dir=$(make_case herdr-projection-confirmed-close)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"

  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "herdr-projection-confirmed-close: forced teardown failed"
  [ ! -e "$case_dir/state/task-x1.herdr-presentation" ] \
    || fail "confirmed exact-pane close did not retire the presentation journal"
  assert_not_contains "$(cat "$log")" "workspace close" \
    "projected teardown must never call workspace close"
  assert_contains "$(cat "$log")" "tab focus w2:t2" \
    "projected teardown did not restore the exact pre-close active tab"
  pass "herdr projection teardown retires its journal only after confirming the exact recorded pane is gone"
}

test_herdr_projection_teardown_retains_journal_when_close_unconfirmed() {
  local case_dir log closed restored
  case_dir=$(make_case herdr-projection-unconfirmed-close)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"

  local rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" FM_FAKE_HERDR_PRESENCE_UNKNOWN=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] \
    || fail "herdr-projection-unconfirmed-close: teardown reported success after an unknown post-close presence read"
  [ -e "$closed" ] \
    || fail "herdr-projection-unconfirmed-close: regression did not exercise an attempted close"
  [ -e "$case_dir/state/task-x1.herdr-presentation" ] \
    || fail "unconfirmed task-pane close incorrectly retired the presentation journal"
  [ -e "$case_dir/state/task-x1.meta" ] \
    || fail "unconfirmed task-pane close erased the durable endpoint metadata"
  assert_grep "close could not be confirmed" "$case_dir/stderr" \
    "unconfirmed projected close did not explain why the journal was retained"
  assert_grep "not confirmed gone" "$case_dir/stderr" \
    "unconfirmed projected close did not explain why the records were retained"
  assert_not_contains "$(cat "$log")" "workspace close" \
    "unconfirmed projected close must not escalate to workspace cleanup"
  pass "herdr projection teardown retains every record when post-close presence is unknown"
}

test_herdr_projection_teardown_surfaces_restore_failure_without_blocking_cleanup() {
  local case_dir log closed restored
  case_dir=$(make_case herdr-projection-restore-failure)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"

  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" \
    FM_FAKE_HERDR_RESTORE_FAIL=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "herdr-projection-restore-failure: a confirmed close with a failed focus restore blocked teardown"
  [ -e "$closed" ] \
    || fail "herdr-projection-restore-failure: regression did not exercise the exact projected-pane close"
  [ ! -e "$case_dir/state/task-x1.herdr-presentation" ] \
    || fail "herdr-projection-restore-failure: confirmed closure did not retire the presentation journal"
  assert_grep "exact-tab restoration failed" "$case_dir/stderr" \
    "herdr-projection-restore-failure: teardown swallowed the focus helper's restore warning"
  pass "herdr projection teardown surfaces failed focus restoration without turning confirmed cleanup into a hard failure"
}

# --- Fix 1: conclude/abort the task's own parked no-mistakes run before the
# worker is removed, and Fix 2: reap leaked descendant processes rooted under
# the task's own worktree/tasktmp - both exercised through the real teardown
# path (bin/fm-teardown.sh), never by matching its source text. ------------

# A parked-at-a-gate `axi status` TOON payload for <branch>/<head>, matching
# the shape no-mistakes actually emits (see tests/fm-crew-state.test.sh's
# run_parked fixture, the same shape bin/fm-crew-state.sh's own tests pin).
parked_axi_status_toon() {  # <branch> <head> [run-id]
  cat <<EOF
run:
  id: "${3:-01RUN}"
  branch: $1
  status: awaiting_approval
  awaiting_agent: parked 2m10s
  head: "$2"
  pr: ""
  findings: none
gate: review
EOF
}

running_axi_status_toon() {  # <branch> <head> [run-id]
  cat <<EOF
run:
  id: "${3:-01RUN}"
  branch: $1
  status: running
  head: "$2"
  pr: ""
steps[1]{step,status,findings,summary}:
  test,running,0,"agent under way"
EOF
}

# Land a shippable commit on the task branch and push it to origin, the same
# "definitely landed, teardown must ALLOW" shape test_no_mistakes_origin_remote_allows
# uses, so these new cases exercise the abort/reap steps on a real successful
# teardown rather than a refusal path.
land_shippable_commit() {
  local case_dir=$1
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin
}

test_parked_own_run_is_aborted_before_teardown() {
  local case_dir rc head
  case_dir=$(make_case parked-run-abort)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  local rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-abort: teardown should still succeed"
  assert_present "$case_dir/nm-abort.log" \
    "parked-run-abort: no-mistakes axi abort was never invoked for the task's own parked run"
  assert_grep "abort --run 01RUN" "$case_dir/nm-abort.log" \
    "parked-run-abort: no-mistakes axi abort did not target the verified run id"
  assert_grep "parked at a gate; aborting" "$case_dir/stderr" \
    "parked-run-abort: teardown did not report aborting the parked run before removing the worker"
  pass "a task's own parked no-mistakes run is aborted, not orphaned, before the worker is removed"
}

test_mismatched_run_after_abort_refuses_unconfirmed() {
  local case_dir rc head
  case_dir=$(make_case parked-run-replaced)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head" 01RUN)" \
  FM_FAKE_AXI_STATUS_AFTER_ABORT="$(parked_axi_status_toon fm/task-x1 "$head" 02RUN)" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "parked-run-replaced: a different run does not confirm the targeted abort"
  assert_grep "abort --run 01RUN" "$case_dir/nm-abort.log" \
    "parked-run-replaced: teardown did not abort only the verified run"
  assert_present "$case_dir/wt" "parked-run-replaced: teardown removed the worktree without confirmation"
  pass "a different run cannot confirm the targeted abort"
}

test_empty_status_after_abort_refuses_unconfirmed() {
  local case_dir rc head
  case_dir=$(make_case parked-run-empty-confirmation)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
  FM_FAKE_NM_EMPTY_AFTER_ABORT=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "parked-run-empty-confirmation: empty status should refuse"
  assert_present "$case_dir/wt" "parked-run-empty-confirmation: teardown removed the worktree"
  pass "empty post-abort status is not accepted as confirmation"
}

test_not_found_status_after_abort_confirms_completion() {
  local case_dir rc head
  case_dir=$(make_case parked-run-not-found-confirmation)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
  FM_FAKE_NM_NOT_FOUND_AFTER_ABORT=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-not-found-confirmation: explicit not-found should confirm completion"
  pass "the CLI's exact run-not-found signal confirms completion"
}

test_parked_own_run_refuses_when_abort_is_unconfirmed() {
  local case_dir rc head pid
  case_dir=$(make_case parked-run-abort-unconfirmed)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  ( cd "$case_dir/wt" && exec sleep 300 ) &
  pid=$!
  disown

  cat > "$case_dir/fakebin/treehouse" <<EOF
#!/usr/bin/env bash
printf 'return\n' >> "$case_dir/treehouse.log"
EOF
  chmod +x "$case_dir/fakebin/treehouse"

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
  FM_FAKE_NM_ABORT_NOOP=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "parked-run-abort-unconfirmed: teardown should refuse"
  assert_grep "REFUSED: no-mistakes run for task-x1 is still parked after axi abort" "$case_dir/stderr" \
    "parked-run-abort-unconfirmed: teardown did not explain the parked-run refusal"
  assert_present "$case_dir/wt" \
    "parked-run-abort-unconfirmed: teardown removed the worktree after refusing"
  assert_present "$case_dir/state/task-x1.meta" \
    "parked-run-abort-unconfirmed: teardown removed task metadata after refusing"
  assert_absent "$case_dir/treehouse.log" \
    "parked-run-abort-unconfirmed: teardown returned the worktree after refusing"
  kill -0 "$pid" 2>/dev/null || fail "parked-run-abort-unconfirmed: process reap ran before refusal"
  kill -KILL "$pid" 2>/dev/null || true
  pass "teardown refuses before reap or removal when a task-owned run remains parked"
}

test_another_branchs_parked_run_is_never_touched() {
  local case_dir rc
  case_dir=$(make_case parked-run-not-ours)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"

  local rc=0
  # A parked run reported for a DIFFERENT branch - e.g. another crew's task
  # still validating on the shared gate - must never be aborted by this task's
  # teardown.
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/some-other-task deadbeef)" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-not-ours: teardown should still succeed"
  assert_absent "$case_dir/nm-abort.log" \
    "parked-run-not-ours: teardown called axi abort for a run on another branch"
  assert_not_contains "$(cat "$case_dir/stderr")" "aborting" \
    "parked-run-not-ours: teardown reported aborting a run it does not own"
  pass "a parked run on another branch is never aborted by this task's teardown (ownership is precise)"
}

# A run parked at a gate that has published a pipeline_owned relationship: its
# own fix tip lives only in the pipeline's worktree and cannot be resolved here,
# so only the submitted head can bind it to this task.
parked_pipeline_owned_axi_status_toon() {  # <branch> <submitted-head> [run-id] [run-head]
  local run_head=${4:-9999999999999999999999999999999999999999}
  cat <<EOF
run:
  id: "${3:-01RUN}"
  branch: $1
  status: awaiting_approval
  awaiting_agent: parked 2m10s
  head: "$run_head"
  pr: ""
  findings: none
  branch_sync:
    state: pipeline_owned
    local:
      head: "$2"
      clean: true
    pipeline:
      submitted_head: "$2"
      current_head: "$run_head"
gate: review
EOF
}

test_parked_pipeline_owned_run_is_aborted_before_teardown() {
  local case_dir rc head
  case_dir=$(make_case parked-pipeline-owned-abort)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  rc=0
  # The run head is a pipeline fix commit that does not exist in this worktree,
  # so the legacy head rule alone cannot bind the run - yet it is genuinely
  # parked at this task's gate and must not be left orphaned.
  FM_FAKE_AXI_STATUS="$(parked_pipeline_owned_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-pipeline-owned-abort: teardown should still succeed"
  assert_present "$case_dir/nm-abort.log" \
    "parked-pipeline-owned-abort: a pipeline-owned parked run was orphaned instead of aborted"
  assert_grep "abort --run 01RUN" "$case_dir/nm-abort.log" \
    "parked-pipeline-owned-abort: axi abort did not target the verified run id"
  pass "a pipeline-owned parked run whose fix tip is absent here is still aborted, not orphaned"
}

test_parked_pipeline_owned_run_for_other_code_is_never_touched() {
  local case_dir rc head
  case_dir=$(make_case parked-pipeline-owned-mismatch)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  rc=0
  # Same branch, and a run head the legacy equality rule would happily bind -
  # but the published submitted head is not this worktree's code. That
  # relationship is authoritative, so no weaker rule may claim the run.
  FM_FAKE_AXI_STATUS="$(parked_pipeline_owned_axi_status_toon fm/task-x1 \
    4444444444444444444444444444444444444444 01RUN "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-pipeline-owned-mismatch: teardown should still succeed"
  assert_absent "$case_dir/nm-abort.log" \
    "parked-pipeline-owned-mismatch: teardown aborted a run whose published owner is other code"
  assert_not_contains "$(cat "$case_dir/stderr")" "aborting" \
    "parked-pipeline-owned-mismatch: teardown reported aborting a run it does not own"
  pass "a pipeline-owned parked run bound to other code is never aborted by this teardown"
}

test_own_autonomous_run_is_left_alone() {
  local case_dir rc head
  case_dir=$(make_case autonomous-run-left-alone)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  rc=0
  FM_FAKE_AXI_STATUS="$(running_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "autonomous-run-left-alone: teardown should still succeed"
  assert_absent "$case_dir/nm-abort.log" \
    "autonomous-run-left-alone: teardown aborted a task-owned autonomous run"
  assert_not_contains "$(cat "$case_dir/stderr")" "aborting" \
    "autonomous-run-left-alone: teardown reported aborting an autonomous run"
  pass "a task-owned autonomous running step is left alone rather than aborted"
}

test_leaked_worktree_process_is_reaped() {
  local case_dir rc pid
  case_dir=$(make_case leaked-process-reap)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"

  # A backgrounded, disowned process rooted (by cwd) under the task's own
  # worktree - the same shape the observed incident's leaked `go test`
  # binaries took (reparented to init, no live task meta to attribute them
  # to once an unpatched teardown had already run).
  ( cd "$case_dir/wt" && exec sleep 300 ) &
  pid=$!
  disown
  sleep 0.3
  kill -0 "$pid" 2>/dev/null || fail "leaked-process-reap: setup sleeper did not start"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "leaked-process-reap: teardown should still succeed"
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
    fail "leaked-process-reap: leaked worktree process survived teardown"
  fi
  assert_grep "reaping leaked worktree process" "$case_dir/stderr" \
    "leaked-process-reap: teardown did not report reaping the leaked process"
  pass "a leaked descendant process rooted under the task's worktree is reaped by teardown, not left surviving"
}

test_leaked_tasktmp_process_is_reaped() {
  local case_dir rc pid
  case_dir=$(make_case leaked-tasktmp-reap)
  write_meta "$case_dir" no-mistakes ship
  # The fixture owns this allocation exactly as a spawn would.
  # shellcheck source=bin/fm-task-tmp-lib.sh
  . "$ROOT/bin/fm-task-tmp-lib.sh"
  TMPDIR="$case_dir" fm_task_tmp_create "$ROOT" "$case_dir/state" task-x1 || fail "fixture allocation failed"
  printf 'tasktmp=%s\ntasktmp_owner=%s\n' "$TASK_TMP" "$TASK_TMP_OWNER" >> "$case_dir/state/task-x1.meta"
  land_shippable_commit "$case_dir"

  ( cd "$TASK_TMP" && exec sleep 300 ) &
  pid=$!
  disown
  sleep 0.3
  kill -0 "$pid" 2>/dev/null || fail "leaked-tasktmp-reap: setup sleeper did not start"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "leaked-tasktmp-reap: teardown should still succeed"
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
    fail "leaked-tasktmp-reap: leaked tasktmp process survived teardown"
  fi
  assert_grep "reaping leaked worktree process" "$case_dir/stderr" \
    "leaked-tasktmp-reap: teardown did not report reaping the leaked tasktmp process"
  pass "a leaked descendant process rooted under the task's per-task tasktmp is reaped by teardown too"
}

test_lsof_absent_reaps_tmux_process_group() {
  local case_dir rc pid path_without_lsof
  case_dir=$(make_case lsof-absent-process-group-reap)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  path_without_lsof=$(make_path_without_lsof "$case_dir")
  PATH="$path_without_lsof" command -v lsof >/dev/null 2>&1 \
    && fail "lsof-absent-process-group-reap: fixture path unexpectedly exposes lsof"

  perl -e 'setpgrp(0, 0); chdir shift or die; exec "sleep", "300"' "$case_dir/wt" &
  pid=$!
  disown
  sleep 0.3
  kill -0 "$pid" 2>/dev/null || fail "lsof-absent-process-group-reap: setup sleeper did not start"
  cat > "$case_dir/fakebin/tmux" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = display-message ] && [ "\${*: -1}" = '#{pane_pid}' ]; then
  printf '%s\n' '$pid'
fi
exit 0
EOF
  chmod +x "$case_dir/fakebin/tmux"

  rc=0
  FM_TEARDOWN_TEST_PATH="$path_without_lsof" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "lsof-absent-process-group-reap: teardown should succeed"
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
    fail "lsof-absent-process-group-reap: tmux process group survived teardown"
  fi
  assert_grep "reaping leaked worktree process group" "$case_dir/stderr" \
    "lsof-absent-process-group-reap: teardown did not use the process-group fallback"
  pass "missing lsof falls back to reaping the tmux pane process group"
}

test_lsof_error_refuses_before_removal() {
  local case_dir rc
  case_dir=$(make_case lsof-error-refusal)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  cat > "$case_dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  cat > "$case_dir/fakebin/treehouse" <<EOF
#!/usr/bin/env bash
printf 'return\n' >> "$case_dir/treehouse.log"
EOF
  chmod +x "$case_dir/fakebin/lsof" "$case_dir/fakebin/treehouse"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "lsof-error-refusal: teardown should refuse"
  assert_grep "REFUSED: cannot determine leaked processes under $case_dir/wt for task-x1 (lsof failed)" "$case_dir/stderr" \
    "lsof-error-refusal: teardown did not explain the lsof refusal"
  assert_present "$case_dir/wt" "lsof-error-refusal: teardown removed the worktree"
  assert_present "$case_dir/state/task-x1.meta" "lsof-error-refusal: teardown removed task metadata"
  assert_absent "$case_dir/treehouse.log" "lsof-error-refusal: teardown returned the worktree"
  pass "an erroring lsof scan refuses teardown and preserves the task"
}

test_reused_pid_identity_is_not_force_killed() {
  local case_dir rc pid
  case_dir=$(make_case reused-pid-identity)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"

  perl -e '$SIG{TERM} = "IGNORE"; sleep 300' &
  pid=$!
  disown
  sleep 0.2
  cat > "$case_dir/fakebin/lsof" <<EOF
#!/usr/bin/env bash
count=0
[ ! -f '$case_dir/lsof-count' ] || count=\$(cat '$case_dir/lsof-count')
count=\$((count + 1))
printf '%s\n' "\$count" > '$case_dir/lsof-count'
if [ "\$count" -le 3 ]; then printf 'p%s\nfcwd\nn%s\n' '$pid' '$case_dir/wt'; fi
EOF
  cat > "$case_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -p ] && [ "${2:-}" = "${FM_FAKE_REUSED_PID:-}" ] \
   && [ "${3:-}" = -o ] && [ "${4:-}" = lstart= ]; then
  count=0
  [ ! -f "$FM_FAKE_PS_COUNT" ] || count=$(cat "$FM_FAKE_PS_COUNT")
  count=$((count + 1))
  printf '%s\n' "$count" > "$FM_FAKE_PS_COUNT"
  if [ "$count" -le 2 ]; then printf 'Tue Aug  4 10:00:00 2026\n'
  else printf 'Tue Aug  4 10:00:01 2026\n'; fi
  exit 0
fi
exec "$REAL_PS_FOR_TEST" "$@"
SH
  chmod +x "$case_dir/fakebin/lsof" "$case_dir/fakebin/ps"

  rc=0
  FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" \
  FM_FAKE_REUSED_PID="$pid" FM_FAKE_PS_COUNT="$case_dir/ps-count" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "reused-pid-identity: teardown should skip the replacement process"
  if ! kill -0 "$pid" 2>/dev/null; then
    fail "reused-pid-identity: teardown force-killed a process whose start time changed"
  fi
  kill -KILL "$pid" 2>/dev/null || true
  pass "a reused pid with a different start time is never force-killed"
}

test_exec_changed_process_is_still_reaped() {
  local case_dir rc pid marker done_flag survived=0
  case_dir=$(make_case exec-changed-process)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  marker="$case_dir/exec-now"
  done_flag="$case_dir/exec-done"

  ( cd "$case_dir/wt" && exec perl -e '
      my ($marker, $done) = @ARGV;
      until (-e $marker) { select undef, undef, undef, 0.01; }
      open my $fh, ">", $done or die "open";
      close $fh;
      exec "perl", "-e", '\''$SIG{TERM} = "IGNORE"; sleep 300'\'';
    ' "$marker" "$done_flag" ) &
  pid=$!
  disown
  sleep 0.2
  cat > "$case_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -p ] && [ "${2:-}" = "${FM_FAKE_EXEC_PID:-}" ] \
   && [ "${3:-}" = -o ] && [ "${4:-}" = lstart= ]; then
  out=$("$REAL_PS_FOR_TEST" "$@") || exit $?
  [ -e "$FM_FAKE_EXEC_MARKER" ] || : > "$FM_FAKE_EXEC_MARKER"
  printf '%s\n' "$out"
  exit 0
fi
exec "$REAL_PS_FOR_TEST" "$@"
SH
  cat > "$case_dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
count=0
[ ! -f "$FM_FAKE_LSOF_COUNT" ] || count=$(cat "$FM_FAKE_LSOF_COUNT")
count=$((count + 1))
printf '%s\n' "$count" > "$FM_FAKE_LSOF_COUNT"
if [ "$count" -eq 2 ]; then
  i=0
  while [ "$i" -lt 100 ]; do
    [ ! -e "$FM_FAKE_EXEC_DONE" ] || break
    sleep 0.01
    i=$((i + 1))
  done
fi
exec "$REAL_LSOF_FOR_TEST" "$@"
SH
  chmod +x "$case_dir/fakebin/ps" "$case_dir/fakebin/lsof"

  rc=0
  FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" \
  FM_FAKE_EXEC_PID="$pid" FM_FAKE_EXEC_MARKER="$marker" \
  FM_FAKE_EXEC_DONE="$done_flag" FM_FAKE_LSOF_COUNT="$case_dir/lsof-count" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  if kill -0 "$pid" 2>/dev/null; then
    survived=1
    kill -KILL "$pid" 2>/dev/null || true
  fi
  expect_code 0 "$rc" "exec-changed-process: teardown should succeed"
  [ "$survived" -eq 0 ] || fail "exec-changed-process: exec-changed leaked process survived teardown"
  pass "an exec change preserves birth identity and the process is reaped"
}

test_process_spawned_during_grace_is_reaped_on_later_pass() {
  local case_dir rc pid child_file child_pid="" parent_survived=0 child_survived=0
  case_dir=$(make_case grace-spawn-convergence)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  child_file="$case_dir/child.pid"

  ( cd "$case_dir/wt" && exec perl -e '
      my $file = shift;
      $SIG{TERM} = sub {
        my $child = fork();
        die "fork" unless defined $child;
        if (!$child) { exec "sleep", "300"; }
        open my $fh, ">", $file or die "open";
        print {$fh} "$child\n";
        close $fh;
        exit 0;
      };
      sleep 300;
    ' "$child_file" ) &
  pid=$!
  disown
  sleep 0.2

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  if [ -f "$child_file" ]; then child_pid=$(cat "$child_file"); fi
  if [ -n "$child_pid" ] && kill -0 "$child_pid" 2>/dev/null; then
    child_survived=1
    kill -KILL "$child_pid" 2>/dev/null || true
  fi
  if kill -0 "$pid" 2>/dev/null; then
    parent_survived=1
    kill -KILL "$pid" 2>/dev/null || true
  fi
  expect_code 0 "$rc" "grace-spawn-convergence: teardown should converge"
  assert_present "$child_file" "grace-spawn-convergence: TERM handler did not spawn a child"
  [ "$child_survived" -eq 0 ] || fail "grace-spawn-convergence: spawned child survived"
  [ "$parent_survived" -eq 0 ] || fail "grace-spawn-convergence: original process survived"
  pass "a process spawned during grace is reaped on a later pass"
}

test_persistent_scan_refuses_after_bounded_retries() {
  local case_dir rc wt_path fake_pid=99999999
  case_dir=$(make_case persistent-reap-refusal)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  wt_path=$(cd "$case_dir/wt" && pwd -P)
  cat > "$case_dir/fakebin/lsof" <<EOF
#!/usr/bin/env bash
printf 'p%s\nfcwd\nn%s\n' '$fake_pid' '$wt_path'
EOF
  cat > "$case_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -p ] && [ "${2:-}" = "${FM_FAKE_PERSISTENT_PID:-}" ] \
   && [ "${3:-}" = -o ] && [ "${4:-}" = lstart= ]; then
  printf 'Tue Aug  4 10:00:00 2026\n'
  exit 0
fi
exec "$REAL_PS_FOR_TEST" "$@"
SH
  chmod +x "$case_dir/fakebin/lsof" "$case_dir/fakebin/ps"

  rc=0
  FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" FM_FAKE_PERSISTENT_PID="$fake_pid" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "persistent-reap-refusal: teardown should refuse"
  assert_grep "remain after 3 reap attempts" "$case_dir/stderr" \
    "persistent-reap-refusal: teardown did not report bounded non-convergence"
  assert_present "$case_dir/wt" "persistent-reap-refusal: teardown removed the worktree"
  assert_present "$case_dir/state/task-x1.meta" "persistent-reap-refusal: teardown removed task metadata"
  pass "persistent leaked processes refuse teardown after bounded retries"
}

test_process_exit_during_identity_lookup_does_not_refuse() {
  local case_dir rc wt_path fake_pid=99999998
  case_dir=$(make_case identity-exit-convergence)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  wt_path=$(cd "$case_dir/wt" && pwd -P)
  cat > "$case_dir/fakebin/lsof" <<EOF
#!/usr/bin/env bash
count=0
[ ! -f "$case_dir/lsof-count" ] || count=\$(cat "$case_dir/lsof-count")
count=\$((count + 1))
printf '%s\n' "\$count" > "$case_dir/lsof-count"
if [ "\$count" -eq 1 ]; then
  printf 'p%s\nfcwd\nn%s\n' '$fake_pid' '$wt_path'
fi
EOF
  cat > "$case_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -p ] && [ "${2:-}" = "${FM_FAKE_EXITED_PID:-}" ]; then
  exit 1
fi
exec "$REAL_PS_FOR_TEST" "$@"
SH
  cat > "$case_dir/fakebin/treehouse" <<EOF
#!/usr/bin/env bash
printf 'returned\n' > "$case_dir/treehouse.log"
EOF
  chmod +x "$case_dir/fakebin/lsof" "$case_dir/fakebin/ps" "$case_dir/fakebin/treehouse"

  rc=0
  FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" FM_FAKE_EXITED_PID="$fake_pid" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "identity-exit-convergence: teardown should succeed"
  assert_present "$case_dir/treehouse.log" \
    "identity-exit-convergence: teardown did not reach worktree return"
  ! grep -q REFUSED "$case_dir/stderr" || \
    fail "identity-exit-convergence: a disappeared process caused teardown refusal"
  pass "a process exiting during identity lookup does not block teardown"
}

test_run_abort_precedes_process_reap_precedes_worktree_removal() {
  local case_dir rc head pid abort_log
  case_dir=$(make_case abort-then-reap-then-remove-order)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  abort_log="$case_dir/nm-abort.log"

  ( cd "$case_dir/wt" && exec sleep 300 ) &
  pid=$!
  disown
  sleep 0.3
  kill -0 "$pid" 2>/dev/null || fail "abort-then-reap-then-remove-order: setup sleeper did not start"

  # A treehouse fake that snapshots, at the exact moment the destructive
  # worktree return runs, whether the run was already aborted and whether the
  # leaked process was already reaped - direct causal proof of ordering from
  # real observed state, not a source-text or line-number correlation.
  cat > "$case_dir/fakebin/treehouse" <<EOF
#!/usr/bin/env bash
if [ -s "$abort_log" ]; then echo "abort-already-happened" >> "$case_dir/order.log"; fi
if ! kill -0 $pid 2>/dev/null; then echo "reap-already-happened" >> "$case_dir/order.log"; fi
exit 0
EOF
  chmod +x "$case_dir/fakebin/treehouse"

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$abort_log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "abort-then-reap-then-remove-order: teardown should still succeed"
  kill -0 "$pid" 2>/dev/null && { kill -KILL "$pid" 2>/dev/null || true; }

  assert_present "$case_dir/order.log" \
    "abort-then-reap-then-remove-order: the destructive worktree return was never invoked"
  assert_grep "abort-already-happened" "$case_dir/order.log" \
    "abort-then-reap-then-remove-order: the run was not yet aborted when the worktree return ran"
  assert_grep "reap-already-happened" "$case_dir/order.log" \
    "abort-then-reap-then-remove-order: the leaked process was not yet reaped when the worktree return ran"
  pass "the run abort and the leaked-process reap both complete before the destructive worktree return"
}

# --- copy-binding check ------------------------------------------------------
# Observed 2026-09-18: a ship task torn down EARLY (PR open, merge poll armed)
# keeps its record so the poll can run, and the pool re-leased its returned
# copy to another task. When the PR merged, the second teardown trusted the
# stale worktree= line, hard-reset the copy - now checked out on the OTHER
# task's branch - and killed the live worker inside it. These cases pin the
# copy-binding check bin/fm-teardown.sh's header describes: a copy is reset
# only while it provably still belongs to THIS task.

# A treehouse fake whose `return --force <copy>` behaves like the real pool
# (hard reset, detached at origin's default branch) and whose `status --json`
# answers FM_FAKE_TREEHOUSE_STATUS_JSON (an empty inventory by default). Every
# invocation is appended to <case-dir>/treehouse.log so a test can prove the
# copy was, or was not, returned.
add_pool_like_treehouse() {  # <case-dir>
  local case_dir=$1
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\\n' "\$*" >> "$case_dir/treehouse.log"
case "\${1:-} \${2:-}" in
  "status --json") printf '%s\\n' "\${FM_FAKE_TREEHOUSE_STATUS_JSON:-[]}" ;;
  "return --force")
    git -C "\$3" reset -q --hard || exit 1
    git -C "\$3" checkout -q --detach origin/main || exit 1
    ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
  : > "$case_dir/treehouse.log"
}

# A tmux fake that records every invocation so a test can prove no pane was
# killed.
add_logging_tmux() {  # <case-dir>
  local case_dir=$1
  cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
printf '%s\\n' "\$*" >> "$case_dir/tmux.log"
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"
  : > "$case_dir/tmux.log"
}

# Every tmux kill the teardown issued must name task-x1's own recorded window
# and never task-x2's: records-only mode still closes this task's endpoint.
assert_tmux_kills_only_own_window() {  # <case-dir> <label>
  local case_dir=$1 label=$2
  assert_no_grep "fm-task-x2" "$case_dir/tmux.log" \
    "$label: the second task's pane was touched: $(cat "$case_dir/tmux.log")"
  ! grep -F -- "kill" "$case_dir/tmux.log" | grep -Fv -- "=firstmate:=fm-task-x1" | grep -q . \
    || fail "$label: a pane other than this task's own window was killed: $(cat "$case_dir/tmux.log")"
}

# Seed the case's allocation ledger with task-x1's acquire of the copy so the
# teardown's release has an acquire to follow and the holder query names
# task-x1 until that release is written.
seed_allocation_acquire() {  # <case-dir> [acquired-at]
  local case_dir=$1 acquired_at=${2:-2026-09-17T19:00:00Z}
  printf '%s\n' 'worktree_allocation=reused' "allocation_project=$case_dir/project" \
    >> "$case_dir/state/task-x1.meta"
  FM_DATA_OVERRIDE="$case_dir/data" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-worktree-allocation.sh" initialize "$case_dir/project" 2026-09-17T18:00:00Z complete \
    || fail "could not initialize the allocation ledger fixture"
  FM_DATA_OVERRIDE="$case_dir/data" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-worktree-allocation.sh" acquire task-x1 "$case_dir/project" "$case_dir/wt" \
    "$acquired_at" reused >/dev/null \
    || fail "could not record the allocation acquire fixture"
}

# Tear task-x1 down EARLY: its PR is open and its merge poll armed, so the
# teardown returns the copy but keeps the record for the poll. Leaves task-x1's
# record stamped teardown_at= and the copy detached at origin/main.
early_teardown_open_pr_task() {  # <case-dir>
  local case_dir=$1 out
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  mkdir -p "$case_dir/data"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$case_dir/data/backlog.md"
  FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" \
    PATH="$case_dir/fakebin:$PATH" "$PR_CHECK" task-x1 https://github.com/example/repo/pull/7 >/dev/null \
    || fail "could not arm the open PR poll fixture"
  add_compatible_tasks_axi "$case_dir"
  out=$(run_teardown "$case_dir" 2>&1) || fail "early teardown of the open PR task failed: $out"
  grep -q '^teardown_at=' "$case_dir/state/task-x1.meta" \
    || fail "early teardown did not stamp teardown_at= into the retained record"
  [ -f "$case_dir/state/task-x1.pr-poll" ] || fail "early teardown did not retain the merge poll"
  grep -E -- "return --force (--if-lease-id [^ ]+ )?$case_dir/wt" "$case_dir/treehouse.log" >/dev/null \
    || fail "early teardown did not return the copy to the pool"
  [ -z "$(git -C "$case_dir/wt" symbolic-ref --quiet --short HEAD 2>/dev/null)" ] \
    || fail "early teardown left the copy on a named branch"
}

# Mark task-x1's PR merged the way the merge poll and bin/fm-pr-merge.sh do:
# merged_at= in the record plus the launch and merge receipts the effort
# capture of a pr-merged outcome requires.
mark_open_pr_task_merged() {  # <case-dir>
  local case_dir=$1 merge_commit
  merge_commit=$(git -C "$case_dir/project" rev-parse origin/main)
  printf '%s\n' 'merged_at=2026-09-18T02:00:00Z' >> "$case_dir/state/task-x1.meta"
  add_gh_pr_merged_for_head "$case_dir" "$merge_commit"
  printf '%s\n' 'schema=fm-task-launch.v1' 'task_id=task-x1' \
    'spawned_at=2026-09-17T19:00:00Z' > "$case_dir/state/task-x1.launch-receipt"
  mkdir -p "$case_dir/data/pr-merges"
  printf '%s\n' 'schema=fm-pr-merge.v3' 'task_id=task-x1' \
    'pr=https://github.com/example/repo/pull/7' 'repository=example/repo' \
    'default_branch=main' "merge_commit=$merge_commit" \
    'spawned_at=2026-09-17T19:00:00Z' 'phase=merged' 'authorization=live-meta' \
    'prepared_epoch=1' 'merged_at=2026-09-18T02:00:00Z' \
    > "$case_dir/data/pr-merges/task-x1.receipt"
}

# Re-lease the returned copy to task-x2 the way spawn does: record its acquire
# in the allocation ledger, check out its branch, land a pushed commit (clean
# and remote-reachable, exactly as the observed incident), bind it with a live
# record, and park a live worker process inside the copy.
release_copy_to_second_task() {  # <case-dir>
  local case_dir=$1
  FM_DATA_OVERRIDE="$case_dir/data" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-worktree-allocation.sh" acquire task-x2 "$case_dir/project" "$case_dir/wt" \
    2026-09-18T01:00:00Z reused >/dev/null \
    || fail "could not record the second task's allocation acquire"
  git -C "$case_dir/wt" checkout -q -b fm/task-x2
  git -C "$case_dir/wt" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "task-x2 work"
  git -C "$case_dir/wt" push -q origin fm/task-x2
  fm_write_meta "$case_dir/state/task-x2.meta" \
    "window=firstmate:fm-task-x2" \
    "endpoint_task_id=task-x2" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=no-mistakes"
  ( cd "$case_dir/wt" && exec sleep 300 ) &
  SECOND_TASK_PID=$!
  disown
  sleep 0.3
  kill -0 "$SECOND_TASK_PID" 2>/dev/null || fail "second task's worker process did not start"
}

# Assert the ordinary post-merge retirement of task-x1's own copy: returned,
# its own window closed, and every record gone.
assert_own_copy_retired() {  # <case-dir> <label>
  local case_dir=$1 label=$2
  assert_no_grep "copy already returned" "$case_dir/output" \
    "$label: this task's own copy was treated as another task's: $(cat "$case_dir/output")"
  assert_grep "return --force $case_dir/wt" "$case_dir/treehouse.log" \
    "$label: this task's own copy was not returned"
  assert_grep "kill-window -t =firstmate:=fm-task-x1" "$case_dir/tmux.log" \
    "$label: this task's own window was not closed: $(cat "$case_dir/tmux.log")"
  assert_absent "$case_dir/state/task-x1.meta" "$label: the record was not retired"
  assert_absent "$case_dir/state/task-x1.pr-poll" "$label: the merge poll was not retired"
  assert_absent "$case_dir/state/task-x1.launch-receipt" "$label: the launch receipt was not retired"
}

# Assert the records-only retirement: the copy, its branch and HEAD, the
# second task's process, pane, and record untouched; task-x1's records gone.
assert_reheld_copy_untouched_and_records_retired() {  # <case-dir> <label> <head-before> <meta-before>
  local case_dir=$1 label=$2 head_before=$3 meta_before=$4
  assert_grep "copy already returned; held by task-x2" "$case_dir/output" \
    "$label: teardown did not report the copy as held by the other task: $(cat "$case_dir/output")"
  [ "$(git -C "$case_dir/wt" symbolic-ref --quiet --short HEAD 2>/dev/null)" = fm/task-x2 ] \
    || fail "$label: the copy is no longer on the second task's branch: $(git -C "$case_dir/wt" rev-parse --abbrev-ref HEAD)"
  [ "$(git -C "$case_dir/wt" rev-parse HEAD)" = "$head_before" ] \
    || fail "$label: the copy's HEAD moved"
  git -C "$case_dir/wt" show-ref --verify --quiet refs/heads/fm/task-x2 \
    || fail "$label: the second task's branch was deleted"
  assert_no_grep "return" "$case_dir/treehouse.log" \
    "$label: the copy was returned to the pool from under the second task"
  assert_tmux_kills_only_own_window "$case_dir" "$label"
  assert_grep "kill-window -t =firstmate:=fm-task-x1" "$case_dir/tmux.log" \
    "$label: this task's own window was not closed: $(cat "$case_dir/tmux.log")"
  [ "$(cat "$case_dir/state/task-x2.meta")" = "$meta_before" ] \
    || fail "$label: the second task's record changed"
  assert_absent "$case_dir/state/task-x1.meta" "$label: the first task's record was not retired"
  assert_absent "$case_dir/state/task-x1.pr-poll" "$label: the merge poll was not retired"
  assert_absent "$case_dir/state/task-x1.pr-poll-registration" "$label: the poll registration was not retired"
  assert_absent "$case_dir/state/task-x1.check.sh" "$label: the check was not retired"
  assert_absent "$case_dir/state/task-x1.context-watch" "$label: the context watch was not retired"
  assert_absent "$case_dir/state/task-x1.launch-receipt" "$label: the launch receipt was not retired"
}

test_early_torn_down_record_never_resets_a_copy_reheld_by_another_task() {
  local case_dir rc head_before meta_before rel
  case_dir=$(make_case reheld-copy)
  write_meta "$case_dir" no-mistakes ship
  add_pool_like_treehouse "$case_dir"
  add_logging_tmux "$case_dir"
  seed_allocation_acquire "$case_dir"
  early_teardown_open_pr_task "$case_dir"
  release_copy_to_second_task "$case_dir"
  # The re-leased copy now carries the second task's own generated hooks.
  plant_generated_hooks "$case_dir/wt" task-x2
  head_before=$(git -C "$case_dir/wt" rev-parse HEAD)
  meta_before=$(cat "$case_dir/state/task-x2.meta")
  : > "$case_dir/state/task-x1.context-watch"
  : > "$case_dir/treehouse.log"
  : > "$case_dir/tmux.log"
  mark_open_pr_task_merged "$case_dir"

  rc=0
  FM_FAKE_TASKS_SHOW_STATE="done" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"

  if ! kill -0 "$SECOND_TASK_PID" 2>/dev/null; then
    fail "reheld-copy: the second task's live worker process was killed by the first task's teardown"
  fi
  kill -KILL "$SECOND_TASK_PID" 2>/dev/null || true
  expect_code 0 "$rc" "reheld-copy: retiring the merged early-torn-down record should succeed records-only"
  assert_reheld_copy_untouched_and_records_retired "$case_dir" reheld-copy "$head_before" "$meta_before"
  while IFS= read -r rel; do
    assert_grep "task-x2 $rel" "$case_dir/wt/$rel" \
      "reheld-copy: records-only cleanup changed the second task's generated $rel"
  done <<EOF
$GENERATED_HOOK_NAMES
EOF
  pass "a merged early-torn-down record retires records-only when the pool re-leased its copy to another task"
}

test_untracked_early_torn_down_record_retires_records_only_when_the_ledger_names_another_holder() {
  local case_dir rc head_before meta_before
  case_dir=$(make_case untracked-reheld-copy)
  write_meta "$case_dir" no-mistakes ship
  add_pool_like_treehouse "$case_dir"
  add_logging_tmux "$case_dir"
  # task-x1 predates allocation tracking: no worktree_allocation=, so its
  # early teardown writes no ledger event at all. The second task's acquire
  # alone must make the copy read as held by that task.
  early_teardown_open_pr_task "$case_dir"
  release_copy_to_second_task "$case_dir"
  head_before=$(git -C "$case_dir/wt" rev-parse HEAD)
  meta_before=$(cat "$case_dir/state/task-x2.meta")
  : > "$case_dir/treehouse.log"
  : > "$case_dir/tmux.log"
  mark_open_pr_task_merged "$case_dir"

  rc=0
  FM_FAKE_TASKS_SHOW_STATE="done" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"

  if ! kill -0 "$SECOND_TASK_PID" 2>/dev/null; then
    fail "untracked-reheld-copy: the second task's live worker process was killed by the first task's teardown"
  fi
  kill -KILL "$SECOND_TASK_PID" 2>/dev/null || true
  expect_code 0 "$rc" "untracked-reheld-copy: a record without allocation tracking should still retire records-only: $(cat "$case_dir/output")"
  assert_reheld_copy_untouched_and_records_retired "$case_dir" untracked-reheld-copy "$head_before" "$meta_before"
  pass "an untracked early-torn-down record retires records-only when the ledger names another holder"
}

test_early_torn_down_record_retires_when_its_returned_copy_sits_free() {
  local case_dir rc
  case_dir=$(make_case returned-copy-free)
  write_meta "$case_dir" no-mistakes ship
  add_pool_like_treehouse "$case_dir"
  add_logging_tmux "$case_dir"
  seed_allocation_acquire "$case_dir"
  early_teardown_open_pr_task "$case_dir"
  : > "$case_dir/treehouse.log"
  : > "$case_dir/tmux.log"
  mark_open_pr_task_merged "$case_dir"

  # No task holds the returned copy, the pool lists it available, and it rests
  # detached at trunk: it is still this task's to retire on the ordinary path.
  rc=0
  FM_FAKE_TASKS_SHOW_STATE="done" \
  FM_FAKE_TREEHOUSE_STATUS_JSON="[{\"name\":\"1\",\"path\":\"$case_dir/wt\",\"status\":\"available\",\"lease_id\":\"\",\"lease_holder\":\"\",\"processes\":[]}]" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"
  expect_code 0 "$rc" "returned-copy-free: retiring the merged early-torn-down record should succeed: $(cat "$case_dir/output")"
  assert_own_copy_retired "$case_dir" returned-copy-free
  pass "a merged early-torn-down record whose returned copy sits free at trunk retires on the ordinary path"
}

test_early_torn_down_record_refuses_when_the_pool_inventory_is_unreadable() {
  local case_dir rc head_before
  case_dir=$(make_case returned-copy-pool-unreadable)
  write_meta "$case_dir" no-mistakes ship
  add_pool_like_treehouse "$case_dir"
  add_logging_tmux "$case_dir"
  seed_allocation_acquire "$case_dir"
  early_teardown_open_pr_task "$case_dir"
  head_before=$(git -C "$case_dir/wt" rev-parse HEAD)
  : > "$case_dir/treehouse.log"
  : > "$case_dir/tmux.log"
  mark_open_pr_task_merged "$case_dir"

  # The copy was released, the ledger names no holder, and the pool inventory
  # does not list the copy: nothing proves it free (a holder from another
  # home sharing the pool would be invisible here), so teardown refuses.
  rc=0
  FM_FAKE_TASKS_SHOW_STATE="done" \
  FM_FAKE_TREEHOUSE_STATUS_JSON="[]" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"
  [ "$rc" -ne 0 ] || fail "returned-copy-pool-unreadable: teardown reset a released copy the pool could not vouch for"
  assert_grep "REFUSED" "$case_dir/stderr" \
    "returned-copy-pool-unreadable: teardown did not refuse: $(cat "$case_dir/output")"
  assert_grep "pool inventory" "$case_dir/stderr" \
    "returned-copy-pool-unreadable: the refusal did not name the inventory: $(cat "$case_dir/stderr")"
  assert_no_grep "copy already returned" "$case_dir/output" \
    "returned-copy-pool-unreadable: an unreadable inventory selected records-only"
  [ -z "$(git -C "$case_dir/wt" symbolic-ref --quiet --short HEAD 2>/dev/null)" ] \
    || fail "returned-copy-pool-unreadable: the copy's branch changed"
  [ "$(git -C "$case_dir/wt" rev-parse HEAD)" = "$head_before" ] \
    || fail "returned-copy-pool-unreadable: the copy's HEAD moved"
  assert_no_grep "return" "$case_dir/treehouse.log" \
    "returned-copy-pool-unreadable: the copy was returned without the pool vouching for it"
  assert_no_grep "kill" "$case_dir/tmux.log" \
    "returned-copy-pool-unreadable: a pane was killed"
  assert_present "$case_dir/state/task-x1.meta" "returned-copy-pool-unreadable: the refusal removed the task record"
  assert_present "$case_dir/state/task-x1.pr-poll" "returned-copy-pool-unreadable: the refusal removed the merge poll"
  pass "a merged early-torn-down record refuses when the pool inventory cannot vouch for its released copy"
}

# A gh-axi fake that lets fm-backlog-integrity.sh's landed-evidence query
# verify task-x1's merge receipt against the forge (default branch main, merge
# commit contained in it) while still reporting PR 7 merged.
add_gh_axi_verifying_merge_receipt() {  # <case-dir>
  local case_dir=$1
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = api ]; then
  case "${4:-}" in
    '{base_ref: .base.ref}') printf '%s\n' 'base_ref: main'; exit 0 ;;
    '{default_branch: .default_branch}') printf '%s\n' 'default_branch: main'; exit 0 ;;
    '{status: .status}') printf '%s\n' 'status: ahead'; exit 0 ;;
  esac
  exit 1
fi
case "${1:-} ${2:-}" in
  "pr list")
    printf '%s\n' "count: 1 (showing first 1)" "pull_requests[1]{number,state}:" "  7,merged" ; exit 0 ;;
  "pr view")
    printf '%s\n' "pull_request:" "  number: 7" "  state: merged" '  merged: "2026-06-26T00:00:00Z"' ; exit 0 ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi"
}

# A retained armed poll, a merged launch-bound receipt, and an absent backlog
# row are independent facts: merging does not necessarily retire the poll.
setup_pruned_armed_merged_task() {  # <case-dir>
  local case_dir=$1
  write_meta "$case_dir" no-mistakes ship
  mkdir -p "$case_dir/data"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$case_dir/data/backlog.md"
  FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" \
    PATH="$case_dir/fakebin:$PATH" "$PR_CHECK" task-x1 https://github.com/example/repo/pull/7 >/dev/null \
    || fail "could not arm the merged task's poll fixture"
  mark_open_pr_task_merged "$case_dir"
  add_gh_axi_verifying_merge_receipt "$case_dir"
  add_compatible_tasks_axi "$case_dir"
}

assert_merged_task_poll_armed() {  # <case-dir>
  ( . "$ROOT/bin/fm-pr-lib.sh" \
      && fm_pr_poll_artifacts_valid "$1/state" task-x1 "$ROOT/bin/fm-pr-poll.sh" ) \
    || fail "merged task fixture did not retain a valid armed poll"
}

test_pruned_armed_merged_receipt_retires_task() {
  local case_dir placement rc artifact
  for placement in present missing; do
    case_dir=$(make_case "pruned-armed-merged-$placement")
    setup_pruned_armed_merged_task "$case_dir"
    [ "$placement" != missing ] || git -C "$case_dir/project" worktree remove "$case_dir/wt"
    assert_merged_task_poll_armed "$case_dir"
    rc=0
    FM_FAKE_TASKS_SHOW_MISSING=1 run_teardown "$case_dir" \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "merged receipt with $placement copy should retire its armed poll: $(cat "$case_dir/stderr")"
    for artifact in meta launch-receipt check.sh pr-poll pr-poll-registration; do
      assert_absent "$case_dir/state/task-x1.$artifact" "merged receipt left $artifact stranded"
    done
    assert_present "$case_dir/data/pr-merges/task-x1.receipt" "cleanup removed durable merge provenance"
    pass "a pruned merged task with $placement copy retires its armed poll on a valid receipt"
  done
}

test_pruned_armed_poll_rejects_unbound_merge_receipts() {
  local case_dir invalid receipt rc artifact
  for invalid in missing task launch pr prepared; do
    case_dir=$(make_case "pruned-armed-receipt-$invalid")
    setup_pruned_armed_merged_task "$case_dir"
    receipt="$case_dir/data/pr-merges/task-x1.receipt"
    case "$invalid" in
      missing) rm "$receipt" ;;
      task) sed 's/^task_id=.*/task_id=task-x2/' "$receipt" > "$receipt.tmp"; mv "$receipt.tmp" "$receipt" ;;
      launch) sed 's/^spawned_at=.*/spawned_at=2026-09-16T19:00:00Z/' "$receipt" > "$receipt.tmp"; mv "$receipt.tmp" "$receipt" ;;
      pr) sed 's@^pr=.*@pr=https://github.com/example/repo/pull/8@' "$receipt" > "$receipt.tmp"; mv "$receipt.tmp" "$receipt" ;;
      prepared) sed 's/^phase=.*/phase=prepared/' "$receipt" > "$receipt.tmp"; mv "$receipt.tmp" "$receipt" ;;
    esac
    assert_merged_task_poll_armed "$case_dir"
    rc=0
    FM_FAKE_TASKS_SHOW_MISSING=1 run_teardown "$case_dir" \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    [ "$rc" -ne 0 ] || fail "$invalid merge receipt retired an armed poll"
    assert_grep 'remains under its armed merge poll' "$case_dir/stderr" "$invalid receipt did not preserve merge deferral"
    for artifact in meta check.sh pr-poll pr-poll-registration; do
      assert_present "$case_dir/state/task-x1.$artifact" "$invalid receipt removed $artifact"
    done
    assert_present "$case_dir/wt/.git" "$invalid receipt removed the copy"
    pass "an armed poll still defers cleanup with a $invalid merge receipt"
  done
}

test_pruned_armed_merged_receipt_refuses_new_pushed_work() {
  local case_dir rc=0 head_before
  case_dir=$(make_case pruned-armed-merged-new-work)
  setup_pruned_armed_merged_task "$case_dir"
  wt_commit_file "$case_dir" pending.txt "additional unmerged work"
  git -C "$case_dir/wt" push -q origin HEAD:refs/heads/fm/task-x1
  git -C "$case_dir/project" fetch -q origin fm/task-x1
  head_before=$(git -C "$case_dir/wt" rev-parse HEAD)
  assert_merged_task_poll_armed "$case_dir"
  FM_FAKE_TASKS_SHOW_MISSING=1 run_teardown "$case_dir" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "merged receipt discarded new pushed work under an armed poll"
  [ "$(git -C "$case_dir/wt" rev-parse HEAD)" = "$head_before" ] \
    || fail "merged receipt changed new pushed work"
  assert_present "$case_dir/state/task-x1.meta" "merged receipt removed the unlanded task"
  assert_merged_task_poll_armed "$case_dir"
  pass "a merged receipt with an armed poll cannot discard subsequently pushed unlanded work"
}

# Task-x1 ships two PRs from one launch: PR 72 merged first under the task's
# first receipt, then PR 75 was registered with its own armed poll. <row> is
# `done` (the first merge closed the row) or `pruned` (retention removed it);
# <pr75> is the forge state of the second PR. The gh mock answers every PR from
# the case's pr-states table.
setup_two_pr_task() {  # <case-dir> <row> <pr75>
  local case_dir=$1 row=$2 pr75=$3 merge_commit
  write_meta "$case_dir" no-mistakes ship
  mkdir -p "$case_dir/data/pr-merges"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$case_dir/data/backlog.md"
  merge_commit=$(git -C "$case_dir/project" rev-parse origin/main)
  printf '%s\n' \
    "https://github.com/example/repo/pull/72 MERGED $merge_commit" \
    "https://github.com/example/repo/pull/75 $pr75 $merge_commit" > "$case_dir/pr-states"
  cat > "$case_dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
[ "${1:-} ${2:-}" = 'pr view' ] || exit 0
read -r _ state head < <(grep -F "$3 " "$(dirname "$0")/../pr-states") || exit 1
case " $* " in
  *"state,headRefOid"*) printf '%s\t%s\n' "$state" "$head" ;;
  *" state "*) printf '%s\n' "$state" ;;
  *headRefOid*) printf '%s\n' "$head" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$case_dir/fakebin/gh"
  add_gh_axi_verifying_merge_receipt "$case_dir"
  FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" \
    PATH="$case_dir/fakebin:$PATH" "$PR_CHECK" task-x1 https://github.com/example/repo/pull/75 >/dev/null \
    || fail "could not register the second PR fixture"
  printf '%s\n' 'schema=fm-task-launch.v1' 'task_id=task-x1' \
    'spawned_at=2026-09-17T19:00:00Z' > "$case_dir/state/task-x1.launch-receipt"
  printf '%s\n' 'schema=fm-pr-merge.v3' 'task_id=task-x1' \
    'pr=https://github.com/example/repo/pull/72' 'repository=example/repo' \
    'default_branch=main' "merge_commit=$merge_commit" \
    'spawned_at=2026-09-17T19:00:00Z' 'phase=merged' 'authorization=live-meta' \
    'prepared_epoch=1' 'merged_at=2026-09-18T02:00:00Z' \
    > "$case_dir/data/pr-merges/task-x1.receipt"
  if [ "$pr75" = MERGED ]; then
    printf '%s\n' 'merged_at=2026-09-18T02:00:00Z' >> "$case_dir/state/task-x1.meta"
    sed 's@/pull/72$@/pull/75@' "$case_dir/data/pr-merges/task-x1.receipt" \
      > "$case_dir/data/pr-merges/task-x1+example+repo+75.receipt"
  fi
  add_compatible_tasks_axi "$case_dir"
  [ "$row" = "done" ] || [ "$row" = pruned ] || fail "unknown two-PR row fixture: $row"
}

test_two_pr_task_lands_only_when_every_pr_merged() {
  local case_dir rc artifact
  case_dir=$(make_case two-pr-one-open)
  setup_two_pr_task "$case_dir" "done" OPEN
  rc=0
  FM_FAKE_TASKS_SHOW_STATE="done" FM_FAKE_TASKS_LOG="$case_dir/tasks.log" run_teardown "$case_dir" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "two-pr-one-open: teardown must refuse while a recorded PR is open"
  assert_grep 'https://github.com/example/repo/pull/75' "$case_dir/stderr" \
    "two-pr-one-open: refusal did not name the open PR"
  assert_no_grep '^done task-x1' "$case_dir/tasks.log" \
    "two-pr-one-open: teardown recorded a completed outcome with a PR still open"
  for artifact in meta check.sh pr-poll pr-poll-registration; do
    assert_present "$case_dir/state/task-x1.$artifact" "two-pr-one-open: refusal removed $artifact"
  done
  assert_present "$case_dir/wt/.git" "two-pr-one-open: refusal removed the copy"
  pass "teardown refuses a two-PR task while one of its PRs is still open"

  case_dir=$(make_case two-pr-both-merged)
  setup_two_pr_task "$case_dir" pruned MERGED
  rc=0
  FM_FAKE_TASKS_SHOW_MISSING=1 run_teardown "$case_dir" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "two-pr-both-merged: teardown should pass once every PR merged: $(cat "$case_dir/stderr")"
  for artifact in meta launch-receipt check.sh pr-poll pr-poll-registration; do
    assert_absent "$case_dir/state/task-x1.$artifact" "two-pr-both-merged: left $artifact stranded"
  done
  assert_present "$case_dir/data/pr-merges/task-x1.receipt" "two-pr-both-merged: removed the first receipt"
  assert_present "$case_dir/data/pr-merges/task-x1+example+repo+75.receipt" \
    "two-pr-both-merged: removed the second receipt"
  pass "teardown retires a two-PR task once both of its PRs merged"
}

test_unresolved_pr_with_reheld_copy_refuses_incomplete_retirement() {
  local pr_state=${1:-closed} case_dir rc=0 head_before meta_before artifact
  case_dir=$(make_case "$pr_state-pr-reheld-copy")
  write_meta "$case_dir" no-mistakes ship
  add_pool_like_treehouse "$case_dir"
  add_logging_tmux "$case_dir"
  seed_allocation_acquire "$case_dir"
  # The content landed independently, without merging this task's PR.
  wt_commit_file "$case_dir" delivered.txt "independently landed work"
  land_on_origin_main "$case_dir" delivered.txt "independently landed work"
  git -C "$case_dir/project" fetch -q origin main
  printf '%s\n' 'schema=fm-task-launch.v1' 'task_id=task-x1' \
    'spawned_at=2026-09-17T19:00:00Z' > "$case_dir/state/task-x1.launch-receipt"
  early_teardown_open_pr_task "$case_dir"
  release_copy_to_second_task "$case_dir"
  # The new owner may be a persistent secondmate, not another ship task.
  sed 's/^kind=ship$/kind=secondmate/' "$case_dir/state/task-x2.meta" > "$case_dir/meta.tmp"
  mv "$case_dir/meta.tmp" "$case_dir/state/task-x2.meta"
  wt_commit_file "$case_dir" pending.txt "task-x2 unlanded work"
  head_before=$(git -C "$case_dir/wt" rev-parse HEAD)
  meta_before=$(cat "$case_dir/state/task-x2.meta")
  : > "$case_dir/treehouse.log"
  : > "$case_dir/tmux.log"
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-} ${2:-}" = 'api /repos/example/repo/pulls/7' ] \
  && [ "${3:-}" = --jq ] \
  && [ "${4:-}" = '{state: (if .merged then "merged" else .state end)}' ]; then
  printf '%s\n' 'state: closed'
  exit 0
fi
exit 1
SH
  if [ "$pr_state" = unknown ]; then
    add_gh_axi_error "$case_dir"
  else
    sed "s/state: closed/state: $pr_state/" "$case_dir/fakebin/gh-axi" > "$case_dir/gh-axi.tmp"
    cat "$case_dir/gh-axi.tmp" > "$case_dir/fakebin/gh-axi"
  fi
  assert_merged_task_poll_armed "$case_dir"
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"
  if ! kill -0 "$SECOND_TASK_PID" 2>/dev/null; then
    fail "$pr_state PR cleanup killed the other task's worker"
  fi
  kill -KILL "$SECOND_TASK_PID" 2>/dev/null || true
  [ "$(git -C "$case_dir/wt" rev-parse HEAD)" = "$head_before" ] \
    || fail "$pr_state PR cleanup changed the other task's HEAD"
  [ "$(cat "$case_dir/state/task-x2.meta")" = "$meta_before" ] \
    || fail "$pr_state PR cleanup changed the other task's record"
  assert_no_grep 'return' "$case_dir/treehouse.log" "$pr_state PR cleanup returned the other task's copy"
  assert_tmux_kills_only_own_window "$case_dir" "$pr_state-pr-reheld-copy"
  [ "$rc" -ne 0 ] || fail "$pr_state PR cleanup reported success while retaining task records: $(cat "$case_dir/output")"
  assert_no_grep 'teardown task-x1 complete' "$case_dir/output" "$pr_state PR cleanup falsely reported completion"
  if [ "$pr_state" = closed ]; then
    assert_grep 'closed without merging' "$case_dir/stderr" "closed PR cleanup did not explain why retirement refused"
  else
    assert_grep 'cleanup deferred with task records retained' "$case_dir/stderr" "$pr_state PR cleanup did not explain incomplete retirement"
  fi
  for artifact in meta check.sh launch-receipt pr-poll pr-poll-registration; do
    assert_present "$case_dir/state/task-x1.$artifact" "$pr_state PR refusal removed $artifact"
  done
  pass "PR state $pr_state with independently landed content and a reheld copy refuses incomplete retirement honestly"
}

test_early_torn_down_record_with_pruned_row_never_judges_the_reheld_copy() {
  local case_dir rc head_before meta_before
  case_dir=$(make_case reheld-copy-pruned-row)
  write_meta "$case_dir" no-mistakes ship
  add_pool_like_treehouse "$case_dir"
  add_logging_tmux "$case_dir"
  seed_allocation_acquire "$case_dir"
  early_teardown_open_pr_task "$case_dir"
  release_copy_to_second_task "$case_dir"
  # The second task's own unlanded work now sits in the copy: judged as if it
  # were task-x1's, it would look like unlanded work and refuse retirement.
  wt_commit_file "$case_dir" exalted.txt "task-x2 unlanded work"
  head_before=$(git -C "$case_dir/wt" rev-parse HEAD)
  meta_before=$(cat "$case_dir/state/task-x2.meta")
  : > "$case_dir/treehouse.log"
  : > "$case_dir/tmux.log"
  mark_open_pr_task_merged "$case_dir"
  add_gh_axi_verifying_merge_receipt "$case_dir"
  # Retention pruned task-x1's backlog row, but its poll is still armed.
  assert_merged_task_poll_armed "$case_dir"

  rc=0
  FM_FAKE_TASKS_SHOW_MISSING=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"

  if ! kill -0 "$SECOND_TASK_PID" 2>/dev/null; then
    fail "reheld-copy-pruned-row: the second task's live worker process was killed by the first task's teardown"
  fi
  kill -KILL "$SECOND_TASK_PID" 2>/dev/null || true
  expect_code 0 "$rc" "reheld-copy-pruned-row: the pruned-row retirement should rest on durable evidence, not the other task's copy: $(cat "$case_dir/output")"
  assert_no_grep "no durable evidence proves its work landed" "$case_dir/output" \
    "reheld-copy-pruned-row: the other task's unlanded work produced a misleading refusal"
  assert_no_grep "verified-landed-worktree" "$case_dir/output" \
    "reheld-copy-pruned-row: evidence was attributed from the other task's copy"
  assert_grep "durable landed-work evidence (merged-pr)" "$case_dir/output" \
    "reheld-copy-pruned-row: teardown did not retire on the merge receipt: $(cat "$case_dir/output")"
  assert_grep "copy already returned; held by task-x2" "$case_dir/output" \
    "reheld-copy-pruned-row: teardown did not report the copy as held by the other task"
  [ "$(git -C "$case_dir/wt" symbolic-ref --quiet --short HEAD 2>/dev/null)" = fm/task-x2 ] \
    || fail "reheld-copy-pruned-row: the copy is no longer on the second task's branch"
  [ "$(git -C "$case_dir/wt" rev-parse HEAD)" = "$head_before" ] \
    || fail "reheld-copy-pruned-row: the copy's HEAD moved"
  [ "$(cat "$case_dir/wt/exalted.txt")" = "task-x2 unlanded work" ] \
    || fail "reheld-copy-pruned-row: the second task's work changed"
  assert_no_grep "return" "$case_dir/treehouse.log" \
    "reheld-copy-pruned-row: the copy was returned to the pool from under the second task"
  assert_tmux_kills_only_own_window "$case_dir" reheld-copy-pruned-row
  [ "$(cat "$case_dir/state/task-x2.meta")" = "$meta_before" ] \
    || fail "reheld-copy-pruned-row: the second task's record changed"
  assert_absent "$case_dir/state/task-x1.meta" "reheld-copy-pruned-row: the first task's record was not retired"
  assert_absent "$case_dir/state/task-x1.pr-poll" "reheld-copy-pruned-row: the merge poll was not retired"
  pass "a pruned-row retirement of a merged early-torn-down record never judges the copy another task now holds"
}

test_early_torn_down_record_refuses_by_name_when_the_pool_reports_its_copy_in_use() {
  local case_dir rc head_before
  case_dir=$(make_case returned-copy-in-use)
  write_meta "$case_dir" no-mistakes ship
  add_pool_like_treehouse "$case_dir"
  add_logging_tmux "$case_dir"
  seed_allocation_acquire "$case_dir"
  early_teardown_open_pr_task "$case_dir"
  head_before=$(git -C "$case_dir/wt" rev-parse HEAD)
  : > "$case_dir/treehouse.log"
  : > "$case_dir/tmux.log"
  mark_open_pr_task_merged "$case_dir"

  # No ledger holder and no record in this home binds the copy, but the pool
  # reports an occupant inside it (a worker that has not created its branch
  # yet): not this task's to reset, so the ordinary path refuses by name.
  rc=0
  FM_FAKE_TASKS_SHOW_STATE="done" \
  FM_FAKE_TREEHOUSE_STATUS_JSON="[{\"name\":\"1\",\"path\":\"$case_dir/wt\",\"status\":\"in-use\",\"lease_id\":\"\",\"lease_holder\":\"\",\"processes\":[{\"pid\":1,\"name\":\"claude\"}]}]" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"
  [ "$rc" -ne 0 ] || fail "returned-copy-in-use: teardown reset a copy the pool reports in use"
  assert_grep "REFUSED" "$case_dir/stderr" \
    "returned-copy-in-use: teardown did not refuse: $(cat "$case_dir/output")"
  assert_grep "live process" "$case_dir/stderr" \
    "returned-copy-in-use: the refusal did not name what the pool reports: $(cat "$case_dir/stderr")"
  assert_no_grep "copy already returned" "$case_dir/output" \
    "returned-copy-in-use: the pool inventory alone selected records-only"
  [ "$(git -C "$case_dir/wt" rev-parse HEAD)" = "$head_before" ] \
    || fail "returned-copy-in-use: the occupied copy's HEAD moved"
  assert_no_grep "return" "$case_dir/treehouse.log" \
    "returned-copy-in-use: an occupied copy was returned from under its occupant"
  assert_no_grep "kill" "$case_dir/tmux.log" \
    "returned-copy-in-use: a pane was killed"
  assert_present "$case_dir/state/task-x1.meta" "returned-copy-in-use: the refusal removed the task record"
  assert_present "$case_dir/state/task-x1.pr-poll" "returned-copy-in-use: the refusal removed the merge poll"
  pass "a merged early-torn-down record refuses by name when the pool reports its returned copy in use"
}

test_early_torn_down_record_still_returns_its_own_unreturned_copy() {
  local case_dir rc
  case_dir=$(make_case returned-copy-failed-return)
  write_meta "$case_dir" no-mistakes ship
  add_pool_like_treehouse "$case_dir"
  add_logging_tmux "$case_dir"
  seed_allocation_acquire "$case_dir"
  early_teardown_open_pr_task "$case_dir"
  # The early return never took effect: the copy is back on this task's branch.
  git -C "$case_dir/wt" checkout -q -b fm/task-x1
  : > "$case_dir/treehouse.log"
  : > "$case_dir/tmux.log"
  mark_open_pr_task_merged "$case_dir"

  rc=0
  FM_FAKE_TASKS_SHOW_STATE="done" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"
  expect_code 0 "$rc" "returned-copy-failed-return: retiring the merged record should succeed: $(cat "$case_dir/output")"
  assert_own_copy_retired "$case_dir" returned-copy-failed-return
  pass "a merged early-torn-down record still returns a copy that is still on its own branch"
}

# Park a live process inside the copy and answer the pool inventory the way
# the real pool does for a leased copy: in use, with that process inside it.
# Sets OWN_COPY_PID and FM_FAKE_TREEHOUSE_STATUS_JSON.
occupy_own_copy_as_the_pool_sees_it() {  # <case-dir> <label>
  local case_dir=$1 label=$2
  ( cd "$case_dir/wt" && exec sleep 300 ) &
  OWN_COPY_PID=$!
  disown
  sleep 0.3
  kill -0 "$OWN_COPY_PID" 2>/dev/null || fail "$label: the task's own process did not start"
  FM_FAKE_TREEHOUSE_STATUS_JSON=$(printf '[{"name":"1","path":"%s","status":"in-use","lease_id":"","lease_holder":"","processes":[{"pid":%s,"name":"sleep"}]}]' \
    "$case_dir/wt" "$OWN_COPY_PID")
  export FM_FAKE_TREEHOUSE_STATUS_JSON
}

test_stamped_but_unreturned_copy_is_returned_on_rerun() {
  local case_dir rc
  case_dir=$(make_case stamped-unreturned-copy)
  write_meta "$case_dir" no-mistakes ship
  add_pool_like_treehouse "$case_dir"
  add_logging_tmux "$case_dir"
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  add_compatible_tasks_axi "$case_dir"
  seed_allocation_acquire "$case_dir"
  mark_open_pr_task_merged "$case_dir"
  # A post-merge teardown stamped teardown_at=, detached the copy and dropped
  # its branch, then the treehouse return failed: the ledger still names this
  # task as the holder and the pool still reports the task's own lease and
  # process inside the copy, so the rerun reaps and retries the return.
  git -C "$case_dir/wt" checkout -q --detach
  git -C "$case_dir/wt" branch -q -D fm/task-x1
  printf '%s\n' 'teardown_at=2026-09-18T02:05:00Z' >> "$case_dir/state/task-x1.meta"
  occupy_own_copy_as_the_pool_sees_it "$case_dir" stamped-unreturned-copy

  rc=0
  FM_FAKE_TASKS_SHOW_STATE="done" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  unset FM_FAKE_TREEHOUSE_STATUS_JSON
  kill -KILL "$OWN_COPY_PID" 2>/dev/null || true
  cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"
  expect_code 0 "$rc" "stamped-unreturned-copy: the rerun should retry the return and retire the record: $(cat "$case_dir/output")"
  assert_own_copy_retired "$case_dir" stamped-unreturned-copy
  FM_DATA_OVERRIDE="$case_dir/data" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-worktree-allocation.sh" holder "$case_dir/project" "$case_dir/wt" > "$case_dir/holder" \
    || fail "stamped-unreturned-copy: the ledger could not be read after the rerun"
  [ ! -s "$case_dir/holder" ] \
    || fail "stamped-unreturned-copy: the ledger still names a holder after the return: $(cat "$case_dir/holder")"
  pass "a record stamped teardown_at= whose return failed retries the return on rerun"
}

test_live_task_on_a_detached_copy_the_pool_reports_in_use_is_torn_down() {
  local case_dir rc
  case_dir=$(make_case live-detached-copy)
  write_meta "$case_dir" no-mistakes ship
  add_pool_like_treehouse "$case_dir"
  add_logging_tmux "$case_dir"
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  add_compatible_tasks_axi "$case_dir"
  seed_allocation_acquire "$case_dir"
  mark_open_pr_task_merged "$case_dir"
  # A live task (no teardown_at=) whose agent left the copy detached at trunk:
  # the ledger names this task as holder and the pool reports the copy in use
  # with the task's own process, which is exactly a leased copy's normal
  # shape, so the ordinary path reaps and returns it.
  git -C "$case_dir/wt" checkout -q --detach
  occupy_own_copy_as_the_pool_sees_it "$case_dir" live-detached-copy

  rc=0
  FM_FAKE_TASKS_SHOW_STATE="done" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  unset FM_FAKE_TREEHOUSE_STATUS_JSON
  kill -KILL "$OWN_COPY_PID" 2>/dev/null || true
  cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"
  expect_code 0 "$rc" "live-detached-copy: a live task's own detached copy should be torn down: $(cat "$case_dir/output")"
  assert_no_grep "REFUSED" "$case_dir/output" \
    "live-detached-copy: the pool's view of this task's own lease refused its teardown"
  assert_own_copy_retired "$case_dir" live-detached-copy
  pass "a live task's detached copy the pool reports in use is still torn down on the ordinary path"
}

test_rerun_after_post_return_failure_retires_own_copy_and_endpoint() {
  local case_dir rc ledger_dir
  if [ "$(id -u)" = 0 ]; then
    echo "skip: a read-only ledger directory cannot fail a write for root (post-return-failure)"
    return 0
  fi
  case_dir=$(make_case post-return-failure)
  write_meta "$case_dir" no-mistakes ship
  add_pool_like_treehouse "$case_dir"
  add_logging_tmux "$case_dir"
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  add_compatible_tasks_axi "$case_dir"
  seed_allocation_acquire "$case_dir"
  mark_open_pr_task_merged "$case_dir"
  # The ordinary post-merge teardown returns the copy, then fails before the
  # pane close: the ledger stays readable but its directory refuses the
  # release write, so no release event exists.
  ledger_dir="$case_dir/data/worktree-allocations"
  chmod a-w "$ledger_dir"
  rc=0
  FM_FAKE_TASKS_SHOW_STATE="done" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "post-return-failure: the first teardown did not fail at the ledger release"
  assert_grep "return --force $case_dir/wt" "$case_dir/treehouse.log" \
    "post-return-failure: the first teardown did not return the copy"
  assert_no_grep "kill" "$case_dir/tmux.log" \
    "post-return-failure: the first teardown closed the pane before failing"
  assert_present "$case_dir/state/task-x1.meta" "post-return-failure: the failed teardown removed the record"
  chmod u+w "$ledger_dir"
  : > "$case_dir/treehouse.log"

  rc=0
  FM_FAKE_TASKS_SHOW_STATE="done" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"
  expect_code 0 "$rc" "post-return-failure: the rerun should retire the record: $(cat "$case_dir/output")"
  assert_own_copy_retired "$case_dir" post-return-failure
  pass "a rerun after a failure past the return retries the return and closes this task's own endpoint"
}

test_early_torn_down_record_reruns_while_its_pr_is_still_open() {
  local case_dir rc
  case_dir=$(make_case early-teardown-rerun-open-pr)
  write_meta "$case_dir" no-mistakes ship
  add_pool_like_treehouse "$case_dir"
  add_logging_tmux "$case_dir"
  seed_allocation_acquire "$case_dir"
  early_teardown_open_pr_task "$case_dir"
  : > "$case_dir/treehouse.log"

  # The PR is still open and the poll still armed: a rerun must keep the
  # record for that poll, which requires the retained record to still parse
  # as valid poll metadata after the early teardown's own stamps. The pool
  # lists the returned copy available, as the real pool does after a return.
  rc=0
  FM_FAKE_TREEHOUSE_STATUS_JSON="[{\"name\":\"1\",\"path\":\"$case_dir/wt\",\"status\":\"available\",\"lease_id\":\"\",\"lease_holder\":\"\",\"processes\":[]}]" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"
  expect_code 0 "$rc" "early-teardown-rerun-open-pr: the rerun under an open PR should succeed: $(cat "$case_dir/output")"
  assert_grep "remains In flight under its armed merge poll" "$case_dir/output" \
    "early-teardown-rerun-open-pr: the rerun did not keep the record for its merge poll: $(cat "$case_dir/output")"
  assert_no_grep "no valid armed merge poll" "$case_dir/output" \
    "early-teardown-rerun-open-pr: the retained record no longer validates as poll metadata"
  assert_present "$case_dir/state/task-x1.meta" "early-teardown-rerun-open-pr: the record was retired under an open PR"
  assert_present "$case_dir/state/task-x1.pr-poll" "early-teardown-rerun-open-pr: the merge poll was retired under an open PR"
  assert_present "$case_dir/state/task-x1.pr-poll-registration" "early-teardown-rerun-open-pr: the poll registration was retired"
  assert_present "$case_dir/state/task-x1.check.sh" "early-teardown-rerun-open-pr: the check was retired under an open PR"
  ( . "$ROOT/bin/fm-pr-lib.sh" \
      && fm_pr_poll_artifacts_valid "$case_dir/state" task-x1 "$ROOT/bin/fm-pr-poll.sh" ) \
    || fail "early-teardown-rerun-open-pr: the retained record and poll artifacts no longer validate"
  pass "an early-torn-down record reruns under its open PR and keeps a valid armed merge poll"
}

test_unreadable_allocation_ledger_refuses_cleanup() {
  local case_dir rc ledger head_before
  case_dir=$(make_case unreadable-ledger)
  write_meta "$case_dir" no-mistakes ship
  add_pool_like_treehouse "$case_dir"
  add_logging_tmux "$case_dir"
  land_shippable_commit "$case_dir"
  seed_allocation_acquire "$case_dir"
  head_before=$(git -C "$case_dir/wt" rev-parse HEAD)
  ledger=$(printf '%s\n' "$case_dir"/data/worktree-allocations/*.jsonl)
  printf '%s\n' 'not json' >> "$ledger"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "unreadable-ledger: teardown proceeded although the ledger could not say who holds the copy"
  assert_grep "allocation ledger" "$case_dir/stderr" \
    "unreadable-ledger: the refusal did not name the ledger: $(cat "$case_dir/stderr")"
  [ "$(git -C "$case_dir/wt" rev-parse HEAD)" = "$head_before" ] \
    || fail "unreadable-ledger: the copy's HEAD moved"
  assert_no_grep "return" "$case_dir/treehouse.log" "unreadable-ledger: the copy was returned"
  assert_no_grep "kill" "$case_dir/tmux.log" "unreadable-ledger: a pane was killed"
  assert_present "$case_dir/state/task-x1.meta" "unreadable-ledger: the refusal removed the task record"
  pass "an unreadable allocation ledger refuses cleanup rather than reading the copy as free"
}

test_live_record_with_a_stale_ledger_holder_refuses_by_name() {
  local case_dir rc head_before pid
  case_dir=$(make_case stale-ledger-holder)
  write_meta "$case_dir" no-mistakes ship
  add_pool_like_treehouse "$case_dir"
  add_logging_tmux "$case_dir"
  land_shippable_commit "$case_dir"
  # The ledger still names task-x9 (an acquire that was never released), but
  # task-x1 is live on fm/task-x1 with its worker inside the copy and has never
  # run a return: the ledger is inconsistent, and nothing may be touched.
  FM_DATA_OVERRIDE="$case_dir/data" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-worktree-allocation.sh" initialize "$case_dir/project" 2026-09-17T18:00:00Z complete \
    || fail "could not initialize the allocation ledger fixture"
  FM_DATA_OVERRIDE="$case_dir/data" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-worktree-allocation.sh" acquire task-x9 "$case_dir/project" "$case_dir/wt" \
    2026-09-17T19:00:00Z reused >/dev/null \
    || fail "could not record the stale holder's acquire"
  head_before=$(git -C "$case_dir/wt" rev-parse HEAD)
  ( cd "$case_dir/wt" && exec sleep 300 ) &
  pid=$!
  disown
  sleep 0.3
  kill -0 "$pid" 2>/dev/null || fail "stale-ledger-holder: the task's own process did not start"

  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"
  if ! kill -0 "$pid" 2>/dev/null; then
    fail "stale-ledger-holder: the live worker process was killed"
  fi
  kill -KILL "$pid" 2>/dev/null || true
  [ "$rc" -ne 0 ] || fail "stale-ledger-holder: a live record with a stale ledger holder was retired: $(cat "$case_dir/output")"
  assert_grep "task-x9" "$case_dir/stderr" \
    "stale-ledger-holder: the refusal did not name the ledger holder: $(cat "$case_dir/stderr")"
  assert_no_grep "copy already returned" "$case_dir/output" \
    "stale-ledger-holder: a live record went records-only on a stale ledger holder"
  [ "$(git -C "$case_dir/wt" symbolic-ref --quiet --short HEAD 2>/dev/null)" = fm/task-x1 ] \
    || fail "stale-ledger-holder: the copy's branch changed"
  [ "$(git -C "$case_dir/wt" rev-parse HEAD)" = "$head_before" ] \
    || fail "stale-ledger-holder: the copy's HEAD moved"
  assert_no_grep "return" "$case_dir/treehouse.log" "stale-ledger-holder: the copy was returned"
  assert_no_grep "kill" "$case_dir/tmux.log" "stale-ledger-holder: a pane was killed"
  assert_present "$case_dir/state/task-x1.meta" "stale-ledger-holder: the refusal removed the task record"
  pass "a live record whose ledger holder is another task refuses by name, even under --force"
}

test_copy_on_another_tasks_branch_refuses_reset_by_name() {
  local case_dir rc head_before flag
  case_dir=$(make_case foreign-branch)
  write_meta "$case_dir" no-mistakes ship
  add_pool_like_treehouse "$case_dir"
  add_logging_tmux "$case_dir"
  land_shippable_commit "$case_dir"
  # The record still binds the copy, but the copy is on another task's branch.
  git -C "$case_dir/wt" checkout -q -b fm/task-x9
  head_before=$(git -C "$case_dir/wt" rev-parse HEAD)

  for flag in "" --force; do
    rc=0
    # shellcheck disable=SC2086  # an empty flag must expand to no argument
    run_teardown "$case_dir" $flag > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    [ "$rc" -ne 0 ] || fail "foreign-branch${flag:+ ($flag)}: teardown reset a copy on another task's branch"
    assert_grep "fm/task-x9" "$case_dir/stderr" \
      "foreign-branch${flag:+ ($flag)}: the refusal did not name the foreign branch: $(cat "$case_dir/stderr")"
    [ "$(git -C "$case_dir/wt" symbolic-ref --quiet --short HEAD 2>/dev/null)" = fm/task-x9 ] \
      || fail "foreign-branch${flag:+ ($flag)}: the copy's branch changed"
    [ "$(git -C "$case_dir/wt" rev-parse HEAD)" = "$head_before" ] \
      || fail "foreign-branch${flag:+ ($flag)}: the copy's HEAD moved"
    assert_no_grep "return" "$case_dir/treehouse.log" \
      "foreign-branch${flag:+ ($flag)}: the copy was returned to the pool"
    assert_no_grep "kill" "$case_dir/tmux.log" \
      "foreign-branch${flag:+ ($flag)}: a pane was killed"
    assert_present "$case_dir/state/task-x1.meta" \
      "foreign-branch${flag:+ ($flag)}: the refusal removed the task record"
  done
  pass "a copy checked out on another task's branch refuses the reset by name, even under --force"
}

test_copy_bound_by_another_live_record_refuses_reset_by_name() {
  local case_dir rc head_before
  case_dir=$(make_case double-bound-copy)
  write_meta "$case_dir" no-mistakes ship
  add_pool_like_treehouse "$case_dir"
  land_shippable_commit "$case_dir"
  git -C "$case_dir/wt" checkout -q --detach origin/main
  head_before=$(git -C "$case_dir/wt" rev-parse HEAD)
  fm_write_meta "$case_dir/state/task-x2.meta" \
    "window=firstmate:fm-task-x2" "endpoint_task_id=task-x2" \
    "worktree=$case_dir/wt" "project=$case_dir/project" "kind=ship" "mode=no-mistakes"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "double-bound-copy: teardown reset a copy another live record binds"
  assert_grep "task-x2" "$case_dir/stderr" \
    "double-bound-copy: the refusal did not name the other task: $(cat "$case_dir/stderr")"
  [ "$(git -C "$case_dir/wt" rev-parse HEAD)" = "$head_before" ] \
    || fail "double-bound-copy: the copy's HEAD moved"
  assert_no_grep "return" "$case_dir/treehouse.log" \
    "double-bound-copy: the copy was returned to the pool"
  assert_present "$case_dir/state/task-x1.meta" "double-bound-copy: the refusal removed the task record"
  pass "a copy another live record binds refuses the reset naming that task"
}

# Register the forge's exact renamed head while the local copy may lag it.
register_renamed_pr() {
  local case_dir=$1 branch=$2 head
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_pr_merged_for_head "$case_dir" "$head"
  cat > "$case_dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" headRefOid "*) printf '%s\n' "$FM_TEST_PR_HEAD" ;;
  *" headRefName "*) printf '%s\n' "$FM_TEST_PR_BRANCH" ;;
esac
SH
  chmod +x "$case_dir/fakebin/gh"
  FM_TEST_PR_HEAD=$head FM_TEST_PR_BRANCH=$branch \
  FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" \
  PATH="$case_dir/fakebin:$PATH" \
    "$PR_CHECK" task-x1 https://github.com/example/repo/pull/7 >/dev/null \
    || fail "could not register renamed PR"
}

test_recorded_renamed_pr_branch_allows_cleanup() {
  local case_dir rc recorded branch
  for branch in fm/task-x1-beside-trigger fm/task-x1b-morph-beside-trigger fm/rescoped-morph; do
    case_dir=$(make_case "renamed-${branch#fm/}")
    write_meta "$case_dir" no-mistakes ship
    add_pool_like_treehouse "$case_dir"
    add_logging_tmux "$case_dir"
    land_shippable_commit "$case_dir"
    seed_allocation_acquire "$case_dir"
    # Registration must use the PR branch, not the still-original local one.
    register_renamed_pr "$case_dir" "$branch"
    recorded=$(cat "$case_dir/state/task-x1.meta")
    git -C "$case_dir/wt" branch -m "$branch"
    rc=0
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"
    expect_code 0 "$rc" "recorded-renamed-branch: cleanup must accept its own PR branch: $(cat "$case_dir/stderr")"
    assert_contains "$recorded" "pr_branch=$branch" "registration did not record the forge's exact branch"
    assert_own_copy_retired "$case_dir" recorded-renamed-branch
  done
  pass "exact registered PR branches allow cleanup after a rename, including a re-scoped task ID"
}

test_unproven_renamed_branches_refuse_cleanup() {
  local case_dir branch flag rc head_before
  for branch in fm/task-x1-other fm/task-x1b-other fm/task-x9; do
    case_dir=$(make_case "unproven-${branch#fm/}")
    write_meta "$case_dir" no-mistakes ship
    add_pool_like_treehouse "$case_dir"
    add_logging_tmux "$case_dir"
    land_shippable_commit "$case_dir"
    seed_allocation_acquire "$case_dir"
    # Even identical commits and an own ledger acquire do not prove branch identity.
    head_before=$(git -C "$case_dir/wt" rev-parse HEAD)
    git -C "$case_dir/wt" branch -m "$branch"
    for flag in '' --force; do
      rc=0
      # shellcheck disable=SC2086
      run_teardown "$case_dir" $flag > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      [ "$rc" -ne 0 ] || fail "unproven branch $branch was accepted${flag:+ under $flag}"
      assert_grep "$branch" "$case_dir/stderr" "refusal omitted unproven branch"
      [ "$(git -C "$case_dir/wt" rev-parse HEAD)" = "$head_before" ] || fail "unproven branch HEAD changed"
      assert_no_grep return "$case_dir/treehouse.log" "unproven copy was returned"
      assert_no_grep kill "$case_dir/tmux.log" "unproven copy's endpoint was killed"
      assert_present "$case_dir/state/task-x1.meta" "unproven task record was removed"
    done
  done
  pass "prefix similarity and identical commits never authorize a different task branch, even under --force"
}

test_recorded_pr_branch_never_overrides_other_holders() {
  local case_dir conflict flag rc head_before branch=fm/rescoped-morph
  for conflict in branch record ledger lease; do
    case_dir=$(make_case "renamed-conflict-$conflict")
    write_meta "$case_dir" no-mistakes ship
    add_pool_like_treehouse "$case_dir"
    add_logging_tmux "$case_dir"
    land_shippable_commit "$case_dir"
    # Keep allocation fields before PR metadata, like a real spawn.
    seed_allocation_acquire "$case_dir"
    register_renamed_pr "$case_dir" "$branch"
    git -C "$case_dir/wt" branch -m "$branch"
    case "$conflict" in
      branch) git -C "$case_dir/wt" branch -m fm/rescoped-morph-other ;;
      record)
        fm_write_meta "$case_dir/state/task-x2.meta" "worktree=$case_dir/wt" ;;
      ledger)
        FM_DATA_OVERRIDE="$case_dir/data" FM_STATE_OVERRIDE="$case_dir/state" \
          "$ROOT/bin/fm-worktree-allocation.sh" acquire task-x2 "$case_dir/project" "$case_dir/wt" \
          2026-09-18T01:00:00Z reused >/dev/null || fail "could not acquire conflicting ledger holder" ;;
      lease)
        # Write spawn-owned lease identity ahead of the PR fields.
        { printf '%s\n' 'pool_lease_id=lease-x1'; cat "$case_dir/state/task-x1.meta"; } > "$case_dir/meta-new"
        cat "$case_dir/meta-new" > "$case_dir/state/task-x1.meta" ;;
    esac
    head_before=$(git -C "$case_dir/wt" rev-parse HEAD)
    for flag in '' --force; do
      rc=0
      # shellcheck disable=SC2086
      FM_FAKE_TREEHOUSE_STATUS_JSON="$(fm_fake_pool_entry 1 "$case_dir/wt" leased '[]' lease-x2 task-x2)" \
        run_teardown "$case_dir" $flag > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      [ "$rc" -ne 0 ] || fail "registered branch overrode conflicting $conflict holder${flag:+ under $flag}"
      assert_grep REFUSED "$case_dir/stderr" "conflicting holder was not refused"
      [ "$(git -C "$case_dir/wt" rev-parse HEAD)" = "$head_before" ] || fail "conflicting holder's HEAD changed"
      assert_no_grep return "$case_dir/treehouse.log" "conflicting holder's copy was returned"
      assert_no_grep kill "$case_dir/tmux.log" "conflicting holder's endpoint was killed"
      assert_present "$case_dir/state/task-x1.meta" "conflicting holder's task record was removed"
    done
  done
  pass "registered renamed PR branches never override branch, live-record, allocation, or pool-lease conflicts"
}

if [ "${1:-}" = --recursive-tasktmp ]; then
  if [ -n "${2:-}" ]; then
    test_forced_secondmate_child_tasktmp "$2"
  else
    for tasktmp_flavor in valid nested reused legacy invalid; do
      test_forced_secondmate_child_tasktmp "$tasktmp_flavor"
    done
  fi
  exit 0
fi

if [ "${1:-}" = --renamed-branch ]; then
  test_recorded_renamed_pr_branch_allows_cleanup
  test_unproven_renamed_branches_refuse_cleanup
  test_recorded_pr_branch_never_overrides_other_holders
  exit 0
fi

if [ "${1:-}" = --copy-binding ]; then
  test_early_torn_down_record_never_resets_a_copy_reheld_by_another_task
  test_untracked_early_torn_down_record_retires_records_only_when_the_ledger_names_another_holder
  test_early_torn_down_record_retires_when_its_returned_copy_sits_free
  test_early_torn_down_record_refuses_when_the_pool_inventory_is_unreadable
  test_early_torn_down_record_with_pruned_row_never_judges_the_reheld_copy
  test_early_torn_down_record_refuses_by_name_when_the_pool_reports_its_copy_in_use
  test_early_torn_down_record_still_returns_its_own_unreturned_copy
  test_stamped_but_unreturned_copy_is_returned_on_rerun
  test_live_task_on_a_detached_copy_the_pool_reports_in_use_is_torn_down
  test_rerun_after_post_return_failure_retires_own_copy_and_endpoint
  test_early_torn_down_record_reruns_while_its_pr_is_still_open
  test_unreadable_allocation_ledger_refuses_cleanup
  test_live_record_with_a_stale_ledger_holder_refuses_by_name
  test_copy_on_another_tasks_branch_refuses_reset_by_name
  test_copy_bound_by_another_live_record_refuses_reset_by_name
  exit 0
fi
if [ "${1:-}" = --footprint ]; then
  test_footprint_gate_refuses_over_budget_copy
  test_footprint_gate_retires_under_budget_copy
  test_footprint_gate_measures_after_return_prune
  test_footprint_override_proceeds_and_logs_reason
  test_footprint_failed_listing_refuses
  test_footprint_literal_paths
  test_footprint_forced_descendants
  exit 0
fi
if [ "${1:-}" = --build-output ]; then
  test_build_output_pruning
  test_stale_index_lock_cleanup_rechecks_dirty_worktree
  test_persistent_index_lock_exhausts_retries_and_refuses_loudly
  exit 0
fi


# --- pool-lease copy binding --------------------------------------------------
#
# A record spawned with the pool's durable per-task lease carries pool_lease_id=
# (bin/fm-spawn.sh). The pool's own inventory then decides whether the copy is
# still this task's: the same lease proceeds and the return is pinned to it;
# a released or re-leased copy under a stamped record retires records-only;
# under a live record it is a lease inconsistency refused by name. These cases
# run against the stateful fake pool in tests/pool-helpers.sh, whose return
# honours --if-lease-id exactly as treehouse does.

# add_lease_pool_treehouse <case-dir> <lease-id>: the fake pool holds the copy
# under <lease-id> for task-x1, and task-x1's record carries that lease.
add_lease_pool_treehouse() {  # <case-dir> <lease-id>
  local case_dir=$1 lease=$2
  mkdir -p "$case_dir/fake"
  : > "$case_dir/fake/treehouse.log"
  fm_fake_pool_write_treehouse "$case_dir/fakebin"
  fm_fake_pool_inventory "$(fm_fake_pool_entry 1 "$case_dir/wt" leased '[]' "$lease" task-x1)" \
    > "$case_dir/fake/status.json"
  printf 'pool_lease_id=%s\n' "$lease" >> "$case_dir/state/task-x1.meta"
  export FM_FAKE_DIR="$case_dir/fake"
  # The suite's log path, so the shared assertions keep reading one file.
  ln -sf "$case_dir/fake/treehouse.log" "$case_dir/treehouse.log"
}

pool_lease_of() {  # <case-dir>
  fm_fake_pool_field "$FM_FAKE_DIR/status.json" "$1/wt" lease_id
}

test_lease_bound_record_returns_its_copy_under_its_own_lease() {
  local case_dir rc
  case_dir=$(make_case lease-own-return)
  write_meta "$case_dir" no-mistakes ship
  add_logging_tmux "$case_dir"
  seed_allocation_acquire "$case_dir"
  add_lease_pool_treehouse "$case_dir" lease-x1-aaaa
  add_compatible_tasks_axi "$case_dir"
  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"
  unset FM_FAKE_DIR
  expect_code 0 "$rc" "lease-own-return: the forced cleanup should succeed: $(cat "$case_dir/output")"
  assert_grep "return --force --if-lease-id lease-x1-aaaa $case_dir/wt" "$case_dir/fake/treehouse.log" \
    "lease-own-return: the copy was not returned under the task's own lease: $(cat "$case_dir/fake/treehouse.log")"
  [ "$(fm_fake_pool_field "$case_dir/fake/status.json" "$case_dir/wt" status)" = available ] \
    || fail "lease-own-return: the pool still holds the lease after cleanup"
  assert_absent "$case_dir/state/task-x1.meta" "lease-own-return: the record was not retired"
  FM_DATA_OVERRIDE="$case_dir/data" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-worktree-allocation.sh" holder "$case_dir/project" "$case_dir/wt" > "$case_dir/holder" \
    || fail "lease-own-return: the ledger could not be read after cleanup"
  [ ! -s "$case_dir/holder" ] \
    || fail "lease-own-return: the ledger still names a holder after the return: $(cat "$case_dir/holder")"
  pass "a lease-bound record returns its copy under its own lease and releases the ledger only after"
}

test_early_torn_down_lease_record_retires_records_only_when_the_pool_re_leased_its_copy() {
  local case_dir rc head_before meta_before
  case_dir=$(make_case lease-reheld-copy)
  write_meta "$case_dir" no-mistakes ship
  add_logging_tmux "$case_dir"
  seed_allocation_acquire "$case_dir"
  add_lease_pool_treehouse "$case_dir" lease-x1-bbbb
  early_teardown_open_pr_task "$case_dir"
  [ -z "$(pool_lease_of "$case_dir")" ] || fail "lease-reheld-copy: early cleanup did not release the lease"
  # The pool leases the released copy to task-x2, exactly as a later spawn does.
  (cd "$case_dir/project" && PATH="$case_dir/fakebin:$PATH" treehouse get --lease --lease-holder task-x2 >/dev/null 2>&1) \
    || fail "lease-reheld-copy: the fake pool could not lease the copy to the second task"
  release_copy_to_second_task "$case_dir"
  head_before=$(git -C "$case_dir/wt" rev-parse HEAD)
  meta_before=$(cat "$case_dir/state/task-x2.meta")
  : > "$case_dir/state/task-x1.context-watch"
  : > "$case_dir/fake/treehouse.log"
  : > "$case_dir/tmux.log"
  mark_open_pr_task_merged "$case_dir"

  rc=0
  FM_FAKE_TASKS_SHOW_STATE="done" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"
  unset FM_FAKE_DIR
  if ! kill -0 "$SECOND_TASK_PID" 2>/dev/null; then
    fail "lease-reheld-copy: the second task's live worker process was killed by the first task's teardown"
  fi
  kill -KILL "$SECOND_TASK_PID" 2>/dev/null || true
  expect_code 0 "$rc" "lease-reheld-copy: retiring the merged early-torn-down record should succeed records-only: $(cat "$case_dir/output")"
  assert_reheld_copy_untouched_and_records_retired "$case_dir" lease-reheld-copy "$head_before" "$meta_before"
  assert_contains "$(cat "$case_dir/output")" "lease-x1-bbbb" \
    "lease-reheld-copy: the records-only notice must name the lease that was released"
  [ "$(fm_fake_pool_field "$case_dir/fake/status.json" "$case_dir/wt" lease_holder)" = task-x2 ] \
    || fail "lease-reheld-copy: the second task's lease was disturbed"
  pass "a merged early-torn-down lease record retires records-only when the pool re-leased its copy"
}

test_early_torn_down_lease_record_retires_records_only_when_its_lease_is_gone() {
  local case_dir rc
  case_dir=$(make_case lease-released-copy)
  write_meta "$case_dir" no-mistakes ship
  add_logging_tmux "$case_dir"
  seed_allocation_acquire "$case_dir"
  add_lease_pool_treehouse "$case_dir" lease-x1-cccc
  early_teardown_open_pr_task "$case_dir"
  : > "$case_dir/fake/treehouse.log"
  : > "$case_dir/tmux.log"
  mark_open_pr_task_merged "$case_dir"
  rc=0
  FM_FAKE_TASKS_SHOW_STATE="done" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"
  unset FM_FAKE_DIR
  expect_code 0 "$rc" "lease-released-copy: retiring the merged record should succeed records-only: $(cat "$case_dir/output")"
  assert_grep "copy already returned; its pool lease lease-x1-cccc was released" "$case_dir/output" \
    "lease-released-copy: teardown did not report the released lease: $(cat "$case_dir/output")"
  assert_no_grep "return" "$case_dir/fake/treehouse.log" \
    "lease-released-copy: the released copy was returned again"
  assert_absent "$case_dir/state/task-x1.meta" "lease-released-copy: the record was not retired"
  pass "a merged early-torn-down lease record whose lease is already released never touches the copy again"
}

test_live_lease_record_whose_lease_the_pool_no_longer_holds_refuses_by_name() {
  local case_dir rc head_before flag
  case_dir=$(make_case lease-live-mismatch)
  write_meta "$case_dir" no-mistakes ship
  add_logging_tmux "$case_dir"
  seed_allocation_acquire "$case_dir"
  add_lease_pool_treehouse "$case_dir" lease-x1-dddd
  # The pool now holds the copy for task-x2 under a different lease while
  # task-x1's record is still live: an inconsistency, never a cleanup.
  fm_fake_pool_inventory "$(fm_fake_pool_entry 1 "$case_dir/wt" leased '[]' lease-x2-eeee task-x2)" \
    > "$case_dir/fake/status.json"
  head_before=$(git -C "$case_dir/wt" rev-parse HEAD)
  for flag in "" --force; do
    : > "$case_dir/fake/treehouse.log"
    : > "$case_dir/tmux.log"
    rc=0
    # shellcheck disable=SC2086 # an empty flag must vanish, not pass as ""
    run_teardown "$case_dir" $flag > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"
    [ "$rc" -ne 0 ] || fail "lease-live-mismatch${flag:+ ($flag)}: a live record whose lease the pool no longer holds must refuse: $(cat "$case_dir/output")"
    assert_grep "REFUSED: copy $case_dir/wt is leased by the pool to task-x2 (lease lease-x2-eeee), not under task task-x1's recorded lease lease-x1-dddd" "$case_dir/output" \
      "lease-live-mismatch${flag:+ ($flag)}: the refusal must name both leases: $(cat "$case_dir/output")"
    assert_no_grep "return" "$case_dir/fake/treehouse.log" "lease-live-mismatch${flag:+ ($flag)}: the copy was returned"
    [ ! -s "$case_dir/tmux.log" ] || fail "lease-live-mismatch${flag:+ ($flag)}: an endpoint was touched: $(cat "$case_dir/tmux.log")"
    [ "$(git -C "$case_dir/wt" rev-parse HEAD)" = "$head_before" ] || fail "lease-live-mismatch${flag:+ ($flag)}: the copy's HEAD moved"
    assert_present "$case_dir/state/task-x1.meta" "lease-live-mismatch${flag:+ ($flag)}: the record was removed"
  done
  # A live record whose lease simply vanished is the same inconsistency.
  fm_fake_pool_inventory "$(fm_fake_pool_entry 1 "$case_dir/wt" available)" > "$case_dir/fake/status.json"
  : > "$case_dir/fake/treehouse.log"
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"
  unset FM_FAKE_DIR
  [ "$rc" -ne 0 ] || fail "lease-live-mismatch (released): a live record whose lease vanished must refuse: $(cat "$case_dir/output")"
  assert_grep "REFUSED: the pool holds no lease on copy $case_dir/wt, yet task task-x1's live record still binds it under lease lease-x1-dddd" "$case_dir/output" \
    "lease-live-mismatch (released): the refusal must name the vanished lease: $(cat "$case_dir/output")"
  assert_no_grep "return" "$case_dir/fake/treehouse.log" "lease-live-mismatch (released): the copy was returned"
  pass "a live lease record whose lease the pool no longer holds is refused by name, --force included"
}

test_lease_record_refuses_when_the_pool_inventory_is_unreadable() {
  local case_dir rc
  case_dir=$(make_case lease-unreadable-pool)
  write_meta "$case_dir" no-mistakes ship
  add_logging_tmux "$case_dir"
  seed_allocation_acquire "$case_dir"
  add_lease_pool_treehouse "$case_dir" lease-x1-ffff
  rc=0
  FM_FAKE_STATUS_FAIL=1 run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"
  unset FM_FAKE_DIR
  [ "$rc" -ne 0 ] || fail "lease-unreadable-pool: an unreadable inventory must refuse a lease-bound cleanup: $(cat "$case_dir/output")"
  assert_grep "REFUSED: task task-x1's record binds copy $case_dir/wt under pool lease lease-x1-ffff, but the pool inventory" "$case_dir/output" \
    "lease-unreadable-pool: the refusal must name the lease and the inventory: $(cat "$case_dir/output")"
  assert_no_grep "return" "$case_dir/fake/treehouse.log" "lease-unreadable-pool: the copy was returned"
  assert_present "$case_dir/state/task-x1.meta" "lease-unreadable-pool: the record was removed"
  pass "a lease-bound record refuses cleanup while the pool cannot answer for its lease"
}

test_lease_record_with_a_malformed_recorded_lease_refuses_and_returns_nothing() {
  local case_dir rc head_before flag recorded label
  case_dir=$(make_case lease-malformed-record)
  write_meta "$case_dir" no-mistakes ship
  add_logging_tmux "$case_dir"
  seed_allocation_acquire "$case_dir"
  add_lease_pool_treehouse "$case_dir" lease-x1-gggg
  add_compatible_tasks_axi "$case_dir"
  head_before=$(git -C "$case_dir/wt" rev-parse HEAD)
  # The pool holds the copy under exactly the lease the record was spawned
  # with, but the record's own copy of it is one bin/fm-spawn.sh could never
  # have written: a CR (a CRLF hand edit), a tab, or nothing at all. Each is a
  # lease-bound record whose lease cannot be trusted, never a pre-lease one.
  for recorded in $'lease-x1-gggg\r' $'lease-x1\tgggg' ''; do
    case "$recorded" in
      *$'\r'*) label=cr ;;
      *$'\t'*) label=tab ;;
      *) label=empty ;;
    esac
    printf 'pool_lease_id=%s\n' "$recorded" >> "$case_dir/state/task-x1.meta"
    for flag in "" --force; do
      : > "$case_dir/fake/treehouse.log"
      : > "$case_dir/tmux.log"
      rc=0
      # shellcheck disable=SC2086 # an empty flag must vanish, not pass as ""
      run_teardown "$case_dir" $flag > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      cat "$case_dir/stdout" "$case_dir/stderr" > "$case_dir/output"
      [ "$rc" -ne 0 ] || fail "lease-malformed-record ($label${flag:+ $flag}): a malformed recorded lease must refuse: $(cat "$case_dir/output")"
      assert_grep "REFUSED: task task-x1's record binds copy $case_dir/wt under a pool lease, but its recorded pool_lease_id= is not a lease" "$case_dir/output" \
        "lease-malformed-record ($label${flag:+ $flag}): the refusal must name the untrusted lease: $(cat "$case_dir/output")"
      [ ! -s "$case_dir/fake/treehouse.log" ] \
        || fail "lease-malformed-record ($label${flag:+ $flag}): the pool was touched: $(cat "$case_dir/fake/treehouse.log")"
      [ ! -s "$case_dir/tmux.log" ] || fail "lease-malformed-record ($label${flag:+ $flag}): an endpoint was touched: $(cat "$case_dir/tmux.log")"
      [ "$(git -C "$case_dir/wt" rev-parse HEAD)" = "$head_before" ] || fail "lease-malformed-record ($label${flag:+ $flag}): the copy's HEAD moved"
      assert_present "$case_dir/state/task-x1.meta" "lease-malformed-record ($label${flag:+ $flag}): the record was removed"
      [ "$(pool_lease_of "$case_dir")" = lease-x1-gggg ] \
        || fail "lease-malformed-record ($label${flag:+ $flag}): the pool's lease was disturbed"
    done
  done
  unset FM_FAKE_DIR
  pass "a lease-bound record whose recorded lease is malformed refuses by name, --force included, and returns nothing"
}



# Focused red-first entry point; the ordinary suite below runs these too.
if [ "${1:-}" = --generated-hooks ]; then
  case "${2:-direct}" in
    reheld) test_early_torn_down_record_never_resets_a_copy_reheld_by_another_task ;;
    *) test_generated_hook_cleanup "${2:-direct}" ;;
  esac
  exit $?
fi

if [ "${1:-}" = --merged-receipt ]; then
  case "${2:-}" in
    retire) test_pruned_armed_merged_receipt_retires_task ;;
    invalid) test_pruned_armed_poll_rejects_unbound_merge_receipts ;;
    unlanded) test_pruned_armed_merged_receipt_refuses_new_pushed_work ;;
    reheld) test_early_torn_down_record_with_pruned_row_never_judges_the_reheld_copy ;;
    closed|open|unknown) test_unresolved_pr_with_reheld_copy_refuses_incomplete_retirement "$2" ;;
    partial) test_teardown_preserves_open_pr_poll_when_compatible ;;
    *) fail "expected --merged-receipt retire|invalid|unlanded|reheld|closed|open|unknown|partial" ;;
  esac
  exit $?
fi

if [ "${1:-}" = --work-safety ]; then
  case "${2:-}" in
    edit|commit) test_shutdown_writer_refuses "$2" ;;
    claude) test_untracked_claude_command_refuses ;;
    generated) test_generated_claude_settings_allow ;;
    retry) test_return_retry_rechecks_work ;;
    independent) test_independent_repository_branch_cleanup ;;
    tracked) test_tracked_hook_paths_allow ;;
    *) fail "expected --work-safety edit|commit|claude|generated|retry|independent|tracked" ;;
  esac
  exit $?
fi

if [ "${1:-}" = --herdr-marker ]; then
  test_herdr_teardown_clears_escalation_marker
  exit 0
fi

if [ "${1:-}" = --multi-pr ]; then
  test_two_pr_task_lands_only_when_every_pr_merged
  exit 0
fi

test_build_output_pruning
test_footprint_gate_refuses_over_budget_copy
test_footprint_gate_retires_under_budget_copy
test_footprint_gate_measures_after_return_prune
test_footprint_override_proceeds_and_logs_reason
test_footprint_failed_listing_refuses
test_footprint_literal_paths
test_footprint_forced_descendants

test_shutdown_writer_refuses edit || exit 1
test_shutdown_writer_refuses commit || exit 1
test_untracked_claude_command_refuses
test_generated_claude_settings_allow
for generated_hook_route in direct orca recursive recursive-orca tracked; do
  test_generated_hook_cleanup "$generated_hook_route"
done
test_return_retry_rechecks_work
test_independent_repository_branch_cleanup
test_tracked_hook_paths_allow

test_local_only_fork_remote_allows
test_teardown_preserves_open_pr_poll_when_compatible
test_teardown_without_backlog_reports_and_proceeds
test_teardown_refuses_when_backlog_row_is_missing
test_pruned_backlog_record_with_landed_work_is_torn_down
test_pruned_armed_merged_receipt_retires_task
test_two_pr_task_lands_only_when_every_pr_merged
test_pruned_armed_poll_rejects_unbound_merge_receipts
test_pruned_armed_merged_receipt_refuses_new_pushed_work
test_unresolved_pr_with_reheld_copy_refuses_incomplete_retirement closed
test_unresolved_pr_with_reheld_copy_refuses_incomplete_retirement open
test_unresolved_pr_with_reheld_copy_refuses_incomplete_retirement unknown
test_pruned_backlog_record_with_unlanded_work_still_refuses
test_pruned_backlog_record_with_pushed_open_pr_preserves_poll
test_pruned_backlog_record_with_stale_receipt_refuses_pushed_work
test_pruned_backlog_record_with_replayed_patch_refuses_pushed_parent
test_teardown_manual_backend_prompts_hand_edit_even_when_tasks_axi_present
test_manual_teardown_refuses_missing_backlog_row
test_manual_teardown_refuses_unverifiable_backlog
test_local_only_truly_unpushed_refuses
test_local_only_merged_to_local_main_allows
test_no_mistakes_origin_remote_allows
test_no_mistakes_truly_unpushed_refuses
test_local_only_force_overrides_unpushed
test_teardown_missing_busy_sidecar_completes
test_teardown_retires_turn_markers
test_herdr_teardown_clears_escalation_marker
test_teardown_removes_usage_cache_entry
test_teardown_captures_effort_before_removing_meta
test_herdr_flat_teardown_refuses_orphaning_records_then_retry_completes
test_herdr_flat_teardown_waits_out_a_healthy_lock_holder
test_herdr_flat_teardown_survives_misconfigured_queue_knobs
test_herdr_flat_teardown_refuses_records_on_unparseable_presence
test_herdr_flat_teardown_preflight_refuses_before_changes
test_forced_secondmate_herdr_child_preflight_refuses_before_changes
test_forced_secondmate_teardown_bounds_locks_taken_while_holding_one
for tasktmp_flavor in valid nested reused legacy invalid; do
  test_forced_secondmate_child_tasktmp "$tasktmp_flavor"
done

test_forced_secondmate_teardown_holds_descendant_lifecycle_locks
test_forced_secondmate_herdr_child_retains_records_when_close_unconfirmed
test_forced_teardown_retains_nested_secondmate_home_when_grandchild_close_unconfirmed
test_herdr_projection_teardown_retires_journal_only_after_confirmed_close
test_herdr_projection_teardown_retains_journal_when_close_unconfirmed
test_herdr_projection_teardown_surfaces_restore_failure_without_blocking_cleanup
test_squash_merged_branch_deleted_allows
test_squash_merged_pr_allows_when_head_ancestor_of_pr_head
test_no_pr_recorded_discovers_merged_pr_by_branch_allows
test_squash_merged_pr_allows_replayed_unpushed_patch
test_merged_pr_with_later_local_commit_refuses
test_pr_check_does_not_refresh_stale_pr_head
test_pr_check_records_remote_head_when_local_lags
test_content_in_default_fallback_allows
test_content_fallback_refreshes_stale_origin_ref
test_dirty_worktree_refuses
test_skip_worktree_flag_refuses
test_assume_unchanged_flag_refuses
test_gh_error_and_content_absent_refuses
test_stale_index_lock_cleared_and_teardown_succeeds
test_live_index_lock_is_never_removed_and_teardown_refuses
test_lsof_error_never_clears_index_lock
test_stale_index_lock_cleanup_rechecks_dirty_worktree
test_non_linked_index_lock_path_is_checked_from_worktree
test_index_lock_mtime_read_failure_refuses
test_transient_index_lock_clears_after_first_attempt_and_retry_succeeds
test_persistent_index_lock_exhausts_retries_and_refuses_loudly
test_empty_retry_wait_uses_default_without_aborting
test_fractional_legacy_retry_wait_refuses_without_arithmetic_error
test_parked_own_run_is_aborted_before_teardown
test_parked_own_run_refuses_when_abort_is_unconfirmed
test_mismatched_run_after_abort_refuses_unconfirmed
test_empty_status_after_abort_refuses_unconfirmed
test_not_found_status_after_abort_confirms_completion
test_another_branchs_parked_run_is_never_touched
test_parked_pipeline_owned_run_is_aborted_before_teardown
test_parked_pipeline_owned_run_for_other_code_is_never_touched
test_own_autonomous_run_is_left_alone
test_leaked_worktree_process_is_reaped
test_leaked_tasktmp_process_is_reaped
test_lsof_absent_reaps_tmux_process_group
test_lsof_error_refuses_before_removal
test_reused_pid_identity_is_not_force_killed
test_exec_changed_process_is_still_reaped
test_process_spawned_during_grace_is_reaped_on_later_pass
test_persistent_scan_refuses_after_bounded_retries
test_process_exit_during_identity_lookup_does_not_refuse
test_run_abort_precedes_process_reap_precedes_worktree_removal
test_early_torn_down_record_never_resets_a_copy_reheld_by_another_task
test_lease_bound_record_returns_its_copy_under_its_own_lease
test_early_torn_down_lease_record_retires_records_only_when_the_pool_re_leased_its_copy
test_early_torn_down_lease_record_retires_records_only_when_its_lease_is_gone
test_live_lease_record_whose_lease_the_pool_no_longer_holds_refuses_by_name
test_lease_record_refuses_when_the_pool_inventory_is_unreadable
test_lease_record_with_a_malformed_recorded_lease_refuses_and_returns_nothing
test_untracked_early_torn_down_record_retires_records_only_when_the_ledger_names_another_holder
test_early_torn_down_record_retires_when_its_returned_copy_sits_free
test_early_torn_down_record_refuses_when_the_pool_inventory_is_unreadable
test_early_torn_down_record_with_pruned_row_never_judges_the_reheld_copy
test_early_torn_down_record_refuses_by_name_when_the_pool_reports_its_copy_in_use
test_early_torn_down_record_still_returns_its_own_unreturned_copy
test_stamped_but_unreturned_copy_is_returned_on_rerun
test_live_task_on_a_detached_copy_the_pool_reports_in_use_is_torn_down
test_rerun_after_post_return_failure_retires_own_copy_and_endpoint
test_early_torn_down_record_reruns_while_its_pr_is_still_open
test_unreadable_allocation_ledger_refuses_cleanup
test_live_record_with_a_stale_ledger_holder_refuses_by_name
test_copy_on_another_tasks_branch_refuses_reset_by_name
test_copy_bound_by_another_live_record_refuses_reset_by_name

test_recorded_renamed_pr_branch_allows_cleanup
test_unproven_renamed_branches_refuse_cleanup
test_recorded_pr_branch_never_overrides_other_holders

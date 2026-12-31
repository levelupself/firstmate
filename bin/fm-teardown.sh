#!/usr/bin/env bash
# Tear down a finished task: return the treehouse worktree, release the Orca
# worktree, or retire a secondmate home; kill the recorded runtime endpoint,
# snapshot codeburn usage, clear volatile state, refresh/prune the project's clone for PR-based ship
# tasks, then print a backlog-refresh reminder for ship and scout teardowns
# (a secondmate teardown prints none, since secondmates are not backlog items).
# REFUSES if the worktree holds work that has not LANDED, because cleanup
# hard-resets/removes the worktree and kills its processes. Work has landed when it is
# reachable from any remote-tracking branch (a fork counts as a remote, so
# upstream-contribution PRs pushed to a fork satisfy this in any mode), OR - for a
# normal ship task whose commits are not so reachable - when its PR is merged and
# GitHub reports a PR head that contains the current local work, or its content is
# already present in the up-to-date default branch. This recognizes the common
# squash-merge-then-delete-branch flow, where the branch's own commits live nowhere
# on a remote yet the change is fully in main.
# The PR itself is resolved from the task's recorded pr= when present, or - when
# no pr= was ever recorded (e.g. a yolo-authorized merge on a repo with no PR CI,
# where the usual "checks green" fm-pr-check.sh trigger never fires) - by looking
# up a merged PR whose head branch matches the worktree's branch, fetching its head
# via refs/pull/<n>/head when the branch itself was deleted. So a missing pr= never
# by itself causes a false refusal of landed work.
# A gh lookup error falls back to the content check; if that is also inconclusive,
# teardown refuses rather than risk discarding unlanded work.
# Uncommitted changes are never landed.
# A task that recorded several PRs - its pr= plus each PR its launch's
# bin/fm-pr-merge.sh receipts name - is landed only once the forge reports
# every one merged; until then non-force cleanup refuses before any other proof.
# Ordinary task safety is checked before stopping writers, again after they
# stop and before deleting artifacts or branches, and before every return
# attempt. A shutdown save or changed retry preserves the copy and records.
# Untracked files are listed individually; generated Claude settings use the
# exact Git exclusion installed by spawn, never a whole-directory exemption.
# When an existing backlog lacks the task row, non-force cleanup additionally
# requires an existing ship worktree's current HEAD to
# be an ancestor of the merged PR head, or its content in the up-to-date default
# branch; remote reachability and unpushed-only patch equivalence do not qualify.
# Only when no ship worktree remains may bin/fm-backlog-integrity.sh's durable
# identity-bound landing receipt or completed scout report authorize cleanup.
# That evidence never overrides a failed current-worktree safety check.
# A recorded PR with valid armed merge poll artifacts defers cleanup ahead of
# either proof unless backlog-integrity verifies a merged landing receipt for
# the same task launch and recorded PR, including a further-PR receipt. That receipt only lifts the poll
# deferral; the independent current-worktree and copy-binding checks still apply.
# Without qualifying proof, cleanup refuses; absence is never permission.
# An In flight row with an armed poll does not authorize cleanup when the PR
# is confirmed closed without merging: teardown refuses and retains the task
# records rather than reporting completion for a poll that cannot finish.
# Once a returned copy belongs to another task, an unresolved armed poll also
# refuses records-only cleanup: there is no copy left for this task to return,
# and keeping its records is not retirement. Initial early cleanup may return
# its own copy while retaining the poll, but reports partial cleanup, never
# task completion.
# docs/architecture.md owns the rationale for independence from retained rows.
# Tracked paths marked skip-worktree or assume-unchanged are treated as dirty
# because those index flags hide changes
# from the ordinary `git status --porcelain` safety check.
# local-only projects additionally accept work merged into the local default
# branch (firstmate performs that merge after configured approval) as a fallback
# for the common case where there is no remote at all.
# Scout tasks (kind=scout in meta) carve out of that check: their worktree is
# declared scratch and the report at data/<task-id>/report.md is the work
# product. Teardown proceeds only once the report exists and the shared
# unresolved-decision completion gate verifies its captain-held inventory.
# Before destructive cleanup, teardown validates task check artifacts and any
# matching quarantine entries as ordinary single-link files on the state
# device. It refuses and preserves task state when that proof fails; otherwise
# it removes the task's check, trust record, PR sidecar, publication record, and
# quarantine entries with the rest of the volatile state.
# Orca tasks use the same safety checks, then close the recorded terminal and
# remove the recorded worktree through `orca worktree rm`; teardown never guesses
# an Orca target from ambient CLI state.
# A Herdr presentation journal never authorizes cleanup. Teardown still closes
# only the exact task pane from ordinary endpoint metadata and never calls
# `workspace close`. It retires the non-authoritative journal only when a
# read-only token correlation agrees with that endpoint and pane closure is
# confirmed. Otherwise the journal stays quarantined for manual inspection.
# Projected closes share the presentation-order lock, refuse to close the
# captain's active tab, and restore the exact response-derived pre-close tab
# if Herdr's last-pane cleanup focuses an unrelated neighboring workspace.
# Secondmates (kind=secondmate in meta) are retired explicitly. Normal
# teardown freezes the home's child task set before checking for in-flight
# crewmate meta files, holding the lock through home removal. --force is the
# approved discard path that prevalidates child removal targets, locks each
# descendant task set and lifecycle, and applies copy-binding to each Treehouse
# child in its owning home.
# Contention refuses the complete teardown before child mutation. Forced
# teardown then discards child work, kills child runtime endpoints, and removes
# the retired home. Removing a leased home releases its durable treehouse lease so the pool slot is freed,
# never left leased forever. If the treehouse return fails, teardown leaves the
# leased home and state in place instead of hiding a still-held lease.
# Remote retirement records remote_retirement_route= in the task metadata
# after confirmed remote success and local presentation/reply cleanup. It is
# the byte-hex encoding of NUL-separated task ID, host, root, and home, and
# authorizes only remaining local finalization when a readable registry
# positively omits that ID. A changed or ambiguous route refuses. Auxiliary
# records are removed before metadata, so a partial removal retains retry
# identity. Repeat the same command to finish; no remote call is repeated
# once registry publication is confirmed.
# Usage: fm-teardown.sh <task-id> [--force] [--footprint-override --reason <text>]
#   --force skips ordinary-task dirty and landed-work checks, skips scout report
#   checks, and discards secondmate child work for kind=secondmate. Only use it
#   when the captain has explicitly said to discard the work.
#   --footprint-override --reason <text> returns a copy whose ignored footprint
#   is still over FM_POOL_COPY_BUDGET_GB after the return prune, appending the
#   reason to state/teardown.log; the flag is refused without a reason.
#
# Copy-binding check (copy-binding): a record binds its worktree= for other
# tasks only until this script stamps teardown_at= into it. A task torn down
# EARLY (its PR still open under an armed merge poll) keeps its record for
# that poll while its copy goes back to the pool, and the pool may hand that
# same copy to another task before the PR merges (observed 2026-09-18: the
# post-merge rerun trusted the stale worktree= line, hard-reset the copy - by
# then checked out on the other task's branch - and killed the live worker
# inside it). So before anything reads, prunes, resets, kills inside, or
# returns a Treehouse copy, teardown proves the copy is still this task's.
# Pool lease (pool-lease): a record spawned with the pool's durable per-task
# lease carries pool_lease_id= (bin/fm-spawn.sh's pool-lease section), and
# for it the pool's own `treehouse status --json` inventory decides first.
# If a valid inventory omits the copy after project identity drift, consult
# only its containing treehouse-state.json, as explicit-path return does.
# That fallback requires one exact canonical path, an intact durable lease,
# and the same Git common directory as the project; unknown state refuses.
# A matching lease with a conflicting holder refuses, even with --force.
# The copy held under that lease and task holder is this task's: the check goes
# on to the ledger and record rules below, the occupant read is skipped (the
# lease and any process inside are this task's own), and the eventual
# `treehouse return --force` is pinned with `--if-lease-id <lease>` so the
# pool itself refuses the return - and nothing is reset - if the copy was
# released or re-leased between the check and the return. A copy the pool no
# longer holds under that lease is no longer this task's: with teardown_at=
# already stamped (an early cleanup already released it) teardown retires
# records-only, printing `copy already returned; held by <holder> under pool
# lease <id> ...` or `copy already returned; its pool lease <id> was released
# ...`; with a live record it is a lease inconsistency (the copy was returned
# outside this task's cleanup) refused by name, --force included, with the
# copy, its processes, and every record untouched. An unreadable or malformed
# project inventory refuses; a valid inventory omitting the copy refuses unless
# the containing-pool fallback above proves ownership. The recorded lease is trusted only in the form
# bin/fm-spawn.sh records it (non-empty, no tab, CR, or LF); a pool_lease_id=
# line that fails that rule is a lease-bound record whose lease cannot be
# trusted and is refused by name before anything else runs, never downgraded
# to the pre-lease rules. A record without pool_lease_id= (spawned before
# leases) keeps every pre-lease rule below unchanged and returns without a
# lease precondition.
# Every record is then keyed on the worktree allocation ledger, the
# firstmate-side mirror of the pool's binding, which says who
# holds it (bin/fm-worktree-allocation.sh holder: the task of the last acquire
# of that copy not followed by that task's release; this script writes the
# release only after a successful treehouse return, and only a fresh spawn or
# a --reacquire-worktree in bin/fm-spawn.sh writes a ledger acquire, while a
# --reattach-worktree deliberately writes none). An unreadable or
# malformed ledger is unknown, not free, and refuses. Records-only mode is
# selected only by a two-part condition: this task's record carries
# teardown_at= (it already ran a return) AND the ledger names another task as
# the holder. A live record (no teardown_at=) whose ledger holder is another
# task is a ledger inconsistency (a stale acquire the pool later re-leased
# without a ledger write) and is refused by name on the ordinary path,
# --force included, with the copy, its processes, its branch, and every
# record untouched. Accepted residual: a record torn down early and later
# reacquired into a copy whose last ledger acquire is a stale never-released
# holder, when its own acquire write also failed at spawn, would read that
# stale holder together with its carried-over teardown_at= and retire
# records-only, which is accepted because it needs a reacquire plus a stale
# holder plus a failed ledger write. In records-only mode teardown prints `copy already returned;
# held by <holder-task-id>`, never reads, prunes, resets, reaps under, or
# returns the copy, still closes THIS task's own recorded endpoint (the
# recorded target, window fm-<task-id>, zellij tab, or herdr session and pane
# - an identity that is per task and never the other task's, so the close is
# a no-op once the early cleanup already ran it), retires only this task's own
# records (meta, launch receipt, merge poll, check, context watch, busy state,
# per-task temp), and exits 0; a pruned backlog row is then judged on durable
# landed-work evidence alone (fm-backlog-integrity.sh landed-evidence), never
# on the copy's HEAD or branch. When the ledger names this task or no one,
# the copy is still this task's and the ordinary path runs, so a rerun after
# a failed return simply retries the return. On that path a copy that another
# live record in this home binds (worktree= resolving to the same directory,
# no teardown_at=), or that is checked out on another task's fm/<other-id>
# branch, is refused by name, --force included, because that work is not this
# task's to discard. An exact pr_branch= recorded from this task's forge PR
# by bin/fm-pr-check.sh also identifies its own branch after a rename; the
# complete PR metadata must validate, and no branch-prefix similarity counts.
# A matching PR branch never overrides another live binder, ledger holder,
# or pool lease. Older records can acquire this evidence by re-registering
# their PR with bin/fm-pr-check.sh; lacking it keeps the branch refusal.
# Otherwise, and only when the ledger records NO holder for the copy
# and the copy is not on fm/<task-id>, the pool inventory (`treehouse status
# --json` run from the project, parsed with node) is extra evidence: a lease,
# live processes, or a non-available status reported inside it refuses by
# name naming what the pool reports. An unreadable, malformed, or unlisting
# inventory never reads as free: for a record that already released the copy
# (teardown_at= present) it is a refusal naming the inventory, to be rerun
# once the pool answers, while a live record (no teardown_at=) on a named
# non-task branch such as main or master keeps proceeding so existing
# consumers that tear down such copies are unaffected. When the ledger names
# this task as holder the
# pool's lease and processes are this task's own (the pool reports every
# leased copy in use with its agent inside), so the inventory is not
# consulted and a detached or main-checked-out copy of a live task, or a
# stamped copy whose return failed, proceeds to the reap and return. The
# inventory never by itself selects records-only. A copy that no other task
# holds - on fm/<task-id>, detached, or on a branch that is not another
# task's fm/<other-id> - remains this task's own, and the landed-work checks
# below decide whether it may be reset. A copy that is not an inspectable git
# worktree (a scout scratch directory) skips this check.
#
# Footprint post-condition (footprint-gate): once the landed-work, run-abort, and
# process-reap steps have passed, a Treehouse task copy is pruned through the
# return rule table and its remaining ignored footprint is measured through
# bin/fm-pool-footprint-lib.sh (git's ignored listing summed with du, symlinks
# not followed). A copy over FM_POOL_COPY_BUDGET_GB (default 12 decimal GB,
# docs/configuration.md) is neither returned to the pool nor retired: teardown
# prints `REFUSED: copy over footprint budget` with its ten largest ignored
# paths and exits non-zero before teardown_at= is stamped, so the record still
# binds the copy for inspection. Every Treehouse return attempt also applies
# the gate, including direct and nested children during forced retirement.
# A refused child retains its records without a deletion fallback. --force never skips
# this gate; --footprint-override --reason <text> bypasses only the
# over-budget refusal, not prune, measurement, or log-write failures. Each
# accepted over-budget gate override is appended to state/teardown.log as one
# `<utc> footprint-override task=<id> worktree=<path> footprint_bytes=<n>
# budget_bytes=<n> reason=<text>` line. state/teardown.log is append-only
# private evidence that no script reads back. The gate skips its own prune,
# but never its measurement, while a git index lock is present, because the
# return path below owns lock patience; rerun teardown once the lock clears.
#
# Transient / stale worktree git lock recovery (teardown-lock-race): a crew process
# killed mid-git-operation can leave a .git/worktrees/<wt>/index.lock (or, for a
# non-linked worktree, .git/index.lock) that makes `treehouse return --force` fail
# with Unable to create '...index.lock': File exists. That lock is usually transient
# (the dying process finishes or exits within seconds) and must never be force-deleted
# while a live git process might still own it - the fix is patience, not rm.
#
# On that failure signature only, teardown_treehouse_return:
#   1. Retries up to FM_TREEHOUSE_RETURN_LOCK_RETRIES times (default 3), waiting
#      FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS (default 1s; falls back to the older
#      FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS name when the new one is unset) between
#      attempts. Retries key off the error text, not whether the lock file still
#      exists after the failed attempt - a lock that self-clears mid-check still
#      deserves a retry of the return.
#   2. Other treehouse return failures still abort immediately and loudly (no retry).
#   3. If every retry still hits the lock signature and the lock remains, it is removed
#      and the return tried once more ONLY when the lock is provably stale per
#      bin/fm-lock-lib.sh's fm_lock_is_provably_stale, passing the worktree dir as the
#      companion directory and FM_STALE_WORKTREE_LOCK_AGE_SECS (default 30s) as the age
#      threshold. That shared proof owns the exact lsof-holder, mtime-age, and fail-safe
#      rules.
#   4. If retries exhaust and the lock is not provably stale, teardown fails as loudly
#      as a normal return failure and notes that the lock persisted across the retry
#      window. A missing `lsof`, or a lock that fails any stale check, is treated as
#      NOT provably stale (fail safe): the lock is left untouched.
# The same proof is used when non-force safety inspection cannot run because the lock
# is present; teardown clears only a provably stale lock, then re-runs the safety
# checks before any destructive return. Teardown output notes every wait, retry, and
# removal so the operator can see what happened.
#
# Pre-teardown cleanup sequence (runs once every landed/discard-work safety
# refusal above has already passed, and BEFORE any worktree return, branch
# delete, or backend kill below - a still-active run or a leaked process may
# own live work in that worktree):
#   Fix 1 - conclude the task's own no-mistakes run. A ship task's worktree can
#     be torn down while its no-mistakes pipeline run is still PARKED at a gate
#     (awaiting_approval/fix_review/any awaiting_agent field), with no worker
#     left to ever answer it - the run then sits there holding a fleet slot
#     indefinitely (observed 2026-08-03: runs parked 7h39m and parked at a
#     post-CI approval gate after the worker was already cleaned up). A run
#     with an autonomous step still under way (running/fixing/ci) is left
#     alone: no-mistakes drives those against its own gate-repo clone, not the
#     crew's worktree, so they are not orphaned by removing the worktree.
#     conclude_task_no_mistakes_run attributes the active-or-most-recent run to
#     THIS task only when its branch matches and its code identity is accepted
#     by bin/fm-nm-run-lib.sh's fm_nm_run_matches_worktree, which states that
#     rule once for every consumer, then runs `no-mistakes axi abort --run <id>`
#     for that verified run instance. A run already terminal
#     (an outcome is set) or not parked at a gate is left untouched. Idempotent:
#     an already-aborted run reads back terminal and is skipped on retry.
#   Fix 2 - reap leaked descendant processes. A backgrounded/disowned process
#     started under the worktree (or its per-task tasktmp) does not receive the
#     SIGHUP/SIGTERM that closing the backend pane sends to its own foreground
#     process group, so it survives reparented to init (observed 2026-08-03:
#     two `go test` binaries, deadlines blown past by ~100x, pinning CPU for
#     hours with no live task meta to attribute them to once teardown had
#     already removed it). reap_task_worktree_processes finds every process
#     whose CURRENT WORKING DIRECTORY is this task's own worktree or tasktmp
#     root via `lsof -a -d cwd` (cheap: bounded by process count, not by
#     walking the worktree's file tree) and sends TERM, then KILL after a short
#     grace period to any survivor whose process identity still matches. Both
#     roots are unique per task and never
#     shared, so this can never reach another task's or the primary's
#     processes. Idempotent: nothing left to find is a silent no-op.
#   Fix 3 - sweep abandoned remote job workers. A remote job worker started
#     from a worktree's own bin/ outlives that worktree's removal without
#     being reachable by Fix 2, because its working directory is wherever it
#     was launched rather than the task worktree (observed 2026-08-07: 29
#     workers at ppid 1, 1-2 days old, each still polling and appending to a
#     log in a pruned no-mistakes gate worktree). bin/fm-remote-job-reap-orphans.sh
#     owns that sweep and its safety rule; it never touches a worker whose code
#     root still exists, so the account's healthy LaunchAgent worker and every
#     live remote secondmate worker are out of scope. Best effort: a sweep
#     failure never blocks this teardown.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
SECONDMATE_REG="$DATA/secondmates.md"
SUB_HOME_MARKER=".fm-secondmate-home"
SUB_HOME_PARENT_MARKER=".fm-secondmate-parent"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-task-tmp-lib.sh
. "$SCRIPT_DIR/fm-task-tmp-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-lock-lib.sh
. "$SCRIPT_DIR/fm-lock-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-public-followup-lib.sh
. "$SCRIPT_DIR/fm-public-followup-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-secondmate-parent-lib.sh
. "$SCRIPT_DIR/fm-secondmate-parent-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-build-output-lib.sh
. "$SCRIPT_DIR/fm-build-output-lib.sh"
# shellcheck source=bin/fm-pool-footprint-lib.sh
. "$SCRIPT_DIR/fm-pool-footprint-lib.sh"
if [ "$#" -lt 1 ] || ! fm_task_id_path_safe "$1"; then
  echo "error: invalid teardown request" >&2
  exit 2
fi
ID=$1
shift
FORCE=
FOOTPRINT_OVERRIDE=0
FOOTPRINT_REASON=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --force) FORCE=--force ;;
    --footprint-override) FOOTPRINT_OVERRIDE=1 ;;
    --reason)
      [ "$#" -gt 1 ] && [ -n "$2" ] || { echo "error: --reason requires a non-empty text" >&2; exit 2; }
      FOOTPRINT_REASON=$2
      shift
      ;;
    *) echo "error: invalid teardown option: $1" >&2; exit 2 ;;
  esac
  shift
done
if [ "$FOOTPRINT_OVERRIDE" -eq 1 ] && [ -z "$FOOTPRINT_REASON" ]; then
  echo "error: --footprint-override requires --reason <text>; the reason is recorded in state/teardown.log" >&2
  exit 2
fi
if [ "$FOOTPRINT_OVERRIDE" -eq 0 ] && [ -n "$FOOTPRINT_REASON" ]; then
  echo "error: --reason is accepted only with --footprint-override" >&2
  exit 2
fi
case "$FOOTPRINT_REASON" in
  *$'\n'*|*$'\r'*) echo "error: --reason must be a single line" >&2; exit 2 ;;
esac
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
CONTROL_LOCK="$STATE/.control-$ID.lock"
CONTROL_LOCK_HELD=0
META_LOCK=
META_LOCK_HELD=0
DESCENDANT_LOCK_PATHS=()
DESCENDANT_TASK_STATES=()
DESCENDANT_TASK_IDS=()
DESCENDANT_TASK_KINDS=()
DESCENDANT_TASK_HOMES=()
teardown_release_locks() {
  local status=$? i
  if declare -F teardown_release_herdr_locks >/dev/null 2>&1; then
    teardown_release_herdr_locks || true
  fi
  for ((i=${#DESCENDANT_LOCK_PATHS[@]} - 1; i >= 0; i--)); do
    fm_lock_release "${DESCENDANT_LOCK_PATHS[$i]}" || true
  done
  DESCENDANT_LOCK_PATHS=()
  if [ "$META_LOCK_HELD" = 1 ]; then
    fm_lock_release "$META_LOCK" || true
    META_LOCK_HELD=0
  fi
  if [ "$CONTROL_LOCK_HELD" = 1 ]; then
    fm_lock_release "$CONTROL_LOCK" || true
    CONTROL_LOCK_HELD=0
  fi
  return "$status"
}
trap teardown_release_locks EXIT
fm_lock_try_acquire "$CONTROL_LOCK" || {
  echo "error: another lifecycle action is already running for task $ID; nothing was changed" >&2
  exit 1
}
CONTROL_LOCK_HELD=1
# Fail closed before any fleet mutation: a no-mistakes gate agent must never tear
# down a worktree (see bin/fm-gate-refuse-lib.sh).
fm_refuse_if_gate_agent
FM_LOCK_LOG_PREFIX=teardown

META="$STATE/$ID.meta"
[ -f "$META" ] || { echo "error: no meta for task $ID at $META" >&2; exit 1; }

teardown_meta_set_once_locked() { # <key> <value>
  local key=$1 value=$2 tmp
  grep -q "^${key}=" "$META" 2>/dev/null && return 0
  tmp=$(mktemp "$STATE/.fm-teardown-meta.XXXXXX") || return 1
  if ! awk -F= -v key="$key" '$1 != key' "$META" > "$tmp" \
    || ! printf '%s=%s\n' "$key" "$value" >> "$tmp" \
    || ! chmod 0600 "$tmp" \
    || ! mv -f -- "$tmp" "$META"; then
    rm -f -- "$tmp"
    return 1
  fi
}
teardown_meta_replace_locked() { # <key> [value]
  local key=$1 value=${2-} tmp
  tmp=$(mktemp "$STATE/.fm-teardown-meta.XXXXXX") || return 1
  if ! awk -F= -v key="$key" '$1 != key' "$META" > "$tmp" \
    || ! { [ -z "$value" ] || printf '%s=%s\n' "$key" "$value" >> "$tmp"; } \
    || ! chmod 0600 "$tmp" \
    || ! mv -f -- "$tmp" "$META"; then
    rm -f -- "$tmp"
    return 1
  fi
}
META_LOCK=$(fm_meta_lock_path "$META") || exit 1
fm_lock_acquire_wait "$META_LOCK"
META_LOCK_HELD=1
[ -f "$META" ] || { echo "error: no meta for task $ID at $META" >&2; exit 1; }

REMOTE_HANDOFF_DIR_PRESENT=0
REMOTE_HANDOFF_DIR_REAL=
REMOTE_OUTBOX_PRESENT=0
REMOTE_PENDING_DIR_PRESENT=0
REMOTE_PENDING_DIR_REAL=
REMOTE_HANDOFF_LOCK=
REMOTE_REGISTRY_LOCK=
REMOTE_REPLY_LIFECYCLE_LOCK=

remote_teardown_locks_release() {
  if [ -n "$REMOTE_REPLY_LIFECYCLE_LOCK" ]; then
    fm_lock_release "$REMOTE_REPLY_LIFECYCLE_LOCK"
    REMOTE_REPLY_LIFECYCLE_LOCK=
  fi
  if [ -n "$REMOTE_HANDOFF_LOCK" ]; then
    fm_lock_release "$REMOTE_HANDOFF_LOCK"
    REMOTE_HANDOFF_LOCK=
  fi
  if [ -n "$REMOTE_REGISTRY_LOCK" ]; then
    fm_lock_release "$REMOTE_REGISTRY_LOCK"
    REMOTE_REGISTRY_LOCK=
  fi
}

remote_recovery_paths_validate() {
  local mode=${1:-initial} handoff_dir outbox pending_dir real rec
  handoff_dir="$DATA/handoff"
  outbox="$handoff_dir/$ID.outbox.md"
  pending_dir="$STATE/pending-replies"
  if [ -e "$handoff_dir" ] || [ -L "$handoff_dir" ]; then
    [ -d "$handoff_dir" ] && [ ! -L "$handoff_dir" ] \
      || { echo "REFUSED: remote handoff recovery directory is unsafe" >&2; return 1; }
    real=$(CDPATH='' cd -- "$handoff_dir" 2>/dev/null && pwd -P) || return 1
    if [ "$mode" = initial ]; then
      REMOTE_HANDOFF_DIR_PRESENT=1
      REMOTE_HANDOFF_DIR_REAL=$real
    elif [ "$REMOTE_HANDOFF_DIR_PRESENT" -ne 1 ] || [ "$REMOTE_HANDOFF_DIR_REAL" != "$real" ]; then
      echo "REFUSED: remote handoff recovery directory changed during retirement" >&2
      return 1
    fi
  elif [ "$mode" != initial ] && [ "$REMOTE_HANDOFF_DIR_PRESENT" -ne 0 ]; then
    echo "REFUSED: remote handoff recovery directory changed during retirement" >&2
    return 1
  fi
  if [ -e "$outbox" ] || [ -L "$outbox" ]; then
    [ -f "$outbox" ] && [ ! -L "$outbox" ] \
      || { echo "REFUSED: remote backlog outbox is unsafe" >&2; return 1; }
    if [ "$mode" = initial ]; then
      REMOTE_OUTBOX_PRESENT=1
    elif [ "$REMOTE_OUTBOX_PRESENT" -ne 1 ]; then
      echo "REFUSED: remote backlog outbox changed during retirement" >&2
      return 1
    fi
  elif [ "$mode" != initial ] && [ "$REMOTE_OUTBOX_PRESENT" -ne 0 ]; then
    echo "REFUSED: remote backlog outbox changed during retirement" >&2
    return 1
  fi
  if [ -e "$pending_dir" ] || [ -L "$pending_dir" ]; then
    [ -d "$pending_dir" ] && [ ! -L "$pending_dir" ] \
      || { echo "REFUSED: pending-replies recovery directory is unsafe" >&2; return 1; }
    real=$(CDPATH='' cd -- "$pending_dir" 2>/dev/null && pwd -P) || return 1
    if [ "$mode" = initial ]; then
      REMOTE_PENDING_DIR_PRESENT=1
      REMOTE_PENDING_DIR_REAL=$real
    elif [ "$REMOTE_PENDING_DIR_PRESENT" -ne 1 ] || [ "$REMOTE_PENDING_DIR_REAL" != "$real" ]; then
      echo "REFUSED: pending-replies recovery directory changed during retirement" >&2
      return 1
    fi
    for rec in "$pending_dir"/*; do
      [ -e "$rec" ] || [ -L "$rec" ] || continue
      [ -f "$rec" ] && [ ! -L "$rec" ] \
        || { echo "REFUSED: pending-replies contains an unsafe recovery entry" >&2; return 1; }
    done
  elif [ "$mode" != initial ] && [ "$REMOTE_PENDING_DIR_PRESENT" -ne 0 ]; then
    echo "REFUSED: pending-replies recovery directory changed during retirement" >&2
    return 1
  fi
}

remote_pending_replies_cleanup() {
  local rec
  [ "$REMOTE_PENDING_DIR_PRESENT" -eq 1 ] || return 0
  (
    CDPATH='' cd -- "$STATE/pending-replies" 2>/dev/null || exit 1
    [ "$(pwd -P)" = "$REMOTE_PENDING_DIR_REAL" ] || exit 1
    for rec in ./*; do
      [ -e "$rec" ] || [ -L "$rec" ] || continue
      [ -f "$rec" ] && [ ! -L "$rec" ] || exit 1
      if [ "$(fm_meta_get "$rec" task_id)" = "$ID" ]; then
        rm -f -- "$rec" || exit 1
      fi
    done
    exit 0
  )
}

remote_outbox_cleanup() {
  [ "$REMOTE_OUTBOX_PRESENT" -eq 1 ] || return 0
  (
    CDPATH='' cd -- "$DATA/handoff" 2>/dev/null || exit 1
    [ "$(pwd -P)" = "$REMOTE_HANDOFF_DIR_REAL" ] || exit 1
    [ -f "$ID.outbox.md" ] && [ ! -L "$ID.outbox.md" ] || exit 1
    rm -f -- "$ID.outbox.md"
  )
}

remote_secondmate_finalize_records() {
  # Keep the identity and its completion receipt until every other removal
  # succeeds. A multi-operand rm may remove files and still return failure.
  status_retire_presentation_task "$STATE" "$ID" || return 1
  rm -f -- "$STATE/$ID.status" "$STATE/$ID.turn-ended" \
    "$STATE/$ID.turn-progress" "$STATE/.$ID.open-decisions-cursor" || return 1
  rm -f -- "$META"
}

remote_secondmate_teardown() {
  local remote_host remote_root remote_home kind route_host route_root route_home out rc tmp rec phase task_id receipt route_count finalizing=0
  remote_host=$(fm_meta_get "$META" remote_host)
  [ -n "$remote_host" ] || return 3
  kind=$(fm_meta_get "$META" kind)
  [ "$kind" = secondmate ] || { echo "REFUSED: remote placement metadata is valid only for a secondmate" >&2; return 1; }
  remote_root=$(fm_meta_get "$META" remote_root)
  remote_home=$(fm_meta_get "$META" home)
  [ -n "$remote_root" ] && [ -n "$remote_home" ] || { echo "REFUSED: remote secondmate metadata is incomplete" >&2; return 1; }
  if ! receipt=$(set -o pipefail; printf '%s\0' "$ID" "$remote_host" "$remote_root" "$remote_home" | od -An -v -tx1 | tr -d ' \n') \
    || [ -z "$receipt" ]; then
    echo "error: remote retirement identity encoding failed; preserving local records" >&2
    return 1
  fi
  if ! secondmate_registry_line_for_id "$SECONDMATE_REG" "$ID"; then
    # Missing, malformed, duplicate, and unreadable are distinct. Only proven
    # absence plus this exact task/route's completion receipt permits retry.
    [ -f "$SECONDMATE_REG" ] && [ ! -L "$SECONDMATE_REG" ] \
      || { echo "REFUSED: remote secondmate registry is unavailable" >&2; return 1; }
    route_count=$(awk -v id="$ID" '$0 == "- " id || index($0, "- " id " ") == 1 { n++ } END { print n+0 }' "$SECONDMATE_REG") || return 1
    if [ "$route_count" != 0 ] || [ "$(fm_meta_get "$META" remote_retirement_route)" != "$receipt" ]; then
      echo "REFUSED: remote secondmate route is missing or ambiguous without matching finalization evidence" >&2
      return 1
    fi
    finalizing=1
  else
    [ "$SECONDMATE_REGISTRY_REMOTE" -eq 1 ] || { echo "REFUSED: secondmate registry route is not remote" >&2; return 1; }
    route_host=$SECONDMATE_REGISTRY_HOST
    route_root=$SECONDMATE_REGISTRY_ROOT
    route_home=$SECONDMATE_REGISTRY_HOME
    [ "$route_host" = "$remote_host" ] && [ "$route_root" = "$remote_root" ] && [ "$route_home" = "$remote_home" ] \
      || { echo "REFUSED: remote secondmate metadata does not match its registry route" >&2; return 1; }
  fi
  [ -z "$FORCE" ] || [ "$FORCE" = --force ] || { echo "error: invalid teardown option: $FORCE" >&2; return 2; }
  remote_recovery_paths_validate initial || return 1
  if [ "$FORCE" != --force ] && [ "$REMOTE_OUTBOX_PRESENT" -eq 1 ]; then
    echo "REFUSED: remote secondmate $ID still has a pending backlog outbox; deliver it or explicitly discard with --force" >&2
    return 1
  fi
  if [ "$FORCE" != --force ] && [ -d "$STATE/pending-replies" ]; then
    for rec in "$STATE/pending-replies"/*; do
      [ -f "$rec" ] || continue
      task_id=$(fm_meta_get "$rec" task_id)
      [ "$task_id" = "$ID" ] || continue
      phase=$(fm_meta_get "$rec" phase)
      [ "$phase" = resolved ] || {
        echo "REFUSED: remote secondmate $ID still has an unresolved routed reply" >&2
        return 1
      }
    done
  fi
  if [ "$finalizing" -eq 1 ]; then
    if [ "$FORCE" = --force ]; then remote_outbox_cleanup || return 1; fi
    remote_pending_replies_cleanup || return 1
    remote_secondmate_finalize_records || return 1
    printf 'teardown %s complete (remote %s:%s)\n' "$ID" "$remote_host" "$remote_home"
    return 0
  fi
  "$SCRIPT_DIR/fm-procevent-remote-reply.sh" retire-quiesce-locked "$ID" "$FORCE" >/dev/null 2>&1 || {
    echo "REFUSED: remote secondmate $ID still has an unhandled captured reply" >&2
    return 1
  }
  "$FM_ROOT/bin/fm-guard.sh" || true
  if [ "$FORCE" = --force ]; then
    if out=$("$SCRIPT_DIR/fm-on.sh" "$ID" fm-remote-secondmate-control.sh retire "$ID" --force < /dev/null 2>&1); then rc=0; else rc=$?; fi
  else
    if out=$("$SCRIPT_DIR/fm-on.sh" "$ID" fm-remote-secondmate-control.sh retire "$ID" < /dev/null 2>&1); then rc=0; else rc=$?; fi
  fi
  if [ "$rc" -ne 0 ]; then
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    if [ "$rc" -eq 255 ]; then
      echo "error: remote retirement completion is unknown; preserving the route and local records for same-host reconciliation" >&2
    elif ! "$SCRIPT_DIR/fm-procevent-remote-reply.sh" arm-locked "$ID" >/dev/null 2>&1; then
      echo "error: remote retirement failed and the reply source could not be re-armed" >&2
    fi
    return "$rc"
  fi
  remote_recovery_paths_validate recheck || {
    echo "error: remote home retired but local recovery paths changed; preserving the local route for retry" >&2
    return 1
  }
  "$SCRIPT_DIR/fm-procevent-remote-reply.sh" retire-finalize-locked "$ID" "$FORCE" >/dev/null 2>&1 || {
    echo "error: remote home retired but reply-source cleanup is incomplete; preserving the local route for retry" >&2
    return 1
  }
  if [ "$FORCE" = --force ]; then
    remote_outbox_cleanup || { echo "error: remote outbox cleanup failed; preserving the local route for retry" >&2; return 1; }
  fi
  remote_pending_replies_cleanup \
    || { echo "error: remote pending-reply cleanup failed; preserving the local route for retry" >&2; return 1; }
  status_retire_presentation_task "$STATE" "$ID" || {
    echo "error: remote presentation cleanup failed; preserving the local route for retry" >&2
    return 1
  }
  teardown_meta_replace_locked remote_retirement_route "$receipt" || return 1
  tmp=$(mktemp "$SECONDMATE_REG.tmp.XXXXXX") || {
    echo "error: remote registry staging failed; preserving the local route for retry" >&2
    return 1
  }
  # Unlike grep -v, awk returns success for a valid empty registry and reports
  # read/write failures separately. Publish before consuming retry metadata.
  if ! awk -v id="$ID" '$0 != "- " id && index($0, "- " id " ") != 1' "$SECONDMATE_REG" > "$tmp" \
    || ! mv -f -- "$tmp" "$SECONDMATE_REG"; then
    rm -f -- "$tmp" || true
    echo "error: remote registry publication failed; preserving the local route for retry" >&2
    return 1
  fi
  remote_secondmate_finalize_records || return 1
  printf 'teardown %s complete (remote %s:%s)\n' "$ID" "$remote_host" "$remote_home"
  return 0
}

remote_secondmate_teardown_locked() {
  local rc
  [ -n "$(fm_meta_get "$META" remote_host)" ] || return 3
  REMOTE_REGISTRY_LOCK=$(secondmate_registry_lock_path "$STATE")
  fm_lock_acquire_wait "$REMOTE_REGISTRY_LOCK" || return 1
  REMOTE_HANDOFF_LOCK="$STATE/.backlog-handoff-$ID.lock"
  fm_lock_acquire_wait "$REMOTE_HANDOFF_LOCK" || {
    remote_teardown_locks_release
    return 1
  }
  REMOTE_REPLY_LIFECYCLE_LOCK=$(secondmate_reply_lifecycle_lock_path "$STATE" "$ID")
  fm_lock_acquire_wait "$REMOTE_REPLY_LIFECYCLE_LOCK" || {
    remote_teardown_locks_release
    return 1
  }
  if remote_secondmate_teardown; then rc=0; else rc=$?; fi
  remote_teardown_locks_release
  return "$rc"
}

if remote_secondmate_teardown_locked; then
  exit 0
else
  remote_teardown_rc=$?
fi
[ "$remote_teardown_rc" -eq 3 ] || exit "$remote_teardown_rc"

# This is the first cleanup authorization check. It is metadata-only and must
# complete before fm-guard, a backend command, file removal, branch deletion,
# worktree return, registry change, or process termination can run.
fm_backend_validate_task_endpoint "$META" "$ID" || exit 1
BACKEND=$FM_BACKEND_VALIDATED_BACKEND
T=$FM_BACKEND_VALIDATED_TARGET
WT=$(fm_meta_get "$META" worktree)
PROJ=$(fm_meta_get "$META" project)
# The pool's own binding for the copy: the durable per-task lease bin/fm-spawn.sh
# took under this task id (pool-lease in the script header). Absent for a
# record spawned before leases, which keeps every pre-lease path unchanged.
POOL_LEASE_ID=$(fm_meta_get "$META" pool_lease_id)
teardown_validate_pool_lease() {
  if grep -q '^pool_lease_id=' "$META" 2>/dev/null; then
    case "$POOL_LEASE_ID" in
      ''|*$'\t'*|*$'\r'*|*$'\n'*)
        echo "REFUSED: task $ID's record binds copy ${WT:-<missing>} under a pool lease, but its recorded pool_lease_id= is not a lease bin/fm-spawn.sh could have recorded (empty, or containing a tab, CR, or LF), so the lease cannot be trusted." >&2
        echo "Repair the pool_lease_id= line in $META from 'treehouse status --json' in ${PROJ:-<missing>} (the copy leased to task $ID), then rerun cleanup; nothing was touched. --force does not override this." >&2
        return 1
        ;;
    esac
  fi
  return 0
}
teardown_validate_pool_lease || exit 1

T_ORCA=
[ "$BACKEND" != orca ] || T_ORCA=$T
if [ "${FM_TEARDOWN_GUARD_DONE:-0}" != 1 ]; then
  "$FM_ROOT/bin/fm-guard.sh" || true
fi
HOME_PATH=$(grep '^home=' "$META" | cut -d= -f2- || true)
PR_URL=$(grep '^pr=' "$META" | tail -1 | cut -d= -f2- || true)
# Ownership is checked again at each destructive use below. Never infer it
# from the task name: old /tmp/fm-<id> paths can belong to several homes.
validate_task_tmp_owner() {
  [ -n "$TASK_TMP" ] || return 0
  # A removed root needs no reaping/deletion. A dangling symlink still refuses.
  if [ ! -e "$TASK_TMP" ] && [ ! -L "$TASK_TMP" ]; then
    TASK_TMP=
    return 0
  fi
  fm_task_tmp_valid "$TASK_TMP" "$TASK_TMP_OWNER" "$TASK_TMP_HOME" "$TASK_TMP_STATE" "$ID" || {
    echo "REFUSED: cannot verify temporary-root ownership for $ID; preserving '$TASK_TMP'" >&2
    return 1
  }
}
capture_task_tmp_owner() {  # <home> <state>
  TASK_TMP=$(fm_meta_get "$META" tasktmp)
  TASK_TMP_OWNER=$(fm_meta_get "$META" tasktmp_owner)
  if [ -n "$TASK_TMP" ] && [ -z "$TASK_TMP_OWNER" ]; then
    echo "warning: preserving unowned legacy temporary root '$TASK_TMP' for $ID" >&2
    TASK_TMP=
  fi
  # Capture identity before retirement can remove the owner home or route.
  if [ -n "$TASK_TMP" ]; then
    fm_task_tmp_context "$1" "$2" || return 1
  fi
  validate_task_tmp_owner
}
capture_task_tmp_owner "$FM_HOME" "$STATE" || exit 1

BUSY_GEN=$(fm_meta_get "$META" busy_gen)
if [ -z "$BUSY_GEN" ]; then
  BUSY_GEN=$(cat "$STATE/$ID.busy-gen" 2>/dev/null || true)
fi
ORCA_WORKTREE_ID=$(fm_meta_get "$META" orca_worktree_id)
ORCA_PATH_MATCH_VERIFIED=0

KIND=$(grep '^kind=' "$META" | cut -d= -f2- || true)
[ -n "$KIND" ] || KIND=ship
MODE=$(grep '^mode=' "$META" | cut -d= -f2- || true)
[ -n "$MODE" ] || MODE=no-mistakes
PUBLIC_FOLLOWUP_HOME=$FM_HOME
PUBLIC_FOLLOWUP_STATE=$STATE
PUBLIC_FOLLOWUP_WORK_HOME=main
PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=0
PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE=0
PUBLIC_FOLLOWUP_RELAY_ACTIVE=0
public_followup_canonical_home() {
  local home=$1
  case "$home" in /*) ;; *) return 1 ;; esac
  CDPATH='' cd -- "$home" 2>/dev/null && pwd -P
}
public_followup_resolve_primary_home() {
  local parent=$1 child=$2 id=$3 parent_meta registry meta_home
  fm_pf_home_id_valid "secondmate:$id" || return 1
  parent=$(public_followup_canonical_home "$parent") || return 1
  child=$(public_followup_canonical_home "$child") || return 1
  [ "$parent" != "$child" ] || return 1
  parent_meta="$parent/state/$id.meta"
  [ -f "$parent_meta" ] && [ ! -L "$parent_meta" ] || return 1
  [ "$(fm_meta_get "$parent_meta" kind)" = secondmate ] || return 1
  meta_home=$(fm_meta_get "$parent_meta" home)
  meta_home=$(CDPATH='' cd -- "$meta_home" 2>/dev/null && pwd -P) || return 1
  [ "$meta_home" = "$child" ] || return 1
  registry="$parent/data/secondmates.md"
  secondmate_registry_validate_bindings "$registry" secondmate_registry_path_key "$id" "$child" || return 1
  printf '%s\n' "$parent"
}
if [ -f "$FM_HOME/$SUB_HOME_MARKER" ]; then
  SECOND_MATE_ID=$(sed -n '1p' "$FM_HOME/$SUB_HOME_MARKER")
  # The durable parent record (written once at seeding, next to the identity
  # marker) names this home's route to its parent: "local" when they share a
  # filesystem, "remote" when the parent lives on another machine. Absent for
  # a home seeded before this record existed, which preserves today's exact
  # env-var-only behavior for that legacy home rather than guessing its route.
  PARENT_ROUTE_FILE="$FM_HOME/$SUB_HOME_PARENT_MARKER"
  PARENT_ROUTE_RECORD=absent
  PARENT_ROUTE=
  PARENT_ROUTE_HOME=
  if [ -e "$PARENT_ROUTE_FILE" ] || [ -L "$PARENT_ROUTE_FILE" ]; then
    PARENT_ROUTE_RECORD=invalid
    if fm_secondmate_parent_record_parse "$PARENT_ROUTE_FILE"; then
      PARENT_ROUTE=$FM_SECONDMATE_PARENT_ROUTE
      PARENT_ROUTE_HOME=$FM_SECONDMATE_PARENT_HOME
      PARENT_ROUTE_RECORD=valid
    fi
  fi
  if [ "$PARENT_ROUTE_RECORD" = invalid ]; then
    PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=1
  elif [ "$PARENT_ROUTE" = remote ]; then
    # The entire promised-public-reply subsystem is same-filesystem by
    # construction (bin/fm-public-followup-emit.sh header): a parent recorded
    # on another machine can never hold a delegated promise for this child, so
    # the delegated-parent path is out of scope and never refuses cleanup on
    # its own. A token committed directly to THIS home's own .env is still a
    # real, same-filesystem signal, so it is still checked - but read only
    # from the file, never from the process environment, so an unrelated
    # export in the remote host's own login shell cannot trigger it the way
    # fm_pf_relay_active's environment-wins rule would.
    if [ -f "$FM_HOME/.env" ]; then
      HOME_ENV_TOKEN=$(fmx_env_get FMX_PAIRING_TOKEN "$FM_HOME/.env")
      [ -z "$HOME_ENV_TOKEN" ] || PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE=1
    fi
    if [ "$PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE" = 1 ]; then
      PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=1
    else
      PUBLIC_FOLLOWUP_HOME=
      PUBLIC_FOLLOWUP_STATE=
    fi
  elif [ "$PARENT_ROUTE" = local ]; then
    PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=1
    PRIMARY_HOME_CANDIDATE=${FM_PUBLIC_FOLLOWUP_PRIMARY_HOME:-$PARENT_ROUTE_HOME}
    PARENT_BINDINGS_MATCH=1
    if [ -n "${FM_PUBLIC_FOLLOWUP_PRIMARY_HOME:-}" ]; then
      LIVE_PARENT_HOME=$(public_followup_canonical_home \
        "$FM_PUBLIC_FOLLOWUP_PRIMARY_HOME") || PARENT_BINDINGS_MATCH=0
      DURABLE_PARENT_HOME=$(public_followup_canonical_home \
        "$PARENT_ROUTE_HOME") || PARENT_BINDINGS_MATCH=0
      if [ "$PARENT_BINDINGS_MATCH" = 1 ] \
        && [ "$LIVE_PARENT_HOME" != "$DURABLE_PARENT_HOME" ]; then
        PARENT_BINDINGS_MATCH=0
      fi
    fi
    if [ "$PARENT_BINDINGS_MATCH" = 1 ] \
      && fm_pf_home_id_valid "secondmate:$SECOND_MATE_ID"; then
      PUBLIC_FOLLOWUP_WORK_HOME="secondmate:$SECOND_MATE_ID"
      if PUBLIC_FOLLOWUP_HOME=$(public_followup_resolve_primary_home \
          "$PRIMARY_HOME_CANDIDATE" "$FM_HOME" "$SECOND_MATE_ID"); then
        PUBLIC_FOLLOWUP_STATE="$PUBLIC_FOLLOWUP_HOME/state"
        PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=0
        if [ "$FORCE" != "--force" ] \
          && fm_pf_relay_active "$PUBLIC_FOLLOWUP_HOME"; then
          PUBLIC_FOLLOWUP_RELAY_ACTIVE=1
        fi
      else
        PUBLIC_FOLLOWUP_HOME=
        PUBLIC_FOLLOWUP_STATE=
      fi
    fi
  else
    # A home seeded before the durable record existed retains the legacy
    # launch-time binding behavior unchanged.
    PRIMARY_HOME_CANDIDATE=${FM_PUBLIC_FOLLOWUP_PRIMARY_HOME:-}
    if [ -n "$PRIMARY_HOME_CANDIDATE" ]; then
      if fm_pf_relay_active "$PRIMARY_HOME_CANDIDATE"; then
        PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE=1
      fi
    elif fm_pf_relay_active "$FM_HOME"; then
      PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE=1
    fi
    if [ "$PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE" = 1 ]; then
      PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=1
      if fm_pf_home_id_valid "secondmate:$SECOND_MATE_ID"; then
        PUBLIC_FOLLOWUP_WORK_HOME="secondmate:$SECOND_MATE_ID"
        if PUBLIC_FOLLOWUP_HOME=$(public_followup_resolve_primary_home \
            "$PRIMARY_HOME_CANDIDATE" "$FM_HOME" "$SECOND_MATE_ID"); then
          PUBLIC_FOLLOWUP_STATE="$PUBLIC_FOLLOWUP_HOME/state"
          PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=0
          if [ "$FORCE" != "--force" ] \
            && fm_pf_relay_active "$PUBLIC_FOLLOWUP_HOME"; then
            PUBLIC_FOLLOWUP_RELAY_ACTIVE=1
          fi
        else
          PUBLIC_FOLLOWUP_HOME=
          PUBLIC_FOLLOWUP_STATE=
        fi
      fi
    else
      PUBLIC_FOLLOWUP_HOME=
      PUBLIC_FOLLOWUP_STATE=
    fi
  fi
elif [ "$KIND" = secondmate ]; then
  PUBLIC_FOLLOWUP_WORK_HOME="secondmate:$ID"
  if [ "$FORCE" != "--force" ] && fm_pf_relay_active "$FM_HOME"; then
    PUBLIC_FOLLOWUP_RELAY_ACTIVE=1
  fi
elif [ "$FORCE" != "--force" ] && fm_pf_relay_active "$FM_HOME"; then
  PUBLIC_FOLLOWUP_RELAY_ACTIVE=1
fi

default_branch() {
  local ref branch
  ref=$(git -C "$PROJ" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -n "$ref" ]; then
    echo "${ref#origin/}"
    return 0
  fi
  for branch in main master; do
    if git -C "$PROJ" show-ref --verify --quiet "refs/heads/$branch"; then
      echo "$branch"
      return 0
    fi
  done
  return 1
}

meta_value() {
  local meta=$1 key=$2
  fm_meta_get "$meta" "$key"
}

require_orca_worktree_id() {
  local meta=$1 id
  id=$(meta_value "$meta" orca_worktree_id)
  if [ -z "$id" ]; then
    echo "error: missing orca_worktree_id in $meta; cannot remove Orca worktree" >&2
    return 1
  fi
  printf '%s\n' "$id"
}

require_orca_terminal() {
  local meta=$1 terminal
  terminal=$(meta_value "$meta" terminal)
  if [ -z "$terminal" ]; then
    echo "error: missing terminal in $meta; cannot close Orca terminal" >&2
    return 1
  fi
  printf '%s\n' "$terminal"
}

if [ "$BACKEND" = orca ] && [ "$KIND" != secondmate ]; then
  ORCA_WORKTREE_ID=$(require_orca_worktree_id "$META") || exit 1
  T_ORCA=$(meta_value "$META" terminal)
  [ -z "$T_ORCA" ] || T=$T_ORCA
fi

# Where a harness's firstmate-owned global turn-end registry entry lives is
# owned by bin/fm-control-lib.sh, so teardown and the control plane's relaunch
# retire the same artifact rather than each carrying its own copy of the path.
remove_grok_turnend_auth() {
  local state_dir=$1 id=$2 token_path token='' path
  token_path=$(fm_control_harness_turnend_token_path grok "$state_dir" "$id") || return 1
  if [ -n "$token_path" ] && [ -f "$token_path" ]; then
    IFS= read -r token < "$token_path" || [ -n "$token" ] || return 1
  fi
  path=$(fm_control_harness_turnend_auth_path grok "$token") || return 1
  [ -n "$path" ] || return 0
  rm -f -- "$path"
}

remove_kimi_turnend_auth() {
  local state_dir=$1 id=$2 token_path token='' path
  token_path=$(fm_control_harness_turnend_token_path kimi "$state_dir" "$id") || return 1
  if [ -n "$token_path" ] && [ -f "$token_path" ]; then
    IFS= read -r token < "$token_path" || [ -n "$token" ] || return 1
  fi
  path=$(fm_control_harness_turnend_auth_path kimi "$token") || return 1
  [ -n "$path" ] || return 0
  rm -f -- "$path"
}

# The generated hook names are owned by bin/fm-control-lib.sh, so every cleanup
# route removes the same set. This removes them all in one rm for a route that
# owns the copy outright; a route that must preserve tracked project hooks keeps
# that policy at its own call site.
remove_generated_hook_files() {  # <worktree>
  local wt=$1 names rel paths=()
  names=$(fm_control_generated_hook_paths) || return 1
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    paths+=("$wt/$rel")
  done <<EOF
$names
EOF
  [ "${#paths[@]}" -gt 0 ] || return 0
  rm -f "${paths[@]}"
}

retire_busy_state() {
  local state_dir=$1 id=$2 gen=${3:-}
  if [ -n "$gen" ]; then
    "$SCRIPT_DIR/fm-busy-event.sh" retire "$state_dir" "$id" --gen "$gen"
  elif [ -f "$state_dir/$id.busy-gen" ]; then
    "$SCRIPT_DIR/fm-busy-event.sh" retire "$state_dir" "$id" --current-gen
  fi
}

validate_pr_poll_cleanup() {
  local state_dir=$1 id=$2 quarantine state_device artifact has_artifact=0
  fm_task_id_path_safe "$id" || return 0
  quarantine="$state_dir/.pr-check-quarantine"
  if [ "$id" = _noncanonical ] \
    && { [ -e "$quarantine/_noncanonical.diagnostic.pending-noncanonical" ] \
      || [ -L "$quarantine/_noncanonical.diagnostic.pending-noncanonical" ] \
      || [ -e "$quarantine/_noncanonical.diagnostic.noncanonical" ] \
      || [ -L "$quarantine/_noncanonical.diagnostic.noncanonical" ]; }; then
    echo "REFUSED: legacy PR-check quarantine migration is incomplete; preserving task state." >&2
    return 1
  fi
  for artifact in "$state_dir/$id.check.sh" "$state_dir/$id.pr-poll" \
    "$state_dir/$id.pr-poll-registration" "$state_dir/$id.pr-poll-retirement" \
    "$state_dir/$id.check-trust"; do
    [ -e "$artifact" ] || [ -L "$artifact" ] || continue
    has_artifact=1
  done
  if [ -e "$quarantine" ] || [ -L "$quarantine" ]; then
    has_artifact=1
  fi
  [ "$has_artifact" -eq 1 ] || return 0
  [ -d "$state_dir" ] && [ ! -L "$state_dir" ] || return 1
  state_device=$(fm_pr_file_device "$state_dir") || return 1
  for artifact in "$state_dir/$id.check.sh" "$state_dir/$id.pr-poll" \
    "$state_dir/$id.pr-poll-registration" "$state_dir/$id.pr-poll-retirement" \
    "$state_dir/$id.check-trust"; do
    [ -e "$artifact" ] || [ -L "$artifact" ] || continue
    if [ ! -f "$artifact" ] || [ -L "$artifact" ] \
      || [ "$(fm_pr_file_device "$artifact")" != "$state_device" ] \
      || [ "$(fm_pr_file_link_count "$artifact")" != 1 ]; then
      echo "REFUSED: unsafe task PR-check artifact; preserving task state." >&2
      return 1
    fi
  done
  if [ -e "$state_dir/$id.pr-poll-retirement" ] \
    || [ -L "$state_dir/$id.pr-poll-retirement" ]; then
    fm_pr_poll_retirement_state_valid "$state_dir" "$id" || {
      echo "REFUSED: invalid PR-poll retirement receipt; preserving task state." >&2
      return 1
    }
  fi
  [ -e "$quarantine" ] || [ -L "$quarantine" ] || return 0
  if [ ! -d "$state_dir" ] || [ -L "$state_dir" ] \
    || [ ! -d "$quarantine" ] || [ -L "$quarantine" ]; then
    echo "REFUSED: unsafe PR-check quarantine path $quarantine; preserving task state." >&2
    return 1
  fi
  if [ "$(fm_pr_file_device "$quarantine")" != "$state_device" ] \
    || [ "$(fm_pr_file_mode "$quarantine")" != 700 ]; then
    echo "REFUSED: PR-check quarantine is not on the task state device; preserving task state." >&2
    return 1
  fi
  for artifact in "$quarantine/$id."*; do
    [ -e "$artifact" ] || [ -L "$artifact" ] || continue
    if ! fm_pr_private_file_valid "$artifact" 600 "$state_device"; then
      echo "REFUSED: unsafe task quarantine entry; preserving task state." >&2
      return 1
    fi
  done
}

remove_pr_poll_artifacts() {
  local state_dir=$1 id=$2 quarantine artifact
  validate_pr_poll_cleanup "$state_dir" "$id" || return 1
  fm_pr_poll_retirement_recover_one "$state_dir" "$id" "$SCRIPT_DIR/fm-pr-poll.sh" || return 1
  rm -f "$state_dir/$id.check.sh" "$state_dir/$id.pr-poll" \
    "$state_dir/$id.pr-poll-registration" "$state_dir/$id.pr-poll-retirement" \
    "$state_dir/$id.check-trust" || return 1
  if fm_task_id_path_safe "$id"; then
    quarantine="$state_dir/.pr-check-quarantine"
    if [ -d "$quarantine" ] && [ ! -L "$quarantine" ]; then
      for artifact in "$quarantine/$id."*; do
        [ -e "$artifact" ] || [ -L "$artifact" ] || continue
        rm -f -- "$artifact" || return 1
      done
      rmdir "$quarantine" 2>/dev/null || true
    fi
  fi
}

# Resolve the PR number for a worktree branch via gh-axi. Echoes the number on a
# single match and returns 0; returns non-zero on no match or any lookup failure,
# so the caller treats it as "no PR found" (fail-safe).
pr_number_from_branch() {
  local branch=$1 out n
  [ -n "$branch" ] && [ "$branch" != HEAD ] || return 1
  out=$( cd "$WT" && gh-axi pr list --state all --head "$branch" --limit 1 2>/dev/null ) || return 1
  n=$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*\([0-9][0-9]*\),.*/\1/p' | head -1)
  [ -n "$n" ] || return 1
  printf '%s' "$n"
}

pr_number_from_target() {
  local target=$1 n
  case "$target" in
    '' ) return 1 ;;
    *"/pull/"*)
      n=${target##*/pull/}
      n=${n%%[!0-9]*}
      ;;
    [0-9]*)
      n=${target%%[!0-9]*}
      ;;
    *) return 1 ;;
  esac
  [ -n "$n" ] || return 1
  printf '%s' "$n"
}

ensure_commit_object() {
  local target=$1 commit=$2 n
  git -C "$WT" cat-file -e "$commit^{commit}" 2>/dev/null && return 0
  n=$(pr_number_from_target "$target") || return 1
  git -C "$WT" remote get-url origin >/dev/null 2>&1 || return 1
  git -C "$WT" fetch --quiet origin "refs/pull/$n/head" >/dev/null 2>&1 || return 1
  git -C "$WT" cat-file -e "$commit^{commit}" 2>/dev/null
}

patch_id_for_commit() {
  local commit=$1
  git -C "$WT" show --pretty=medium --no-ext-diff "$commit" 2>/dev/null \
    | git patch-id --stable 2>/dev/null \
    | awk 'NR == 1 { print $1 }'
}

unpushed_patches_are_in_pr_head() {
  local pr_head=$1 current base pr_patch_ids commit patch_id unpushed
  current=$(git -C "$WT" rev-parse --verify HEAD 2>/dev/null) || return 1
  base=$(git -C "$WT" merge-base "$current" "$pr_head" 2>/dev/null) || return 1
  pr_patch_ids=$(
    git -C "$WT" log --format=%H "$base..$pr_head" -- 2>/dev/null \
      | while IFS= read -r commit; do
          patch_id_for_commit "$commit"
        done \
      | sed '/^$/d' \
      | sort -u
  ) || return 1
  [ -n "$pr_patch_ids" ] || return 1
  unpushed=$(git -C "$WT" log --format=%H HEAD --not --remotes -- 2>/dev/null) || return 1
  [ -n "$unpushed" ] || return 1
  while IFS= read -r commit; do
    [ -n "$commit" ] || continue
    patch_id=$(patch_id_for_commit "$commit") || return 1
    [ -n "$patch_id" ] || return 1
    printf '%s\n' "$pr_patch_ids" | grep -qxF "$patch_id" || return 1
  done <<EOF
$unpushed
EOF
}

# Is the worktree's PR merged for local work contained in that PR? Resolves the
# PR from the recorded pr= URL first, then from the branch name, and asks GitHub
# for both the PR state and head. Returns non-zero when the PR is not merged, the
# current work is not contained in the PR head, no PR is found, or any gh error
# occurs - the caller then falls back to the content check.
pr_is_merged() {
  local branch=$1 target view state head current
  if [ -n "$PR_URL" ]; then
    target=$PR_URL
  else
    target=$(pr_number_from_branch "$branch") || return 1
  fi
  [ -n "$target" ] || return 1
  view=$(cd "$WT" && gh pr view "$target" --json state,headRefOid -q '.state + "\t" + .headRefOid' 2>/dev/null) || return 1
  state=${view%%$'\t'*}
  head=${view#*$'\t'}
  [ "$state" != "$view" ] || return 1
  case "$state" in
    MERGED|merged) ;;
    *) return 1 ;;
  esac
  [ -n "$head" ] || return 1
  ensure_commit_object "$target" "$head" || return 1
  current=$(git -C "$WT" rev-parse --verify HEAD 2>/dev/null) || return 1
  git -C "$WT" merge-base --is-ancestor "$current" "$head" 2>/dev/null && return 0
  unpushed_patches_are_in_pr_head "$head"
}

# Is the branch's content already present in the up-to-date default branch? Fetches
# first, then 3-way merges the default branch with HEAD: when HEAD introduces nothing
# the default branch does not already contain (e.g. its change landed via squash) the
# merged tree equals the default branch's tree. This isolates branch-only changes, so
# unrelated commits the default branch gained past the merge-base do not count as
# "added". Returns non-zero when inconclusive (no default ref, or a merge conflict),
# so the caller refuses rather than guesses.
content_in_default() {
  local name ref default_tree merged_tree
  name=$(default_branch) || return 1
  if git -C "$WT" remote get-url origin >/dev/null 2>&1; then
    git -C "$WT" fetch --quiet origin "+refs/heads/$name:refs/remotes/origin/$name" >/dev/null 2>&1 || return 1
    ref="refs/remotes/origin/$name"
  elif git -C "$WT" rev-parse --quiet --verify "refs/heads/$name" >/dev/null 2>&1; then
    ref="refs/heads/$name"
  else
    return 1
  fi
  default_tree=$(git -C "$WT" rev-parse --quiet --verify "$ref^{tree}" 2>/dev/null) || return 1
  [ -n "$default_tree" ] || return 1
  merged_tree=$(git -C "$WT" merge-tree --write-tree "$ref" HEAD 2>/dev/null) || return 1
  merged_tree=$(printf '%s\n' "$merged_tree" | head -1)
  [ "$merged_tree" = "$default_tree" ]
}

# Has the worktree's committed work actually LANDED, though its commits are not
# reachable from any remote-tracking branch? True when a merged PR proves the
# current local work is contained in the PR head, OR the content is already in the
# default branch (fallback, which also covers the no-PR and gh-error paths). False
# only for genuinely unlanded work.
work_is_landed() {
  local branch=$1
  pr_is_merged "$branch" && return 0
  content_in_default
}

current_head_in_merged_pr() {
  local branch=$1 target view state head current
  if [ -n "$PR_URL" ]; then
    target=$PR_URL
  else
    target=$(pr_number_from_branch "$branch") || return 1
  fi
  [ -n "$target" ] || return 1
  view=$(cd "$WT" && gh pr view "$target" --json state,headRefOid -q '.state + "\t" + .headRefOid' 2>/dev/null) || return 1
  state=${view%%$'\t'*}
  head=${view#*$'\t'}
  [ "$state" != "$view" ] || return 1
  case "$state" in
    MERGED|merged) ;;
    *) return 1 ;;
  esac
  [ -n "$head" ] || return 1
  ensure_commit_object "$target" "$head" || return 1
  current=$(git -C "$WT" rev-parse --verify HEAD 2>/dev/null) || return 1
  git -C "$WT" merge-base --is-ancestor "$current" "$head" 2>/dev/null
}

# Print the PR of each bin/fm-pr-merge.sh receipt bound to this task's current
# launch: its first receipt and every further-PR receipt beside it. The launch
# is the record's spawned_at=, else its launch receipt's.
launch_merge_receipt_prs() {
  local launch receipt
  launch=$(fm_meta_get "$META" spawned_at)
  [ -n "$launch" ] || launch=$(sed -n 's/^spawned_at=//p' "$STATE/$ID.launch-receipt" 2>/dev/null | tail -1)
  [ -n "$launch" ] || return 0
  for receipt in "$DATA/pr-merges/$ID.receipt" "$DATA/pr-merges/$ID+"*.receipt; do
    [ -f "$receipt" ] && [ ! -L "$receipt" ] || continue
    [ "$(sed -n 's/^task_id=//p' "$receipt" | tail -1)" = "$ID" ] || continue
    [ "$(sed -n 's/^spawned_at=//p' "$receipt" | tail -1)" = "$launch" ] || continue
    sed -n 's/^pr=//p' "$receipt" | tail -1
  done
}

# A task that shipped several PRs has landed only when every PR it recorded -
# its current pr= and each PR its launch's merge receipts name - is merged on
# the forge. One recorded PR leaves every other proof exactly as it was.
multi_pr_landed_gate() {
  local prs url state unmerged=
  [ "$FORCE" != --force ] || return 0
  case "$KIND" in scout|secondmate) return 0 ;; esac
  prs=$({ [ -z "$PR_URL" ] || printf '%s\n' "$PR_URL"; launch_merge_receipt_prs; } | awk 'NF && !seen[$0]++')
  [ "$(printf '%s\n' "$prs" | grep -c .)" -gt 1 ] || return 0
  while IFS= read -r url; do
    state=$(gh pr view "$url" --json state -q .state 2>/dev/null) || state=unknown
    case "$state" in
      MERGED|merged) ;;
      *) unmerged="$unmerged $url (${state:-unknown})" ;;
    esac
  done <<EOF
$prs
EOF
  [ -n "$unmerged" ] || return 0
  echo "REFUSED: task $ID recorded several PRs and not every one is merged:$unmerged" >&2
  echo "Land each recorded PR before cleanup, or get the captain's explicit OK to discard, then --force." >&2
  return 1
}

backlog_refresh_reminder() {
  local pr report_path show task_state row_status evidence pr_state
  local -a done_args
  [ "$KIND" = secondmate ] && return 0
  row_status=$("$SCRIPT_DIR/fm-backlog-integrity.sh" row-state "$ID") || return 1
  if [ "$row_status" = no-backlog ]; then
    printf '%s\n' "Backlog: cleanup for $ID proceeded with no backlog present; there was no lifecycle row to update."
    return 0
  fi
  if [ "$row_status" = absent ]; then
    if [ "$FORCE" = --force ]; then
      printf '%s\n' "Backlog: $ID has no backlog record to update; cleanup proceeded under explicit discard authority."
      return 0
    fi
    if [ -n "$PR_URL" ] && fm_pr_poll_artifacts_valid "$STATE" "$ID" "$SCRIPT_DIR/fm-pr-poll.sh"; then
      evidence=$("$SCRIPT_DIR/fm-backlog-integrity.sh" landed-evidence "$ID" 2>/dev/null) || evidence=
      if [ "$evidence" != merged-pr ] \
        || ! launch_merge_receipt_prs | grep -qxF "$PR_URL"; then
        PRESERVE_PR_POLL=1
        echo "error: task $ID has no backlog record and remains under its armed merge poll; cleanup deferred" >&2
        return 1
      fi
    fi
    evidence=
    if [ "$KIND" = ship ] && [ "$TEARDOWN_COPY_RECORDS_ONLY" != 1 ] && { [ -e "$WT" ] || [ -L "$WT" ]; }; then
      if [ -d "$WT" ] && {
        current_head_in_merged_pr "$(git -C "$WT" rev-parse --abbrev-ref HEAD 2>/dev/null)" \
          || content_in_default
      }; then
        evidence=verified-landed-worktree
      fi
    else
      evidence=$("$SCRIPT_DIR/fm-backlog-integrity.sh" landed-evidence "$ID" 2>/dev/null) || evidence=
    fi
    if [ -z "$evidence" ]; then
      echo "error: task $ID is absent from the backlog and no durable evidence proves its work landed" >&2
      echo "Restore the task's record, or land its work, before cleanup can retire this task's state." >&2
      return 1
    fi
    printf '%s\n' "Backlog: $ID has no backlog record - completed history retention prunes old Done entries - so cleanup proceeded on durable landed-work evidence ($evidence)."
    return 0
  fi
  if fm_tasks_axi_backend_available "$CONFIG"; then
    if [ "$FORCE" = --force ]; then
      "$SCRIPT_DIR/fm-backlog-integrity.sh" failed "$ID" \
        || { echo "error: could not preserve failed backlog outcome for $ID" >&2; return 1; }
      printf '%s\n' "Backlog: $ID was not recorded as Done; unfinished work was returned to Queued."
      return 0
    fi
    case "$KIND" in
      scout)
        report_path="data/$ID/report.md"
        done_args=("done" "$ID" --report "$report_path")
        ;;
      *)
        if [ "$MODE" = local-only ]; then
          done_args=("done" "$ID" --note "local main")
        else
          pr=$PR_URL
          if [ -n "$pr" ]; then
            show=$(cd "$FM_HOME" && tasks-axi show "$ID" --full 2>/dev/null) \
              || { echo "error: could not read backlog state for $ID" >&2; return 1; }
            task_state=$(printf '%s\n' "$show" | sed -n 's/^  state: //p' | head -1)
            if [ "$task_state" = "done" ]; then
              done_args=("done" "$ID" --pr "$pr")
            elif [ "$task_state" = in_flight ] \
              && fm_pr_poll_artifacts_valid "$STATE" "$ID" "$SCRIPT_DIR/fm-pr-poll.sh"; then
              show=
              if fm_pr_url_parse "$pr" && [ "$FM_PR_PROVIDER" = github ]; then
                show=$(gh-axi api "/repos/$FM_PR_OWNER/$FM_PR_REPO/pulls/$FM_PR_NUMBER" \
                  --jq '{state: (if .merged then "merged" else .state end)}' 2>/dev/null) || show=
              fi
              pr_state=$(printf '%s\n' "$show" | sed -n 's/^[[:space:]]*state: //p' | head -1)
              case "$pr_state" in
                closed|CLOSED)
                  echo "error: task $ID PR is closed without merging; cleanup deferred with task records retained" >&2
                  return 1
                  ;;
              esac
              PRESERVE_PR_POLL=1
              printf '%s\n' "Backlog: $ID remains In flight under its armed merge poll; the open PR was not recorded as Done."
              return 0
            else
              echo "error: open PR task $ID has no valid armed merge poll" >&2
              return 1
            fi
          else
            "$SCRIPT_DIR/fm-backlog-integrity.sh" failed "$ID" \
              || { echo "error: could not preserve unfinished backlog outcome for $ID" >&2; return 1; }
            printf '%s\n' "Backlog: $ID was not recorded as Done because no PR was recorded; unfinished work was returned to Queued. Run tasks-axi ready, check date gates, and dispatch only work whose blockers are gone and date is due."
            return 0
          fi
        fi
        ;;
    esac
    "$SCRIPT_DIR/fm-backlog-integrity.sh" "${done_args[@]}" \
      || { echo "error: could not record the completed backlog outcome for $ID" >&2; return 1; }
    printf '%s\n' "Backlog: $ID recorded complete. Run tasks-axi ready for dependency-cleared candidates, check date gates, and dispatch only work whose blockers are gone and date is due."
  else
    printf '%s\n' "Backlog: $ID just finished. Update data/backlog.md - move $ID to Done, keep Done to the 10 most recent, then re-scan Queued and dispatch only work whose blockers are gone and date is due."
  fi
}

path_is_ancestor_of() {
  local ancestor=$1 path=$2
  [ -n "$ancestor" ] || return 1
  [ -n "$path" ] || return 1
  [ "$ancestor" != "$path" ] || return 1
  case "$path" in
    "$ancestor"/*) return 0 ;;
  esac
  return 1
}

removal_target_abs_path() {
  local target=$1
  if [ -d "$target" ]; then
    cd "$target" && pwd -P
  else
    cd "$(dirname "$target")" && printf '%s/%s\n' "$(pwd -P)" "$(basename "$target")"
  fi
}

worktree_registered_for_project() {
  local project=$1 target=$2 abs_target listed line listed_abs
  [ -n "$project" ] || return 1
  [ -d "$project" ] || return 1
  git -C "$project" rev-parse --git-dir >/dev/null 2>&1 || return 1
  abs_target=$(removal_target_abs_path "$target")
  listed=$(git -C "$project" -c core.quotePath=false worktree list --porcelain 2>/dev/null) || return 1
  while IFS= read -r line; do
    case "$line" in
      worktree\ *)
        listed_abs=$(removal_target_abs_path "${line#worktree }" 2>/dev/null || true)
        [ "$listed_abs" = "$abs_target" ] && return 0
        ;;
    esac
  done <<EOF
$listed
EOF
  return 1
}

inspectable_git_worktree() {
  local target=$1 top
  [ -n "$target" ] || return 1
  [ -d "$target" ] || return 1
  top=$(git -C "$target" rev-parse --show-toplevel 2>/dev/null) || return 1
  [ -n "$top" ] || return 1
  [ -d "$top" ] || return 1
  git -C "$top" rev-parse --git-dir >/dev/null 2>&1
}

canonical_existing_dir() {
  local target=$1
  [ -n "$target" ] || return 1
  [ -d "$target" ] || return 1
  ( cd "$target" && pwd -P )
}

retry_wait_secs_is_valid() {
  [[ "$1" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]]
}

STALE_WORKTREE_LOCK_AGE_SECS=${FM_STALE_WORKTREE_LOCK_AGE_SECS:-30}
# Bounded patience window for transient index.lock after killing a crew process.
# New knobs are preferred; FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS remains an alias
# for the per-attempt wait so existing tests and operators keep working.
TREEHOUSE_RETURN_LOCK_RETRIES=${FM_TREEHOUSE_RETURN_LOCK_RETRIES:-3}
TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=${FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS:-${FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS:-1}}
if ! retry_wait_secs_is_valid "$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS"; then
  echo "teardown: invalid treehouse return lock retry wait '$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS'; using 1s" >&2
  TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=1
fi
# Compatibility alias used by the safety-check wait path and older call sites.
STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS
TEARDOWN_TREEHOUSE_LOCK_REFUSED=2
TEARDOWN_FOOTPRINT_REFUSED=5
TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED=3
TEARDOWN_PROCEVENT_RESTORE_FAILED=4

# True when treehouse/git stderr shows the transient index.lock "File exists" race.
# Other return failures must not enter the retry path.
treehouse_return_is_index_lock_error() {
  local text=$1
  printf '%s\n' "$text" | grep -Eq "Unable to create ['\"].*index\\.lock['\"]: File exists"
}

# Absolute path to the git index lock for a worktree/repo dir, or empty when it
# cannot be resolved (dir missing or not a git worktree at all).
worktree_git_lock_path() {
  local dir=$1 lock abs_dir
  [ -n "$dir" ] && [ -d "$dir" ] || return 1
  lock=$(git -C "$dir" rev-parse --git-path index.lock 2>/dev/null) || return 1
  [ -n "$lock" ] || return 1
  case "$lock" in
    /*) printf '%s\n' "$lock" ;;
    *)
      abs_dir=$(canonical_existing_dir "$dir") || return 1
      printf '%s/%s\n' "$abs_dir" "$lock"
      ;;
  esac
}

# The lock-staleness proof (lsof holder check, mtime age, fail-safe defaults)
# is owned by bin/fm-lock-lib.sh's fm_lock_is_provably_stale, sourced above.
# Teardown passes the worktree dir as the companion directory and its own
# STALE_WORKTREE_LOCK_AGE_SECS threshold.

worktree_safety_blocked_by_lock() {
  local reason=$1 lock
  lock=$(worktree_git_lock_path "$WT") || lock=""
  [ -n "$lock" ] && [ -e "$lock" ] || return 1
  echo "teardown: cannot inspect worktree $WT for $reason while git lock $lock is present; checking whether the lock is stale" >&2
  return 0
}

cleanup_stale_lock_for_safety_check() {
  local dir=$1 lock
  lock=$(worktree_git_lock_path "$dir") || lock=""
  [ -n "$lock" ] && [ -e "$lock" ] || return 0

  echo "teardown: worktree safety check blocked by git lock $lock; waiting ${STALE_WORKTREE_LOCK_RETRY_WAIT_SECS}s and retrying (owning process may be exiting)" >&2
  sleep "$STALE_WORKTREE_LOCK_RETRY_WAIT_SECS"

  if [ ! -e "$lock" ]; then
    echo "teardown: worktree safety check lock cleared on its own; retrying safety checks" >&2
    return 0
  fi

  if fm_lock_is_provably_stale "$lock" "$dir" "$STALE_WORKTREE_LOCK_AGE_SECS"; then
    rm -f "$lock"
    echo "teardown: removed provably-stale git lock $lock (age >= ${STALE_WORKTREE_LOCK_AGE_SECS}s, no live holder) and retrying worktree safety checks" >&2
    return 0
  fi

  echo "teardown: worktree safety check blocked by git lock $lock that is not provably stale (may belong to a live process); leaving it in place" >&2
  return "$TEARDOWN_TREEHOUSE_LOCK_REFUSED"
}

# Return a worktree/home via `treehouse return --force`, tolerating a transient or
# stale git index.lock left by a killed crew process. See the script header.
teardown_treehouse_return_attempt() {
  local dir=$1 cd_dir=$2 prune=$3 lease_id=${4:-} safety_check=${5:-} lock
  if [ -n "$prune" ]; then
    lock=$(worktree_git_lock_path "$dir") || return 1
    if [ -e "$lock" ]; then
      printf "fatal: Unable to create '%s': File exists.\n" "$lock" >&2
      return 128
    fi
  fi
  if [ -n "$safety_check" ]; then
    "$safety_check" || return 1
  fi
  teardown_footprint_gate "$dir" || return "$TEARDOWN_FOOTPRINT_REFUSED"
  # A lease-bound copy is returned only under this task's exact lease: the
  # pool itself refuses the return if the copy has since been released or
  # re-leased, so no check-then-return window can reset someone else's copy.
  if [ -n "$lease_id" ]; then
    ( cd "$cd_dir" && treehouse return --force --if-lease-id "$lease_id" "$dir" )
  else
    ( cd "$cd_dir" && treehouse return --force "$dir" )
  fi
}

teardown_treehouse_return() {
  local dir=$1 cd_dir=$2 label=$3 post_cleanup_check=${4:-} prune=${5:-} lease_id=${6:-}
  local out lock attempt=0 max_retries lock_desc return_rc

  if [ -n "$prune" ]; then
    prune=$("$SCRIPT_DIR/fm-pool-build-sweep.sh" --return-copy "$dir" --dry-run) || return 1
  fi

  # Capture stdout+stderr so non-lock failures stay visible and lock failures can
  # be matched by signature even when the lock file is already gone mid-check.
  if out=$( teardown_treehouse_return_attempt "$dir" "$cd_dir" "$prune" "$lease_id" "$post_cleanup_check" 2>&1 ); then
    [ -n "$out" ] && printf '%s\n' "$out"
    return 0
  else
    return_rc=$?
  fi
  [ "$return_rc" -ne "$TEARDOWN_FOOTPRINT_REFUSED" ] || { printf '%s\n' "$out" >&2; return "$return_rc"; }
  [ -n "$out" ] && printf '%s\n' "$out" >&2

  if ! treehouse_return_is_index_lock_error "$out"; then
    return 1
  fi

  lock=$(worktree_git_lock_path "$dir") || lock=""
  if [ -n "$lock" ]; then
    lock_desc=$lock
  else
    lock_desc="index.lock"
  fi

  max_retries=$TREEHOUSE_RETURN_LOCK_RETRIES
  case "$max_retries" in ''|*[!0-9]*) max_retries=3 ;; esac

  while [ "$attempt" -lt "$max_retries" ]; do
    attempt=$(( attempt + 1 ))
    echo "teardown: $label return failed with transient git lock ($lock_desc); waiting ${TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS}s and retrying ($attempt/${max_retries})" >&2
    sleep "$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS"

    if out=$( teardown_treehouse_return_attempt "$dir" "$cd_dir" "$prune" "$lease_id" "$post_cleanup_check" 2>&1 ); then
      [ -n "$out" ] && printf '%s\n' "$out"
      echo "teardown: $label return succeeded on retry; lock cleared on its own" >&2
      return 0
    else
      return_rc=$?
    fi
    [ "$return_rc" -ne "$TEARDOWN_FOOTPRINT_REFUSED" ] || { printf '%s\n' "$out" >&2; return "$return_rc"; }
    [ -n "$out" ] && printf '%s\n' "$out" >&2

    if ! treehouse_return_is_index_lock_error "$out"; then
      echo "teardown: $label return failed with a non-lock error after retry; aborting" >&2
      return 1
    fi
  done

  # Refresh lock path after the patience window; it may have appeared, moved, or
  # cleared while we waited.
  lock=$(worktree_git_lock_path "$dir") || lock=""
  if [ -n "$lock" ] && [ -e "$lock" ]; then
    lock_desc=$lock
    if fm_lock_is_provably_stale "$lock" "$dir" "$STALE_WORKTREE_LOCK_AGE_SECS"; then
      rm -f "$lock"
      echo "teardown: removed provably-stale git lock $lock (age >= ${STALE_WORKTREE_LOCK_AGE_SECS}s, no live holder) and retrying $label return" >&2
      if out=$( teardown_treehouse_return_attempt "$dir" "$cd_dir" "$prune" "$lease_id" "$post_cleanup_check" 2>&1 ); then
        [ -n "$out" ] && printf '%s\n' "$out"
        echo "teardown: $label return succeeded after stale-lock cleanup" >&2
        return 0
      else
        return_rc=$?
      fi
      [ "$return_rc" -ne "$TEARDOWN_FOOTPRINT_REFUSED" ] || { printf '%s\n' "$out" >&2; return "$return_rc"; }
      [ -n "$out" ] && printf '%s\n' "$out" >&2
      echo "teardown: $label return still failing after stale-lock cleanup" >&2
      return 1
    fi

    echo "teardown: $label return failed: git lock $lock_desc persisted across ${max_retries} retries (waiting ${TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS}s each) and is not provably stale (may belong to a live process); leaving it in place" >&2
    return "$TEARDOWN_TREEHOUSE_LOCK_REFUSED"
  fi

  echo "teardown: $label return failed: git index.lock signature persisted across ${max_retries} retries (waiting ${TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS}s each) even after the lock file disappeared" >&2
  return 1
}

# teardown_footprint_gate <worktree>: the footprint post-condition described in
# the script header. Runs the return prune first (unless a git index lock is
# present), then measures what the prune left behind.
teardown_footprint_gate() {
  local wt=$1 budget total lock
  budget=$(fm_pool_copy_budget_bytes) || return 1
  if lock=$(worktree_git_lock_path "$wt") && [ -e "$lock" ]; then
    echo "teardown: git lock $lock is present; measuring the footprint of $wt without its return prune" >&2
  else
    "$SCRIPT_DIR/fm-pool-build-sweep.sh" --return-copy "$wt" || {
      echo "REFUSED: return prune failed for worktree $wt; preserving the copy and task state." >&2
      return 1
    }
  fi
  total=$(fm_pool_footprint_bytes "$wt") || {
    echo "REFUSED: cannot measure the ignored footprint of worktree $wt; preserving the copy and task state." >&2
    return 1
  }
  [ "$total" -gt "$budget" ] || return 0
  if [ "$FOOTPRINT_OVERRIDE" -eq 1 ]; then
    printf '%s footprint-override task=%s worktree=%s footprint_bytes=%s budget_bytes=%s reason=%s\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$ID" "$wt" "$total" "$budget" "$FOOTPRINT_REASON" \
      >> "$STATE/teardown.log" || {
      echo "REFUSED: cannot record the footprint override in $STATE/teardown.log; preserving the copy and task state." >&2
      return 1
    }
    echo "teardown: footprint override accepted for $wt ($(fm_pool_footprint_human "$total") of ignored output against a $(fm_pool_footprint_gb "$budget") GB budget): $FOOTPRINT_REASON" >&2
    return 0
  fi
  {
    echo "REFUSED: copy over footprint budget: worktree $wt still holds $(fm_pool_footprint_human "$total") of ignored output after the return prune (FM_POOL_COPY_BUDGET_GB=$(fm_pool_footprint_gb "$budget") GB)."
    echo "The copy stays out of the pool and task $ID keeps its record; nothing was changed. Largest ignored paths:"
    fm_pool_footprint_report_lines "$wt" 10
    echo "Remove or relocate that output and rerun, or rerun with --footprint-override --reason '<why>' to return it anyway."
  } >&2
  return 1
}

validate_worktree_teardown_safety() {
  local hidden_raw hidden entry tag path flag
  local dirty_raw dirty unpushed_raw unpushed DEFAULT unmerged_raw unmerged branch
  [ -d "$WT" ] || return 0
  [ "$FORCE" != "--force" ] || return 0
  case "$KIND" in
    secondmate|scout) return 0 ;;
  esac

  if ! hidden_raw=$(git -C "$WT" ls-files -v 2>/dev/null); then
    if worktree_safety_blocked_by_lock "hidden index flags"; then
      return "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED"
    fi
    echo "REFUSED: cannot inspect worktree $WT for hidden index flags." >&2
    echo "Restore the git index state, or get the captain's explicit OK to discard, then --force." >&2
    return 1
  fi
  hidden=$(printf '%s\n' "$hidden_raw" | LC_ALL=C grep -E '^[a-zS] ' || true)
  if [ -n "$hidden" ]; then
    echo "REFUSED: worktree $WT has tracked paths hidden from ordinary dirty checks." >&2
    printf '%s\n' "$hidden" | while IFS= read -r entry; do
      tag=${entry%% *}
      path=${entry#? }
      case "$tag" in
        S) flag=skip-worktree ;;
        s) flag="skip-worktree and assume-unchanged" ;;
        *) flag=assume-unchanged ;;
      esac
      printf 'hidden index flag %s: %s\n' "$flag" "$path" >&2
    done
    echo "Clear every listed index flag and inspect the revealed changes before teardown, or get the captain's explicit OK to discard, then --force." >&2
    return 1
  fi

  if ! dirty_raw=$(git -C "$WT" status --porcelain --untracked-files=all 2>/dev/null); then
    if worktree_safety_blocked_by_lock "uncommitted changes"; then
      return "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED"
    fi
    echo "REFUSED: cannot inspect worktree $WT for uncommitted changes." >&2
    echo "Restore the git index state, or get the captain's explicit OK to discard, then --force." >&2
    return 1
  fi
  dirty=$(printf '%s\n' "$dirty_raw" | grep -vE '^\?\? \.fm-(grok|kimi)-turnend$' | head -1 || true)

  if ! unpushed_raw=$(git -C "$WT" log --oneline HEAD --not --remotes -- 2>/dev/null); then
    if worktree_safety_blocked_by_lock "commits not on a remote"; then
      return "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED"
    fi
    echo "REFUSED: cannot inspect worktree $WT for commits not on a remote." >&2
    echo "Restore the git index state, or get the captain's explicit OK to discard, then --force." >&2
    return 1
  fi
  unpushed=$(printf '%s\n' "$unpushed_raw" | head -5)

  if [ -n "$unpushed" ] && [ "$MODE" = local-only ]; then
    DEFAULT=$(default_branch) || { echo "REFUSED: cannot determine default branch for $PROJ; expected origin/HEAD, main, or master." >&2; return 1; }
    if ! unmerged_raw=$(git -C "$WT" log --oneline HEAD --not "$DEFAULT" -- 2>/dev/null); then
      if worktree_safety_blocked_by_lock "commits not on $DEFAULT"; then
        return "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED"
      fi
      echo "REFUSED: cannot inspect worktree $WT for commits not on $DEFAULT." >&2
      echo "Restore the git index state, or get the captain's explicit OK to discard, then --force." >&2
      return 1
    fi
    unmerged=$(printf '%s\n' "$unmerged_raw" | head -5)
    if [ -n "$dirty" ] || [ -n "$unmerged" ]; then
      echo "REFUSED: local-only worktree $WT has work not yet merged into $DEFAULT and not on any remote." >&2
      [ -n "$dirty" ] && printf 'uncommitted changes present: %s\n' "$dirty" >&2
      [ -n "$unmerged" ] && printf 'commits not yet on %s:\n%s\n' "$DEFAULT" "$unmerged" >&2
      echo "Merge the branch into local $DEFAULT first (bin/fm-merge-local.sh after the captain approves), or push to a fork/remote, or get the captain's explicit OK to discard, then --force." >&2
      return 1
    fi
  elif [ -n "$dirty" ]; then
    echo "REFUSED: worktree $WT has uncommitted changes." >&2
    printf 'uncommitted changes present: %s\n' "$dirty" >&2
    echo "Commit them (or get the captain's explicit OK to discard, then --force)." >&2
    return 1
  elif [ -n "$unpushed" ]; then
    branch=${TEARDOWN_WORKTREE_BRANCH_FOR_SAFETY:-}
    if [ -z "$branch" ]; then
      branch=$(git -C "$WT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)
      TEARDOWN_WORKTREE_BRANCH_FOR_SAFETY=$branch
    fi
    if ! work_is_landed "$branch"; then
      echo "REFUSED: worktree $WT has work not on any remote and not landed." >&2
      printf 'unpushed commits:\n%s\n' "$unpushed" >&2
      echo "Push the branch, land its PR, or get the captain's explicit OK to discard, then --force." >&2
      return 1
    fi
  fi
  return 0
}

# Copy-binding check (copy-binding; see the script header). Decides, before
# anything reads or resets the recorded Treehouse copy, whether that copy still
# belongs to THIS task. Sets TEARDOWN_COPY_RECORDS_ONLY=1 when the allocation
# ledger names another task as the copy's current holder, so the remainder of
# teardown retires only this task's own records and endpoint.
TEARDOWN_COPY_RECORDS_ONLY=0

# teardown_copy_other_binder: the id of another record in this home that still
# binds $WT (its worktree= resolves to the same directory and it carries no
# teardown_at=), or nothing. This mirrors the binding rule bin/fm-spawn.sh
# applies before handing out a copy.
teardown_copy_other_binder() {
  local wt_real meta other_id other_wt other_real
  wt_real=$(canonical_existing_dir "$WT") || wt_real=$WT
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    other_id=$(basename "$meta" .meta)
    [ "$other_id" != "$ID" ] || continue
    ! grep -q '^teardown_at=' "$meta" 2>/dev/null || continue
    other_wt=$(fm_meta_get "$meta" worktree)
    [ -n "$other_wt" ] || continue
    other_real=$(canonical_existing_dir "$other_wt") || other_real=$other_wt
    [ "$other_real" = "$wt_real" ] || continue
    printf '%s\n' "$other_id"
    return 0
  done
  return 1
}

# teardown_copy_pool_occupant: what the pool itself says holds $WT. Prints the
# occupant (a lease holder, live processes, or a non-available status) and
# returns 0; prints nothing and returns 0 when the pool reports the copy free;
# returns 1 when the inventory cannot be read or does not list the copy. Parsed
# with node for the same reason bin/fm-spawn.sh parses it that way: jq is not a
# required tool, and a missing parser must never read as a free copy.
teardown_copy_pool_occupant() {
  local inventory wt_real
  wt_real=$(canonical_existing_dir "$WT") || wt_real=$WT
  inventory=$(cd "$PROJ" && treehouse status --json 2>/dev/null) || return 1
  FM_TEARDOWN_POOL_INVENTORY="$inventory" FM_TEARDOWN_COPY="$wt_real" node - <<'NODE'
const fs = require('fs')
let parsed
try { parsed = JSON.parse(process.env.FM_TEARDOWN_POOL_INVENTORY || '') } catch { process.exit(1) }
if (!Array.isArray(parsed)) process.exit(1)
const real = p => { try { return fs.realpathSync(p) } catch { return p } }
const copy = real(process.env.FM_TEARDOWN_COPY)
const entry = parsed.find(e => e && typeof e.path === 'string' && real(e.path) === copy)
if (!entry || typeof entry.status !== 'string' || !Array.isArray(entry.processes)) process.exit(1)
const lease = [entry.lease_holder, entry.lease_id].find(v => typeof v === 'string' && v !== '')
if (lease) process.stdout.write(`pool lease ${lease}\n`)
else if (entry.processes.length > 0) process.stdout.write(`${entry.processes.length} live process(es) the pool reports inside it\n`)
else if (entry.status !== 'available') process.stdout.write(`pool status ${entry.status}\n`)
NODE
}

teardown_copy_records_only() {  # <why>
  echo "teardown: copy already returned; $1 - retiring only task $ID's records, leaving $WT and its processes untouched"
  TEARDOWN_COPY_RECORDS_ONLY=1
}

# teardown_copy_ledger_holder: the task the allocation ledger records as the
# current holder of $WT (see the script header). Prints that id, or nothing
# when no task holds the copy, and returns 0; returns 1 when the ledger cannot
# be read, which the caller treats as unknown.
teardown_copy_ledger_holder() {
  local project
  project=$(meta_value "$META" allocation_project)
  [ -n "$project" ] || project=$PROJ
  "$SCRIPT_DIR/fm-worktree-allocation.sh" holder "$project" "$WT" 2>/dev/null
}

# teardown_copy_pool_lease: the lease the pool currently holds on $WT, as
# "<lease-id>\t<holder>" ("\t" when unleased). Returns 1 when the inventory
# is invalid or neither it nor the containing-pool fallback proves ownership.
teardown_copy_pool_lease() {
  local inventory wt_real
  wt_real=$(canonical_existing_dir "$WT") || wt_real=$WT
  inventory=$(cd "$PROJ" && treehouse status --json 2>/dev/null) || return 1
  FM_TEARDOWN_POOL_INVENTORY="$inventory" FM_TEARDOWN_COPY="$wt_real" FM_TEARDOWN_PROJECT="$PROJ" node - <<'NODE'
const fs = require('fs'), path = require('path'), cp = require('child_process')
let parsed
try { parsed = JSON.parse(process.env.FM_TEARDOWN_POOL_INVENTORY || '') } catch { process.exit(1) }
if (!Array.isArray(parsed)) process.exit(1)
const real = p => { try { return fs.realpathSync(p) } catch { return p } }
const copy = real(process.env.FM_TEARDOWN_COPY)
const clean = v => typeof v === 'string' && !/[\t\r\n]/.test(v)
if (!parsed.every(e => e && typeof e === 'object' && !Array.isArray(e) &&
    clean(e.path) && path.isAbsolute(e.path) && clean(e.status) && e.status !== '' &&
    Array.isArray(e.processes) && clean(e.lease_id) && clean(e.lease_holder) &&
    (e.lease_id === '' || e.lease_holder !== ''))) process.exit(1)
const matches = entries => entries.filter(e => e && typeof e.path === 'string' && path.isAbsolute(e.path) && real(e.path) === copy)
let entries = matches(parsed)
if (entries.length === 0) {
  // Explicit-path Treehouse return first consults <pool>/<slot>/<repo>'s
  // containing pool. Status instead derives today's pool from the project,
  // which can differ after an origin change. Read only that containing state,
  // never scan pools or infer ownership from a slot number.
  try {
    const project = fs.realpathSync(process.env.FM_TEARDOWN_PROJECT)
    const git = (p, ...args) => cp.execFileSync('git', ['-C', p, 'rev-parse', ...args], {encoding:'utf8', stdio:['ignore','pipe','ignore']}).trim()
    const common = p => fs.realpathSync(git(p, '--path-format=absolute', '--git-common-dir'))
    if (copy === project || fs.realpathSync(git(copy, '--show-toplevel')) !== copy || common(copy) !== common(project)) process.exit(1)
    const file = path.join(path.dirname(path.dirname(copy)), 'treehouse-state.json')
    if (!fs.lstatSync(file).isFile()) process.exit(1)
    const state = JSON.parse(fs.readFileSync(file, 'utf8'))
    if (!state || !Array.isArray(state.worktrees)) process.exit(1)
    entries = matches(state.worktrees)
    if (entries.length !== 1) process.exit(1)
    const e = entries[0]
    // State is a different contract from status JSON. Only an intact durable
    // lease at the exact canonical path is evidence for this fallback.
    if (e.path !== copy || e.name !== path.basename(path.dirname(copy)) || e.leased !== true ||
        (e.destroying !== undefined && e.destroying !== false) || !clean(e.lease_id) || e.lease_id === '' ||
        !clean(e.lease_holder) || e.lease_holder === '') process.exit(1)
  } catch { process.exit(1) }
}
if (entries.length !== 1) process.exit(1)
const entry = entries[0]
if (!clean(entry.lease_id) || (entry.lease_id !== '' && !clean(entry.lease_holder))) process.exit(1)
process.stdout.write(`${entry.lease_id}\t${entry.lease_id === '' ? '' : entry.lease_holder}\n`)
NODE
}

# teardown_copy_lease_check: the pool-lease half of the copy-binding check
# (see the script header). Only for a record that carries pool_lease_id=.
teardown_copy_lease_check() {
  local lease pool_lease pool_holder
  if ! lease=$(teardown_copy_pool_lease); then
    echo "REFUSED: task $ID's record binds copy $WT under pool lease $POOL_LEASE_ID, but the pool inventory (treehouse status --json in $PROJ, then the recorded copy's containing pool when omitted) cannot prove its ownership, so whether the pool still holds that lease is unknown." >&2
    echo "Rerun cleanup once the pool answers for the copy; nothing in it was touched." >&2
    return 1
  fi
  pool_lease=${lease%%$'\t'*}
  pool_holder=${lease#*$'\t'}
  if [ "$pool_lease" = "$POOL_LEASE_ID" ]; then
    [ "$pool_holder" = "$ID" ] && return 0
    echo "REFUSED: copy $WT holds task $ID's recorded lease $POOL_LEASE_ID but names ${pool_holder:-no holder} as its holder; reconcile pool ownership before cleanup. --force does not override this." >&2
    return 1
  fi
  if grep -q '^teardown_at=' "$META" 2>/dev/null; then
    if [ -n "$pool_lease" ]; then
      teardown_copy_records_only "held by ${pool_holder:-another holder} under pool lease $pool_lease; this task's lease $POOL_LEASE_ID was released"
    else
      teardown_copy_records_only "its pool lease $POOL_LEASE_ID was released and the pool holds no lease on it"
    fi
    return 0
  fi
  if [ -n "$pool_lease" ]; then
    echo "REFUSED: copy $WT is leased by the pool to ${pool_holder:-another holder} (lease $pool_lease), not under task $ID's recorded lease $POOL_LEASE_ID, yet task $ID has never released it (no teardown_at= in its record)." >&2
  else
    echo "REFUSED: the pool holds no lease on copy $WT, yet task $ID's live record still binds it under lease $POOL_LEASE_ID (no teardown_at= in its record), so the copy was returned outside this task's cleanup." >&2
  fi
  echo "That is a lease inconsistency; reconcile which task owns the copy before cleanup. --force does not override this." >&2
  return 1
}

teardown_copy_binding_check() {
  local branch other='' holder='' ledger_holder occupant lease_proved=0
  inspectable_git_worktree "$WT" || return 0
  if [ -n "$POOL_LEASE_ID" ]; then
    teardown_copy_lease_check || return 1
    [ "$TEARDOWN_COPY_RECORDS_ONLY" != 1 ] || return 0
    # The pool holds this task's own lease on the copy, so its lease and
    # processes are this task's and the occupant read below is not consulted.
    lease_proved=1
  fi
  if ! ledger_holder=$(teardown_copy_ledger_holder); then
    echo "REFUSED: the worktree allocation ledger for $WT cannot be read, so which task holds the copy is unknown." >&2
    echo "Repair the project's ledger under data/worktree-allocations, then rerun cleanup." >&2
    return 1
  fi
  if [ -n "$ledger_holder" ] && [ "$ledger_holder" != "$ID" ]; then
    if grep -q '^teardown_at=' "$META" 2>/dev/null; then
      teardown_copy_records_only "held by $ledger_holder"
      return 0
    fi
    echo "REFUSED: the allocation ledger names task $ledger_holder as the holder of copy $WT, yet task $ID has never released it (no teardown_at= in its record)." >&2
    echo "That is a ledger inconsistency; reconcile which task owns the copy before cleanup. --force does not override this." >&2
    return 1
  fi
  branch=$(git -C "$WT" symbolic-ref --quiet --short HEAD 2>/dev/null) || branch=
  other=$(teardown_copy_other_binder) || other=
  if [ -n "$other" ]; then
    holder="task $other (its record still binds the copy)"
  else
    case "$branch" in
      "fm/$ID") ;;
      fm/*)
        if ! fm_pr_metadata_identity_parse "$META" || [ "$FM_PR_META_BRANCH" != "$branch" ]; then
          holder="task ${branch#fm/} (branch $branch is checked out)"
        fi
        ;;
    esac
  fi
  if [ -z "$holder" ] && [ -z "$ledger_holder" ] && [ "$branch" != "fm/$ID" ] && [ "$lease_proved" -eq 0 ]; then
    if occupant=$(teardown_copy_pool_occupant); then
      [ -z "$occupant" ] || holder=$occupant
    elif grep -q '^teardown_at=' "$META" 2>/dev/null; then
      echo "REFUSED: copy $WT was already released by task $ID, the allocation ledger records no holder for it, and the pool inventory (treehouse status --json in $PROJ) cannot be read or does not list the copy, so it cannot be proved free." >&2
      echo "Rerun cleanup once the pool answers for the copy; nothing in it was touched." >&2
      return 1
    fi
  fi
  if [ -n "$holder" ]; then
    echo "REFUSED: copy $WT is held by $holder, not by task $ID (expected branch fm/$ID)." >&2
    echo "Resetting or returning it would destroy that holder's session; reconcile which task owns the copy before cleanup. --force does not override this." >&2
    return 1
  fi
  return 0
}

# Apply the direct-task copy decision in the child's own home. Dynamic locals
# keep its metadata, sibling bindings and allocation ledger separate from the
# retiring parent, including when the two homes reuse a task id.
TEARDOWN_CHILD_COPY_RECORDS_ONLY=0
teardown_child_copy_binding_check() {  # <home> <meta>
  local child_owner_home=$1 META=$2 ID STATE WT PROJ POOL_LEASE_ID
  local TEARDOWN_COPY_RECORDS_ONLY=0
  local -x FM_HOME=$1 FM_DATA_OVERRIDE="$1/data" FM_STATE_OVERRIDE="$1/state"
  ID=$(basename "$META" .meta)
  STATE="$child_owner_home/state"
  WT=$(meta_value "$META" worktree)
  PROJ=$(meta_value "$META" project)
  POOL_LEASE_ID=$(meta_value "$META" pool_lease_id)
  TEARDOWN_CHILD_COPY_RECORDS_ONLY=0
  teardown_validate_pool_lease || return 1
  teardown_copy_binding_check || return 1
  TEARDOWN_CHILD_COPY_RECORDS_ONLY=$TEARDOWN_COPY_RECORDS_ONLY
}

# Fix 1 (see script header): does the active-or-most-recent no-mistakes run in
# worktree $1 belong to THIS task, and is it parked at a gate awaiting an agent
# that is about to be removed? Prints nothing; returns 0 only on a genuine
# match so the caller knows it is safe to abort - never a guess.
NM_TEARDOWN_TIMEOUT=${FM_TEARDOWN_NM_TIMEOUT:-10}
case "$NM_TEARDOWN_TIMEOUT" in ''|*[!0-9]*) NM_TEARDOWN_TIMEOUT=10 ;; esac
TASK_RUN_ID=
task_status_is_own_parked_run() {  # <worktree> <axi-status-output>
  local wt=$1 out=$2 branch run_id run_branch status outcome awaiting has_gate
  TASK_RUN_ID=
  branch=$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null) || return 1
  [ -n "$branch" ] || return 1
  [ -n "$out" ] || return 1
  run_id=$(fm_nm_strip_quotes "$(fm_nm_field "$out" id)")
  [ -n "$run_id" ] || return 1
  run_branch=$(fm_nm_strip_quotes "$(fm_nm_field "$out" branch)")
  [ -n "$run_branch" ] && [ "$run_branch" = "$branch" ] || return 1
  # Code identity is decided by fm_nm_run_matches_worktree in
  # bin/fm-nm-run-lib.sh: a run that publishes a pipeline_owned relationship is
  # bound by its submitted head, because its own fix tip does not exist here.
  # Both of its failure codes mean "not this task's run", so both leave it be.
  fm_nm_run_matches_worktree "$wt" "$out" || return 1
  outcome=$(fm_nm_strip_quotes "$(fm_nm_field "$out" outcome)")
  [ -z "$outcome" ] || return 1
  status=$(fm_nm_strip_quotes "$(fm_nm_field "$out" status)")
  awaiting=$(printf '%s\n' "$out" | grep -E '^[[:space:]]*awaiting_agent:' | head -1 || true)
  has_gate=$(printf '%s\n' "$out" | grep -Eq '^[[:space:]]*gate:[[:space:]]*' && echo 1 || echo 0)
  case "$status" in
    awaiting_approval|fix_review) TASK_RUN_ID=$run_id; return 0 ;;
  esac
  if [ -n "$awaiting" ] || [ "$has_gate" = 1 ]; then
    TASK_RUN_ID=$run_id
    return 0
  fi
  return 1
}

task_run_is_own_parked_run() {  # <worktree>
  local wt=$1 out
  # Accepted best-effort residual: query failures stay fail-open because making
  # no-mistakes availability a prerequisite would block ship tasks with no run.
  out=$(fm_nm_run "$wt" "$NM_TEARDOWN_TIMEOUT" axi status)
  task_status_is_own_parked_run "$wt" "$out"
}

task_status_is_terminal_run() {  # <axi-status-output> <run-id>
  local out=$1 expected_id=$2 run_id outcome
  run_id=$(fm_nm_strip_quotes "$(fm_nm_field "$out" id)")
  [ "$run_id" = "$expected_id" ] || return 1
  outcome=$(fm_nm_strip_quotes "$(fm_nm_field "$out" outcome)")
  case "$outcome" in
    cancelled|failed|passed|checks-passed) return 0 ;;
  esac
  return 1
}

task_status_is_run_not_found() {  # <status-error> <run-id>
  local actual expected
  actual=$(fm_nm_trim "$1")
  expected=$(printf 'error: "run \\"%s\\" not found"' "$2")
  [ "$actual" = "$expected" ]
}

# Abort THIS task's own parked no-mistakes run before the worker that would
# have answered its gate is removed, so no run is left orphaned holding a
# fleet slot. Only KIND=ship drives a no-mistakes validation of its own
# worktree (scouts and secondmates never do, mirroring bin/fm-crew-state.sh);
# a run not attributed to this exact branch+head is left completely alone.
conclude_task_no_mistakes_run() {  # <worktree>
  local wt=$1 out run_id
  [ "$KIND" = ship ] || return 0
  [ -d "$wt" ] || return 0
  command -v no-mistakes >/dev/null 2>&1 || return 0
  task_run_is_own_parked_run "$wt" || return 0
  run_id=$TASK_RUN_ID
  echo "teardown: no-mistakes run for $ID is parked at a gate; aborting before the worker is removed" >&2
  # Accepted best-effort residual: abort supports run-id targeting but no atomic
  # live-state condition; fully closing the resume race needs upstream compare-and-cancel.
  fm_nm_run_checked "$wt" "$NM_TEARDOWN_TIMEOUT" axi abort --run "$run_id" >/dev/null 2>&1 || true
  if out=$(fm_nm_run_bounded "$wt" "$NM_TEARDOWN_TIMEOUT" axi status --run "$run_id" 2>&1); then
    task_status_is_terminal_run "$out" "$run_id" && return 0
  elif task_status_is_run_not_found "$out" "$run_id"; then
    return 0
  fi
  echo "REFUSED: no-mistakes run for $ID is still parked after axi abort; confirm it stopped (no-mistakes axi status) or abort it manually (no-mistakes axi abort --run <id>) before retrying teardown." >&2
  return 1
}

# Fix 2 (see script header): pids of every process whose CURRENT WORKING
# DIRECTORY is exactly $1 or under it, from one bounded system-wide `lsof -a
# -d cwd` scan (never the recursive +D file-tree walk, which lsof itself
# documents as slow). Never $$ (this script's own pid). Empty output when
# nothing matches; failure means the scan could not establish a safe result.
pids_with_cwd_under() {  # <dir>
  local dir=$1 out pid path line
  [ -n "$dir" ] && [ -d "$dir" ] || return 0
  dir=$(cd "$dir" && pwd -P) || return 1
  out=$(lsof -a -d cwd -Fpn 2>/dev/null) || return 1
  [ -n "$out" ] || return 0
  pid=
  while IFS= read -r line; do
    case "$line" in
      p*)
        pid=${line#p}
        case "$pid" in ''|*[!0-9]*) return 1 ;; esac
        ;;
      fcwd) [ -n "$pid" ] || return 1 ;;
      n*)
        [ -n "$pid" ] || return 1
        path=${line#n}
        case "$path" in
          "$dir"|"$dir"/*)
            [ -n "$pid" ] && [ "$pid" != "$$" ] && printf '%s\n' "$pid"
            ;;
        esac
        ;;
      '') ;;
      *) return 1 ;;
    esac
  done <<EOF
$out
EOF
}

task_process_identity() {  # <pid>
  local pid=$1 proc_root stat_line starttime value
  local -a stat_fields
  proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  if [ -r "$proc_root/$pid/stat" ]; then
    stat_line=$(cat "$proc_root/$pid/stat" 2>/dev/null) || return 1
    read -r -a stat_fields <<< "${stat_line##*)}"
    [ "${#stat_fields[@]}" -ge 20 ] || return 1
    starttime=${stat_fields[19]}
    case "$starttime" in ''|*[!0-9]*) return 1 ;; esac
    printf 'starttime=%s\n' "$starttime"
    return 0
  fi
  value=$(LC_ALL=C ps -p "$pid" -o lstart= 2>/dev/null) || return 1
  value=$(fm_nm_trim "$value")
  [ -n "$value" ] || return 1
  case "$value" in *$'\n'*|*$'\r'*) return 1 ;; esac
  printf 'lstart=%s\n' "$value"
}

task_process_identity_matches() {  # <pid> <identity>
  local current
  current=$(task_process_identity "$1") || return 1
  [ "$current" = "$2" ]
}

task_pid_list_contains() {  # <pid-list> <pid>
  printf '%s\n' "$1" | grep -Fxq "$2"
}

task_pids_under_roots() {  # <dir>...
  TASK_PIDS=
  TASK_PIDS_FAILED_DIR=
  local dir dir_pids pids=""
  for dir in "$@"; do
    [ -n "$dir" ] || continue
    if ! dir_pids=$(pids_with_cwd_under "$dir"); then
      TASK_PIDS_FAILED_DIR=$dir
      return 1
    fi
    pids="$pids
$dir_pids"
  done
  TASK_PIDS=$(printf '%s\n' "$pids" | grep -E '^[0-9]+$' | sort -un || true)
}

reap_task_backend_process_group() {  # <label>
  local label=$1 leader leader_start pgid current_pgid own_pgid
  if [ "$BACKEND" != tmux ]; then
    echo "warning: lsof is unavailable; cannot resolve a process-group fallback for $BACKEND task $ID" >&2
    return 0
  fi
  leader=$(tmux display-message -p -t "$T" '#{pane_pid}' 2>/dev/null) || leader=""
  case "$leader" in ''|*[!0-9]*)
    echo "warning: lsof is unavailable; cannot resolve the tmux pane process group for $ID" >&2
    return 0
    ;;
  esac
  leader_start=$(task_process_identity "$leader") || {
    echo "warning: lsof is unavailable; cannot identify the tmux pane process group for $ID" >&2
    return 0
  }
  pgid=$(ps -o pgid= -p "$leader" 2>/dev/null) || pgid=""
  pgid=$(printf '%s' "$pgid" | tr -d '[:space:]')
  case "$pgid" in ''|*[!0-9]*|0|1)
    echo "warning: lsof is unavailable; cannot resolve the tmux pane process group for $ID" >&2
    return 0
    ;;
  esac
  own_pgid=$(ps -o pgid= -p "$$" 2>/dev/null) || own_pgid=""
  own_pgid=$(printf '%s' "$own_pgid" | tr -d '[:space:]')
  if [ "$pgid" = "$own_pgid" ]; then
    echo "warning: lsof is unavailable; refusing to signal teardown's own process group for $ID" >&2
    return 0
  fi
  task_process_identity_matches "$leader" "$leader_start" || return 0
  current_pgid=$(ps -o pgid= -p "$leader" 2>/dev/null) || current_pgid=""
  current_pgid=$(printf '%s' "$current_pgid" | tr -d '[:space:]')
  [ "$current_pgid" = "$pgid" ] || return 0
  echo "teardown: reaping leaked $label process group for $ID: $pgid" >&2
  kill -TERM -- "-$pgid" 2>/dev/null || true
  sleep 1
  if task_process_identity_matches "$leader" "$leader_start" \
     && [ "$(ps -o pgid= -p "$leader" 2>/dev/null | tr -d '[:space:]')" = "$pgid" ] \
     && kill -0 -- "-$pgid" 2>/dev/null; then
    echo "teardown: force-killing leaked $label process group for $ID: $pgid" >&2
    kill -KILL -- "-$pgid" 2>/dev/null || true
  fi
}

# Reap every process rooted (by cwd) under this task's own worktree or tasktmp
# - both unique per task and never shared - before either is removed. TERM
# first, then KILL after a short grace period for anything still alive; a
# process that exits on its own between the two passes is simply absent from
# the recheck. A missing lsof uses the backend process-group fallback; an lsof
# scan error refuses before destructive teardown.
reap_task_worktree_processes() {  # <label> <dir>...
  local label=$1 pids pid identity current_pids i pass=1 max_passes=3
  local -a tracked_pids tracked_identities remaining_pids remaining_identities
  shift
  if ! command -v lsof >/dev/null 2>&1; then
    reap_task_backend_process_group "$label"
    return 0
  fi
  while [ "$pass" -le "$max_passes" ]; do
    if ! task_pids_under_roots "$@"; then
      echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID (lsof failed); preserving the worktree/tasktmp for manual inspection or retry." >&2
      return 1
    fi
    pids=$TASK_PIDS
    [ -n "$pids" ] || return 0
    tracked_pids=()
    tracked_identities=()
    while IFS= read -r pid; do
      [ -n "$pid" ] || continue
      if ! identity=$(task_process_identity "$pid"); then
        if ! task_pids_under_roots "$@"; then
          echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID (lsof failed); preserving the worktree/tasktmp for manual inspection or retry." >&2
          return 1
        fi
        if task_pid_list_contains "$TASK_PIDS" "$pid"; then
          echo "REFUSED: cannot verify leaked process $pid identity for $ID; preserving the worktree/tasktmp for manual inspection or retry." >&2
          return 1
        fi
        continue
      fi
      tracked_pids+=("$pid")
      tracked_identities+=("$identity")
    done <<EOF
$pids
EOF
    if [ "${#tracked_pids[@]}" -eq 0 ]; then
      pass=$((pass + 1))
      continue
    fi
    if ! task_pids_under_roots "$@"; then
      echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID (lsof failed); preserving the worktree/tasktmp for manual inspection or retry." >&2
      return 1
    fi
    current_pids=$TASK_PIDS
    echo "teardown: reaping leaked $label process(es) for $ID: $(printf '%s' "$pids" | tr '\n' ' ')" >&2
    for i in "${!tracked_pids[@]}"; do
      pid=${tracked_pids[$i]}
      identity=${tracked_identities[$i]}
      if task_pid_list_contains "$current_pids" "$pid" \
         && task_process_identity_matches "$pid" "$identity"; then
        kill -TERM "$pid" 2>/dev/null || true
      fi
    done
    sleep 1
    if ! task_pids_under_roots "$@"; then
      echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID (lsof failed); preserving the worktree/tasktmp for manual inspection or retry." >&2
      return 1
    fi
    current_pids=$TASK_PIDS
    remaining_pids=()
    remaining_identities=()
    for i in "${!tracked_pids[@]}"; do
      pid=${tracked_pids[$i]}
      identity=${tracked_identities[$i]}
      if task_pid_list_contains "$current_pids" "$pid" \
         && task_process_identity_matches "$pid" "$identity"; then
        remaining_pids+=("$pid")
        remaining_identities+=("$identity")
      fi
    done
    if [ "${#remaining_pids[@]}" -gt 0 ]; then
      echo "teardown: force-killing leaked $label process(es) for $ID: ${remaining_pids[*]}" >&2
      if ! task_pids_under_roots "$@"; then
        echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID (lsof failed); preserving the worktree/tasktmp for manual inspection or retry." >&2
        return 1
      fi
      current_pids=$TASK_PIDS
      for i in "${!remaining_pids[@]}"; do
        pid=${remaining_pids[$i]}
        identity=${remaining_identities[$i]}
        if task_pid_list_contains "$current_pids" "$pid" \
           && task_process_identity_matches "$pid" "$identity"; then
          kill -KILL "$pid" 2>/dev/null || true
        fi
      done
    fi
    pass=$((pass + 1))
  done
  if ! task_pids_under_roots "$@"; then
    echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID (lsof failed); preserving the worktree/tasktmp for manual inspection or retry." >&2
    return 1
  fi
  [ -z "$TASK_PIDS" ] && return 0
  echo "REFUSED: leaked $label processes for $ID remain after $max_passes reap attempts; preserving the worktree/tasktmp for manual inspection or retry." >&2
  return 1
}

require_orca_worktree_path_match() {
  local worktree_id=$1 inspected=$2 resolved inspected_abs resolved_abs
  resolved=$(fm_backend_worktree_path orca "$worktree_id") || {
    echo "REFUSED: cannot resolve Orca worktree id $worktree_id to a path; preserving metadata." >&2
    return 1
  }
  inspected_abs=$(canonical_existing_dir "$inspected") || {
    echo "REFUSED: cannot canonicalize inspected worktree ${inspected:-<missing>}; preserving metadata." >&2
    return 1
  }
  resolved_abs=$(canonical_existing_dir "$resolved") || {
    echo "REFUSED: Orca worktree id $worktree_id resolved to uninspectable path ${resolved:-<missing>}; preserving metadata." >&2
    return 1
  }
  if [ "$resolved_abs" != "$inspected_abs" ]; then
    echo "REFUSED: Orca worktree id $worktree_id resolves to $resolved_abs, not inspected worktree $inspected_abs." >&2
    echo "Cannot verify dirty or unlanded work for the worktree Orca would remove; preserving metadata." >&2
    return 1
  fi
}

require_orca_worktree_path_match_if_present() {
  local worktree_id=$1 inspected=$2
  [ -n "$inspected" ] && [ -e "$inspected" ] || return 0
  require_orca_worktree_path_match "$worktree_id" "$inspected"
}

firstmate_home_has_treehouse_slot() {
  local home=$1
  worktree_registered_for_project "$FM_ROOT" "$home"
}

validate_removal_target() {
  local target=$1 label=$2 abs_target abs_home abs_root
  [ -n "$target" ] || return 0
  [ -e "$target" ] || return 0
  abs_target=$(removal_target_abs_path "$target")
  if abs_home=$(cd "$FM_HOME" 2>/dev/null && pwd -P); then
    :
  else
    abs_home=
  fi
  abs_root=$(cd "$FM_ROOT" && pwd -P)
  case "$abs_target" in
    ''|/) echo "REFUSED: unsafe $label removal target $target" >&2; return 1 ;;
  esac
  if [ -n "$abs_home" ] && [ "$abs_target" = "$abs_home" ]; then
    echo "REFUSED: unsafe $label removal target $target is the active firstmate home" >&2
    return 1
  fi
  if [ "$abs_target" = "$abs_root" ]; then
    echo "REFUSED: unsafe $label removal target $target is the firstmate repo" >&2
    return 1
  fi
  if [ -n "$abs_home" ] && path_is_ancestor_of "$abs_target" "$abs_home"; then
    echo "REFUSED: unsafe $label removal target $target is an ancestor of the active firstmate home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_target" "$abs_root"; then
    echo "REFUSED: unsafe $label removal target $target is an ancestor of the firstmate repo" >&2
    return 1
  fi
  if [ -n "$abs_home" ] && path_is_ancestor_of "$abs_home" "$abs_target"; then
    echo "REFUSED: unsafe $label removal target $target is inside the active firstmate home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_root" "$abs_target"; then
    echo "REFUSED: unsafe $label removal target $target is inside the firstmate repo" >&2
    return 1
  fi
  printf '%s\n' "$abs_target"
}

registered_descendant_home_for_removal() {
  local reg=$1 target=$2 line id registered_home registered_abs
  [ -f "$reg" ] || return 1
  if ! secondmate_registry_validate_bindings "$reg" secondmate_registry_path_key; then
    echo "REFUSED: $SECONDMATE_REGISTRY_ERROR" >&2
    return 2
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "- "*)
        secondmate_registry_parse_line "$line" || {
          echo "REFUSED: malformed secondmate registry entry: $line" >&2
          return 2
        }
        id=$SECONDMATE_REGISTRY_ID
        registered_home=$SECONDMATE_REGISTRY_HOME
        registered_abs=$(removal_target_abs_path "$registered_home" 2>/dev/null || true)
        [ -n "$registered_abs" ] || continue
        [ "$registered_abs" = "$target" ] && continue
        if path_is_ancestor_of "$target" "$registered_abs"; then
          printf '%s\t%s\n' "$id" "$registered_abs"
          return 0
        fi
        ;;
    esac
  done < "$reg"
  return 1
}

validate_firstmate_operational_dirs_for_removal() {
  local home=$1 label=$2 name dir abs_home abs_dir
  abs_home=$(removal_target_abs_path "$home")
  for name in data state config projects; do
    dir="$home/$name"
    [ -e "$dir" ] || [ -L "$dir" ] || continue
    if [ -L "$dir" ] && [ ! -e "$dir" ]; then
      echo "REFUSED: unsafe $label $name directory $dir resolves outside the secondmate home" >&2
      return 1
    fi
    if [ -d "$dir" ]; then
      abs_dir=$(cd "$dir" && pwd -P)
    elif [ -e "$dir" ]; then
      echo "REFUSED: unsafe $label $name path $dir is not a directory" >&2
      return 1
    else
      abs_dir=
    fi
    if [ -z "$abs_dir" ] || ! path_is_ancestor_of "$abs_home" "$abs_dir"; then
      echo "REFUSED: unsafe $label $name directory $dir resolves outside the secondmate home" >&2
      return 1
    fi
  done
}

validate_child_worktree_for_removal() {
  local target=$1 project=$2 abs_target abs_home abs_root
  [ -n "$target" ] || return 0
  [ -e "$target" ] || return 0
  abs_target=$(validate_removal_target "$target" "child worktree") || return 1
  if abs_home=$(cd "$FM_HOME" 2>/dev/null && pwd -P); then
    if path_is_ancestor_of "$abs_home" "$abs_target"; then
      echo "REFUSED: unsafe child worktree removal target $target is inside the active firstmate home" >&2
      return 1
    fi
  fi
  abs_root=$(cd "$FM_ROOT" && pwd -P)
  if path_is_ancestor_of "$abs_root" "$abs_target"; then
    echo "REFUSED: unsafe child worktree removal target $target is inside the firstmate repo" >&2
    return 1
  fi
  if ! worktree_registered_for_project "$project" "$target"; then
    echo "REFUSED: unsafe child worktree removal target $target is not a git worktree for ${project:-the recorded project}" >&2
    return 1
  fi
  printf '%s\n' "$abs_target"
}

safe_rm_rf() {
  local target=$1 label=$2
  validate_removal_target "$target" "$label" >/dev/null || return 1
  rm -rf -- "$target"
}

safe_rm_rf_child_worktree() {
  local target=$1 project=$2
  validate_child_worktree_for_removal "$target" "$project" >/dev/null || return 1
  rm -rf -- "$target"
}

validate_firstmate_home_for_removal() {
  local home=$1 label=$2 expected_id=${3:-} abs_home_path marker_id conflict child_id child_home
  [ -n "$home" ] || return 0
  [ -e "$home" ] || return 0
  abs_home_path=$(validate_removal_target "$home" "$label") || return 1
  if [ ! -f "$abs_home_path/$SUB_HOME_MARKER" ]; then
    echo "REFUSED: unsafe $label removal target $home is not a seeded secondmate home" >&2
    return 1
  fi
  if [ -n "$expected_id" ]; then
    marker_id=$(cat "$abs_home_path/$SUB_HOME_MARKER" 2>/dev/null || true)
    if [ "$marker_id" != "$expected_id" ]; then
      echo "REFUSED: unsafe $label removal target $home is marked for secondmate ${marker_id:-unknown}, expected $expected_id" >&2
      return 1
    fi
    if [ -e "$SECONDMATE_REG" ] || [ -L "$SECONDMATE_REG" ]; then
      if ! secondmate_registry_validate_bindings "$SECONDMATE_REG" secondmate_registry_path_key "$expected_id" "$abs_home_path"; then
        case "$SECONDMATE_REGISTRY_ERROR" in
          overlapping\ secondmate\ home\ assignment:*)
            echo "REFUSED: unsafe $label removal target $home contains registered secondmate home; $SECONDMATE_REGISTRY_ERROR" >&2
            ;;
          *) echo "REFUSED: $SECONDMATE_REGISTRY_ERROR" >&2 ;;
        esac
        return 1
      fi
    fi
  fi
  validate_firstmate_operational_dirs_for_removal "$abs_home_path" "$label" || return 1
  conflict=
  if conflict=$(registered_descendant_home_for_removal "$SECONDMATE_REG" "$abs_home_path"); then
    :
  else
    conflict_rc=$?
    [ "$conflict_rc" -eq 1 ] || return 1
  fi
  if [ -z "$conflict" ]; then
    if conflict=$(registered_descendant_home_for_removal "$abs_home_path/data/secondmates.md" "$abs_home_path"); then
      :
    else
      conflict_rc=$?
      [ "$conflict_rc" -eq 1 ] || return 1
    fi
  fi
  if [ -n "$conflict" ]; then
    IFS=$'\t' read -r child_id child_home <<EOF
$conflict
EOF
    echo "REFUSED: unsafe $label removal target $home contains registered secondmate home $child_home for $child_id" >&2
    return 1
  fi
  printf '%s\n' "$abs_home_path"
}

remove_firstmate_home() {
  local home=$1 label=$2 expected_id=${3:-} abs_home_path process_event_backup
  [ -n "$home" ] || return 0
  [ -e "$home" ] || return 0
  abs_home_path=$(validate_firstmate_home_for_removal "$home" "$label" "$expected_id") || return 1
  [ -n "$abs_home_path" ] || return 0
  process_event_backup=$(snapshot_firstmate_home_process_events "$abs_home_path" "$label") || return 1
  if ! cleanup_firstmate_home_process_events "$abs_home_path" "$label"; then
    restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
    return 1
  fi
  if firstmate_home_has_treehouse_slot "$abs_home_path"; then
    command -v treehouse >/dev/null 2>&1 || {
      echo "error: treehouse command not found; cannot return $label $abs_home_path" >&2
      restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
      return 1
    }
    teardown_treehouse_return "$abs_home_path" "$FM_ROOT" "$label" || {
      echo "error: treehouse return failed for $label $abs_home_path; lease may still be held" >&2
      restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
      return 1
    }
    [ -z "$process_event_backup" ] || rm -rf -- "$process_event_backup"
    return 0
  fi
  if safe_rm_rf "$abs_home_path" "$label"; then
    [ -z "$process_event_backup" ] || rm -rf -- "$process_event_backup"
    return 0
  fi
  restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
  return 1
}

firstmate_home_has_process_events() {
  local home=$1 path owner claim_root
  for path in "$home/state/procevent"/*.source "$home/state/procevent"/*.runner; do
    if [ -e "$path" ] || [ -L "$path" ]; then
      return 0
    fi
  done
  claim_root=${FM_PROCEVENT_CLAIM_ROOT:-${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/procevent-claims}
  for path in "$claim_root"/*.claim; do
    [ -f "$path" ] && [ ! -L "$path" ] || continue
    IFS= read -r owner < "$path" 2>/dev/null || continue
    [ "$owner" = "$home" ] && return 0
  done
  return 1
}

snapshot_firstmate_home_process_events() {
  local home=$1 label=$2 backup path
  if ! firstmate_home_has_process_events "$home"; then
    printf '\n'
    return 0
  fi
  backup=$(umask 077; mktemp -d "${home%/*}/.fm-procevent-restore.XXXXXX") || {
    echo "REFUSED: cannot stage recoverable process-event state for $label $home" >&2
    return 1
  }
  for path in "$home/state/procevent"/*.source; do
    [ -e "$path" ] || continue
    if [ ! -f "$path" ] || [ -L "$path" ] || ! cp -p -- "$path" "$backup/"; then
      rm -rf -- "$backup"
      echo "REFUSED: cannot preserve process-event registrations for $label $home" >&2
      return 1
    fi
  done
  printf '%s\n' "$backup"
}

restore_firstmate_home_process_events() {
  local home=$1 label=$2 backup=$3 reg source tmp runner
  [ -n "$backup" ] || return 0
  [ -d "$backup" ] && [ ! -L "$backup" ] || {
    echo "error: process-event restoration failed for $label $home; recovery backup is unavailable at $backup" >&2
    return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
  }
  reg="$home/state/procevent"
  (umask 077; mkdir -p "$reg") || {
    echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
    return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
  }
  [ -d "$reg" ] && [ ! -L "$reg" ] || {
    echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
    return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
  }
  for source in "$backup"/*.source; do
    [ -e "$source" ] || continue
    [ -f "$source" ] && [ ! -L "$source" ] || {
      echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
      return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
    }
    tmp=$(umask 077; mktemp "$reg/.restore.XXXXXX") || {
      echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
      return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
    }
    if ! cp -- "$source" "$tmp" || ! chmod 0600 "$tmp" || ! mv -f -- "$tmp" "$reg/${source##*/}"; then
      rm -f -- "$tmp"
      echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
      return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
    fi
  done
  runner="$home/bin/fm-procevent.sh"
  if [ ! -f "$runner" ] || [ -L "$runner" ] || [ ! -x "$runner" ]; then
    runner="$SCRIPT_DIR/fm-procevent.sh"
  fi
  if ! FM_HOME="$home" FM_ROOT_OVERRIDE="$FM_ROOT" "$runner" reconcile >/dev/null; then
    echo "error: process-event restoration could not rearm $label $home; active waits may remain retired; recover registrations from $backup" >&2
    return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
  fi
  rm -rf -- "$backup"
}

cleanup_firstmate_home_process_events() {
  local home=$1 label=$2 runner="$1/bin/fm-procevent.sh"
  firstmate_home_has_process_events "$home" || return 0
  if [ ! -f "$runner" ] || [ -L "$runner" ] || [ ! -x "$runner" ]; then
    echo "REFUSED: $label $home has process-event state but no sweep-capable bin/fm-procevent.sh; restore the home script and rerun teardown" >&2
    return 1
  fi
  if ! FM_HOME="$home" FM_ROOT_OVERRIDE="$home" "$runner" sweep-home; then
    echo "REFUSED: process-event cleanup is incomplete for $label $home; preserving the home, lease, and retirement records for retry" >&2
    return 1
  fi
  if firstmate_home_has_process_events "$home"; then
    echo "REFUSED: process-event state remains for $label $home after its bounded sweep; preserving the home, lease, and retirement records for retry" >&2
    return 1
  fi
}

preflight_firstmate_home_process_events() {
  local home=$1 label=$2 runner="$1/bin/fm-procevent.sh"
  firstmate_home_has_process_events "$home" || return 0
  if [ ! -f "$runner" ] || [ -L "$runner" ] || [ ! -x "$runner" ]; then
    echo "REFUSED: $label $home has process-event state but no sweep-capable bin/fm-procevent.sh; restore the home script and rerun teardown" >&2
    return 1
  fi
  if ! FM_HOME="$home" FM_ROOT_OVERRIDE="$home" "$runner" sweep-home --preflight >/dev/null; then
    echo "REFUSED: process-event cleanup cannot safely proceed for $label $home; preserving the home, lease, and retirement records for retry" >&2
    return 1
  fi
}

preflight_firstmate_home_process_event_tree() {
  local home=$1 label=$2 sub_state child_meta child_kind child_home child_wt child_id
  sub_state="$home/state"
  if [ -d "$sub_state" ]; then
    for child_meta in "$sub_state"/*.meta; do
      [ -e "$child_meta" ] || continue
      child_kind=$(meta_value "$child_meta" kind)
      [ "$child_kind" = secondmate ] || continue
      child_id=$(basename "$child_meta" .meta)
      child_wt=$(meta_value "$child_meta" worktree)
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      preflight_firstmate_home_process_event_tree "$child_home" "child firstmate home for $child_id" || return 1
    done
  fi
  preflight_firstmate_home_process_events "$home" "$label"
}

freeze_firstmate_home_task_set() {
  local retiring_home=$1 sub_state task_set_lock
  sub_state="$retiring_home/state"
  if [ -L "$sub_state" ]; then
    echo "REFUSED: secondmate home $retiring_home has a symbolic-link state path at $sub_state; teardown changed nothing" >&2
    return 1
  fi
  if [ -e "$sub_state" ] && [ ! -d "$sub_state" ]; then
    echo "REFUSED: secondmate home $retiring_home has a non-directory state path at $sub_state; teardown changed nothing" >&2
    return 1
  fi
  if ! mkdir -p -- "$sub_state"; then
    echo "REFUSED: secondmate home $retiring_home state directory could not be established at $sub_state; teardown changed nothing" >&2
    return 1
  fi
  if [ -L "$sub_state" ] || [ ! -d "$sub_state" ]; then
    echo "REFUSED: secondmate home $retiring_home state path is not a safe directory at $sub_state; teardown changed nothing" >&2
    return 1
  fi
  # Freeze membership before an empty check or descendant enumeration. Taken
  # parent before child and held until exit; fm_task_set_lock_path owns why.
  task_set_lock=$(fm_task_set_lock_path "$sub_state") || {
    echo "REFUSED: secondmate home $retiring_home has an invalid task-set lock path; teardown changed nothing" >&2
    return 1
  }
  if ! fm_lock_try_acquire "$task_set_lock"; then
    echo "REFUSED: secondmate home $retiring_home is publishing a task right now (task-set lock is held); teardown changed nothing" >&2
    return 1
  fi
  DESCENDANT_LOCK_PATHS+=("$task_set_lock")
}

collect_descendant_task_locks() {
  local home=$1 sub_state child_meta child_id child_kind child_wt child_home
  local -a child_ids
  sub_state="$home/state"
  freeze_firstmate_home_task_set "$home" || return 1
  child_ids=()
  for child_meta in "$sub_state"/*.meta; do
    [ -e "$child_meta" ] || continue
    child_ids+=("$(basename "$child_meta" .meta)")
  done
  [ "${#child_ids[@]}" -gt 0 ] || return 0
  while IFS= read -r child_id; do
    child_meta="$sub_state/$child_id.meta"
    child_kind=$(meta_value "$child_meta" kind)
    [ -n "$child_kind" ] || child_kind=ship
    child_home=
    if [ "$child_kind" = secondmate ]; then
      child_wt=$(meta_value "$child_meta" worktree)
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
    fi
    DESCENDANT_TASK_STATES+=("$sub_state")
    DESCENDANT_TASK_IDS+=("$child_id")
    DESCENDANT_TASK_KINDS+=("$child_kind")
    DESCENDANT_TASK_HOMES+=("$child_home")
    [ "$child_kind" != secondmate ] \
      || collect_descendant_task_locks "$child_home" \
      || return 1
  done < <(printf '%s\n' "${child_ids[@]}" | LC_ALL=C sort)
}

preflight_descendant_task_locks() {
  local home=$1 i state task_id meta control_lock meta_lock kind child_wt child_home
  DESCENDANT_TASK_STATES=()
  DESCENDANT_TASK_IDS=()
  DESCENDANT_TASK_KINDS=()
  DESCENDANT_TASK_HOMES=()
  collect_descendant_task_locks "$home" || return 1
  # Acquisition order, which every other holder of these locks must match so
  # they cannot cycle: each home's task-set lock first (parent home before child
  # home, during collection above), then per-task locks in that same
  # parent-before-child preorder, sorted by id within each home, each control
  # lock before its matching metadata lock. No child lock holder ever reaches
  # back for a parent lock. bin/fm-spawn.sh takes the same task-set lock before
  # its own per-task locks when it publishes a fresh record.
  for ((i=0; i < ${#DESCENDANT_TASK_IDS[@]}; i++)); do
    state=${DESCENDANT_TASK_STATES[$i]}
    task_id=${DESCENDANT_TASK_IDS[$i]}
    meta="$state/$task_id.meta"
    control_lock="$state/.control-$task_id.lock"
    meta_lock=$(fm_meta_lock_path "$meta") || {
      echo "REFUSED: descendant task $task_id has an invalid metadata lock path; teardown changed nothing" >&2
      return 1
    }
    if ! fm_lock_try_acquire "$control_lock"; then
      echo "REFUSED: descendant task $task_id has a lifecycle action in flight (control lock is held); teardown changed nothing" >&2
      return 1
    fi
    DESCENDANT_LOCK_PATHS+=("$control_lock")
    if ! fm_lock_try_acquire "$meta_lock"; then
      echo "REFUSED: descendant task $task_id has a metadata update in flight (metadata lock is held); teardown changed nothing" >&2
      return 1
    fi
    DESCENDANT_LOCK_PATHS+=("$meta_lock")
    [ -f "$meta" ] || {
      echo "REFUSED: descendant task $task_id changed while teardown acquired its locks; teardown changed nothing" >&2
      return 1
    }
    kind=$(meta_value "$meta" kind)
    [ -n "$kind" ] || kind=ship
    [ "$kind" = "${DESCENDANT_TASK_KINDS[$i]}" ] || {
      echo "REFUSED: descendant task $task_id changed kind while teardown acquired its locks; teardown changed nothing" >&2
      return 1
    }
    if [ "$kind" = secondmate ]; then
      child_wt=$(meta_value "$meta" worktree)
      child_home=$(meta_value "$meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      [ "$child_home" = "${DESCENDANT_TASK_HOMES[$i]}" ] || {
        echo "REFUSED: descendant task $task_id changed home while teardown acquired its locks; teardown changed nothing" >&2
        return 1
      }
    fi
  done
}

# Dynamic scope isolates the child's recorded allocation and endpoint from
# the parent, including when the child copy has already been returned/reused.
teardown_child_task_tmp() {  # <home> <meta> [cleanup]
  local META=$2 ID TASK_TMP TASK_TMP_OWNER TASK_TMP_HOME TASK_TMP_STATE BACKEND T
  ID=$(basename "$META" .meta)
  capture_task_tmp_owner "$1" "$1/state" || return 1
  [ "${3:-}" = cleanup ] && [ -n "$TASK_TMP" ] || return 0
  BACKEND=$(fm_backend_of_meta "$META")
  T=$(fm_backend_target_of_meta "$META")
  reap_task_worktree_processes temporary-root "$TASK_TMP" || return 1
  validate_task_tmp_owner || return 1
  [ -z "$TASK_TMP" ] || rm -rf -- "$TASK_TMP"
}

validate_firstmate_home_children_removal() {
  local home=$1 sub_state child_meta child_id child_wt child_proj child_kind child_home child_backend child_orca_worktree_id
  sub_state="$home/state"
  [ -d "$sub_state" ] || return 0
  for child_meta in "$sub_state"/*.meta; do
    [ -e "$child_meta" ] || continue
    child_id=$(basename "$child_meta" .meta)
    fm_backend_validate_task_endpoint "$child_meta" "$child_id" || return 1
    validate_pr_poll_cleanup "$sub_state" "$child_id" || return 1
    teardown_child_task_tmp "$home" "$child_meta" || return 1
    child_wt=$(meta_value "$child_meta" worktree)
    child_kind=$(meta_value "$child_meta" kind)
    [ -n "$child_kind" ] || child_kind=ship
    child_backend=$(fm_backend_of_meta "$child_meta")
    if [ "$child_kind" = secondmate ]; then
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      validate_firstmate_home_for_removal "$child_home" "child firstmate home" "$child_id" >/dev/null || return 1
      validate_firstmate_home_children_removal "$child_home" || return 1
    elif [ "$child_backend" = orca ]; then
      child_orca_worktree_id=$(require_orca_worktree_id "$child_meta") || return 1
      if [ -n "$child_wt" ] && [ -e "$child_wt" ]; then
        child_proj=$(meta_value "$child_meta" project)
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
        require_orca_worktree_path_match "$child_orca_worktree_id" "$child_wt" || return 1
      fi
    elif [ -n "$child_wt" ] && [ -e "$child_wt" ]; then
      child_proj=$(meta_value "$child_meta" project)
      validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
      teardown_child_copy_binding_check "$home" "$child_meta" || return 1
    fi
  done
}

TEARDOWN_HERDR_LOCK_RECORDS=
teardown_release_herdr_locks() {
  local lock_session lock_path
  [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ] || return 0
  while IFS=$'\t' read -r lock_session lock_path; do
    [ -n "$lock_path" ] || continue
    fm_lock_release "$lock_path" || true
  done <<FMEOF
$TEARDOWN_HERDR_LOCK_RECORDS
FMEOF
  TEARDOWN_HERDR_LOCK_RECORDS=
}

teardown_herdr_session_lock_held() {  # <session>
  local session=$1 lock_session lock_path
  [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ] || return 1
  while IFS=$'\t' read -r lock_session lock_path; do
    [ "$lock_session" != "$session" ] || return 0
  done <<FMEOF
$TEARDOWN_HERDR_LOCK_RECORDS
FMEOF
  return 1
}

teardown_herdr_require_prerequisites() {  # <task-id>
  local task_id=$1 prerequisite
  if ! fm_backend_source herdr; then
    echo "error: herdr teardown prerequisites are unavailable for $task_id; nothing was changed - restore the adapter and rerun teardown" >&2
    return 1
  fi
  for prerequisite in \
    fm_backend_herdr_parse_target \
    fm_backend_herdr_pane_presence_state \
    fm_backend_herdr_workspace_presence_state \
    fm_backend_herdr_endpoint_confirmed_gone \
    fm_backend_herdr_explicit_close_pane_confirmed \
    fm_backend_herdr_presentation_session_lock_path \
    fm_backend_herdr_presentation_lock_resolve_knobs \
    fm_backend_herdr_presentation_lock_queue; do
    if ! declare -F "$prerequisite" >/dev/null 2>&1; then
      echo "error: herdr teardown prerequisites are unavailable for $task_id; nothing was changed - restore the adapter and rerun teardown" >&2
      return 1
    fi
  done
  if ! declare -F fm_lock_try_acquire >/dev/null 2>&1; then
    # shellcheck source=bin/fm-wake-lib.sh
    . "$SCRIPT_DIR/fm-wake-lib.sh"
  fi
  if ! declare -F fm_lock_try_acquire >/dev/null 2>&1 \
    || ! declare -F fm_lock_release >/dev/null 2>&1; then
    echo "error: herdr teardown lock machinery is unavailable for $task_id; nothing was changed - restore the lock support and rerun teardown" >&2
    return 1
  fi
}

teardown_herdr_preflight_target() {  # <target> <task-id>
  local target=$1 task_id=$2 session pane presence lock_path verified_lock_path lock_session held_path queue_polls
  teardown_herdr_require_prerequisites "$task_id" || return 1
  if ! fm_backend_herdr_parse_target "$target"; then
    echo "error: herdr endpoint $target for $task_id could not be parsed exactly; nothing was changed - repair the endpoint metadata and rerun teardown" >&2
    return 1
  fi
  session=$FM_BACKEND_HERDR_SESSION
  pane=$FM_BACKEND_HERDR_PANE
  presence=$(fm_backend_herdr_pane_presence_state "$session" "$pane")
  case "$presence" in
    dead|present) ;;
    *)
      echo "error: herdr endpoint $target for $task_id has ambiguous structured presence; nothing was changed - restore reliable endpoint inspection and rerun teardown" >&2
      return 1
      ;;
  esac
  if ! lock_path=$(fm_backend_herdr_presentation_session_lock_path "$session"); then
    echo "error: herdr session presentation lock could not be resolved for $task_id; nothing was changed - rerun teardown once the session is reachable and unambiguous" >&2
    return 1
  fi
  if [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ]; then
    while IFS=$'\t' read -r lock_session held_path; do
      if [ "$lock_session" = "$session" ]; then
        if [ "$held_path" != "$lock_path" ]; then
          echo "error: herdr session presentation lock changed during preflight for $task_id; nothing was changed - rerun teardown once session identity is stable" >&2
          return 1
        fi
        return 0
      fi
    done <<FMEOF
$TEARDOWN_HERDR_LOCK_RECORDS
FMEOF
  fi
  # Teardown cannot degrade: refusing here means the operator must rerun it by
  # hand, so this queues behind a healthy holder for the adapter-owned budget
  # rather than giving up while a concurrent teardown is still legitimately
  # inside its own destructive sequence.
  # That full budget applies only while this teardown holds no session
  # presentation lock yet. Once one is held, every further lock uses the
  # adapter's short held bound: a forced secondmate teardown takes the parent
  # session's lock and then queues on each child endpoint's own session lock,
  # and each child's session comes from its parsed endpoint rather than the
  # environment, so two concurrent forced teardowns spanning several sessions
  # have no common acquisition order. Waiting the full budget while holding
  # another session's lock would stretch that cycle from seconds to minutes for
  # no benefit, while the short bound is exactly the prior behavior.
  fm_backend_herdr_presentation_lock_resolve_knobs
  queue_polls=
  if [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ]; then
    queue_polls=$FM_BACKEND_HERDR_PRESENTATION_LOCK_HELD_BUDGET
  fi
  if fm_backend_herdr_presentation_lock_queue "$lock_path" "teardown of $task_id" "$queue_polls"; then
    if ! verified_lock_path=$(fm_backend_herdr_presentation_session_lock_path "$session") \
      || [ "$verified_lock_path" != "$lock_path" ]; then
      fm_lock_release "$lock_path" || true
      echo "error: herdr session presentation lock changed during preflight for $task_id; nothing was changed - rerun teardown once session identity is stable" >&2
      return 1
    fi
    if [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ]; then
      TEARDOWN_HERDR_LOCK_RECORDS="$TEARDOWN_HERDR_LOCK_RECORDS
$session	$lock_path"
    else
      TEARDOWN_HERDR_LOCK_RECORDS="$session	$lock_path"
    fi
    return 0
  fi
  echo "error: herdr session presentation lock is contended for $task_id; nothing was changed - rerun teardown once the contention clears" >&2
  return 1
}

preflight_firstmate_home_herdr_children() {  # <home>
  local home=$1 sub_state child_meta child_id child_backend child_target child_kind child_home child_wt
  sub_state="$home/state"
  [ -d "$sub_state" ] || return 0
  for child_meta in "$sub_state"/*.meta; do
    [ -e "$child_meta" ] || continue
    child_id=$(basename "$child_meta" .meta)
    fm_backend_validate_task_endpoint "$child_meta" "$child_id" || return 1
    child_backend=$FM_BACKEND_VALIDATED_BACKEND
    child_target=$FM_BACKEND_VALIDATED_TARGET
    if [ "$child_backend" = herdr ]; then
      teardown_herdr_preflight_target "$child_target" "$child_id" || return 1
    fi
    child_kind=$(meta_value "$child_meta" kind)
    [ -n "$child_kind" ] || child_kind=ship
    if [ "$child_kind" = secondmate ]; then
      child_wt=$(meta_value "$child_meta" worktree)
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      preflight_firstmate_home_herdr_children "$child_home" || return 1
    fi
  done
}

cleanup_firstmate_home_children() {
  local home=$1 sub_state child_meta child_id child_t child_wt child_proj child_kind child_home child_backend child_orca_worktree_id child_busy_gen child_records_only child_lease child_allocation_project
  sub_state="$home/state"
  [ -d "$sub_state" ] || return 0
  for child_meta in "$sub_state"/*.meta; do
    [ -e "$child_meta" ] || continue
    child_id=$(basename "$child_meta" .meta)
    child_wt=$(meta_value "$child_meta" worktree)
    child_proj=$(meta_value "$child_meta" project)
    child_kind=$(meta_value "$child_meta" kind)
    [ -n "$child_kind" ] || child_kind=ship
    child_backend=$(fm_backend_of_meta "$child_meta")
    if [ "$child_backend" = orca ]; then
      child_t=$(meta_value "$child_meta" terminal)
    else
      child_t=$(fm_backend_target_of_meta "$child_meta")
    fi
    if [ "$child_backend" = orca ] && [ "$child_kind" != secondmate ]; then
      child_orca_worktree_id=$(require_orca_worktree_id "$child_meta") || return 1
      if [ -n "$child_wt" ] && [ -e "$child_wt" ]; then
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
      fi
    fi
    child_records_only=0
    child_lease=$(meta_value "$child_meta" pool_lease_id)
    if [ "$child_kind" != secondmate ] && [ "$child_backend" != orca ]; then
      teardown_child_copy_binding_check "$home" "$child_meta" || return 1
      child_records_only=$TEARDOWN_CHILD_COPY_RECORDS_ONLY
    fi
    if [ -n "$child_t" ]; then
      if [ "$child_backend" = herdr ]; then
        fm_backend_herdr_parse_target "$child_t" || return 1
        if ! teardown_herdr_session_lock_held "$FM_BACKEND_HERDR_SESSION"; then
          echo "error: herdr session presentation lock is not held for child $child_id; retaining that child's durable identity records and stopping forced cleanup" >&2
          return 1
        fi
        fm_backend_herdr_kill_serialized "$FM_BACKEND_HERDR_SESSION" "$FM_BACKEND_HERDR_PANE" 2>/dev/null || true
        if ! fm_backend_herdr_endpoint_confirmed_gone "$child_t"; then
          echo "error: herdr pane $child_t for child $child_id is not confirmed gone; retaining that child's durable identity records and stopping forced cleanup" >&2
          return 1
        fi
      elif [ "$child_backend" = zellij ]; then
        # Zellij titles are scoped by the owning home tag, so forced secondmate
        # cleanup must verify child tabs as that child home, not the parent.
        ( unset FM_ROOT_OVERRIDE; FM_HOME=$home FM_ROOT=$home fm_backend_kill "$child_backend" "$child_t" "$(meta_value "$child_meta" zellij_tab_id)" "fm-$child_id" ) 2>/dev/null || true
      else
        fm_backend_kill "$child_backend" "$child_t" "$(meta_value "$child_meta" zellij_tab_id)" "fm-$child_id" 2>/dev/null || true
      fi
    fi
    # The endpoint is closed; reap and remove only this child's owned root
    # while its home/state identity and durable allocation record still exist.
    teardown_child_task_tmp "$home" "$child_meta" cleanup || return 1
    if [ "$child_kind" = secondmate ]; then
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      if [ -n "$child_home" ] && [ -d "$child_home" ]; then
        cleanup_firstmate_home_children "$child_home" || return $?
        remove_firstmate_home "$child_home" "child firstmate home" "$child_id" || return $?
      fi
    elif [ "$child_backend" = orca ]; then
      if [ -n "$child_wt" ] && [ -d "$child_wt" ]; then
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
        remove_generated_hook_files "$child_wt"
      fi
      fm_backend_remove_worktree "$child_backend" "$child_orca_worktree_id" || return 1
    elif [ "$child_records_only" = 1 ]; then
      : # Only this child's endpoint and records are retired; the copy is released.
    elif [ -n "$child_wt" ] && [ -d "$child_wt" ]; then
      validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
      remove_generated_hook_files "$child_wt"
      if [ -n "$child_proj" ] && [ -d "$child_proj" ] && command -v treehouse >/dev/null 2>&1; then
        # Never replace a pool ownership refusal (or another return failure)
        # with raw deletion. Preserve the child's records for an honest retry.
        teardown_treehouse_return "$child_wt" "$child_proj" "child worktree" "" "" "$child_lease" || return $?
        if [ -n "$(meta_value "$child_meta" worktree_allocation)" ]; then
          child_allocation_project=$(meta_value "$child_meta" allocation_project)
          [ -n "$child_allocation_project" ] || child_allocation_project=$child_proj
          FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" FM_STATE_OVERRIDE="$sub_state" \
            "$SCRIPT_DIR/fm-worktree-allocation.sh" release "$child_id" "$child_allocation_project" "$child_wt" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" || return 1
        fi
      else
        safe_rm_rf_child_worktree "$child_wt" "$child_proj"
      fi
    fi
    remove_grok_turnend_auth "$sub_state" "$child_id" || return 1
    remove_kimi_turnend_auth "$sub_state" "$child_id" || return 1
    remove_pr_poll_artifacts "$sub_state" "$child_id" || return 1
    child_busy_gen=$(meta_value "$child_meta" busy_gen)
    if [ -z "$child_busy_gen" ]; then
      child_busy_gen=$(cat "$sub_state/$child_id.busy-gen" 2>/dev/null || true)
    fi
    retire_busy_state "$sub_state" "$child_id" "$child_busy_gen" || return 1
    status_retire_presentation_task "$sub_state" "$child_id" || return 1
    rm -f "$sub_state/$child_id.turn-ended" "$sub_state/$child_id.turn-progress" \
      "$sub_state/$child_id.meta" "$sub_state/$child_id.pi-ext.ts" \
      "$sub_state/$child_id.grok-turnend-token" "$sub_state/$child_id.kimi-turnend-token" \
      "$sub_state/$child_id.muse-session" "$sub_state/$child_id.muse-session-current" \
      "$sub_state/$child_id.cursor-session" "$sub_state/$child_id.codex-session"
  done
}

remove_secondmate_registry_entry() {
  local id=$1 tmp lock rc=0
  [ -f "$SECONDMATE_REG" ] || return 0
  lock=$(secondmate_registry_lock_path "$STATE")
  fm_lock_acquire_wait "$lock" || return 1
  tmp="$SECONDMATE_REG.tmp.$$"
  grep -vE "^- $id( |$)" "$SECONDMATE_REG" > "$tmp" || true
  mv "$tmp" "$SECONDMATE_REG" || rc=$?
  fm_lock_release "$lock"
  return "$rc"
}

validate_pr_poll_cleanup "$STATE" "$ID" || exit 1

if [ "$KIND" = secondmate ]; then
  [ -n "$HOME_PATH" ] || HOME_PATH=$WT
  validate_firstmate_home_for_removal "$HOME_PATH" "secondmate home" "$ID" >/dev/null || exit 1
  if [ "$FORCE" = "--force" ]; then
    validate_firstmate_home_children_removal "$HOME_PATH" || exit 1
    preflight_descendant_task_locks "$HOME_PATH" || exit 1
    validate_firstmate_home_children_removal "$HOME_PATH" || exit 1
    if [ "$BACKEND" = herdr ]; then
      teardown_herdr_preflight_target "$T" "$ID" || exit 1
    fi
    preflight_firstmate_home_herdr_children "$HOME_PATH" || exit 1
  else
    # Normal retirement only needs the owning home's membership lock: any
    # existing child causes refusal below, without visiting that child's home.
    freeze_firstmate_home_task_set "$HOME_PATH" || exit 1
  fi
fi

if [ "$KIND" = secondmate ] && [ "$FORCE" != "--force" ]; then
  SUB_STATE="$HOME_PATH/state"
  if [ -d "$SUB_STATE" ]; then
    for child_meta in "$SUB_STATE"/*.meta; do
      [ -e "$child_meta" ] || continue
      echo "REFUSED: secondmate $ID still has in-flight work in $SUB_STATE." >&2
      echo "Found $(basename "$child_meta"). Let that home finish or explicitly discard with --force." >&2
      exit 1
    done
  fi
fi

if [ "$KIND" = secondmate ]; then
  preflight_firstmate_home_process_event_tree "$HOME_PATH" "secondmate home" || exit 1
fi

if [ "$KIND" = secondmate ] && [ "$FORCE" = "--force" ]; then
  cleanup_firstmate_home_children "$HOME_PATH" || exit $?
fi

if [ "$KIND" = scout ] && [ "$FORCE" != "--force" ]; then
  REPORT="$DATA/$ID/report.md"
  if [ ! -f "$REPORT" ]; then
    echo "REFUSED: scout task $ID has no report at $REPORT." >&2
    echo "The report is the work product. Have the crewmate write it, or use --force after explicit discard approval." >&2
    exit 1
  fi
  if ! FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
      FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-decision-hold.sh" verify "$ID" >/dev/null; then
    echo "REFUSED: scout task $ID has not passed the unresolved-decision completion gate." >&2
    echo "Inventory its report and any visual review through bin/fm-decision-hold.sh before teardown." >&2
    exit 1
  fi
fi

# A public commitment is not kept until its final reply lands in the ORIGINAL
# thread, and this cleanup removes the task records that make the promise
# reconcilable. Refuse while this home still owes a public reply for exactly this
# work. Both gates live in bin/fm-public-followup-lib.sh, so a home that never
# opted into the myfirstmate relay runs one [ -f ] test and nothing else here.
if [ "$FORCE" != "--force" ] && [ "$PUBLIC_FOLLOWUP_PARENT_UNRESOLVED" = 1 ]; then
  echo "REFUSED: cannot resolve the primary home for marked secondmate $SECOND_MATE_ID; refusing cleanup without its durable parent binding." >&2
  exit 1
fi
if [ "$FORCE" != "--force" ] \
  && [ -n "$PUBLIC_FOLLOWUP_STATE" ] \
  && [ "$PUBLIC_FOLLOWUP_RELAY_ACTIVE" = 1 ] \
  && fm_pf_has_registrations "$PUBLIC_FOLLOWUP_STATE"; then
  if ! PUBLIC_FOLLOWUP_BLOCKING=$(FM_HOME="$PUBLIC_FOLLOWUP_HOME" FM_STATE_OVERRIDE="$PUBLIC_FOLLOWUP_STATE" \
      "$SCRIPT_DIR/fm-public-followup.sh" guard-work "$PUBLIC_FOLLOWUP_WORK_HOME" "$ID" 2>/dev/null); then
    echo "REFUSED: task $ID still owes a public reply through the myfirstmate relay." >&2
    printf '%s\n' "$PUBLIC_FOLLOWUP_BLOCKING" >&2
    echo "Deliver it with bin/fm-public-followup.sh deliver <obligation-id>, waive it with tasks-axi public-followup waive, or use --force after explicit discard approval." >&2
    exit 1
  fi
fi

if [ "$BACKEND" = orca ] && [ "$KIND" != scout ] && [ "$KIND" != secondmate ] && [ "$FORCE" != "--force" ]; then
  if ! inspectable_git_worktree "$WT"; then
    echo "REFUSED: Orca ship task $ID has no inspectable git worktree at ${WT:-<missing>}." >&2
    echo "Cannot verify dirty or unlanded work; restore the worktree path or get explicit OK to discard, then --force." >&2
    exit 1
  fi
  require_orca_worktree_path_match "$ORCA_WORKTREE_ID" "$WT" || exit 1
  ORCA_PATH_MATCH_VERIFIED=1
fi

# Copy-binding check (see the script header): nothing below may read, reset,
# prune, kill inside, or return the recorded copy until it is proved to still
# be this task's. Orca worktrees have their own path-match proof above, and a
# secondmate home is not a task copy.
if [ "$BACKEND" != orca ] && [ "$KIND" != secondmate ] && [ -d "$WT" ]; then
  teardown_copy_binding_check || exit 1
fi

validate_worktree_teardown_safety_with_lock_recovery() {
  local safety_rc
  if validate_worktree_teardown_safety; then
    return 0
  else
    safety_rc=$?
  fi
  [ "$safety_rc" -eq "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED" ] || return "$safety_rc"
  cleanup_stale_lock_for_safety_check "$WT" || return 1
  validate_worktree_teardown_safety
}

if [ "$TEARDOWN_COPY_RECORDS_ONLY" != 1 ] && [ -d "$WT" ] && [ "$FORCE" != "--force" ]; then
  validate_worktree_teardown_safety_with_lock_recovery || exit 1
fi

multi_pr_landed_gate || exit 1
PRESERVE_PR_POLL=0
backlog_refresh_reminder || exit 1
if [ "$TEARDOWN_COPY_RECORDS_ONLY" = 1 ] && [ "$PRESERVE_PR_POLL" = 1 ]; then
  echo "error: task $ID copy already returned but its armed merge poll remains unresolved; cleanup deferred with task records retained" >&2
  exit 1
fi

# Every landed/discard-work refusal above has now passed (or --force skipped
# them). Fix 1 and Fix 2 (see script header) run here, unconditionally on
# --force, and before ANY destructive step below - a still-parked run or a
# leaked process can own live work in this exact worktree. Not for
# kind=secondmate: a secondmate home's own runtime lifecycle is owned by the
# dedicated process-event and firstmate-home removal machinery further below,
# not by task-worktree cleanup.
if [ "$KIND" != secondmate ] && [ "$TEARDOWN_COPY_RECORDS_ONLY" != 1 ]; then
  conclude_task_no_mistakes_run "$WT"
  validate_task_tmp_owner || exit 1
  reap_task_worktree_processes worktree "$WT" "$TASK_TMP"
  # TERM handlers and concluding runs can save work after the initial proof.
  # Repeat the complete proof before the first artifact prune or branch change.
  validate_worktree_teardown_safety_with_lock_recovery || exit 1
fi

# Fix 3 (see script header): sweep remote job workers abandoned by an already
# pruned code root. Best effort - a sweep failure never blocks this teardown.
"$SCRIPT_DIR/fm-remote-job-reap-orphans.sh" >&2 || true

# Footprint post-condition (see script header): prune, then refuse to return a
# Treehouse copy that is still over budget. Runs before any stamp or removal so
# a refusal leaves the record binding the copy exactly as it was.
if [ "$BACKEND" != orca ] && [ "$KIND" != secondmate ] && [ -d "$WT" ] \
  && [ "$TEARDOWN_COPY_RECORDS_ONLY" != 1 ]; then
  teardown_footprint_gate "$WT" || exit 1
fi

# A Herdr close may reposition shared workspace order, so the whole
# destructive sequence below (worktree return, pane close, record removal)
# runs under the named-session presentation lock, acquired BEFORE anything is
# returned or erased: a refusal here leaves the isolated copy, every durable
# record, and the endpoint all still intact for a plain rerun.
# teardown_herdr_preflight_target owns how long that acquisition queues behind
# a live holder before it refuses. An unresolvable lock path (for example an
# unreachable server) also refuses before any destructive step.
TEARDOWN_HERDR_SESSION=
TEARDOWN_HERDR_PANE=
if [ "$BACKEND" = herdr ]; then
  teardown_herdr_preflight_target "$T" "$ID" || exit 1
  fm_backend_herdr_parse_target "$T" || exit 1
  TEARDOWN_HERDR_SESSION=$FM_BACKEND_HERDR_SESSION
  TEARDOWN_HERDR_PANE=$FM_BACKEND_HERDR_PANE
fi

# Capture while task metadata and local session sources are still available.
# Session stamps keep later occupants of the returned copy out of this snapshot.
if [ "$KIND" != secondmate ]; then
  "$FM_ROOT/bin/fm-task-usage.sh" "$ID" --snapshot \
    || echo "teardown: warning: could not snapshot codeburn usage for $ID" >&2
fi

# This is the last non-destructive point at which volatile task metadata and
# the final durable usage snapshot coexist. Stamp once, capture the raw row,
# and enqueue ingestion before returning the worktree or deleting task state.
if [ "$KIND" != secondmate ]; then
  if [ "$FORCE" = --force ]; then
    TEARDOWN_OUTCOME=forced
  elif [ "$KIND" = scout ]; then
    TEARDOWN_OUTCOME=scout-complete
  elif grep -q '^local_landed_at=' "$META"; then
    TEARDOWN_OUTCOME=local-landed
  elif grep -q '^merged_at=' "$META"; then
    TEARDOWN_OUTCOME='pr-merged'
  else
    TEARDOWN_OUTCOME=
  fi
  teardown_meta_set_once_locked teardown_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    || { echo "error: could not stamp deterministic teardown time for $ID" >&2; exit 1; }
  if [ -n "$TEARDOWN_OUTCOME" ]; then
    teardown_meta_replace_locked outcome "$TEARDOWN_OUTCOME" \
      || { echo "error: could not stamp deterministic teardown outcome for $ID" >&2; exit 1; }
    "$FM_ROOT/bin/fm-effort-store.sh" capture "$ID" --outcome "$TEARDOWN_OUTCOME" \
      || { echo "error: could not capture deterministic effort for $ID; retaining task state" >&2; exit 1; }
  else
    teardown_meta_replace_locked outcome \
      || { echo "error: could not preserve missing teardown outcome for $ID" >&2; exit 1; }
    "$FM_ROOT/bin/fm-effort-store.sh" capture "$ID" \
      || { echo "error: could not capture deterministic effort for $ID; retaining task state" >&2; exit 1; }
  fi
fi

# Best-effort: drop the local task branch so the shared repo does not accumulate refs.
if [ "$BACKEND" = orca ] && [ "$KIND" != secondmate ]; then
  if [ "$ORCA_PATH_MATCH_VERIFIED" != 1 ]; then
    require_orca_worktree_path_match_if_present "$ORCA_WORKTREE_ID" "$WT" || exit 1
    ORCA_PATH_MATCH_VERIFIED=1
  fi
  if [ -d "$WT" ]; then
    branch=$(git -C "$WT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)
    if [ "$branch" != "HEAD" ]; then
      if git -C "$WT" checkout --detach -q 2>/dev/null; then
        git -C "$WT" branch -D "$branch" >/dev/null 2>&1 || true
      fi
    fi
    remove_generated_hook_files "$WT"
  fi
  [ -z "$T_ORCA" ] || fm_backend_kill "$BACKEND" "$T" "$(meta_value "$META" zellij_tab_id)" "fm-$ID" 2>/dev/null || true
  fm_backend_remove_worktree "$BACKEND" "$ORCA_WORKTREE_ID"
elif [ "$TEARDOWN_COPY_RECORDS_ONLY" = 1 ]; then
  : # the copy was already returned and is no longer this task's; see teardown_copy_binding_check
elif [ -d "$WT" ] && [ "$KIND" != secondmate ]; then
  branch=$(git -C "$WT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)
  TEARDOWN_WORKTREE_BRANCH_FOR_SAFETY=$branch
  branch_git_dir=
  if [ "$branch" != "HEAD" ]; then
    # Bind branch cleanup to this repository before the copy can be returned.
    branch_git_dir=$(git -C "$WT" rev-parse --git-common-dir 2>/dev/null) || branch_git_dir=
    case "$branch_git_dir" in
      '') ;;
      /*) ;;
      *) branch_git_dir="$WT/$branch_git_dir" ;;
    esac
    if [ -n "$branch_git_dir" ]; then
      branch_git_dir=$(canonical_existing_dir "$branch_git_dir") || branch_git_dir=
    fi
    git -C "$WT" checkout --detach -q 2>/dev/null || true
  fi
  # Ordinary ships keep tracked project hooks clean for the repeated proof;
  # scouts and explicit discards retain their existing artifact removal.
  generated_hook_paths=$(fm_control_generated_hook_paths) || {
    echo "REFUSED: cannot resolve generated hook names for $WT; preserving the copy and task state." >&2
    exit 1
  }
  while IFS= read -r hook_path; do
    [ -n "$hook_path" ] || continue
    if [ "$FORCE" != --force ] && [ "$KIND" != scout ]; then
      tracked_hook=$(git -C "$WT" ls-files -- "$hook_path" 2>/dev/null) || {
        echo "REFUSED: cannot inspect generated hook ownership in $WT; preserving the copy and task state." >&2
        exit 1
      }
      [ -z "$tracked_hook" ] || continue
    fi
    rm -f "$WT/$hook_path"
  done <<EOF
$generated_hook_paths
EOF
  # Kills remaining processes in the worktree (including the agent), resets, returns
  # to pool. treehouse resolves the pool from the working directory, so run it from
  # the project. teardown_treehouse_return tolerates transient and stale git locks
  # left by a killed crew process; see the script header for retry and stale-lock proof.
  post_lock_cleanup_check=
  if [ "$FORCE" != "--force" ] && [ "$KIND" != scout ] && [ "$KIND" != secondmate ]; then
    post_lock_cleanup_check=validate_worktree_teardown_safety
  fi
  # Only reproducible ignored output qualifies; landed work was checked above.
  teardown_treehouse_return "$WT" "$PROJ" "worktree" "$post_lock_cleanup_check" prune "$POOL_LEASE_ID" || {
    echo "error: treehouse return failed for worktree $WT; teardown aborted" >&2
    exit 1
  }
  # A failed attempt can reveal new work on retry; keep its branch until the
  # copy has actually returned, even if the first attempt detached it.
  if [ "$branch" != "HEAD" ] && [ -n "$branch_git_dir" ]; then
    git --git-dir="$branch_git_dir" branch -D "$branch" >/dev/null 2>&1 || true
  fi
fi

WORKTREE_ALLOCATION=$(meta_value "$META" worktree_allocation)
if [ "$KIND" != secondmate ] && [ -n "$WORKTREE_ALLOCATION" ]; then
  RELEASED_AT=$(meta_value "$META" teardown_at)
  [ -n "$RELEASED_AT" ] || RELEASED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  ALLOCATION_PROJECT=$(meta_value "$META" allocation_project)
  [ -n "$ALLOCATION_PROJECT" ] || ALLOCATION_PROJECT=$PROJ
  "$SCRIPT_DIR/fm-worktree-allocation.sh" release "$ID" "$ALLOCATION_PROJECT" "$WT" "$RELEASED_AT" || {
    echo "error: could not record worktree release for $ID; retaining task state" >&2
    exit 1
  }
fi

HERDR_PRESENTATION_JOURNAL="$STATE/$ID.herdr-presentation"
HERDR_PRESENTATION_RETIRE_CANDIDATE=0
HERDR_PRESENTATION_SESSION=
HERDR_PRESENTATION_PANE=
if [ "$BACKEND" = herdr ] \
   && { [ -e "$HERDR_PRESENTATION_JOURNAL" ] || [ -L "$HERDR_PRESENTATION_JOURNAL" ]; }; then
  fm_backend_source herdr || true
  HERDR_PRESENTATION_SESSION=$(meta_value "$META" herdr_session)
  HERDR_PRESENTATION_WORKSPACE=$(meta_value "$META" herdr_workspace_id)
  HERDR_PRESENTATION_PANE=$(meta_value "$META" herdr_pane_id)
  if [ -n "$HERDR_PRESENTATION_SESSION" ] \
     && [ -n "$HERDR_PRESENTATION_WORKSPACE" ] \
     && [ -n "$HERDR_PRESENTATION_PANE" ] \
     && [ "$T" = "$HERDR_PRESENTATION_SESSION:$HERDR_PRESENTATION_PANE" ] \
     && fm_backend_herdr_projection_endpoint_matches_journal \
       "$HERDR_PRESENTATION_SESSION" "$HERDR_PRESENTATION_WORKSPACE" \
       "$HERDR_PRESENTATION_JOURNAL" "$ID"; then
    HERDR_PRESENTATION_RETIRE_CANDIDATE=1
  fi
fi

# The endpoint closed here is this task's own recorded identity, never the
# copy's current holder's, so records-only mode closes it too (a no-op when
# the early cleanup already did).
if [ "$HERDR_PRESENTATION_RETIRE_CANDIDATE" = 1 ]; then
  # The presentation lock was acquired before the worktree return above; a
  # contended lock already refused this teardown while everything was intact.
  if teardown_herdr_session_lock_held "$HERDR_PRESENTATION_SESSION"; then
    # stderr is deliberately NOT discarded here. This is the highest-frequency
    # projected-close call site, and the helper's only stderr output is a real
    # warning - unverifiable workspace.move support, a refused focus-unsafe
    # close, an unconfirmed repositioned-workspace removal, or a failed exact
    # restore.
    # Swallowing them left a wrong active workspace with no operator-visible
    # signal at all. The close stays non-fatal exactly as before: the presence
    # gate below is what decides whether any durable record may be removed.
    fm_backend_herdr_projection_close_pane_focus_preserving \
      "$HERDR_PRESENTATION_SESSION" "$HERDR_PRESENTATION_PANE" || true
  else
    echo "warning: herdr presentation focus lock unavailable; refusing a concurrent focus-unsafe pane close" >&2
  fi
elif [ "$BACKEND" = herdr ]; then
  if teardown_herdr_session_lock_held "$TEARDOWN_HERDR_SESSION"; then
    fm_backend_herdr_kill_serialized "$TEARDOWN_HERDR_SESSION" "$TEARDOWN_HERDR_PANE" 2>/dev/null || true
  else
    echo "warning: herdr session presentation lock path is unavailable; skipping the pane close rather than closing unlocked" >&2
  fi
elif [ "$BACKEND" != orca ]; then
  fm_backend_kill "$BACKEND" "$T" "$(meta_value "$META" zellij_tab_id)" "fm-$ID" 2>/dev/null || true
fi
if [ "$HERDR_PRESENTATION_RETIRE_CANDIDATE" = 1 ]; then
  if [ "$(fm_backend_herdr_pane_agent_state "$HERDR_PRESENTATION_SESSION" "$HERDR_PRESENTATION_PANE")" = dead ]; then
    rm -f "$HERDR_PRESENTATION_JOURNAL"
  else
    echo "warning: exact herdr task-pane close could not be confirmed for $ID; retaining the presentation journal and attempting no workspace cleanup" >&2
  fi
elif [ "$BACKEND" = herdr ] \
     && { [ -e "$HERDR_PRESENTATION_JOURNAL" ] || [ -L "$HERDR_PRESENTATION_JOURNAL" ]; }; then
  echo "warning: herdr presentation journal for $ID remains quarantined; no workspace cleanup was attempted" >&2
fi
# A refused, skipped, or failed Herdr close must never erase a live task's
# durable endpoint identity: unless the exact pane is confirmed gone, retain
# every record and stop before any removal below so a later rerun can retry
# the locked close. Only a structured not-found proves the pane gone; unknown
# presence, missing or malformed endpoint identity, and missing confirmation
# machinery all refuse.
if [ "$BACKEND" = herdr ]; then
  fm_backend_source herdr || true
  if ! declare -F fm_backend_herdr_endpoint_confirmed_gone >/dev/null 2>&1; then
    echo "error: herdr endpoint confirmation is unavailable for $ID; retaining every durable task record" >&2
    exit 1
  fi
  if ! fm_backend_herdr_endpoint_confirmed_gone "$T"; then
    echo "error: herdr pane $T for $ID is not confirmed gone after its close was refused, skipped, or failed; retaining every durable task record - rerun teardown once the close can run under the session lock" >&2
    exit 1
  fi
fi
if [ "$KIND" = secondmate ]; then
  [ -n "$HOME_PATH" ] || HOME_PATH=$WT
  remove_firstmate_home "$HOME_PATH" "secondmate home" "$ID" || exit $?
  remove_secondmate_registry_entry "$ID"
fi
remove_grok_turnend_auth "$STATE" "$ID" || exit 1
remove_kimi_turnend_auth "$STATE" "$ID" || exit 1
fm_backend_clear_transition "$BACKEND" "$STATE" "$T" || true
# Revalidate the recorded allocation before deleting it; legacy roots stay.
validate_task_tmp_owner || exit 1
[ -z "$TASK_TMP" ] || rm -rf -- "$TASK_TMP"
[ "$PRESERVE_PR_POLL" = 1 ] || remove_pr_poll_artifacts "$STATE" "$ID" || exit 1
retire_busy_state "$STATE" "$ID" "$BUSY_GEN" || exit 1
status_retire_presentation_task "$STATE" "$ID" || exit 1
rm -f "$STATE/$ID.turn-ended" "$STATE/$ID.turn-progress" \
  "$STATE/$ID.pi-ext.ts" "$STATE/$ID.grok-turnend-token" \
  "$STATE/$ID.kimi-turnend-token" "$STATE/$ID.muse-session" \
  "$STATE/$ID.muse-session-current" "$STATE/$ID.cursor-session" \
  "$STATE/$ID.codex-session" \
  "$STATE/.$ID.open-decisions-cursor" \
  "$STATE/$ID.control-relaunch" "$STATE/$ID.control-relaunch.meta-prior" \
  "$STATE/$ID.control-relaunch.brief-prior" "$STATE/$ID.control-relaunch.note" \
  "$STATE/usage-cache/$ID.json" \
  "$STATE/$ID.context-watch" "$STATE/.context-surfaced-$ID"
if [ "$PRESERVE_PR_POLL" != 1 ]; then
  rm -f "$STATE/$ID.meta" "$STATE/$ID.launch-receipt"
fi
if [ "$KIND" != secondmate ]; then
  "$FM_ROOT/bin/fm-effort-store.sh" enqueue \
    || echo "teardown: warning: could not finalize deterministic effort for $ID" >&2
fi
fm_lock_release "$META_LOCK"
META_LOCK_HELD=0
if [ "$KIND" != scout ] && [ "$KIND" != secondmate ] && [ "$MODE" != local-only ]; then
  "$FM_ROOT/bin/fm-fleet-sync.sh" "$PROJ" || true
fi
if [ "$PRESERVE_PR_POLL" = 1 ]; then
  echo "teardown $ID partial: cleanup deferred with task records retained under its armed merge poll (window $T, worktree $WT)"
else
  echo "teardown $ID complete (window $T, worktree $WT)"
fi

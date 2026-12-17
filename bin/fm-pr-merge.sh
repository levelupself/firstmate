#!/usr/bin/env bash
# Merge a task's PR after recording durable task-to-PR provenance.
# A live task first records pr= and any available pr_head= through
# bin/fm-pr-check.sh, so teardown can verify landed work after squash merges.
# A task whose volatile metadata is already gone is accepted only when the
# backlog's Done history records the same canonical PR, or an earlier exact
# merge receipt proves a retry of the same request. Done history is the live
# Done section plus data/done-archive.md as bin/fm-backlog-tsv.sh reads them,
# so a Done row that completed-history retention already pruned still
# authorizes; a Done row naming a different PR, or no Done row, refuses. Such a
# merge records authorization=done-history and, because no launch identity
# exists, spawned_at= empty: the Done row's closing date is a merge-history
# fact, not a launch time, and the lifecycle consumers that key on spawned_at
# bind to a launch receipt this task no longer has. Its project checkout comes
# from the project registry (data/projects.md) instead of the missing
# metadata: exactly one registered clone under projects/ must carry a GitHub
# remote for the PR's owner/repository, or the request is refused before any
# provenance is written. The effort store's launch-bound merge capture is
# skipped for such a merge because no lifecycle record can bind to it; the
# backlog outcome, which accepts the already-Done row, and the Linear write
# still run. Last, after the merged receipt, the backlog outcome, and the
# Linear write, bin/fm-effort-store.sh capture-ci reads the PR's CI run ledger
# from the forge for every authorization, so the fleet's own records land
# before any forge read; that read is reported and never fatal. A launch-bound
# receipt (authorization=live-meta) keeps its
# spawned_at requirement exactly as before, and a Done-history receipt is never
# rotated into history because it has no launch to rotate by.
# Every accepted request writes a prepared data/pr-merges/<task-id>.receipt
# before the forge mutation. A task may ship several PRs from one launch: once
# that first receipt is merged, a different PR is accepted only when the live
# metadata already registers it through bin/fm-pr-check.sh and every other
# further PR of the launch is merged. It then gets its own receipt,
# data/pr-merges/<task-id>+<owner>+<repo>+<number>.receipt, under the same
# contract; any other different PR still refuses as a provenance conflict. A successful merge advances it to merged only
# after the forge reports the merge commit on its current default branch;
# post-mutation confirmation has a 120-second retry budget, including API read
# time, with exponential sleeps from 1 second capped at 10 seconds and clipped
# to the remaining budget. An in-flight evidence read may finish after the
# deadline. bin/fm-pr-evidence.py owns scalar decoding and schema validation;
# malformed present evidence stops immediately with a field diagnostic.
# Failed confirmation preserves prepared provenance; after a forge mutation,
# verify the PR and its default-branch commit before retrying the merge,
# whether confirmation timed out or evidence was malformed. When the project's origin is
# a local filesystem mirror, the confirmed commit is fetched from the matching
# GitHub remote and written to that mirror by fast-forward only before the merge
# outcome is stamped. The merged receipt records that branch and commit plus
# the forge merge time when available. An unavailable forge time stays empty
# rather than becoming "now".
# The full canonical GitHub PR URL is parsed by bin/fm-pr-lib.sh and the derived
# owner/repository and PR number are passed to forge tools as separate arguments.
# Before an unmerged PR reaches the forge mutation, bin/fm-pr-checks.sh must
# report passing for checked_head; failing and ABSENT checks both preserve
# prepared provenance and refuse the merge. Every authorization revalidates the
# current default destination immediately before mutation. GitHub cannot bind
# that base atomically: a retarget after this read remains a residual race.
# Native gh pr merge carries --match-head-commit because gh-axi 0.1.29 silently
# drops it. The forge must reject a replacement head rather than merge it.
#
# Merge method defaults to --squash when the caller passes none of --squash,
# --merge, --rebase, or --method after the optional -- separator. Extra args
# must not include --repo or -R because the repository comes only from the URL,
# or --match-head-commit because the checked evidence owns that condition.
# gh-axi's --method form is translated to native gh's method flag.
# Usage: fm-pr-merge.sh <task-id> <pr-url> [-- <extra gh-axi pr merge args>]
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-task-meta-lock-lib.sh
. "$SCRIPT_DIR/fm-task-meta-lock-lib.sh"

if [ "$#" -lt 2 ]; then
  echo "error: invalid PR merge request" >&2
  exit 2
fi
ID=$1
RAW_URL=$2
# bin/fm-pr-lib.sh parses GitLab merge request URLs so the watcher can follow
# them, but this path still addresses only GitHub by owner/repository. The
# provider check holds that refusal exactly as it was until merge parity lands.
if ! fm_pr_task_id_valid "$ID" || ! fm_pr_url_parse "$RAW_URL" \
  || [ "$FM_PR_PROVIDER" != github ]; then
  echo "error: invalid PR merge request" >&2
  exit 2
fi
URL=$FM_PR_URL
PR_OWNER=$FM_PR_OWNER
PR_REPO=$FM_PR_REPO
PR_NUMBER=$FM_PR_NUMBER
shift 2
[ "${1:-}" = "--" ] && shift

caller_has_merge_method() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --squash|--merge|--rebase|--method|--method=*) return 0 ;;
    esac
  done
  return 1
}

reject_repo_overrides() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --repo|--repo=*|-R|-R?*)
        echo "error: extra merge arguments must not override the repository" >&2
        return 1
        ;;
      --match-head-commit|--match-head-commit=*)
        echo "error: extra merge arguments must not override the checked head" >&2
        return 1
        ;;
    esac
  done
}

done_history_matches_request() {
  "$SCRIPT_DIR/fm-backlog-tsv.sh" "$DATA/backlog.md" "$DATA/done-archive.md" |
    awk -F '\t' -v id="$ID" -v url="$URL" '
      $1 == "done" && $2 == id && $4 == url { found = 1 }
      END { exit(found ? 0 : 1) }
    '
}

reject_repo_overrides "$@" || exit 1
# A Done row that completed-history retention pruned into the archive is absent
# from the live backlog but is still this task's Done history; every other
# absent row keeps the preflight refusal.
if [ "$("$SCRIPT_DIR/fm-backlog-integrity.sh" row-state "$ID" 2>/dev/null)" = absent ] \
  && done_history_matches_request; then
  :
else
  "$SCRIPT_DIR/fm-backlog-integrity.sh" check-row "$ID" --allow-absent || exit 1
fi

# Task-derived paths are constructed only after the canonical ID validation.
META="$STATE/$ID.meta"
PROVENANCE_DIR="$DATA/pr-merges"
PROVENANCE_RECEIPT="$PROVENANCE_DIR/$ID.receipt"
MERGE_LOCK="$STATE/.pr-merge-$ID.lock"
MERGE_LOCK_HELD=0
CURRENT_SPAWNED_AT=$(sed -n 's/^spawned_at=//p' "$META" 2>/dev/null | tail -1)
PROJECT=$(sed -n 's/^project=//p' "$META" 2>/dev/null | tail -1)
# '+' never occurs in a task id, owner, or repository, so this name is unique
# per task and PR and never collides with another task's first receipt.
ADDITIONAL_RECEIPT="$PROVENANCE_DIR/$ID+$PR_OWNER+$PR_REPO+$PR_NUMBER.receipt"

merge_lock_cleanup() {
  if [ "$MERGE_LOCK_HELD" = 1 ]; then
    fm_lock_release "$MERGE_LOCK" || true
    MERGE_LOCK_HELD=0
  fi
}

trap merge_lock_cleanup EXIT
trap 'exit 1' HUP INT TERM
fm_lock_acquire_wait "$MERGE_LOCK"
MERGE_LOCK_HELD=1

receipt_value() {
  local key=$1
  sed -n "s/^${key}=//p" "$PROVENANCE_RECEIPT" 2>/dev/null | tail -1
}

receipt_matches_request() {
  local authorization merged_at merged_epoch phase prepared_epoch schema
  [ -f "$PROVENANCE_RECEIPT" ] && [ ! -L "$PROVENANCE_RECEIPT" ] || return 1
  [ "$(grep -c '^schema=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 1 ] || return 1
  [ "$(grep -c '^task_id=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 1 ] || return 1
  [ "$(grep -c '^pr=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 1 ] || return 1
  [ "$(grep -c '^phase=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 1 ] || return 1
  [ "$(grep -c '^authorization=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 1 ] || return 1
  [ "$(grep -c '^prepared_epoch=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 1 ] || return 1
  [ "$(grep -c '^spawned_at=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 1 ] || return 1
  schema=$(receipt_value schema)
  [ "$schema" = fm-pr-merge.v1 ] || [ "$schema" = fm-pr-merge.v2 ] \
    || [ "$schema" = fm-pr-merge.v3 ] || [ "$schema" = fm-pr-merge.v4 ] || return 1
  [ "$(receipt_value task_id)" = "$ID" ] || return 1
  [ "$(receipt_value pr)" = "$URL" ] || return 1
  authorization=$(receipt_value authorization)
  [ "$authorization" = live-meta ] || [ "$authorization" = done-history ] || return 1
  # A launch-bound receipt carries the launch time; a Done-history receipt may
  # carry none because the task had no launch identity when it was accepted.
  printf '%s\n' "$(receipt_value spawned_at)" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' \
    || { [ "$authorization" = done-history ] && [ -z "$(receipt_value spawned_at)" ]; } || return 1
  [ -z "$CURRENT_SPAWNED_AT" ] || [ "$(receipt_value spawned_at)" = "$CURRENT_SPAWNED_AT" ] || return 1
  prepared_epoch=$(receipt_value prepared_epoch)
  case "$prepared_epoch" in ''|*[!0-9]*) return 1 ;; esac
  phase=$(receipt_value phase)
  case "$phase" in
    prepared)
      if [ "$schema" = fm-pr-merge.v2 ] || [ "$schema" = fm-pr-merge.v3 ] || [ "$schema" = fm-pr-merge.v4 ]; then
        [ "$(grep -c '^merged_epoch=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 0 ] || return 1
        [ "$(grep -c '^merged_at=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 1 ] \
          && [ -z "$(receipt_value merged_at)" ]
      else
        [ "$(grep -c '^merged_at=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 0 ] || return 1
        [ "$(grep -c '^merged_epoch=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 0 ]
      fi
      ;;
    merged)
      if [ "$schema" = fm-pr-merge.v2 ] || [ "$schema" = fm-pr-merge.v3 ] || [ "$schema" = fm-pr-merge.v4 ]; then
        [ "$(grep -c '^merged_epoch=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 0 ] || return 1
        [ "$(grep -c '^merged_at=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 1 ] || return 1
        merged_at=$(receipt_value merged_at)
        [ -z "$merged_at" ] \
          || printf '%s\n' "$merged_at" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
      else
        [ "$(grep -c '^merged_at=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 0 ] || return 1
        [ "$(grep -c '^merged_epoch=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 1 ] || return 1
        merged_epoch=$(receipt_value merged_epoch)
        case "$merged_epoch" in ''|*[!0-9]*) return 1 ;; esac
      fi
      ;;
    *) return 1 ;;
  esac
  if [ "$schema" = fm-pr-merge.v3 ] || [ "$schema" = fm-pr-merge.v4 ]; then
    [ "$(grep -c '^repository=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 1 ] || return 1
    [ "$(grep -c '^default_branch=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 1 ] || return 1
    [ "$(grep -c '^merge_commit=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 1 ] || return 1
    [ "$(receipt_value repository)" = "$PR_OWNER/$PR_REPO" ] || return 1
    if [ "$phase" = merged ]; then
      git check-ref-format --branch "$(receipt_value default_branch)" >/dev/null 2>&1 || return 1
      printf '%s\n' "$(receipt_value merge_commit)" | grep -Eq '^[0-9a-f]{40}$' || return 1
    else
      [ -z "$(receipt_value default_branch)" ] || return 1
      [ -z "$(receipt_value merge_commit)" ] || return 1
    fi
  fi
  if [ "$schema" = fm-pr-merge.v4 ]; then
    [ "$(grep -c '^project=' "$PROVENANCE_RECEIPT" 2>/dev/null || true)" -eq 1 ] || return 1
    [ -n "$(receipt_value project)" ] || return 1
    [ -z "$PROJECT" ] || [ "$(receipt_value project)" = "$PROJECT" ] || return 1
  fi
}

write_provenance_receipt() {
  local phase=$1 authorization=$2 prepared_epoch=$3 merged_at=${4:-} merge_commit=${5:-} tmp
  if [ -e "$DATA" ] || [ -L "$DATA" ]; then
    [ -d "$DATA" ] && [ ! -L "$DATA" ] || {
      echo "error: merge provenance data directory is unavailable" >&2
      return 1
    }
  else
    mkdir -p "$DATA" || return 1
  fi
  if [ -e "$PROVENANCE_DIR" ] || [ -L "$PROVENANCE_DIR" ]; then
    [ -d "$PROVENANCE_DIR" ] && [ ! -L "$PROVENANCE_DIR" ] || {
      echo "error: merge provenance directory is unavailable" >&2
      return 1
    }
  else
    mkdir "$PROVENANCE_DIR" || return 1
  fi
  if [ -e "$PROVENANCE_RECEIPT" ] || [ -L "$PROVENANCE_RECEIPT" ]; then
    [ -f "$PROVENANCE_RECEIPT" ] && [ ! -L "$PROVENANCE_RECEIPT" ] || {
      echo "error: merge provenance receipt is unavailable" >&2
      return 1
    }
    receipt_matches_request || {
      echo "error: merge provenance conflicts with this task and PR" >&2
      return 1
    }
  fi
  umask 077
  tmp=$(mktemp "$PROVENANCE_DIR/.$ID.receipt.XXXXXX") || return 1
  {
    printf '%s\n' \
      'schema=fm-pr-merge.v4' \
      "task_id=$ID" \
      "pr=$URL" \
      "repository=$PR_OWNER/$PR_REPO" \
      "project=$PROJECT" \
      "default_branch=$DEFAULT_BRANCH" \
      "merge_commit=$merge_commit" \
      "spawned_at=$CURRENT_SPAWNED_AT" \
      "phase=$phase" \
      "authorization=$authorization" \
      "prepared_epoch=$prepared_epoch" \
      "merged_at=$merged_at"
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  chmod 600 "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$PROVENANCE_RECEIPT"
}

# Whether <checkout>'s remote <remote> names the PR's GitHub owner/repository.
github_remote_matches_pr() {
  local checkout=$1 remote=$2 remote_url slug
  while IFS= read -r remote_url; do
    case "$remote_url" in
      https://github.com/*) slug=${remote_url#https://github.com/} ;;
      git@github.com:*) slug=${remote_url#git@github.com:} ;;
      ssh://git@github.com/*) slug=${remote_url#ssh://git@github.com/} ;;
      *) continue ;;
    esac
    slug=${slug%.git}
    if [ "${slug,,}" = "${PR_OWNER,,}/${PR_REPO,,}" ]; then
      return 0
    fi
  done < <(git -C "$checkout" config --get-all "remote.$remote.url" 2>/dev/null || true)
  return 1
}

# Print the one registered project clone whose GitHub remote names the PR's
# owner/repository. Registry names come from data/projects.md exactly as
# bin/fm-project-mode.sh reads them; a name that is not a plain directory
# component, a missing clone, or a clone with no matching remote is skipped.
# Zero or several matches fail: a Done record cannot pick between checkouts.
registry_project_for_pr() {
  local name checkout remote match matches=0
  match=
  [ -f "$DATA/projects.md" ] && [ ! -L "$DATA/projects.md" ] || return 1
  while IFS= read -r name; do
    case "$name" in ''|.|..|*/*|-*) continue ;; esac
    checkout="$PROJECTS/$name"
    [ -d "$checkout" ] || continue
    git -C "$checkout" rev-parse --git-dir >/dev/null 2>&1 || continue
    while IFS= read -r remote; do
      [ -n "$remote" ] || continue
      if github_remote_matches_pr "$checkout" "$remote"; then
        matches=$((matches + 1))
        match=$checkout
        break
      fi
    done < <(git -C "$checkout" remote 2>/dev/null || true)
  done < <(awk '$1 == "-" && $2 != "" { print $2 }' "$DATA/projects.md")
  [ "$matches" -eq 1 ] || return 1
  printf '%s\n' "$match"
}

# Whether this request is a further PR of a launch whose earlier PRs all merged:
# the first receipt is merged for another PR of this same launch, the live
# metadata already registers this PR, and no other further PR is in flight.
additional_pr_request() {
  local receipt
  [ -f "$PROVENANCE_RECEIPT" ] && [ ! -L "$PROVENANCE_RECEIPT" ] || return 1
  [ -f "$META" ] && [ ! -L "$META" ] || return 1
  [ -n "$CURRENT_SPAWNED_AT" ] || return 1
  [ "$(sed -n 's/^pr=//p' "$META" | tail -1)" = "$URL" ] || return 1
  [ "$(receipt_value task_id)" = "$ID" ] || return 1
  [ "$(receipt_value pr)" != "$URL" ] || return 1
  [ "$(receipt_value spawned_at)" = "$CURRENT_SPAWNED_AT" ] || return 1
  [ "$(receipt_value phase)" = merged ] || return 1
  for receipt in "$PROVENANCE_DIR/$ID+"*.receipt; do
    [ -e "$receipt" ] || [ -L "$receipt" ] || continue
    [ "$receipt" != "$ADDITIONAL_RECEIPT" ] || continue
    [ "$(sed -n 's/^spawned_at=//p' "$receipt" 2>/dev/null | tail -1)" = "$CURRENT_SPAWNED_AT" ] || continue
    [ "$(sed -n 's/^phase=//p' "$receipt" 2>/dev/null | tail -1)" = merged ] || return 1
  done
}

if [ -e "$ADDITIONAL_RECEIPT" ] || [ -L "$ADDITIONAL_RECEIPT" ] || additional_pr_request; then
  PROVENANCE_RECEIPT=$ADDITIONAL_RECEIPT
fi

AUTHORIZATION=
if [ -e "$PROVENANCE_RECEIPT" ] || [ -L "$PROVENANCE_RECEIPT" ]; then
  if ! receipt_matches_request \
    && [ -n "$CURRENT_SPAWNED_AT" ] \
    && { [ "$(receipt_value schema)" = fm-pr-merge.v1 ] || [ "$(receipt_value schema)" = fm-pr-merge.v2 ] || [ "$(receipt_value schema)" = fm-pr-merge.v3 ] || [ "$(receipt_value schema)" = fm-pr-merge.v4 ]; } \
    && [ "$(receipt_value task_id)" = "$ID" ] \
    && [ "$(receipt_value phase)" = merged ] \
    && printf '%s\n' "$(receipt_value spawned_at)" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' \
    && [ "$(receipt_value spawned_at)" != "$CURRENT_SPAWNED_AT" ]; then
    HISTORY_DIR="$PROVENANCE_DIR/history"
    [ ! -e "$HISTORY_DIR" ] || { [ -d "$HISTORY_DIR" ] && [ ! -L "$HISTORY_DIR" ]; } \
      || { echo "error: merge provenance history is unavailable" >&2; exit 1; }
    mkdir -p "$HISTORY_DIR"
    OLD_SPAWNED_AT=$(receipt_value spawned_at)
    HISTORY_RECEIPT="$HISTORY_DIR/$(basename "$PROVENANCE_RECEIPT" .receipt).${OLD_SPAWNED_AT//:/-}.receipt"
    [ ! -e "$HISTORY_RECEIPT" ] || { echo "error: merge provenance history conflicts" >&2; exit 1; }
    mv "$PROVENANCE_RECEIPT" "$HISTORY_RECEIPT"
  fi
fi
if [ -e "$PROVENANCE_RECEIPT" ] || [ -L "$PROVENANCE_RECEIPT" ]; then
  receipt_matches_request || {
    echo "error: merge provenance conflicts with this task and PR" >&2
    if [ "$(receipt_value phase)" = merged ] && [ "$(receipt_value pr)" != "$URL" ]; then
      echo "hint: register a further PR of this task with bin/fm-pr-check.sh before merging it" >&2
    fi
    exit 1
  }
  CURRENT_SPAWNED_AT=$(receipt_value spawned_at)
  AUTHORIZATION=$(receipt_value authorization)
  if [ "$(receipt_value schema)" = fm-pr-merge.v4 ]; then
    PROJECT=$(receipt_value project)
  elif [ "$(receipt_value phase)" = prepared ] && [ -z "$PROJECT" ]; then
    echo "error: prepared merge provenance has no project checkout identity" >&2
    exit 1
  fi
elif [ -f "$META" ] && [ ! -L "$META" ]; then
  printf '%s\n' "$CURRENT_SPAWNED_AT" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' || {
    echo "error: task launch identity is unavailable" >&2
    exit 1
  }
  "$SCRIPT_DIR/fm-pr-check.sh" "$ID" "$URL"
  grep -qxF "pr=$URL" "$META" || {
    echo "error: PR metadata recording failed" >&2
    exit 1
  }
  AUTHORIZATION=live-meta
elif done_history_matches_request; then
  PROJECT=$(registry_project_for_pr) || {
    echo "error: no registered project clone matches $PR_OWNER/$PR_REPO; the Done record cannot supply a project checkout identity" >&2
    exit 1
  }
  CURRENT_SPAWNED_AT=
  AUTHORIZATION=done-history
else
  echo "error: task metadata is unavailable and no launch-bound merge receipt exists; Done history records no matching PR" >&2
  exit 1
fi
[ -n "$PROJECT" ] || {
  echo "error: project checkout identity is unavailable" >&2
  exit 1
}

PREPARED_EPOCH=$(receipt_value prepared_epoch)
case "$PREPARED_EPOCH" in ''|*[!0-9]*) PREPARED_EPOCH=$(date +%s) ;; esac
DEFAULT_BRANCH=
if [ "$(receipt_value phase)" != merged ]; then
  write_provenance_receipt prepared "$AUTHORIZATION" "$PREPARED_EPOCH"
fi

# shellcheck source=bin/fm-pr-landed-lib.sh
. "$SCRIPT_DIR/fm-pr-landed-lib.sh"

load_merge_evidence() {
  local rc
  fm_pr_load_github_landing && return 0
  rc=$?
  # The merge interface historically classifies wrong-base as unavailable
  # default-branch evidence; the poll exposes the distinct reason.
  [ "$rc" -ne 5 ] || return 2
  return "$rc"
}

load_post_merge_evidence() {
  local deadline remaining rc delay=1
  deadline=$(($(date +%s) + 120))
  while :; do
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    if load_merge_evidence; then
      return 0
    else
      rc=$?
      [ "$rc" -ne 4 ] || return 4
    fi
    remaining=$((deadline - $(date +%s)))
    [ "$remaining" -gt 0 ] || return 1
    [ "$delay" -le "$remaining" ] || delay=$remaining
    sleep "$delay"
    delay=$((delay * 2))
    [ "$delay" -le 10 ] || delay=10
  done
}

sync_local_mirror() {
  local forge_fetch forge_remote forge_tip mirror_after mirror_before mirror_git_dir
  local mirror_path origin_url pack_output ref_update_output remote
  local -a forge_remotes=()

  if [ -z "$PROJECT" ]; then
    echo "error: forge merge succeeded, but merge provenance has no project checkout identity" >&2
    return 1
  fi
  if ! git -C "$PROJECT" rev-parse --git-dir >/dev/null 2>&1; then
    echo "error: forge merge succeeded, but the project checkout is unavailable; local mirror state is unknown" >&2
    return 1
  fi
  origin_url=$(git -C "$PROJECT" config --get remote.origin.url 2>/dev/null) || {
    echo "error: forge merge succeeded, but project origin is unavailable; local mirror state is unknown" >&2
    return 1
  }
  case "$origin_url" in
    /*) mirror_path=$origin_url ;;
    ./*|../*) mirror_path=$(realpath -e -- "$PROJECT/$origin_url" 2>/dev/null) || mirror_path= ;;
    ~/*) mirror_path=$(realpath -e -- "${HOME:?}/${origin_url#~/}" 2>/dev/null) || mirror_path= ;;
    file:///*) mirror_path=$(realpath -e -- "${origin_url#file://}" 2>/dev/null) || mirror_path= ;;
    *)
      echo "mirror: not configured; project origin is not a local filesystem mirror"
      return 0
      ;;
  esac
  mirror_path=$(realpath -e -- "$mirror_path" 2>/dev/null) || {
    echo "error: forge merge succeeded, but the local mirror origin path is unavailable" >&2
    return 1
  }
  mirror_git_dir=$(git --git-dir="$mirror_path" rev-parse --absolute-git-dir 2>/dev/null) || {
    echo "error: forge merge succeeded, but the local mirror origin is not a Git repository" >&2
    return 1
  }
  mirror_git_dir=$(realpath -e -- "$mirror_git_dir" 2>/dev/null) || return 1
  if [ "$mirror_git_dir" != "$mirror_path" ] \
    || [ "$(git --git-dir="$mirror_path" rev-parse --is-bare-repository 2>/dev/null)" != true ]; then
    echo "error: forge merge succeeded, but the local mirror origin is not the expected bare repository" >&2
    return 1
  fi

  while IFS= read -r remote; do
    [ -n "$remote" ] && [ "$remote" != origin ] || continue
    if github_remote_matches_pr "$PROJECT" "$remote"; then
      forge_remotes+=("$remote")
    fi
  done < <(git -C "$PROJECT" remote)
  if [ "${#forge_remotes[@]}" -ne 1 ]; then
    echo "error: forge merge succeeded, but the project has ${#forge_remotes[@]} GitHub remotes matching $PR_OWNER/$PR_REPO; local mirror origin was not updated" >&2
    return 1
  fi
  forge_remote=${forge_remotes[0]}

  if ! forge_fetch=$(git -C "$PROJECT" fetch --no-tags "$forge_remote" \
      "refs/heads/$DEFAULT_BRANCH" 2>&1); then
    echo "error: forge merge succeeded, but $forge_remote/$DEFAULT_BRANCH could not be fetched; local mirror origin was not updated: $forge_fetch" >&2
    return 1
  fi
  forge_tip=$(git -C "$PROJECT" rev-parse FETCH_HEAD)
  if ! git -C "$PROJECT" merge-base --is-ancestor "$MERGE_COMMIT" "$forge_tip"; then
    echo "error: forge merge succeeded, but $forge_remote/$DEFAULT_BRANCH does not contain confirmed commit $MERGE_COMMIT; local mirror origin was not updated" >&2
    return 1
  fi

  if ! mirror_before=$(git --git-dir="$mirror_path" rev-parse "refs/heads/$DEFAULT_BRANCH" 2>&1); then
    echo "error: forge merge succeeded, but local mirror origin refs/heads/$DEFAULT_BRANCH could not be read: $mirror_before" >&2
    return 1
  fi
  if [ "$mirror_before" = "$MERGE_COMMIT" ]; then
    echo "mirror: origin refs/heads/$DEFAULT_BRANCH already at $MERGE_COMMIT"
    return 0
  fi
  if git -C "$PROJECT" merge-base --is-ancestor "$mirror_before" "$MERGE_COMMIT"; then
    set -o pipefail
    if ! pack_output=$(
      printf '%s\n^%s\n' "$MERGE_COMMIT" "$mirror_before" \
        | git -C "$PROJECT" pack-objects --stdout --revs \
        | git --git-dir="$mirror_path" index-pack --stdin 2>&1
    ); then
      set +o pipefail
      echo "error: forge merge succeeded, but confirmed objects could not be copied to the local mirror: $pack_output" >&2
      return 1
    fi
    set +o pipefail
    if ref_update_output=$(git --git-dir="$mirror_path" update-ref \
        "refs/heads/$DEFAULT_BRANCH" "$MERGE_COMMIT" "$mirror_before" 2>&1); then
      echo "mirror: origin refs/heads/$DEFAULT_BRANCH fast-forwarded $mirror_before -> $MERGE_COMMIT"
      return 0
    fi
    mirror_after=$(git --git-dir="$mirror_path" rev-parse "refs/heads/$DEFAULT_BRANCH" 2>/dev/null || printf unknown)
    echo "REFUSED: local mirror origin moved from $mirror_before to $mirror_after before refs/heads/$DEFAULT_BRANCH could fast-forward to $MERGE_COMMIT; forge merge succeeded and the mirror was not overwritten: $ref_update_output" >&2
    return 1
  fi
  if git -C "$PROJECT" merge-base --is-ancestor "$MERGE_COMMIT" "$mirror_before"; then
    echo "mirror: origin refs/heads/$DEFAULT_BRANCH already contains $MERGE_COMMIT at $mirror_before"
    return 0
  fi
  echo "REFUSED: local mirror origin cannot fast-forward refs/heads/$DEFAULT_BRANCH from $mirror_before to $MERGE_COMMIT because the histories diverged; forge merge succeeded and the mirror was not forced" >&2
  return 1
}

merge_args=()
if ! caller_has_merge_method "$@"; then
  merge_args=(--squash)
fi

# Preserve gh-axi's supported --method syntax when using native gh.
native_args=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --method)
      [ "$#" -ge 2 ] || { echo "error: --method requires a value" >&2; exit 1; }
      method=$2
      shift 2
      ;;
    --method=*) method=${1#*=}; shift ;;
    --body|--body-file|--subject)
      [ "$#" -ge 2 ] || { echo "error: $1 requires a value" >&2; exit 1; }
      native_args+=("$1" "$2")
      shift 2
      continue
      ;;
    *) native_args+=("$1"); shift; continue ;;
  esac
  case "$method" in
    merge|squash|rebase) native_args+=("--$method") ;;
    *) echo "error: --method must be merge, squash, or rebase" >&2; exit 1 ;;
  esac
done

if load_merge_evidence; then
  :
else
  merge_evidence_rc=$?
  case "$merge_evidence_rc" in
    1)
      if ! CHECK_REPORT=$("$SCRIPT_DIR/fm-pr-checks.sh" "$URL"); then
        echo "error: PR CI check status is unavailable; provenance remains prepared" >&2
        exit 1
      fi
      CHECK_STATE=$(printf '%s\n' "$CHECK_REPORT" | sed -n 's/^check_state: \([^[:space:]][^[:space:]]*\)$/\1/p')
      case "$CHECK_STATE" in
        passing) ;;
        failing|ABSENT)
          printf '%s\n' "$CHECK_REPORT" >&2
          echo "error: PR CI checks are $CHECK_STATE; provenance remains prepared" >&2
          exit 1
          ;;
        *)
          echo "error: PR CI check status is invalid; provenance remains prepared" >&2
          exit 1
          ;;
      esac
      CHECKED_HEAD=$(printf '%s\n' "$CHECK_REPORT" | sed -n 's/^checked_head: \([0-9a-f]*\)$/\1/p')
      fm_pr_head_valid "$CHECKED_HEAD" || {
        echo "error: PR checked head is unavailable; provenance remains prepared" >&2
        exit 1
      }
      fm_pr_require_default_base github github.com "$PR_OWNER/$PR_REPO" "$PR_NUMBER" || {
        echo "error: PR default-branch destination could not be verified; provenance remains prepared" >&2
        exit 1
      }
      ;;
    4) echo "error: invalid forge evidence; provenance remains prepared" >&2; exit 1 ;;
    2) echo "error: merged PR default-branch evidence is unavailable; provenance remains prepared" >&2; exit 1 ;;
    *) echo "error: forge merge state is unavailable; provenance remains prepared" >&2; exit 1 ;;
  esac
  gh pr merge "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" \
    "${merge_args[@]+"${merge_args[@]}"}" "${native_args[@]+"${native_args[@]}"}" \
    --match-head-commit "$CHECKED_HEAD"
  load_post_merge_evidence || {
    merge_evidence_rc=$?
    if [ "$merge_evidence_rc" -eq 4 ]; then
      echo "error: merge was issued but forge evidence is invalid; provenance remains prepared; verify $URL before retrying the merge" >&2
      exit 1
    fi
    echo "error: confirmation timed out: merge was issued but could not be confirmed on the default branch; provenance remains prepared; verify $URL and its default-branch commit before retrying the merge" >&2
    exit 1
  }
fi
sync_local_mirror || exit 1
write_provenance_receipt merged "$AUTHORIZATION" "$PREPARED_EPOCH" "$MERGED_AT" "$MERGE_COMMIT"
if [ -f "$META" ] && [ ! -L "$META" ]; then
  if [ -n "$MERGED_AT" ]; then
    fm_task_meta_set_once "$META" merged_at "$MERGED_AT" || {
      echo "error: merged PR succeeded but its forge timestamp could not be recorded" >&2
      exit 1
    }
  fi
  fm_task_meta_set_once "$META" outcome pr-merged || {
    echo "error: merged PR succeeded but its lifecycle outcome could not be recorded" >&2
    exit 1
  }
fi
# The effort store binds a merge lifecycle record to the task's launch identity;
# a Done-history merge has none, so there is no record it could capture.
if [ "$AUTHORIZATION" = done-history ]; then
  echo "effort: not captured; a Done-history merge has no launch identity to bind a lifecycle record to"
else
  "$FM_ROOT/bin/fm-effort-store.sh" capture "$ID" --outcome pr-merged >/dev/null || {
    echo "error: merged PR succeeded but its effort record could not be captured" >&2
    exit 1
  }
fi
"$SCRIPT_DIR/fm-backlog-integrity.sh" landed "$ID" PR-merge --pr "$URL" || {
  echo "error: merged PR succeeded but the backlog outcome could not be recorded" >&2
  exit 1
}

# The merge has landed. Record that outcome in Linear - Done, plus the pull
# request as an attachment - because this is the last moment the task id and the
# pull request are known together; data/backlog.md prunes Done to the recent few.
# Non-fatal by contract (bin/fm-linear-merge-write.sh always exits 0), and after
# every fatal step so a merge that failed above never reaches it.
"$SCRIPT_DIR/fm-linear-merge-write.sh" "$ID" "$URL" || true

# The PR's CI run ledger is read from the forge now, while it is the forge's
# own record of this landing; it is keyed by task and PR rather than launch, so
# a Done-history merge captures too. It runs after the fleet's own records so a
# slow forge never delays the backlog outcome or the Linear write, and the
# merge has already landed, so a forge read that fails is reported, never
# fatal: `fm-effort-store.sh backfill-ci` recovers any receipt without a ledger.
if CI_CAPTURE=$("$FM_ROOT/bin/fm-effort-store.sh" capture-ci "$ID" "$URL" --from merge 2>&1); then
  printf '%s\n' "$CI_CAPTURE" | sed 's/^/ci: /'
else
  echo "ci: not captured; run fm-effort-store.sh backfill-ci later: $(printf '%s\n' "$CI_CAPTURE" | tail -1)"
fi

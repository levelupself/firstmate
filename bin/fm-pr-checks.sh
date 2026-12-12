#!/usr/bin/env bash
# Report a GitHub PR's CI checks as exactly one of passing, failing, or ABSENT.
# checked_head is a bare SHA for the immutable commit whose rollup was read;
# it must be used as the merge's expected-head condition. Never combine checks
# read by PR number with a head SHA obtained in a later request.
# ABSENT means gh-axi found no registered checks and is never a passing result.
# A pending check is failing for merge-readiness purposes, while skipped checks
# do not prevent an otherwise passing result.
# The forge's mergeable_state is reported beside the check state so an absent
# run caused by a merge conflict remains distinguishable from a repository that
# has no configured CI.
# Usage: fm-pr-checks.sh <pr-url>
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"

if [ "$#" -ne 1 ] || ! fm_pr_url_parse "$1" || [ "$FM_PR_PROVIDER" != github ]; then
  echo "error: invalid PR check request" >&2
  exit 2
fi

PR_OWNER=$FM_PR_OWNER
PR_REPO=$FM_PR_REPO
PR_NUMBER=$FM_PR_NUMBER

if ! HEAD_OUTPUT=$(gh-axi api "/repos/$PR_OWNER/$PR_REPO/pulls/$PR_NUMBER" \
  --jq '{head_sha: .head.sha, mergeable_state: .mergeable_state}'); then
  echo "error: PR head and mergeable state are unavailable" >&2
  exit 1
fi
HEAD_FIELDS=$(printf '%s\n' "$HEAD_OUTPUT" | python3 "$SCRIPT_DIR/fm-pr-evidence.py" readiness) || exit 1
mapfile -t fields <<< "$HEAD_FIELDS"
CHECKED_HEAD=${fields[0]}
MERGEABLE_STATE=${fields[1]}

# Query the commit object by immutable OID, not the moving PR reference.
# The rollup covers all contexts, avoiding a first-page-only green result.
# SUCCESS includes neutral/skipped CheckRuns; EXPECTED StatusContexts, like
# skipped checks in the existing reporter, do not prevent readiness.
# shellcheck disable=SC2016 # GraphQL variables stay literal; URL segments are validated.
CHECK_QUERY='query($head: GitObjectID!) {
  repository(owner: "'"$PR_OWNER"'", name: "'"$PR_REPO"'") {
    object(oid: $head) { ... on Commit {
      oid
      statusCheckRollup { state contexts { totalCount } }
    } }
  }
}'
if ! CHECKS_OUTPUT=$(gh-axi api POST graphql --field "query=$CHECK_QUERY" \
  --field "head=$CHECKED_HEAD" \
  --jq 'if .errors then error("commit checks unavailable") else
    .data.repository.object | {checked_head: .oid, rollup_state: .statusCheckRollup.state,
    check_count: (if .statusCheckRollup == null then 0 else .statusCheckRollup.contexts.totalCount end)} end'); then
  echo "error: PR CI checks are unavailable" >&2
  exit 1
fi
CHECK_FIELDS=$(printf '%s\n' "$CHECKS_OUTPUT" | python3 "$SCRIPT_DIR/fm-pr-evidence.py" checks) || exit 1
mapfile -t fields <<< "$CHECK_FIELDS"
if [ "${fields[0]}" != "$CHECKED_HEAD" ]; then
  echo "error: PR CI evidence belongs to a different commit" >&2
  exit 1
fi

printf 'check_state: %s\n' "${fields[1]}"
printf 'checked_head: %s\n' "$CHECKED_HEAD"
printf 'mergeable_state: %s\n' "$MERGEABLE_STATE"
printf '%s\n' "$CHECKS_OUTPUT" | sed '/^checked_head:/d'

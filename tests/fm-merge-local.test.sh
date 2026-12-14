#!/usr/bin/env bash
# Behavior tests for approved local landing publication.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=tests/lib.sh
. "$ROOT/tests/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-merge-local-tests)
trap 'rm -rf "$TMP_ROOT"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok - $*"; }

commit_file() {
  local repo=$1 file=$2 value=$3 message=$4
  printf '%s\n' "$value" > "$repo/$file"
  git -C "$repo" add "$file"
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -q -m "$message"
}

# Omit unrelated deferred effort ingestion and fleet monitoring from fixtures.
helper_root="$TMP_ROOT/helper-root"
mkdir -p "$helper_root/bin"
printf '#!/usr/bin/env bash\nexit 0\n' > "$helper_root/bin/fm-guard.sh"
chmod +x "$helper_root/bin/fm-guard.sh"

home="$TMP_ROOT/home"
project="$TMP_ROOT/project"
mirror="$TMP_ROOT/mirror.git"
github="$TMP_ROOT/github.git"
mkdir -p "$home/state" "$home/data"
git init -q --bare "$mirror"
git init -q --bare "$github"
git init -q -b main "$project"
commit_file "$project" baseline.txt baseline baseline
git -C "$project" remote add mirror "$mirror"
git -C "$project" remote add github "$github"
git -C "$project" push -q mirror main
git -C "$project" push -q github main
git --git-dir="$mirror" symbolic-ref HEAD refs/heads/main
git --git-dir="$github" symbolic-ref HEAD refs/heads/main
git -C "$project" checkout -q -b fm/local-publish
commit_file "$project" feature.txt published feature
landed=$(git -C "$project" rev-parse HEAD)
git -C "$project" checkout -q main
cat > "$home/state/local-publish.meta" <<EOF
project=$project
mode=local-only
spawned_at=2026-09-03T00:00:00Z
EOF

FM_HOME="$home" FM_ROOT_OVERRIDE="$helper_root" \
  "$ROOT/bin/fm-merge-local.sh" local-publish > "$TMP_ROOT/local-publish.out"

grep -F 'local-merge for local-publish proceeded with no backlog present' \
  "$TMP_ROOT/local-publish.out" >/dev/null \
  || fail "approved landing did not explicitly report the absent backlog"

[ "$(git --git-dir="$mirror" rev-parse main)" = "$landed" ] \
  || fail "approved landing did not update the local bare mirror"
[ "$(git --git-dir="$github" rev-parse main)" = "$landed" ] \
  || fail "approved landing did not update the GitHub remote"
pass "approved landing updates every configured remote whose HEAD names the project default"

git -C "$project" checkout -q -b fm/missing-backlog-row
commit_file "$project" missing-row.txt missing missing
missing_row_head=$(git -C "$project" rev-parse HEAD)
git -C "$project" checkout -q main
cat > "$home/state/missing-backlog-row.meta" <<EOF
project=$project
mode=local-only
spawned_at=2026-09-03T00:00:30Z
EOF
printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
if FM_HOME="$home" FM_ROOT_OVERRIDE="$helper_root" \
    "$ROOT/bin/fm-merge-local.sh" missing-backlog-row > "$TMP_ROOT/missing-row.out" 2>&1; then
  fail "local landing unexpectedly accepted a missing backlog row"
fi
grep -F 'task missing-backlog-row is absent from the backlog' "$TMP_ROOT/missing-row.out" >/dev/null \
  || fail "local landing refusal did not identify the missing row"
[ "$(git -C "$project" rev-parse main)" != "$missing_row_head" ] \
  || fail "local landing changed main before refusing the missing row"
rm "$home/data/backlog.md"
pass "local landing refuses a missing row before repository mutation"

git -C "$project" checkout -q -b fm/refused-publish
commit_file "$project" refused.txt refused refused
git -C "$project" checkout -q main
before=$(git -C "$project" rev-parse main)
competitor="$TMP_ROOT/competitor"
git clone -q "$mirror" "$competitor"
commit_file "$competitor" remote.txt remote remote
git -C "$competitor" push -q origin main
remote_before=$(git --git-dir="$mirror" rev-parse main)
cat > "$home/state/refused-publish.meta" <<EOF
project=$project
mode=local-only
spawned_at=2026-09-03T00:01:00Z
EOF

if FM_HOME="$home" FM_ROOT_OVERRIDE="$helper_root" \
    "$ROOT/bin/fm-merge-local.sh" refused-publish >"$TMP_ROOT/refused.out" 2>&1; then
  fail "non-fast-forward remote unexpectedly allowed a local landing"
fi
grep -F 'REFUSED: mirror cannot fast-forward refs/heads/main' "$TMP_ROOT/refused.out" >/dev/null \
  || fail "non-fast-forward refusal did not name the remote and branch"
[ "$(git -C "$project" rev-parse main)" = "$before" ] \
  || fail "refused remote publication still changed the local default"
[ "$(git --git-dir="$mirror" rev-parse main)" = "$remote_before" ] \
  || fail "refused remote publication rewrote the remote"
pass "a non-fast-forward remote stops the landing without force or local movement"

unpublished="$TMP_ROOT/unpublished"
git init -q -b main "$unpublished"
commit_file "$unpublished" baseline.txt baseline baseline
git -C "$unpublished" checkout -q -b fm/no-publication-remote
commit_file "$unpublished" unpublished.txt unpublished unpublished
git -C "$unpublished" checkout -q main
unpublished_before=$(git -C "$unpublished" rev-parse main)
cat > "$home/state/no-publication-remote.meta" <<EOF
project=$unpublished
mode=local-only
spawned_at=2026-09-03T00:02:00Z
EOF

if FM_HOME="$home" FM_ROOT_OVERRIDE="$helper_root" \
    "$ROOT/bin/fm-merge-local.sh" no-publication-remote >"$TMP_ROOT/no-publication-remote.out" 2>&1; then
  fail "landing without a publication remote unexpectedly succeeded"
fi
grep -F 'REFUSED: no configured remote advertises main as its default branch' \
  "$TMP_ROOT/no-publication-remote.out" >/dev/null \
  || fail "missing publication remote refusal was not clear"
grep -F 'configured remotes inspected: none' "$TMP_ROOT/no-publication-remote.out" >/dev/null \
  || fail "missing publication remote refusal did not report the inspected set"
[ "$(git -C "$unpublished" rev-parse main)" = "$unpublished_before" ] \
  || fail "missing publication remote refusal changed the local default"
pass "a landing without a discoverable publication remote is refused"

# Real Git talks to a controlled receive-pack endpoint. Upload-pack remains
# readable; only the remote's write capability/failure changes between cases.
transport="$TMP_ROOT/transport"
cat > "$transport" <<'EOF'
#!/usr/bin/env bash
set -eu
service=$1 repo=$2 access=$3
printf '%s %s\n' "$service" "$access" >> "$repo.calls"
if [ "$service" = git-receive-pack ]; then
  case "$access" in
    denied)
      echo 'remote: Permission to fixtures/upstream.git denied to fixture-writer.' >&2
      exit 1 ;;
    write-denied)
      echo 'remote: Write access to repository not granted.' >&2
      exit 1 ;;
    unreachable)
      echo 'fatal: unable to access own remote: Could not resolve host: own.invalid' >&2
      exit 1 ;;
    auth-failed)
      echo 'fatal: Authentication failed for own remote' >&2
      exit 1 ;;
    forbidden)
      echo 'fatal: The requested URL returned error: 403' >&2
      exit 1 ;;
  esac
fi
exec "$service" "$repo"
EOF
chmod +x "$transport"

capability_case() {
  local case_id=$1 own_name=$2 other_name=$3 access=$4
  local repo="$TMP_ROOT/$case_id" own="$TMP_ROOT/$case_id-own.git"
  local other="$TMP_ROOT/$case_id-other.git" output="$TMP_ROOT/$case_id.out"
  local base target
  git init -q -b main "$repo"
  git -C "$repo" config protocol.ext.allow always
  commit_file "$repo" baseline.txt baseline baseline
  base=$(git -C "$repo" rev-parse HEAD)
  git clone -q --bare "$repo" "$own"
  git clone -q --bare "$repo" "$other"
  git -C "$repo" remote add "$own_name" "$own"
  git -C "$repo" remote add "$other_name" "ext::$transport %S $other $access"
  git -C "$repo" checkout -q -b "fm/$case_id"
  commit_file "$repo" feature.txt feature feature
  target=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" checkout -q main
  cat > "$home/state/$case_id.meta" <<EOF
project=$repo
mode=local-only
spawned_at=2026-09-05T00:00:00Z
EOF
  case "$access" in
    denied|write-denied)
      if ! FM_HOME="$home" FM_ROOT_OVERRIDE="$helper_root" \
          "$ROOT/bin/fm-merge-local.sh" "$case_id" > "$output" 2>&1; then
        fail "read-only $other_name blocked approved landing: $(cat "$output")"
      fi
      [ "$(git -C "$repo" rev-parse main)" = "$target" ] || fail "fork landing did not move main"
      [ "$(git --git-dir="$own" rev-parse main)" = "$target" ] || fail "own remote was left behind"
      [ "$(git --git-dir="$other" rev-parse main)" = "$base" ] || fail "read-only upstream changed"
      grep -F "excluded remote $other_name: push access denied" "$output" >/dev/null \
        || fail "outcome omitted excluded remote and reason"
      grep -F "published remote $own_name:" "$output" >/dev/null \
        || fail "outcome omitted published remote"
      [ "$(grep -c 'git-receive-pack' "$other.calls")" -eq 1 ] \
        || fail "excluded upstream was not capability-checked exactly once"
      pass "fork lands with writable $own_name and visibly excludes read-only $other_name ($access)"
      ;;
    *)
      if FM_HOME="$home" FM_ROOT_OVERRIDE="$helper_root" \
          "$ROOT/bin/fm-merge-local.sh" "$case_id" > "$output" 2>&1; then
        fail "$access own remote unexpectedly allowed landing"
      fi
      grep -F "REFUSED: $other_name cannot fast-forward" "$output" >/dev/null \
        || fail "uncertain push failure did not name $other_name: $(cat "$output")"
      case "$access" in
        unreachable) grep -F 'Could not resolve host: own.invalid' "$output" >/dev/null ;;
        auth-failed) grep -F 'Authentication failed' "$output" >/dev/null ;;
        forbidden) grep -F 'returned error: 403' "$output" >/dev/null ;;
      esac || fail "concrete $access failure was hidden"
      [ "$(git -C "$repo" rev-parse main)" = "$base" ] || fail "failed preflight moved main"
      [ "$(git --git-dir="$own" rev-parse main)" = "$base" ] || fail "failed preflight published another remote"
      [ "$(git --git-dir="$other" rev-parse main)" = "$base" ] || fail "failed preflight moved failing remote"
      pass "$access own remote refuses with concrete failure and no branch movement"
      ;;
  esac
}

# Names deliberately contradict conventional origin/fork/upstream assumptions.
capability_case readonly-origin fork origin denied
capability_case readonly-fork origin fork denied
capability_case readonly-arbitrary zebra alpha write-denied
capability_case unreachable-own mirror upstream unreachable
capability_case unauthenticated-own mirror fork auth-failed
capability_case ambiguous-forbidden mirror origin forbidden

# Each race uses real repositories and mutates refs at an observable Git boundary.
# Run the cases independently so one failure does not hide the other regressions.
race_fixture() {
  race_id=$1
  race_repo="$TMP_ROOT/$race_id"
  race_remote="$TMP_ROOT/$race_id.git"
  git init -q -b main "$race_repo"
  commit_file "$race_repo" baseline.txt baseline baseline
  race_base=$(git -C "$race_repo" rev-parse HEAD)
  git clone -q --bare "$race_repo" "$race_remote"
  git -C "$race_repo" remote add origin "$race_remote"
  git -C "$race_repo" checkout -q -b "fm/$race_id"
  commit_file "$race_repo" a.txt a a
  race_a=$(git -C "$race_repo" rev-parse HEAD)
  git -C "$race_repo" checkout -q -b "fm/$race_id-second"
  commit_file "$race_repo" b.txt b b
  race_b=$(git -C "$race_repo" rev-parse HEAD)
  git -C "$race_repo" checkout -q main
  cat > "$home/state/$race_id.meta" <<EOF
project=$race_repo
mode=local-only
spawned_at=2026-12-12T00:00:00Z
EOF
}

race_merge() {
  FM_HOME="$home" FM_ROOT_OVERRIDE="$helper_root" \
    "$ROOT/bin/fm-merge-local.sh" "$race_id" > "$TMP_ROOT/$race_id.out" 2>&1
}

race_receipt() {
  grep -Fx "landed_sha=$race_a" "$home/data/local-landings/$race_id.receipt" >/dev/null \
    || fail "receipt did not name selected A"
  grep -Fx 'phase=landed' "$home/data/local-landings/$race_id.receipt" >/dev/null \
    || fail "receipt was not completed"
}

race_task_ref() {
  race_fixture race-task-ref
  cat > "$race_repo/.git/hooks/pre-push" <<EOF
#!/usr/bin/env bash
exec git -C "$race_repo" update-ref "refs/heads/fm/$race_id" "$race_b"
EOF
  chmod +x "$race_repo/.git/hooks/pre-push"
  race_merge || fail "selected A could not land: $(cat "$TMP_ROOT/$race_id.out")"
  [ "$(git -C "$race_repo" rev-parse "fm/$race_id")" = "$race_b" ] || fail "task ref did not advance"
  [ "$(git --git-dir="$race_remote" rev-parse main)" = "$race_a" ] \
    || fail "task ref advanced during preflight: published unrecorded B instead of selected A"
  [ "$(git -C "$race_repo" rev-parse main)" = "$race_a" ] || fail "local landing did not select A"
  race_receipt
  pass "task ref movement during preflight preserves selected commit and receipt"
}

race_default_ref() {
  race_fixture race-default-ref
  cat > "$race_repo/.git/hooks/pre-push" <<EOF
#!/usr/bin/env bash
exec git -C "$race_repo" merge --ff-only "$race_b"
EOF
  chmod +x "$race_repo/.git/hooks/pre-push"
  if race_merge; then
    fail "default base changed during preflight but landing did not refuse"
  fi
  grep -F 'default branch changed during preflight' "$TMP_ROOT/$race_id.out" >/dev/null \
    || fail "changed base refusal did not explain the race"
  [ "$(git --git-dir="$race_remote" rev-parse main)" = "$race_base" ] || fail "changed base was published"
  [ ! -e "$home/data/local-landings/$race_id.receipt" ] || fail "changed base prepared a misleading receipt"
  pass "default base movement during preflight refuses before publication"
}

# The wrapper delegates every operation to real Git. It models another writer
# between landing and publication, or pauses a landing while a peer preflights.
race_bin="$TMP_ROOT/race-bin"
mkdir -p "$race_bin"
real_git=$(command -v git)
cat > "$race_bin/git" <<'EOF'
#!/usr/bin/env bash
set -eu
if [ "${1:-}" = -C ] && [ "$2" = "$RACE_REPO" ]; then
  case "${3:-}" in
    merge)
      if [ "${RACE_ROLE:-}" = first ]; then
        "$REAL_GIT" "$@"
        : > "$RACE_REPO/../first-merged"
        for ((i=0; i<200; i++)); do
          [ ! -e "$RACE_REPO/../release-first" ] || exit 0
          sleep 0.05
        done
        exit 1
      elif [ "${RACE_ROLE:-}" = second ] && [ ! -e "$RACE_REPO/../first-published" ]; then
        : > "$RACE_REPO/../overlap"
      fi
      ;;
    push)
      case " $* " in
        *' --dry-run '*)
          if [ "${RACE_ROLE:-}" = second ]; then
            : > "$RACE_REPO/../second-preflight"
          fi
          ;;
        *)
          if [ "${RACE_ROLE:-}" = drift ]; then
            "$REAL_GIT" -C "$RACE_REPO" merge --ff-only "$RACE_B" >/dev/null
          fi
          "$REAL_GIT" "$@"
          if [ "${RACE_ROLE:-}" = first ]; then
            "$REAL_GIT" --git-dir="$RACE_REMOTE" rev-parse main > "$RACE_REPO/../first-published"
          fi
          exit 0
          ;;
      esac
      ;;
  esac
fi
exec "$REAL_GIT" "$@"
EOF
chmod +x "$race_bin/git"

race_push_ref() {
  race_fixture race-push-ref
  PATH="$race_bin:$PATH" REAL_GIT="$real_git" RACE_REPO="$race_repo" \
    RACE_B="$race_b" RACE_ROLE=drift race_merge || fail "immutable publication failed"
  [ "$(git -C "$race_repo" rev-parse main)" = "$race_b" ] || fail "publication ref did not move"
  [ "$(git --git-dir="$race_remote" rev-parse main)" = "$race_a" ] \
    || fail "moving default ref replaced selected A during publication"
  race_receipt
  pass "publication uses immutable A even if an outside writer moves the default ref"
}

race_wait_file() {
  local file=$1 i
  for ((i=0; i<200; i++)); do
    [ ! -e "$file" ] || return 0
    sleep 0.05
  done
  return 1
}

race_concurrent() {
  race_fixture race-concurrent
  local other_home="$TMP_ROOT/other-home" first_pid second_pid first_rc=0 second_rc=0 sync_ok=1
  mkdir -p "$other_home/state" "$other_home/data"
  cp "$home/state/$race_id.meta" "$other_home/state/$race_id-second.meta"
  PATH="$race_bin:$PATH" REAL_GIT="$real_git" RACE_REPO="$race_repo" \
    RACE_REMOTE="$race_remote" RACE_ROLE=first race_merge &
  first_pid=$!
  race_wait_file "$TMP_ROOT/first-merged" || sync_ok=0
  PATH="$race_bin:$PATH" REAL_GIT="$real_git" RACE_REPO="$race_repo" \
    RACE_ROLE=second FM_HOME="$other_home" FM_ROOT_OVERRIDE="$helper_root" \
    "$ROOT/bin/fm-merge-local.sh" "$race_id-second" > "$TMP_ROOT/second.out" 2>&1 &
  second_pid=$!
  race_wait_file "$TMP_ROOT/second-preflight" || sync_ok=0
  # Give an unprotected peer time to reach merge while the first is suspended.
  for ((i=0; i<20; i++)); do
    [ ! -e "$TMP_ROOT/overlap" ] || break
    sleep 0.05
  done
  : > "$TMP_ROOT/release-first"
  wait "$first_pid" || first_rc=$?
  wait "$second_pid" || second_rc=$?
  [ "$sync_ok" = 1 ] || fail "concurrent fixture did not reach both boundaries"
  [ "$first_rc" = 0 ] && [ "$second_rc" = 0 ] \
    || fail "concurrent landing failed: $(cat "$TMP_ROOT/$race_id.out" "$TMP_ROOT/second.out")"
  [ ! -e "$TMP_ROOT/overlap" ] || fail "another home's task mutated default before first publication completed"
  [ "$(cat "$TMP_ROOT/first-published")" = "$race_a" ] || fail "peer head replaced first publication"
  race_receipt
  [ "$(git --git-dir="$race_remote" rev-parse main)" = "$race_b" ] || fail "peer publication did not complete"
  grep -Fx "landed_sha=$race_b" "$other_home/data/local-landings/$race_id-second.receipt" >/dev/null \
    || fail "peer receipt did not name B"
  pass "project landing serialization spans publication across tasks and homes"
}

race_failed=0
(race_task_ref) || race_failed=1
(race_default_ref) || race_failed=1
(race_push_ref) || race_failed=1
(race_concurrent) || race_failed=1
[ "$race_failed" = 0 ] || exit 1

printf '# all fm-merge-local tests passed\n' 

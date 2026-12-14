#!/usr/bin/env bash
# Remote success must not consume local retry authority before publication.
# Only transport and reply-source lifecycle are stubbed; no live endpoints run.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-remote-retirement-publication)
CODE="$TMP_ROOT/code"
mkdir -p "$CODE"
cp -R "$ROOT/bin" "$CODE/bin"
cat > "$CODE/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
cat > "$CODE/bin/fm-procevent-remote-reply.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_HOME/reply.log"
exit 0
SH
cat > "$CODE/bin/fm-on.sh" <<'SH'
#!/usr/bin/env bash
# Repeated remote retire is idempotent, including after local publication fails.
printf '%s\n' "$*" >> "$FM_HOME/remote.log"
touch "$FM_HOME/remote-retired"
exit 0
SH
chmod +x "$CODE/bin/fm-guard.sh" "$CODE/bin/fm-procevent-remote-reply.sh" "$CODE/bin/fm-on.sh"

# Delegate injected failures to real utilities so the failure is an I/O error,
# rather than relying on permission bits (which root test runners can bypass).
FAKEBIN="$TMP_ROOT/fakebin"
mkdir -p "$FAKEBIN"
export U21_REAL_RM U21_REAL_MV U21_REAL_GREP U21_REAL_AWK U21_REAL_MKTEMP U21_REAL_OD
U21_REAL_RM=$(command -v rm)
U21_REAL_MV=$(command -v mv)
U21_REAL_GREP=$(command -v grep)
U21_REAL_AWK=$(command -v awk)
U21_REAL_MKTEMP=$(command -v mktemp)
U21_REAL_OD=$(command -v od)
cat > "$FAKEBIN/rm" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ "${U21_FAULT:-}" = final-remove ] && [ "$arg" = "$FM_HOME/state/ios.turn-progress" ]; then
    touch "$FM_HOME/injected"
    # Simulate rm consuming an earlier operand before failing on a later one.
    "$U21_REAL_RM" -f -- "$FM_HOME/state/ios.turn-ended"
    exit 1
  fi
  if [ "${U21_FAULT:-}" = meta-remove ] && [ "$arg" = "$FM_HOME/state/ios.meta" ]; then
    touch "$FM_HOME/injected"
    exit 1
  fi
  if [ "${U21_FAULT:-}" = remove ] && [ "$arg" = ./a-retiring ]; then
    touch "$FM_HOME/injected"
    exec "$U21_REAL_RM" -f -- "$FM_HOME/refuse-remove-directory"
  fi
done
exec "$U21_REAL_RM" "$@"
SH
cat > "$FAKEBIN/mv" <<'SH'
#!/usr/bin/env bash
if [ "${U21_FAULT:-}" = rename ] && [ "${*: -1}" = "$FM_HOME/data/secondmates.md" ]; then
  touch "$FM_HOME/injected"
  exec "$U21_REAL_MV" "$@" "$FM_HOME/not-a-directory/registry"
fi
exec "$U21_REAL_MV" "$@"
SH
for utility in grep awk; do
  cat > "$FAKEBIN/$utility" <<'SH'
#!/usr/bin/env bash
utility=${0##*/}
case "$utility" in grep) real=$U21_REAL_GREP ;; awk) real=$U21_REAL_AWK ;; esac
if [ "${U21_FAULT:-}" = read ] && [ "${*: -1}" = "$FM_HOME/data/secondmates.md" ]; then
  touch "$FM_HOME/injected"
  exec "$real" "$@" "$FM_HOME/missing-registry"
fi
exec "$real" "$@"
SH
done
cat > "$FAKEBIN/mktemp" <<'SH'
#!/usr/bin/env bash
case "${U21_FAULT:-}:${*: -1}" in
  stage:"$FM_HOME/data/secondmates.md.tmp."*)
    touch "$FM_HOME/injected"
    exec "$U21_REAL_MKTEMP" "$FM_HOME/not-a-directory/registry.XXXXXX"
    ;;
esac
exec "$U21_REAL_MKTEMP" "$@"
SH
cat > "$FAKEBIN/od" <<'SH'
#!/usr/bin/env bash
if [ "${U21_FAULT:-}" = receipt-encode ] && [ "$*" = "-An -v -tx1" ]; then
  touch "$FM_HOME/injected"
  exit 1
fi
exec "$U21_REAL_OD" "$@"
SH
chmod +x "$FAKEBIN/"*

make_case() {
  CASE="$TMP_ROOT/$1"
  mkdir -p "$CASE/data" "$CASE/state/pending-replies" "$CASE/config" "$CASE/refuse-remove-directory"
  printf 'keep\n' > "$CASE/refuse-remove-directory/child"
  printf 'file\n' > "$CASE/not-a-directory"
  printf '%s\n' '- ios - remote domain (host: remote-mac; root: /remote/root; home: /remote/home; scope: test; projects: alpha; added 2026-12-14)' \
    > "$CASE/data/secondmates.md"
  printf 'kind=secondmate\nremote_host=remote-mac\nremote_root=/remote/root\nhome=/remote/home\n' > "$CASE/state/ios.meta"
  cp "$CASE/state/ios.meta" "$CASE/original.meta"
  cp "$CASE/data/secondmates.md" "$CASE/original.registry"
}

run_teardown() {
  RC=0
  PATH="$FAKEBIN:$PATH" FM_HOME="$CASE" FM_ROOT_OVERRIDE="$CODE" U21_FAULT=${1:-} \
    "$CODE/bin/fm-teardown.sh" ios > "$CASE/output" 2>&1 || RC=$?
}

assert_retired() {
  [ "$RC" -eq 0 ] || fail "retirement failed: $(cat "$CASE/output")"
  assert_absent "$CASE/state/ios.meta" 'successful retirement retained metadata'
  assert_no_grep '- ios ' "$CASE/data/secondmates.md" 'successful retirement retained route'
}

test_unrelated_last() {
  make_case unrelated-last
  printf 'task_id=ios\nphase=resolved\n' > "$CASE/state/pending-replies/a-retiring"
  printf 'task_id=sibling\nphase=resolved\n' > "$CASE/state/pending-replies/z-sibling"
  cp "$CASE/state/pending-replies/z-sibling" "$CASE/sibling.before"
  run_teardown
  assert_retired
  cmp -s "$CASE/sibling.before" "$CASE/state/pending-replies/z-sibling" || fail 'unrelated final reply changed'
  assert_absent "$CASE/state/pending-replies/a-retiring" 'retiring reply survived'
  pass 'unrelated lexically last pending reply survives successful retirement'
}

test_failure_retry() {
  local fault=$1
  make_case "$fault"
  if [ "$fault" = remove ]; then
    printf 'task_id=ios\nphase=resolved\n' > "$CASE/state/pending-replies/a-retiring"
    printf 'task_id=ios\nphase=resolved\n' > "$CASE/state/pending-replies/z-retiring"
  fi
  run_teardown "$fault"
  assert_present "$CASE/remote-retired" "$fault: failure did not occur after remote success"
  [ "$RC" -ne 0 ] || fail "$fault: retirement falsely reported success"
  assert_present "$CASE/injected" "$fault: intended I/O failure was not exercised"
  grep -v '^remote_retirement_route=' "$CASE/state/ios.meta" > "$CASE/retry.meta"
  cmp -s "$CASE/original.meta" "$CASE/retry.meta" || fail "$fault: retry identity changed or vanished"
  cmp -s "$CASE/original.registry" "$CASE/data/secondmates.md" || fail "$fault: route changed or vanished"
  if [ "$fault" = remove ]; then
    assert_present "$CASE/state/pending-replies/a-retiring" 'failed removal consumed pending reply'
  fi
  run_teardown
  assert_retired
  [ "$(wc -l < "$CASE/remote.log" | tr -d ' ')" = 2 ] || fail "$fault: retry did not reach same remote route"
  pass "$fault failure preserves route and metadata for a successful identical retry"
}

test_empty_registry() {
  make_case empty-registry
  run_teardown
  assert_retired
  [ ! -s "$CASE/data/secondmates.md" ] || fail 'last route did not produce an empty registry'
  pass 'removing the final route publishes an empty registry successfully'
}


test_presentation_failure_retry() {
  make_case presentation
  printf 'malformed\n' > "$CASE/state/.status-presentation-cursor"
  run_teardown
  assert_present "$CASE/remote-retired" 'presentation failure preceded remote success'
  [ "$RC" -ne 0 ] || fail 'malformed presentation manifest reported success'
  cmp -s "$CASE/original.meta" "$CASE/state/ios.meta" || fail 'presentation failure consumed metadata'
  cmp -s "$CASE/original.registry" "$CASE/data/secondmates.md" || fail 'presentation failure consumed route'
  rm "$CASE/state/.status-presentation-cursor"
  run_teardown
  assert_retired
  pass 'presentation failure preserves route for an identical repaired retry'
}

test_final_failure_retry() {
  local fault=$1
  make_case "$fault"
  printf 'ended\n' > "$CASE/state/ios.turn-ended"
  printf 'progress\n' > "$CASE/state/ios.turn-progress"
  run_teardown "$fault"
  assert_present "$CASE/remote-retired" "$fault: remote was not retired"
  [ "$RC" -ne 0 ] || fail "$fault: cleanup failure reported success"
  assert_present "$CASE/injected" "$fault: fault did not run"
  assert_present "$CASE/state/ios.meta" "$fault: cleanup lost the last task identity"
  if [ "$fault" = final-remove ]; then
    assert_absent "$CASE/state/ios.turn-ended" 'partial removal was not exercised'
    assert_present "$CASE/state/ios.turn-progress" 'later failing operand was removed'
  fi
  run_teardown
  assert_retired
  assert_absent "$CASE/state/ios.turn-ended" 'retry retained ended marker'
  assert_absent "$CASE/state/ios.turn-progress" 'retry retained progress marker'
  [ "$(wc -l < "$CASE/remote.log" | tr -d ' ')" = 1 ] || fail "$fault: finalization retry repeated remote retirement"
  pass "$fault: identical retry finishes local finalization after route publication"
}

# A completion receipt is local finalization authority for exactly one task
# route. It cannot replace a changed, ambiguous, or unavailable registration.
test_finalization_refuses_changed_identity() {
  local change=$1 field
  make_case "identity-$change"
  run_teardown meta-remove
  [ "$RC" -ne 0 ] || fail 'identity setup did not stop after publication'
  assert_present "$CASE/injected" 'identity setup missed final metadata removal'
  case "$change" in
    host|root|home)
      case "$change" in host) field=remote_host ;; root) field=remote_root ;; home) field=home ;; esac
      awk -F= -v key="$field" '$1 == key { $0=$0 "-changed" } { print }' "$CASE/state/ios.meta" > "$CASE/changed.meta"
      mv "$CASE/changed.meta" "$CASE/state/ios.meta" ;;
    receipt)
      grep -v '^remote_retirement_route=' "$CASE/state/ios.meta" > "$CASE/changed.meta"
      mv "$CASE/changed.meta" "$CASE/state/ios.meta" ;;
    replacement)
      sed 's/host: remote-mac/host: replacement-mac/' "$CASE/original.registry" > "$CASE/data/secondmates.md" ;;
    duplicate)
      cat "$CASE/original.registry" "$CASE/original.registry" > "$CASE/data/secondmates.md" ;;
    malformed) printf '%s\n' '- ios - malformed route' > "$CASE/data/secondmates.md" ;;
    unavailable) rm "$CASE/data/secondmates.md" ;;
    unresolved) printf 'task_id=ios\nphase=pending\n' > "$CASE/state/pending-replies/new-reply" ;;
  esac
  cp "$CASE/state/ios.meta" "$CASE/before-retry.meta"
  run_teardown
  [ "$RC" -ne 0 ] || fail "$change: finalization accepted changed retry authority"
  cmp -s "$CASE/before-retry.meta" "$CASE/state/ios.meta" || fail "$change: refused retry consumed identity"
  [ "$(wc -l < "$CASE/remote.log" | tr -d ' ')" = 1 ] || fail "$change: refused retry contacted a remote"
  if [ "$change" = unresolved ]; then
    assert_present "$CASE/state/pending-replies/new-reply" 'finalization discarded a new unresolved reply'
  fi
  pass "$change: remote finalization refuses changed or unavailable retry authority"
}

test_receipt_encoding_failure() {
  make_case receipt-encode
  : > "$CASE/data/secondmates.md"
  run_teardown receipt-encode
  assert_present "$CASE/injected" 'receipt encoding failure was not exercised'
  expect_code 1 "$RC" 'receipt encoding failure must refuse local cleanup without a receipt'
  cmp -s "$CASE/original.meta" "$CASE/state/ios.meta" || fail 'receipt encoding failure consumed task identity'
  assert_absent "$CASE/remote.log" 'receipt encoding failure contacted a remote'
  pass 'receipt encoding failure cannot authorize finalization without a receipt'
}

failures=0
(test_receipt_encoding_failure) || failures=$((failures + 1))
(test_unrelated_last) || failures=$((failures + 1))
for fault in remove read rename stage; do
  (test_failure_retry "$fault") || failures=$((failures + 1))
done
(test_empty_registry) || failures=$((failures + 1))
(test_presentation_failure_retry) || failures=$((failures + 1))
for fault in final-remove meta-remove; do
  (test_final_failure_retry "$fault") || failures=$((failures + 1))
done
for change in host root home receipt replacement duplicate malformed unavailable unresolved; do
  (test_finalization_refuses_changed_identity "$change") || failures=$((failures + 1))
done
[ "$failures" -eq 0 ] || { printf '%s cases failed\n' "$failures"; exit 1; }
printf 'ALL TESTS PASSED (19 cases)\n'

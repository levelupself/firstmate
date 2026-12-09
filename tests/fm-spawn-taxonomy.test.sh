#!/usr/bin/env bash
# fm-spawn.sh task taxonomy: a fresh ship or scout spawn resolves its task id
# against the private data/usage-taxonomy.json map (bin/fm-task-taxonomy.mjs)
# and records project, phase, area, and any milestone in state/<id>.meta. An
# unclassified id warns and launches unless config/task-taxonomy-strict is
# present, which refuses the spawn before any endpoint or record exists.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-taxonomy)

make_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) exit 0 ;;
  has-session|new-session|new-window|kill-window) exit 0 ;;
  send-keys) printf '%s\n' "$*" >> "${FM_FAKE_SENDLOG:?FM_FAKE_SENDLOG unset}"; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_pane_shell "$fakebin/tmux"
  fm_fake_treehouse_lease "$fakebin"
  printf '%s\n' "$fakebin"
}

write_map() {  # <home>
  cat > "$1/data/usage-taxonomy.json" <<'JSON'
{
  "rules": [
    {"match": "^tax-lane-(\\w+)-z\\d$", "project": "demo", "phase": "engine", "area": "{1}", "milestone": "act1"},
    {"match": "^tax-scout-", "project": "demo", "phase": "research", "area": "survey"}
  ],
  "milestones": {"act1": {"estimate_usd": 40}}
}
JSON
}

make_case() {  # <name> <id> [map|nomap]
  local name=$1 id=$2 map=${3:-map} case_dir home proj wt fakebin sendlog
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  sendlog="$case_dir/pane-send-log"
  fakebin=$(make_fakebin "$case_dir/fake")
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf 'codex\n' > "$home/config/crew-harness"
  [ "$map" = nomap ] || write_map "$home"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  mkdir -p "$home/data/$id"
  printf 'brief for %s\n' "$id" > "$home/data/$id/brief.md"
  fm_test_backlog_queue "$home" "$id"
  touch "$home/state/.last-watcher-beat"
  : > "$sendlog"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin|$sendlog"
}

read_case() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR SENDLOG <<EOF
$1
EOF
}

run_spawn() {  # <id> [extra spawn args...]
  local id=$1
  shift
  FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" \
    FM_FAKE_PANE_PATH="$WT_DIR" FM_FAKE_SENDLOG="$SENDLOG" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" "$PROJ_DIR" "$@" 2>&1
}

test_classified_ship_records_taxonomy() {
  local rec id out status meta
  id=tax-lane-render-z1
  rec=$(make_case classified "$id")
  read_case "$rec"
  out=$(run_spawn "$id" --mode local-only --yolo off)
  status=$?
  expect_code 0 "$status" "a classified ship spawn should succeed: $out"
  meta="$HOME_DIR/state/$id.meta"
  assert_grep 'taxonomy_project=demo' "$meta" "meta lacks the resolved project"
  assert_grep 'taxonomy_phase=engine' "$meta" "meta lacks the resolved phase"
  assert_grep 'taxonomy_area=render' "$meta" "meta lacks the capture-substituted area"
  assert_grep 'taxonomy_milestone=act1' "$meta" "meta lacks the rule's milestone"
  assert_not_contains "$out" "unclassified" "a classified spawn must not warn"
  pass "a classified ship spawn records project, phase, area, and milestone in meta"
}

test_classified_scout_records_taxonomy() {
  local rec id out status meta
  id=tax-scout-survey-z2
  rec=$(make_case scout "$id")
  read_case "$rec"
  out=$(run_spawn "$id" --scout)
  status=$?
  expect_code 0 "$status" "a classified scout spawn should succeed: $out"
  meta="$HOME_DIR/state/$id.meta"
  assert_grep 'taxonomy_phase=research' "$meta" "scout meta lacks the resolved phase"
  assert_no_grep 'taxonomy_milestone=' "$meta" "a rule without a milestone must record none"
  pass "a classified scout spawn records its taxonomy without an absent milestone"
}

test_unclassified_warns_and_launches() {
  local rec id out status meta
  id=tax-other-z3
  rec=$(make_case unclassified "$id")
  read_case "$rec"
  out=$(run_spawn "$id" --mode local-only --yolo off)
  status=$?
  expect_code 0 "$status" "an unclassified spawn without the strict flag should launch: $out"
  assert_contains "$out" "warning: task id $id is unclassified" "the spawn must warn about the unclassified id"
  meta="$HOME_DIR/state/$id.meta"
  assert_no_grep 'taxonomy_' "$meta" "an unclassified spawn must not stamp a classification"
  pass "an unclassified id warns and launches without a recorded classification"
}

test_strict_refuses_unclassified() {
  local rec id out status
  id=tax-other-z4
  rec=$(make_case strict "$id")
  read_case "$rec"
  : > "$HOME_DIR/config/task-taxonomy-strict"
  out=$(run_spawn "$id" --mode local-only --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "strict mode must refuse an unclassified id: $out"
  assert_contains "$out" "error: task id $id is unclassified" "the refusal must name the id"
  assert_absent "$HOME_DIR/state/$id.meta" "a refused spawn left task metadata behind"
  assert_no_grep codex "$SENDLOG" "a launch was sent despite the strict refusal"
  pass "config/task-taxonomy-strict refuses an unclassified id before any endpoint exists"
}

test_strict_launches_classified() {
  local rec id out status
  id=tax-lane-audio-z5
  rec=$(make_case strict-ok "$id")
  read_case "$rec"
  : > "$HOME_DIR/config/task-taxonomy-strict"
  out=$(run_spawn "$id" --mode local-only --yolo off)
  status=$?
  expect_code 0 "$status" "strict mode must still launch a classified id: $out"
  assert_grep 'taxonomy_area=audio' "$HOME_DIR/state/$id.meta" "strict classified spawn lacks its area"
  pass "strict mode launches a classified id"
}

test_absent_map_is_silent_unless_strict() {
  local rec id out status
  id=tax-nomap-z6
  rec=$(make_case nomap "$id" nomap)
  read_case "$rec"
  out=$(run_spawn "$id" --mode local-only --yolo off)
  status=$?
  expect_code 0 "$status" "a home without a taxonomy map should launch: $out"
  assert_not_contains "$out" "unclassified" "a home that never opted in must see no unclassified warning"
  assert_not_contains "$out" "task taxonomy map" "a home that never opted in must see no map warning"
  assert_no_grep 'taxonomy_' "$HOME_DIR/state/$id.meta" "no map must record no classification"

  id=tax-nomap-z7
  rec=$(make_case nomap-strict "$id" nomap)
  read_case "$rec"
  : > "$HOME_DIR/config/task-taxonomy-strict"
  out=$(run_spawn "$id" --mode local-only --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "strict mode without a map must refuse: $out"
  assert_contains "$out" "usage-taxonomy.json" "the refusal must name the missing map"
  assert_absent "$HOME_DIR/state/$id.meta" "a refused spawn left task metadata behind"
  pass "an absent map is silent by default and refused under strict mode"
}

test_invalid_map_warns_or_refuses() {
  local rec id out status
  id=tax-lane-bad-z8
  rec=$(make_case invalid "$id")
  read_case "$rec"
  printf '{"rules": [{"match": "(", "project": "p", "phase": "x", "area": "y"}]}\n' > "$HOME_DIR/data/usage-taxonomy.json"
  out=$(run_spawn "$id" --mode local-only --yolo off)
  status=$?
  expect_code 0 "$status" "an invalid map without the strict flag should still launch: $out"
  assert_contains "$out" "warning: task taxonomy map" "the spawn must warn about the invalid map"
  assert_no_grep 'taxonomy_' "$HOME_DIR/state/$id.meta" "an invalid map must record no classification"

  id=tax-lane-bad-z9
  rec=$(make_case invalid-strict "$id")
  read_case "$rec"
  printf 'not json\n' > "$HOME_DIR/data/usage-taxonomy.json"
  : > "$HOME_DIR/config/task-taxonomy-strict"
  out=$(run_spawn "$id" --mode local-only --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "strict mode must refuse an invalid map: $out"
  assert_contains "$out" "error: task taxonomy map" "the refusal must name the invalid map"
  assert_absent "$HOME_DIR/state/$id.meta" "a refused spawn left task metadata behind"
  pass "an invalid map warns by default and refuses under strict mode"
}

test_classified_ship_records_taxonomy
test_classified_scout_records_taxonomy
test_unclassified_warns_and_launches
test_strict_refuses_unclassified
test_strict_launches_classified
test_absent_map_is_silent_unless_strict
test_invalid_map_warns_or_refuses

echo "# all fm-spawn-taxonomy tests passed"

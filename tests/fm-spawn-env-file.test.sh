#!/usr/bin/env bash
# fm-spawn.sh --env-file: a caller-supplied KEY=VALUE file is exported into the
# task's pane shell before the harness launches, so the agent and every child
# process inherit it. An isolated copy strips the ambient environment an
# ordinary pooled copy happens to inherit (a like-for-like model comparison
# stopped because MTG_ORACLE_ROOT was unset in every arm), and the fix has to be
# mechanical rather than a line in the brief the worker may or may not act on.
#
# The fake tmux below records every sent line so the test can prove the order:
# every export lands before the launch command, values are shell-quoted, and a
# file that is malformed or names a firstmate-owned variable refuses the spawn
# before any endpoint exists.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-env-file)
export FM_BACKEND=tmux

make_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
if [ -n "${FM_FAKE_BATCH_POINTER:-}" ] && [ -s "$FM_FAKE_BATCH_POINTER" ]; then
  FM_FAKE_PANE_PATH=$(cat "$FM_FAKE_BATCH_POINTER")
  FM_FAKE_SENDLOG="${FM_FAKE_PANE_PATH%/*}/pane-send-log"
fi
case "$*" in
  *"#{pane_current_command}"*) printf 'bash\n'; exit 0 ;;
  *"#{pane_pid}"*) printf '2147483646\n'; exit 0 ;;
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) cat "${FM_FAKE_SENDLOG}.windows" 2>/dev/null; exit 0 ;;
  new-window)
    while [ $# -gt 0 ]; do
      if [ "$1" = -n ]; then printf '%s\n' "$2" >> "${FM_FAKE_SENDLOG}.windows"; break; fi
      shift
    done
    exit 0
    ;;
  has-session|new-session|kill-window) exit 0 ;;
  send-keys) printf '%s\n' "$*" >> "${FM_FAKE_SENDLOG:?FM_FAKE_SENDLOG unset}"; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_pane_shell "$fakebin/tmux"
  # The batch owns two copies; resolve the current fake pane before pwd probes.
  # shellcheck disable=SC2016 # Expand these variables in the generated fake.
  sed '1a\
if [ -n "${FM_FAKE_BATCH_POINTER:-}" ] && [ -s "$FM_FAKE_BATCH_POINTER" ]; then FM_FAKE_PANE_PATH=$(cat "$FM_FAKE_BATCH_POINTER"); fi
' "$fakebin/tmux" > "$fakebin/tmux.new"
  mv "$fakebin/tmux.new" "$fakebin/tmux"
  chmod +x "$fakebin/tmux"
  fm_fake_treehouse_lease "$fakebin"
  printf '%s\n' "$fakebin"
}

make_case() {  # <name> <id>
  local name=$1 id=$2 case_dir home proj wt fakebin sendlog
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  sendlog="$case_dir/pane-send-log"
  fakebin=$(make_fakebin "$case_dir/fake")
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf 'codex\n' > "$home/config/crew-harness"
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
    "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off "$@" 2>&1
}

test_env_file_exports_land_before_the_launch() {
  local rec id out status env_file export_line launch_line
  id=envfile-exports-z1
  rec=$(make_case exports "$id")
  read_case "$rec"
  env_file="$CASE_DIR/arm.env"
  printf "MTG_ORACLE_ROOT=/data/oracle\nQUOTED=it's here\n\n# a comment\n" > "$env_file"

  out=$(run_spawn "$id" --env-file "$env_file")
  status=$?
  expect_code 0 "$status" "spawn with a valid --env-file should succeed: $out"
  assert_grep "export MTG_ORACLE_ROOT='/data/oracle'" "$SENDLOG" \
    "the first variable was not exported into the pane"
  assert_grep "export QUOTED='it'\\''s here'" "$SENDLOG" \
    "a value with an apostrophe was not shell-quoted"
  export_line=$(grep -n "export MTG_ORACLE_ROOT" "$SENDLOG" | head -1 | cut -d: -f1)
  launch_line=$(grep -n "codex" "$SENDLOG" | head -1 | cut -d: -f1)
  [ -n "$launch_line" ] || fail "no launch command was sent"
  [ "$export_line" -lt "$launch_line" ] || fail "the export (line $export_line) landed after the launch (line $launch_line)"
  assert_grep "env_file=$env_file" "$HOME_DIR/state/$id.meta" \
    "meta did not record the env file the pane was launched with"
  # Execute the delivered shell interface against a fake runtime, proving the
  # stamp in the created rollout equals the activated launch receipt.
  cat > "$FAKEBIN_DIR/codex" <<'STUB'
#!/usr/bin/env bash
node - <<'JS'
const fs=require('fs'),path=require('path');const store=process.env.CODEX_HOME
fs.mkdirSync(path.join(store,'sessions'),{recursive:true})
fs.writeFileSync(path.join(store,'sessions','created.jsonl'),JSON.stringify({type:'session_meta',payload:{id:'created',cwd:process.cwd(),originator:process.env.CODEX_INTERNAL_ORIGINATOR_OVERRIDE}})+'\n')
JS
STUB
  chmod +x "$FAKEBIN_DIR/codex"
  node - "$SENDLOG" "$CASE_DIR/launch.sh" <<'JS'
const fs=require('fs');const [log,out]=process.argv.slice(2)
const lines=fs.readFileSync(log,'utf8').split('\n').filter(x=>x.includes(' -l ')).map(x=>x.slice(x.indexOf(' -l ')+4))
fs.writeFileSync(out,lines.join('\n')+'\n')
JS
  (cd "$WT_DIR" && CODEX_HOME="$CASE_DIR/codex-store" PATH="$FAKEBIN_DIR:$PATH" bash "$CASE_DIR/launch.sh") || fail 'delivered launch command failed'
  FM_HOME="$HOME_DIR" node "$ROOT/bin/fm-task-session.mjs" index "$id" > "$CASE_DIR/index.json" || fail 'created session was not stamped'
  node -e 'const x=JSON.parse(require("fs").readFileSync(process.argv[1]));if(x.length!==1||x[0].id!=="created")process.exit(1)' "$CASE_DIR/index.json" || fail 'launch stamp join'
  pass "activated launch stamps the created session through the real delivered command"
  pass "--env-file exports every variable, shell-quoted, before the launch command"
}

test_env_file_refuses_a_malformed_line() {
  local rec id out status env_file
  id=envfile-malformed-z2
  rec=$(make_case malformed "$id")
  read_case "$rec"
  env_file="$CASE_DIR/arm.env"
  printf 'GOOD=1\nnot an assignment\n' > "$env_file"

  out=$(run_spawn "$id" --env-file "$env_file")
  status=$?
  [ "$status" -ne 0 ] || fail "a malformed env file must refuse the spawn: $out"
  assert_contains "$out" "not an assignment" "the refusal must name the offending line"
  assert_absent "$HOME_DIR/state/$id.meta" "a refused spawn left task metadata behind"
  assert_no_grep codex "$SENDLOG" "a launch was sent despite the malformed env file"
  pass "--env-file refuses a malformed line before any endpoint exists"
}

test_env_file_refuses_firstmate_owned_names() {
  local rec id out status env_file
  id=envfile-owned-z3
  rec=$(make_case owned "$id")
  read_case "$rec"
  env_file="$CASE_DIR/arm.env"
  printf 'FM_HOME=/elsewhere\n' > "$env_file"

  out=$(run_spawn "$id" --env-file "$env_file")
  status=$?
  [ "$status" -ne 0 ] || fail "an env file naming FM_HOME must refuse the spawn: $out"
  assert_contains "$out" "FM_HOME" "the refusal must name the owned variable"
  assert_absent "$HOME_DIR/state/$id.meta" "a refused spawn left task metadata behind"
  pass "--env-file refuses firstmate-owned variable names"
}


run_batch_spawn() {
  FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" \
    FM_FAKE_PANE_PATH="$WT_DIR" FM_FAKE_SENDLOG="$SENDLOG" \
    FM_FAKE_BATCH_POINTER="$CASE_DIR/current-copy" PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$@" 2>&1
}

test_batch_env_file_exports_and_recovers() {
  local kind rec second second_dir id_a id_b env_file out status id dir log
  for kind in ship scout; do
    id_a="envbatch-$kind-a"
    id_b="envbatch-$kind-b"
    rec=$(make_case "batch-$kind-a" "$id_a")
    second=$(make_case "batch-$kind-b" "$id_b")
    second_dir=${second%%|*}
    read_case "$rec"
    mkdir -p "$HOME_DIR/data/$id_b"
    cp "$second_dir/home/data/$id_b/brief.md" "$HOME_DIR/data/$id_b/brief.md"
    fm_test_backlog_ensure_queue "$HOME_DIR" "$id_b"
    # The pool selects a separate copy for each project, and the fake pane
    # follows that selection. Recovery selects the same retained copy below.
    mv "$FAKEBIN_DIR/treehouse" "$FAKEBIN_DIR/treehouse.original"
    cat > "$FAKEBIN_DIR/treehouse" <<'SH'
#!/usr/bin/env bash
export FM_FAKE_PANE_PATH="${PWD%/*}/wt"
printf '%s\n' "$FM_FAKE_PANE_PATH" > "$FM_FAKE_BATCH_POINTER"
exec "${0}.original" "$@"
SH
    chmod +x "$FAKEBIN_DIR/treehouse"
    env_file="$CASE_DIR/arm env.txt"
    printf "BATCH_VALUE=it's shared\n" > "$env_file"
    local -a args=("$id_a=$PROJ_DIR" "$id_b=$second_dir/project" --harness codex)
    if [ "$kind" = ship ]; then args+=(--mode no-mistakes --yolo off); else args+=(--scout); fi
    # Supply a relative path to prove the validated absolute path is forwarded.
    out=$(cd "$CASE_DIR" && run_batch_spawn "${args[@]}" --env-file 'arm env.txt')
    status=$?
    expect_code 0 "$status" "two $kind batch children should launch: $out"
    for id in "$id_a" "$id_b"; do
      dir=$CASE_DIR
      [ "$id" != "$id_b" ] || dir=$second_dir
      log="$dir/pane-send-log"
      assert_grep "export BATCH_VALUE='it'\\''s shared'" "$log" "$id missed its batch export"
      assert_grep "env_file=$env_file" "$HOME_DIR/state/$id.meta" "$id did not retain the absolute env file"
      : > "$log"
      printf '%s\n' "$dir/wt" > "$CASE_DIR/current-copy"
      out=$(run_batch_spawn "$id" --relaunch)
      status=$?
      expect_code 0 "$status" "$id should recover using its recorded file: $out"
      assert_grep "export BATCH_VALUE='it'\\''s shared'" "$log" "$id recovery lost the export"
      assert_grep "env_file=$env_file" "$HOME_DIR/state/$id.meta" "$id recovery lost its recorded path"
    done
    pass "$kind batch exports and records the environment file for both children and recovers both"
  done
}

test_batch_env_file_refuses_before_children() {
  local rec out status contents
  rec=$(make_case batch-invalid envbatch-invalid-a)
  read_case "$rec"
  for contents in 'not an assignment' 'FM_HOME=/elsewhere'; do
    printf '%s\n' "$contents" > "$CASE_DIR/invalid.env"
    out=$(run_batch_spawn "envbatch-invalid-a=$PROJ_DIR" "envbatch-invalid-b=$PROJ_DIR" \
      --mode no-mistakes --yolo off --env-file "$CASE_DIR/invalid.env")
    status=$?
    [ "$status" -ne 0 ] || fail "invalid batch env file was accepted: $out"
    assert_contains "$out" "${contents%%=*}" "batch refusal must identify invalid input"
    assert_not_contains "$out" 'batch:' "invalid file reached the child dispatch loop"
    assert_absent "$HOME_DIR/state/envbatch-invalid-a.meta" "invalid batch published first child"
    assert_absent "$HOME_DIR/state/envbatch-invalid-b.meta" "invalid batch published second child"
    assert_absent "${SENDLOG}.windows" "invalid batch created an endpoint"
    [ ! -s "$SENDLOG" ] || fail "invalid batch sent commands"
  done
  pass "invalid batch environment files are refused before either child launches"
}

test_batch_env_file_refuses_before_children
test_batch_env_file_exports_and_recovers
test_env_file_exports_land_before_the_launch
test_env_file_refuses_a_malformed_line
test_env_file_refuses_firstmate_owned_names

echo "# all fm-spawn-env-file tests passed"

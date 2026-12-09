#!/usr/bin/env bash
# fm-usage-report.sh: the grouped usage report over data/<id>/usage.json
# snapshots, grouped by project, phase, and area, with cost per milestone and
# actual-vs-estimate from the private data/usage-taxonomy.json map. A recorded
# classification (stamped at spawn and carried by the snapshot or live meta)
# wins over the current map, so later map edits never reshuffle history.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

REPORT="$ROOT/bin/fm-usage-report.sh"
TMP_ROOT=$(fm_test_tmproot fm-usage-report)
export FM_HOME="$TMP_ROOT/home"
export FM_DATA_OVERRIDE="$FM_HOME/data"
export FM_STATE_OVERRIDE="$FM_HOME/state"
mkdir -p "$FM_HOME/data" "$FM_HOME/state"

cat > "$FM_HOME/data/usage-taxonomy.json" <<'JSON'
{
  "rules": [
    {"match": "^demo-lane-(\\w+)$", "project": "demo", "phase": "engine", "area": "{1}", "milestone": "act1"},
    {"match": "^demo-scout-", "project": "demo", "phase": "research", "area": "survey"}
  ],
  "milestones": {"act1": {"estimate_usd": 20}, "act2": {"estimate_usd": 25}, "act3": {}}
}
JSON

usage() {  # <id> <cost> <input> <output> [taxonomy-json]
  local id=$1 cost=$2 input=$3 output=$4 taxonomy=${5:-}
  mkdir -p "$FM_HOME/data/$id"
  printf 'brief\n' > "$FM_HOME/data/$id/brief.md"
  if [ -n "$taxonomy" ]; then
    printf '{"schema":"fm-task-usage.v3","id":"%s","cost_usd":%s,"tokens":{"input":%s,"output":%s,"cache_read":0,"cache_write":0},"taxonomy":%s}\n' \
      "$id" "$cost" "$input" "$output" "$taxonomy" > "$FM_HOME/data/$id/usage.json"
  else
    printf '{"schema":"fm-task-usage.v1","id":"%s","cost_usd":%s,"tokens":{"input":%s,"output":%s,"cache_read":0,"cache_write":0}}\n' \
      "$id" "$cost" "$input" "$output" > "$FM_HOME/data/$id/usage.json"
  fi
}

usage demo-lane-render 6 1000000 500000
usage demo-lane-audio 9 2000000 0
# Recorded at spawn under act2 before the map moved the lane family to act1:
# the recorded classification must win.
usage demo-lane-net 30 0 0 '{"project":"demo","phase":"engine","area":"netcode","milestone":"act2"}'
usage demo-scout-tools 2 0 0
usage stray-task 4 0 0
# A live task without a snapshot yet, with a classification stamped in meta.
mkdir -p "$FM_HOME/data/demo-lane-live"
printf 'brief\n' > "$FM_HOME/data/demo-lane-live/brief.md"
printf 'kind=ship\ntaxonomy_project=demo\ntaxonomy_phase=engine\ntaxonomy_area=live\ntaxonomy_milestone=act1\n' > "$FM_HOME/state/demo-lane-live.meta"
# A secondmate is not a task cycle and must never appear.
printf 'kind=secondmate\n' > "$FM_HOME/state/sm-home.meta"
# A data directory that is not a task (no brief, no usage) must be ignored.
mkdir -p "$FM_HOME/data/some-board"

json=$("$REPORT" --json) || fail "the JSON report should succeed"
printf '%s' "$json" | node -e '
const r=JSON.parse(require("fs").readFileSync(0,"utf8"))
const g=k=>r.groups.find(x=>[x.project,x.phase,x.area].join("/")===k)
const m=k=>r.milestones.find(x=>x.milestone===k)
const check=(ok,msg)=>{ if(!ok){ console.error(msg); process.exit(1) } }
check(r.schema==="fm-usage-report.v1","schema")
check(g("demo/engine/render")?.cost_usd===6&&g("demo/engine/render")?.tokens===1500000,"render group cost and tokens")
check(g("demo/engine/netcode")?.cost_usd===30,"recorded classification wins over the map")
check(!g("demo/engine/net"),"the current map must not reclassify a recorded task")
check(g("demo/research/survey")?.tasks.join()==="demo-scout-tools","scout group")
check(m("act1")?.cost_usd===15&&m("act1")?.estimate_usd===20&&m("act1")?.delta_usd===-5,"act1 actual vs estimate")
check(m("act2")?.cost_usd===30&&m("act2")?.delta_usd===5,"act2 overrun")
check(m("act3")&&m("act3").estimate_usd===null&&m("act3").cost_usd===0,"milestone without estimate or tasks still listed")
check(r.unclassified.join()==="stray-task","unclassified list")
check(r.not_recorded.join()==="demo-lane-live","live task without snapshot")
check(r.total_usd===51,"total")
check(!JSON.stringify(r).includes("sm-home")&&!JSON.stringify(r).includes("some-board"),"non-task entries excluded")
' || fail "grouped JSON report content"
pass "JSON report groups by project/phase/area, honors recorded classification, and compares milestones"

text=$("$REPORT") || fail "the text report should succeed"
assert_contains "$text" "netcode" "text report lists the recorded area"
assert_contains "$text" "act1" "text report lists the milestone"
assert_contains "$text" "unclassified" "text report names unclassified tasks"
assert_contains "$text" "stray-task" "text report names the unclassified id"
assert_contains "$text" "demo-lane-live" "text report names the not-yet-recorded task"
pass "text report renders groups, milestones, unclassified, and not-yet-recorded tasks"

json=$("$REPORT" --json '^demo-scout-') || fail "a filtered report should succeed"
printf '%s' "$json" | node -e '
const r=JSON.parse(require("fs").readFileSync(0,"utf8"))
if(r.groups.length!==1||r.total_usd!==2||r.unclassified.length) process.exit(1)
' || fail "id filter"
pass "an id regex filters the report"

printf '{"rules": [{"match": "^x", "project": "p"}]}\n' > "$FM_HOME/data/usage-taxonomy.json"
out=$("$REPORT" 2>&1)
status=$?
[ "$status" -ne 0 ] || fail "an invalid map must fail the report: $out"
assert_contains "$out" "usage-taxonomy.json" "the failure names the map"
pass "an invalid map fails the report naming the map"

rm -f "$FM_HOME/data/usage-taxonomy.json"
json=$("$REPORT" --json) || fail "a report without a map should still succeed"
printf '%s' "$json" | node -e '
const r=JSON.parse(require("fs").readFileSync(0,"utf8"))
if(!r.groups.some(g=>g.area==="netcode")||!r.unclassified.includes("demo-lane-render")) process.exit(1)
' || fail "no map: recorded classifications still group and the rest are unclassified"
pass "without a map, recorded classifications still group and the rest are unclassified"

echo "# all fm-usage-report tests passed"

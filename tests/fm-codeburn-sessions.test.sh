#!/usr/bin/env bash
# The codeburn usage ingest is shared host-wide: concurrent usage reads
# coalesce into one ingest, ingests never overlap, and reuse never serves data
# older than a read is entitled to.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-codeburn-sessions)

# Stored window rows combine into one report row per session: totals summed,
# models unioned in order, duplicate-window and malformed sessions passed
# through. Grouping appends each row once rather than copying the session's
# earlier rows, so the array elements it walks grow linearly with windows.
node - "$ROOT/bin/fm-codeburn-sessions.mjs" <<'JS' || fail 'window rows combined differently or grouping copied earlier rows'
import('node:url').then(({pathToFileURL}) => import(pathToFileURL(process.argv[2]))).then(({combine}) => {
  const row = (provider, sessionId, extra) => ({provider, sessionId, models: ['GPT-5'], calls: 1, inputTokens: 1,
    outputTokens: 2, cacheReadTokens: 3, cacheWriteTokens: 4, cost: 0.5, ...extra})
  const fixture = [
    {window: '1970-01-01', row: row('codex', 'a', {startedAt: 'a0', lastActive: 'a0', models: ['GPT-4']})},
    {window: '1970-01-01', row: row('claude', 'a', {cost: 7})},
    {window: '1970-01-01', row: row('codex', 'dup', {calls: 2})},
    {window: '1970-01-01', row: row('codex', 'dup', {calls: 3})},
    {window: '1970-01-01', row: row('codex', 'bad', {models: []})},
    {window: '2026-12-29', row: row('codex', 'a', {startedAt: 'a1', lastActive: 'a1', models: ['GPT-5', 'GPT-4'], calls: 4, cost: 1.25})},
    {window: '2026-12-29', row: row('codex', 'neg', {cost: 2})},
    {window: '2026-12-29', row: row('codex', 'bad', {cost: 3})},
    {window: '2026-12-29', row: row('codex', 'solo', {cost: 9})},
    {window: '2026-12-30', row: row('codex', 'a', {startedAt: 'a2', lastActive: 'a2', models: ['o3'], inputTokens: 10})},
    {window: '2026-12-30', row: row('codex', 'neg', {cost: -1})},
  ]
  const expected = [
    {provider: 'codex', sessionId: 'a', models: ['GPT-4', 'GPT-5', 'o3'], calls: 6, inputTokens: 12, outputTokens: 6,
      cacheReadTokens: 9, cacheWriteTokens: 12, cost: 2.25, startedAt: 'a0', lastActive: 'a2'},
    fixture[1].row, fixture[2].row, fixture[3].row, fixture[4].row, fixture[10].row, fixture[8].row,
  ]
  const got = JSON.stringify(combine(fixture))
  if (got !== JSON.stringify(expected)) throw new Error(`fixture combined to ${got}`)
  // Counts array elements walked through the iteration protocol while one
  // session spread over the given number of windows is combined.
  const measure = windows => {
    const many = Array.from({length: windows}, (_, i) => ({window: `w${String(i).padStart(5, '0')}`,
      row: row('codex', 'long', {startedAt: `s${i}`, models: [i % 2 ? 'GPT-5' : 'GPT-4']})}))
    const iterate = Array.prototype[Symbol.iterator]
    let steps = 0
    Array.prototype[Symbol.iterator] = function () {
      const inner = iterate.call(this)
      return {next() { const step = inner.next(); if (!step.done) steps++; return step }, [Symbol.iterator]() { return this }}
    }
    let long
    try { long = combine(many) } finally { Array.prototype[Symbol.iterator] = iterate }
    if (long.length !== 1 || long[0].calls !== windows || long[0].cost !== windows / 2 || long[0].startedAt !== 's0'
      || JSON.stringify(long[0].models) !== '["GPT-4","GPT-5"]') throw new Error(`${windows} windows combined to ${JSON.stringify(long)}`)
    return steps
  }
  const [half, full] = [measure(1000), measure(2000)]
  // Linear work doubles with the window count; copying each earlier row quadruples it.
  if (full > 2.5 * half) throw new Error(`grouping walked ${half} array elements for 1000 windows but ${full} for 2000`)
}).catch(error => { console.error(error.message); process.exit(1) })
JS
pass 'window rows combine per session with linear grouping work'

fm_test_postgres || { echo 'skip: postgres server binaries not found'; exit 0; }
node "$ROOT/tests/fm-codeburn-sessions-races.mjs" run "$ROOT/bin/fm-codeburn-sessions.mjs" "$TMP_ROOT/races" \
  || fail 'controlled abandoned-lock recovery races'
export FM_HOME="$TMP_ROOT/home"
export CODEX_HOME="$TMP_ROOT/codex"
export CLAUDE_CONFIG_DIR="$TMP_ROOT/claude"
export FM_CODEBURN_CACHE_DIR="$TMP_ROOT/scan-cache"
export FM_CODEBURN_CACHE_TTL=60
export FM_CODEBURN_BIN="$TMP_ROOT/codeburn"
export FM_USAGE_FIXTURE="$TMP_ROOT/export.json"
export SCAN_LOG="$TMP_ROOT/scans.log"
export SCAN_INFLIGHT="$TMP_ROOT/inflight"
export SCAN_SECONDS=1
mkdir -p "$FM_HOME/state" "$FM_HOME/data" "$CODEX_HOME/sessions" "$CLAUDE_CONFIG_DIR" "$TMP_ROOT/pool"
# The stub logs every open-window scan and records any overlap with another scan.
fm_fake_codeburn "$FM_CODEBURN_BIN" <<'STUB'
mkdir "$SCAN_INFLIGHT" 2>/dev/null || echo overlap >> "$SCAN_LOG"
echo "scan $*" >> "$SCAN_LOG"
sleep "$SCAN_SECONDS"
cat "$FM_USAGE_FIXTURE"
rmdir "$SCAN_INFLIGHT" 2>/dev/null || true
STUB
SESSION="$ROOT/bin/fm-task-session.mjs"
USAGE="$ROOT/bin/fm-task-usage.sh"
TASKS="t1 t2 t3 t4 t5"
for task in $TASKS; do
  fm_write_meta "$FM_HOME/state/$task.meta" "worktree=$TMP_ROOT/pool" 'harness=codex' 'spawned_at=2026-09-13T00:00:00Z' 'kind=ship'
  node "$SESSION" init "$task" 2026-09-13T00:00:00Z >/dev/null || fail "initialize $task"
  stamp=$(node "$SESSION" register "$task" codex "$TMP_ROOT/pool") || fail "register $task"
  printf '%s %s\n' "$task" "$stamp" >> "$TMP_ROOT/stamps"
done
write_fixture() {  # <cost multiplier>
  node - "$CODEX_HOME/sessions" "$TMP_ROOT/pool" "$TMP_ROOT/stamps" "$FM_USAGE_FIXTURE" "$1" <<'JS'
const fs=require('fs');const [dir,cwd,stamps,out,mult]=process.argv.slice(2)
const records=[]
fs.readFileSync(stamps,'utf8').trim().split('\n').forEach((line,i)=>{
  const [task,stamp]=line.split(' ')
  fs.writeFileSync(`${dir}/${task}.jsonl`,JSON.stringify({type:'session_meta',payload:{id:task,originator:stamp,cwd}})+'\n')
  records.push({sessionId:task,provider:'codex',models:['GPT-5'],calls:1,cost:(i+1)*Number(mult),inputTokens:10,outputTokens:20,cacheReadTokens:30,cacheWriteTokens:0})
})
fs.writeFileSync(out,JSON.stringify(records))
JS
}
scans() { grep -c '^scan ' "$SCAN_LOG" 2>/dev/null || true; }
assert_no_overlap() { ! grep -q '^overlap' "$SCAN_LOG" 2>/dev/null || fail "$1"; }
cost_of() { node -e 'process.stdout.write(String(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).cost_usd))' "$1"; }
write_fixture 1

# Concurrent live reads, exactly as the fleet snapshot fans them out.
for task in $TASKS; do
  "$USAGE" "$task" --json > "$TMP_ROOT/$task.json" 2>"$TMP_ROOT/$task.err" &
done
wait
[ "$(scans)" = 1 ] || fail "five concurrent live reads ran $(scans) ingests: $(cat "$SCAN_LOG")"
assert_no_overlap 'concurrent live reads overlapped ingests'
i=0
for task in $TASKS; do
  i=$((i + 1))
  [ "$(cost_of "$TMP_ROOT/$task.json")" = "$i" ] || fail "$task read the wrong spend: $(cat "$TMP_ROOT/$task.json" "$TMP_ROOT/$task.err")"
done
pass 'concurrent live reads coalesce into one ingest with per-task spend intact'

# A fresh live read inside the reuse window serves the shared result.
"$USAGE" t1 --json > "$TMP_ROOT/again.json" || fail 'reuse read failed'
[ "$(scans)" = 1 ] || fail 'a live read inside the reuse window rescanned'
pass 'a live read inside the reuse window reuses the shared scan'

# A persisted snapshot always measures a scan started after it was requested,
# and a later live read never reports less than that snapshot.
write_fixture 2
"$USAGE" t2 --snapshot >/dev/null || fail 'snapshot failed'
[ "$(scans)" = 2 ] || fail 'a snapshot reused a scan older than its request'
[ "$(cost_of "$FM_HOME/data/t2/usage.json")" = 4 ] || fail 'snapshot measured stale spend'
"$USAGE" t2 --json > "$TMP_ROOT/after.json" || fail 'live read after a snapshot failed'
[ "$(cost_of "$TMP_ROOT/after.json")" = 4 ] || fail 'a live read after a snapshot served an older scan'
pass 'snapshots always measure a fresh scan and later live reads never regress'

# Concurrent snapshots never overlap ingests.
write_fixture 3
for task in t3 t4 t5; do
  "$USAGE" "$task" --snapshot >/dev/null 2>"$TMP_ROOT/$task.snap.err" &
done
wait
assert_no_overlap 'concurrent snapshots overlapped ingests'
for task in t3 t4 t5; do
  [ -f "$FM_HOME/data/$task/usage.json" ] || fail "$task snapshot missing: $(cat "$TMP_ROOT/$task.snap.err")"
done
[ "$(cost_of "$FM_HOME/data/t5/usage.json")" = 15 ] || fail 'concurrent snapshot measured stale spend'
pass 'concurrent snapshots serialize their ingests'

# With reuse disabled, a live read still rescans.
before=$(scans)
FM_CODEBURN_CACHE_TTL=0 "$USAGE" t1 --json >/dev/null || fail 'uncached read failed'
[ "$(scans)" = $((before + 1)) ] || fail 'a zero reuse window still served the shared scan'
pass 'a zero reuse window forces a fresh scan'

# Legacy lock contents left by a dead process do not wedge reads.
sleep 0 & dead=$!
wait "$dead"
mkdir -p "$FM_CODEBURN_CACHE_DIR"
printf '{"pid":%s,"token":"dead","deadline_ms":%s}\n' "$dead" "$(( ($(date +%s) + 3600) * 1000 ))" > "$FM_CODEBURN_CACHE_DIR/scan.lock"
before=$(scans)
FM_CODEBURN_CACHE_TTL=0 FM_TASK_USAGE_TIMEOUT=10 "$USAGE" t1 --json >/dev/null || fail 'a dead scan lock wedged the read'
[ "$(scans)" = $((before + 1)) ] || fail 'the read did not rescan after reclaiming a dead lock'
pass 'a dead process legacy scan lock is reclaimed'

# A read that cannot get the scan inside its budget stops instead of piling on.
LOCK_HOLDER_PID=
cleanup_holder() {
  if [ -n "$LOCK_HOLDER_PID" ]; then
    kill "$LOCK_HOLDER_PID" 2>/dev/null || true
    wait "$LOCK_HOLDER_PID" 2>/dev/null || true
  fi
  fm_test_cleanup
}
trap cleanup_holder EXIT
python3 - "$FM_CODEBURN_CACHE_DIR/scan.lock" "$TMP_ROOT/lock-ready" <<'PY' &
import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
with open(sys.argv[2], 'w') as ready:
    ready.write('ready')
time.sleep(30)
PY
LOCK_HOLDER_PID=$!
for _ in {1..100}; do
  [ ! -e "$TMP_ROOT/lock-ready" ] || break
  sleep 0.05
done
[ -e "$TMP_ROOT/lock-ready" ] || fail 'kernel lock holder did not start'
before=$(scans)
started=$(node -e 'console.log(Date.now())')
if FM_CODEBURN_CACHE_TTL=0 FM_TASK_USAGE_TIMEOUT=1 "$USAGE" t1 --json >/dev/null 2>"$TMP_ROOT/busy.err"; then
  fail 'a read ran while another live process held the scan'
fi
elapsed=$(( $(node -e 'console.log(Date.now())') - started ))
[ "$elapsed" -lt 3000 ] || fail "a read exceeded its one-second lock budget: ${elapsed}ms"
[ "$(scans)" = "$before" ] || fail 'a read scanned while another live process held the scan'
assert_contains "$(cat "$TMP_ROOT/busy.err")" 'codeburn' 'a busy scan names codeburn in its refusal'
pass 'a read waiting on a live scan holder stops at its budget without scanning'

# Kernel ownership disappears on process exit without deleting its inode.
kill "$LOCK_HOLDER_PID"
wait "$LOCK_HOLDER_PID" 2>/dev/null || true
LOCK_HOLDER_PID=
FM_CODEBURN_CACHE_TTL=0 "$USAGE" t1 --json >/dev/null || fail 'an abandoned kernel lock wedged the read'
[ "$(scans)" = $((before + 1)) ] || fail 'a read did not refresh after the kernel lock owner exited'
pass 'an abandoned kernel scan lock releases without pathname reclamation'

# The fleet snapshot over every task triggers at most one ingest.
fm_test_postgres_db fleet || fail 'create a fresh usage store for the fleet snapshot'
: > "$SCAN_LOG"
out=$(FM_FLEET_USAGE_TIMEOUT=30 "$ROOT/bin/fm-fleet-snapshot.sh" --json 2>/dev/null) || fail 'fleet snapshot failed'
[ "$(scans)" = 1 ] || fail "fleet snapshot over five tasks ran $(scans) ingests"
printf '%s' "$out" | jq -e '[.tasks[] | select(.usage.schema == "fm-task-usage.v3")] | length == 5' >/dev/null \
  || fail "fleet snapshot lost per-task usage: $out"
pass 'a fleet snapshot over many tasks runs one ingest'

# A task that registers a session after the shared scan started still reads its
# rows: the reused scan lacks them, so the read waits for one fresh scan.
fm_write_meta "$FM_HOME/state/t6.meta" "worktree=$TMP_ROOT/pool" 'harness=codex' 'spawned_at=2026-09-13T00:00:00Z' 'kind=ship'
node "$SESSION" init t6 2026-09-13T00:00:00Z >/dev/null || fail 'initialize t6'
stamp=$(node "$SESSION" register t6 codex "$TMP_ROOT/pool") || fail 'register t6'
printf 't6 %s\n' "$stamp" >> "$TMP_ROOT/stamps"
write_fixture 1
"$USAGE" t6 --json > "$TMP_ROOT/t6.json" 2>"$TMP_ROOT/t6.err" || fail "a session newer than the shared scan was unavailable: $(cat "$TMP_ROOT/t6.err")"
[ "$(cost_of "$TMP_ROOT/t6.json")" = 6 ] || fail "t6 read the wrong spend: $(cat "$TMP_ROOT/t6.json")"
[ "$(scans)" = 2 ] || fail "a reused scan missing a new session ran $(scans) ingests"
"$USAGE" t1 --json >/dev/null || fail 'read after the refresh failed'
[ "$(scans)" = 2 ] || fail 'a read with every session present rescanned'
pass 'a reused scan missing a newly registered session refreshes once'

# An empty reuse window setting falls back to the default instead of disabling reuse.
FM_CODEBURN_CACHE_TTL='' "$USAGE" t1 --json >/dev/null || fail 'empty reuse window read failed'
[ "$(scans)" = 2 ] || fail 'an empty reuse window setting disabled reuse'
pass 'an empty reuse window setting keeps the default window'

# A rowless session whose file predates the reused scan keeps reusing it, while
# a session file changed after that scan earns one fresh scan.
fm_write_meta "$FM_HOME/state/t7.meta" "worktree=$TMP_ROOT/pool" 'harness=codex' 'spawned_at=2026-09-13T00:00:00Z' 'kind=ship'
node "$SESSION" init t7 2026-09-13T00:00:00Z >/dev/null || fail 'initialize t7'
stamp=$(node "$SESSION" register t7 codex "$TMP_ROOT/pool") || fail 'register t7'
printf 't7 %s\n' "$stamp" >> "$TMP_ROOT/stamps"
write_fixture 1
jq '[.[] | select(.sessionId != "t7")]' "$FM_USAGE_FIXTURE" > "$FM_USAGE_FIXTURE.tmp" && mv "$FM_USAGE_FIXTURE.tmp" "$FM_USAGE_FIXTURE"
touch -t 202001010000 "$CODEX_HOME/sessions/t7.jsonl"
before=$(scans)
for _ in 1 2 3; do
  if "$USAGE" t7 --json >/dev/null 2>"$TMP_ROOT/t7.err"; then fail 'a rowless session read reported usage'; fi
done
assert_contains "$(cat "$TMP_ROOT/t7.err")" 'codeburn rows unavailable' 'a rowless session names its missing rows'
[ "$(scans)" = "$before" ] || fail "an unchanged rowless session ran $(( $(scans) - before )) extra ingests"
touch "$CODEX_HOME/sessions/t7.jsonl"
"$USAGE" t7 --json >/dev/null 2>&1 && fail 'a rowless session read reported usage after its file changed'
[ "$(scans)" = $((before + 1)) ] || fail 'a session file changed after the reused scan did not refresh it once'
"$USAGE" t7 --json >/dev/null 2>&1 && fail 'a rowless session read reported usage after the refresh'
[ "$(scans)" = $((before + 1)) ] || fail 'a rowless session rescanned after the refresh already covered its file'
pass 'only a session file changed after the reused scan triggers a fresh scan'

# Ingest is incremental: history before yesterday is read from codeburn once and
# sealed in the store, while later refreshes query only the open recent window.
fm_test_postgres_db incremental || fail 'create the incremental usage store'
export CODEBURN_SEALED_LOG="$TMP_ROOT/sealed.log"
: > "$SCAN_LOG"
: > "$CODEBURN_SEALED_LOG"
write_fixture 1
"$USAGE" t1 --json >/dev/null || fail 'bootstrap ingest read failed'
FM_CODEBURN_CACHE_TTL=0 "$USAGE" t1 --json >/dev/null || fail 'incremental ingest read failed'
node - "$SCAN_LOG" "$CODEBURN_SEALED_LOG" <<'JS' || fail "ingest windows were not incremental: $(cat "$SCAN_LOG" "$CODEBURN_SEALED_LOG")"
const fs=require('fs')
const lines=f=>fs.readFileSync(f,'utf8').split('\n').filter(Boolean)
const arg=(line,name)=>{const m=line.match(new RegExp(`(?:^| )${name} (\\S+)`));return m&&m[1]}
const scans=lines(process.argv[2]), sealed=lines(process.argv[3])
if(scans.length!==2||sealed.length!==1) process.exit(1)
if([...scans,...sealed].some(line=>line.includes('--period'))) process.exit(1)
if(arg(sealed[0],'--from')!=='1970-01-01') process.exit(1)
if(scans.some(line=>!(arg(line,'--from')>arg(sealed[0],'--to')))) process.exit(1)
JS
rows=$(psql -X -A -t -d "$FM_USAGE_PG_DSN" -c 'SELECT count(*) FROM codeburn_session_usage' 2>&1) \
  || fail "the usage table is not queryable: $rows"
[ "$rows" -ge 5 ] || fail "the usage table holds $rows rows, expected the ingested sessions"
pass 'history is sealed once and later ingests query only the open window into the usage table'

# One session's usage split across sealed history and the open window reports
# its combined totals, and sealed rows persist without being queried again.
fm_test_postgres_db split || fail 'create the split-window usage store'
export FM_USAGE_SEALED_FIXTURE="$TMP_ROOT/sealed.json"
printf '%s\n' '[{"sessionId":"t1","provider":"codex","models":["GPT-4"],"calls":2,"cost":10,"inputTokens":1,"outputTokens":2,"cacheReadTokens":3,"cacheWriteTokens":4}]' > "$FM_USAGE_SEALED_FIXTURE"
write_fixture 1
"$USAGE" t1 --json > "$TMP_ROOT/split.json" || fail 'split-window read failed'
unset FM_USAGE_SEALED_FIXTURE
FM_CODEBURN_CACHE_TTL=0 "$USAGE" t1 --json > "$TMP_ROOT/split-again.json" || fail 'split-window refresh failed'
for out in "$TMP_ROOT/split.json" "$TMP_ROOT/split-again.json"; do
  jq -e '.cost_usd == 11 and .calls == 3 and .sessions == 1
    and .tokens == {"input":11,"output":22,"cache_read":33,"cache_write":4}
    and .actual_models == ["GPT-4","GPT-5"] and ([.models[].cost_usd] == [null,null])' "$out" >/dev/null \
    || fail "split-window session lost its combined totals: $(cat "$out")"
done
pass 'a session split across sealed history and the open window reports combined totals'

# An unreachable usage store refuses by name before running any codeburn query.
before=$(scans)
if FM_CODEBURN_CACHE_TTL=0 FM_USAGE_PG_DSN="postgresql:///absent?host=$TMP_ROOT/no-socket" \
  "$USAGE" t1 --json >/dev/null 2>"$TMP_ROOT/store.err"; then
  fail 'a read without a reachable usage store reported usage'
fi
assert_contains "$(cat "$TMP_ROOT/store.err")" 'usage store' 'an unreachable store names the usage store'
[ "$(scans)" = "$before" ] || fail 'a read without a reachable usage store still ran codeburn'
pass 'an unreachable usage store refuses without scanning'

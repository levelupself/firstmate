// Host-wide shared, incremental codeburn usage store for fm-task-usage.mjs.
// codeburn session rows are ingested into Postgres, and reads query that store
// instead of running expensive full-history `codeburn sessions --period all` scans.
// sharedSessions({minStartMs,timeoutMs,keys}) returns {started_ms,report}: the
// codeburn-shaped rows of the requested [{provider,id}] sessions as of the
// latest ingest, which started at or after minStartMs. It reuses the store when
// that ingest qualifies, otherwise waits for the single ingest lock and ingests
// itself. A caller that cannot get a qualifying ingest before timeoutMs elapses
// throws instead of starting another ingest.
// Store: FM_USAGE_PG_DSN (default postgresql:///firstmate_usage), reached only
// through the psql CLI. An ingest asks codeburn for UTC day windows: history
// through the day before yesterday is queried once and sealed, and the open
// window from the next unsealed day onward is replaced by every ingest.
//   codeburn_ingest(source, sealed_through, started_ms, finished_ms)
//   codeburn_session_usage(id, source, window_from, sealed, provider, session_id, report_row)
// report_row is codeburn's raw session row for one window, and a read sums one
// session's rows across windows. source binds the codeburn binary and the
// session-store environment it reads. Dropping both tables forces a full re-ingest.
// Lock: FM_CODEBURN_CACHE_DIR, default ${XDG_CACHE_HOME:-~/.cache}/firstmate/codeburn-sessions.
// scan.lock is a permanent inode guarded by flock via the Python 3 standard
// library on Linux/macOS; never rename or unlink it. The locked worker and its
// codeburn queries inherit the lock descriptor, so process exit releases
// abandoned ownership without removing another owner's path.
import fs from 'node:fs'
import path from 'node:path'
import os from 'node:os'
import {createHash, randomUUID} from 'node:crypto'
import {spawnSync} from 'node:child_process'
import {fileURLToPath} from 'node:url'

const SCHEMA = 'fm-codeburn-usage.v1'
const HISTORY_START = '1970-01-01'
const SUMMED = ['calls', 'inputTokens', 'outputTokens', 'cacheReadTokens', 'cacheWriteTokens', 'cost']
const bin = () => process.env.FM_CODEBURN_BIN || 'codeburn'
const dsn = () => process.env.FM_USAGE_PG_DSN || 'postgresql:///firstmate_usage'
const lockDir = () => process.env.FM_CODEBURN_CACHE_DIR
  || path.join(process.env.XDG_CACHE_HOME || path.join(os.homedir(), '.cache'), 'firstmate', 'codeburn-sessions')
const self = fileURLToPath(import.meta.url)
const day = ms => new Date(ms).toISOString().slice(0, 10)
const addDays = (date, n) => day(Date.parse(date + 'T00:00:00Z') + n * 86400000)

function sourceKey() {
  return createHash('sha256').update(JSON.stringify([
    SCHEMA, bin(), process.env.HOME || '', process.env.CODEX_HOME || '', process.env.CLAUDE_CONFIG_DIR || '',
  ])).digest('hex').slice(0, 24)
}

// Dollar-quotes text as an SQL literal under a tag the text cannot contain.
function literal(text) {
  let tag
  do tag = `$fm${randomUUID().replaceAll('-', '')}$`; while (text.includes(tag))
  return tag + text + tag
}

function psql(sql, timeoutMs) {
  if (timeoutMs <= 0) throw new Error('codeburn usage store budget exhausted')
  const result = spawnSync('psql', ['-X', '-q', '-A', '-t', '-v', 'ON_ERROR_STOP=1', '-d', dsn()], {
    input: sql, encoding: 'utf8', timeout: timeoutMs, maxBuffer: 256 * 1024 * 1024,
    env: {...process.env, PGAPPNAME: 'fm-codeburn-sessions'},
  })
  if (result.error || result.status !== 0) {
    throw new Error(`codeburn usage store unavailable (FM_USAGE_PG_DSN): ${result.error?.message || result.stderr.trim() || result.status}`)
  }
  return result.stdout.trim()
}

// The latest ingest's state plus every stored window row of the wanted
// sessions, read in one snapshot; null before the first ingest.
function readStore(source, wanted, timeoutMs) {
  const out = psql(`SELECT to_regclass('codeburn_ingest') IS NOT NULL AND to_regclass('codeburn_session_usage') IS NOT NULL AS fm_ready \\gset
\\if :fm_ready
SELECT json_build_object('sealed_through', i.sealed_through, 'started_ms', i.started_ms, 'rows',
  (SELECT coalesce(json_agg(json_build_object('window', u.window_from, 'row', u.report_row) ORDER BY u.window_from, u.id), '[]')
   FROM codeburn_session_usage u
   JOIN jsonb_to_recordset(${literal(JSON.stringify(wanted))}::jsonb) AS k(provider text, id text)
     ON u.provider = k.provider AND u.session_id = k.id
   WHERE u.source = i.source))
FROM codeburn_ingest i WHERE i.source = '${source}';
\\endif
`, timeoutMs)
  return out ? JSON.parse(out) : null
}

const validModels = models => Array.isArray(models) && models.length > 0
  && models.every(name => typeof name === 'string' && name.trim()) && new Set(models).size === models.length

// One codeburn-shaped row per session; fm-task-usage.mjs validates the rows it
// owns, so a malformed window row passes through unsummed to be rejected there.
// Exported so tests/fm-codeburn-sessions.test.sh can pin it without a store.
export function combine(rows) {
  const groups = new Map()
  for (const {window, row} of rows) {
    const key = row.provider + '\0' + row.sessionId
    const group = groups.get(key)
    if (group) group.push({window, row})
    else groups.set(key, [{window, row}])
  }
  const report = []
  for (const group of groups.values()) {
    const parts = group.map(part => part.row)
    // A session repeated inside one codeburn window stays ambiguous.
    if (parts.length === 1 || new Set(group.map(part => part.window)).size !== parts.length) {
      report.push(...parts)
      continue
    }
    const bad = parts.find(row => !validModels(row.models) || SUMMED.some(field => !(Number.isFinite(row[field]) && row[field] >= 0)))
    if (bad) { report.push(bad); continue }
    const combined = {...parts.at(-1), startedAt: parts[0].startedAt, models: [...new Set(parts.flatMap(row => row.models))]}
    for (const field of SUMMED) combined[field] = parts.reduce((sum, row) => sum + row[field], 0)
    report.push(combined)
  }
  return report
}

function query(from, to, deadline, lockFd) {
  const remaining = deadline - Date.now()
  if (remaining <= 0) throw new Error(`codeburn sessions ingest budget exhausted before ${from}..${to} could refresh`)
  const result = spawnSync(bin(), ['--timezone', 'UTC', 'sessions', '--from', from, '--to', to, '--format', 'json'], {
    encoding: 'utf8', timeout: remaining, maxBuffer: 64 * 1024 * 1024,
    // A query surviving its worker must keep exclusion until it exits too.
    stdio: ['ignore', 'pipe', 'pipe', lockFd],
  })
  if (result.error || result.status !== 0) throw new Error(`codeburn sessions unavailable for ${from}..${to}: ${result.error?.message || result.stderr || result.status}`)
  let report
  try { report = JSON.parse(result.stdout) } catch (e) { throw new Error(`unparsable codeburn session report for ${from}..${to}: ${e.message}`) }
  if (!Array.isArray(report)) throw new Error(`unsupported codeburn session report for ${from}..${to}`)
  return result.stdout
}

// Only the exec'd worker calls this, while holding the inherited kernel lock.
// The transaction also refuses to commit over an ingest it did not start from.
function ingest(source, minStartMs, deadline, lockFd) {
  const state = readStore(source, [], deadline - Date.now())
  if (state && state.started_ms >= minStartMs) return
  const startedMs = Date.now(), today = day(startedMs), target = addDays(today, -2)
  const previous = state?.sealed_through || null
  const sealedThrough = previous && previous > target ? previous : target
  const windows = []
  if (!previous || previous < target) windows.push({from: previous ? addDays(previous, 1) : HISTORY_START, to: target, sealed: true})
  windows.push({from: addDays(sealedThrough, 1), to: addDays(today, 1), sealed: false})
  for (const window of windows) window.report = query(window.from, window.to, deadline, lockFd)
  const fingerprint = state ? `${state.sealed_through || '-'}/${state.started_ms}` : 'none'
  psql(`BEGIN;
DO $$BEGIN PERFORM pg_advisory_xact_lock(hashtext('fm-codeburn-usage-ingest')); END$$;
CREATE TABLE IF NOT EXISTS codeburn_ingest (
  source text PRIMARY KEY, sealed_through date NOT NULL, started_ms bigint NOT NULL, finished_ms bigint NOT NULL);
CREATE TABLE IF NOT EXISTS codeburn_session_usage (
  id bigserial PRIMARY KEY, source text NOT NULL, window_from date NOT NULL, sealed boolean NOT NULL,
  provider text NOT NULL, session_id text NOT NULL, report_row jsonb NOT NULL);
CREATE INDEX IF NOT EXISTS codeburn_session_usage_session ON codeburn_session_usage (source, provider, session_id);
DO $$BEGIN
  IF coalesce((SELECT sealed_through::text || '/' || started_ms FROM codeburn_ingest WHERE source = '${source}'), 'none') <> '${fingerprint}' THEN
    RAISE EXCEPTION 'codeburn usage store changed during this ingest';
  END IF;
END$$;
DELETE FROM codeburn_session_usage WHERE source = '${source}' AND NOT sealed;
${windows.map(window => `INSERT INTO codeburn_session_usage (source, window_from, sealed, provider, session_id, report_row)
SELECT '${source}', '${window.from}', ${window.sealed}, e->>'provider', e->>'sessionId', e
FROM jsonb_array_elements(${literal(window.report)}::jsonb) e
WHERE jsonb_typeof(e->'provider') = 'string' AND jsonb_typeof(e->'sessionId') = 'string';`).join('\n')}
INSERT INTO codeburn_ingest (source, sealed_through, started_ms, finished_ms)
VALUES ('${source}', '${sealedThrough}', ${startedMs}, ${Date.now()})
ON CONFLICT (source) DO UPDATE SET sealed_through = EXCLUDED.sealed_through,
  started_ms = EXCLUDED.started_ms, finished_ms = EXCLUDED.finished_ms;
COMMIT;
`, deadline - Date.now())
}

export function sharedSessions({minStartMs, timeoutMs, keys = []}) {
  const source = sourceKey(), deadline = Date.now() + timeoutMs
  const wanted = [...new Map(keys.map(key => [key.provider + '\0' + key.id, {provider: String(key.provider), id: String(key.id)}])).values()]
  const current = () => {
    const store = readStore(source, wanted, deadline - Date.now())
    return store && store.started_ms >= minStartMs ? {started_ms: store.started_ms, report: combine(store.rows)} : null
  }
  const reused = current()
  if (reused) return reused
  const dir = lockDir()
  fs.mkdirSync(dir, {recursive: true, mode: 0o700})
  const result = spawnSync('python3', [path.join(path.dirname(self), 'fm-codeburn-lock.py'),
    path.join(dir, 'scan.lock'), String(deadline), process.execPath, self, source, String(minStartMs)], {
    encoding: 'utf8', maxBuffer: 64 * 1024 * 1024,
  })
  if (result.error || result.status !== 0) throw new Error(`codeburn sessions unavailable: ${result.error?.message || result.stderr || result.status}`)
  const fresh = current()
  if (!fresh) throw new Error('codeburn usage store has no ingest after a completed refresh')
  return fresh
}

if (process.argv[1] === self && process.argv[2] === '--locked-scan') {
  const [source, minStartMs, deadline, lockFd] = process.argv.slice(3)
  try { ingest(source, Number(minStartMs), Number(deadline), Number(lockFd)) }
  catch (error) { console.error(error.message); process.exitCode = 1 }
}

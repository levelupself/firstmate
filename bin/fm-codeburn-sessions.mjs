// Host-wide shared `codeburn sessions --period all` scan for fm-task-usage.mjs.
// The full scan is expensive, so every caller on the host reads one cached
// result and at most one scan runs at a time.
// sharedSessions({minStartMs,timeoutMs}) returns {started_ms,report}, the parsed
// report of a scan that started at or after minStartMs, reusing the cache when
// one qualifies, otherwise waiting for the single scan lock and scanning itself. A caller that
// cannot get a qualifying result before timeoutMs elapses throws instead of
// starting another scan.
// Cache: FM_CODEBURN_CACHE_DIR, default ${XDG_CACHE_HOME:-~/.cache}/firstmate/codeburn-sessions.
// <key>.scan holds one JSON header line {schema,started_ms,finished_ms} followed
// by the raw report; the key binds the codeburn binary and the session-store
// environment it reads. scan.lock is a permanent inode guarded by flock via
// the Python 3 standard library on Linux/macOS; never rename or unlink it.
// The locked worker and its scanner inherit the lock descriptor, so process
// exit releases abandoned ownership without removing another owner's path.
import fs from 'node:fs'
import path from 'node:path'
import os from 'node:os'
import {createHash, randomUUID} from 'node:crypto'
import {spawnSync} from 'node:child_process'
import {fileURLToPath} from 'node:url'

const SCHEMA = 'fm-codeburn-sessions.v1'
const ARGS = ['--timezone', 'UTC', 'sessions', '--period', 'all', '--format', 'json']
const bin = () => process.env.FM_CODEBURN_BIN || 'codeburn'
const cacheDir = () => process.env.FM_CODEBURN_CACHE_DIR
  || path.join(process.env.XDG_CACHE_HOME || path.join(os.homedir(), '.cache'), 'firstmate', 'codeburn-sessions')
const self = fileURLToPath(import.meta.url)

function cacheFile(dir) {
  const key = createHash('sha256').update(JSON.stringify([
    bin(), ARGS, process.env.HOME || '', process.env.CODEX_HOME || '', process.env.CLAUDE_CONFIG_DIR || '',
  ])).digest('hex').slice(0, 24)
  return path.join(dir, key + '.scan')
}

// Returns the cached report only when its scan started at or after minStartMs,
// checking the header before reading or parsing the report body.
function readCache(file, minStartMs) {
  let fd
  try { fd = fs.openSync(file, 'r') } catch { return null }
  try {
    const head = Buffer.alloc(4096)
    const n = fs.readSync(fd, head, 0, head.length, 0)
    const split = head.subarray(0, n).indexOf(10)
    if (split < 0) return null
    const header = JSON.parse(head.subarray(0, split).toString('utf8'))
    if (header?.schema !== SCHEMA || !Number.isFinite(header.started_ms) || header.started_ms < minStartMs) return null
    const text = fs.readFileSync(fd, 'utf8')
    return {started_ms: header.started_ms, report: JSON.parse(text.slice(text.indexOf('\n') + 1))}
  } catch { return null } finally { fs.closeSync(fd) }
}

function writeCache(file, startedMs, stdout) {
  const staged = `${file}.${process.pid}.${randomUUID()}`
  const fd = fs.openSync(staged, 'w', 0o600)
  try { fs.writeFileSync(fd, JSON.stringify({schema: SCHEMA, started_ms: startedMs, finished_ms: Date.now()}) + '\n' + stdout) }
  finally { fs.closeSync(fd) }
  fs.renameSync(staged, file)
}

// Only the exec'd worker calls this, while holding the inherited kernel lock.
function scan(file, minStartMs, deadline, lockFd) {
  const cached = readCache(file, minStartMs)
  if (cached) return cached
  const remaining = deadline - Date.now()
  if (remaining <= 0) throw new Error(`codeburn sessions scan budget exhausted before ${file} could refresh`)
  const startedMs = Date.now()
  const result = spawnSync(bin(), ARGS, {
    encoding: 'utf8', timeout: remaining, maxBuffer: 64 * 1024 * 1024,
    // A scanner surviving its worker must keep exclusion until it exits too.
    stdio: ['ignore', 'pipe', 'pipe', lockFd],
  })
  if (result.error || result.status !== 0) throw new Error(`codeburn sessions unavailable for ${file}: ${result.error?.message || result.stderr || result.status}`)
  let report
  try { report = JSON.parse(result.stdout) } catch (e) { throw new Error(`unparsable codeburn session report for ${file}: ${e.message}`) }
  writeCache(file, startedMs, result.stdout)
  return {started_ms: startedMs, report}
}

export function sharedSessions({minStartMs, timeoutMs}) {
  const dir = cacheDir()
  fs.mkdirSync(dir, {recursive: true, mode: 0o700})
  const file = cacheFile(dir), lock = path.join(dir, 'scan.lock')
  const deadline = Date.now() + timeoutMs
  const cached = readCache(file, minStartMs)
  if (cached) return cached
  const result = spawnSync('python3', [path.join(path.dirname(self), 'fm-codeburn-lock.py'),
    lock, String(deadline), process.execPath, self, file, String(minStartMs)], {
    encoding: 'utf8', maxBuffer: 64 * 1024 * 1024,
  })
  if (result.error || result.status !== 0) throw new Error(`codeburn sessions unavailable: ${result.error?.message || result.stderr || result.status}`)
  return JSON.parse(result.stdout)
}

if (process.argv[1] === self && process.argv[2] === '--locked-scan') {
  const [file, minStartMs, deadline, lockFd] = process.argv.slice(3)
  try { console.log(JSON.stringify(scan(file, Number(minStartMs), Number(deadline), Number(lockFd)))) }
  catch (error) { console.error(error.message); process.exitCode = 1 }
}

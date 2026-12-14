// Deterministic skill evidence for the effort store. Only deferred ingestion or
// an explicit --rescan reads transcripts; rebuild consumes durable snapshots.
// See docs/effort-store.md for record shapes, attribution and heuristic limits.
import fs from 'node:fs'
import path from 'node:path'
import os from 'node:os'
import crypto from 'node:crypto'
import {spawnSync} from 'node:child_process'
import {index as sessionIndex} from './fm-task-session.mjs'
import {classifyTool} from './fm-model-bench-analyze.mjs'

const SNAPSHOT_SCHEMA = 'fm-task-skill-usage.v1'
const SAFE_NAME = /^[a-zA-Z0-9][a-zA-Z0-9_.:-]*$/
const EXEMPT = new Set(['credential-handling', 'ask-user-authority', 'project-management',
  'decision-hold-lifecycle', 'harness-adapters', 'firstmate-coding-guidelines',
  'firstmate-home-layout', 'task-lifecycle', 'secondmate-provisioning', 'process-event-sources'])
const read = file => { try { return fs.readFileSync(file, 'utf8') } catch { return null } }
const json = file => { try { return JSON.parse(read(file)) } catch { return null } }
const inside = (root, file) => { const rel = path.relative(root, file); return rel === '' || (!rel.startsWith('../') && rel !== '..' && !path.isAbsolute(rel)) }
function files(root, suffix, result = []) {
  let entries
  try { entries = fs.readdirSync(root, {withFileTypes: true}) } catch { return result }
  for (const entry of entries) {
    if (entry.isSymbolicLink() || entry.name === '.git' || entry.name === 'node_modules') continue
    const file = path.join(root, entry.name)
    if (entry.isDirectory()) files(file, suffix, result)
    else if (entry.isFile() && file.endsWith(suffix)) result.push(file)
  }
  return result.sort()
}
function save(file, object) {
  fs.mkdirSync(path.dirname(file), {recursive: true})
  const tmp = `${file}.${process.pid}.tmp`
  fs.writeFileSync(tmp, JSON.stringify(object)+'\n', {mode: 0o600})
  fs.renameSync(tmp, file)
}
function skillInfo(file, options, projectRoots) {
  const text = read(file)
  if (text === null) return null
  const repo = options.rootDir
  const tracked = [...new Set([repo,options.homeDir])].some(root=>inside(root,file) && spawnSync('git',['-C',root,'ls-files','--error-unmatch','--',path.relative(root,file)],{stdio:'ignore'}).status === 0)
  const project = projectRoots.some(root => root !== options.homeDir && root !== options.rootDir && inside(root, file))
  const scope = tracked ? 'shared' : project ? 'project' : 'local'
  const front = text.match(/^---\r?\n([\s\S]*?)\r?\n---(?:\r?\n|$)/)?.[1] || ''
  const name = front.match(/^name:\s*["']?([^\s"']+)/m)?.[1] || path.basename(path.dirname(file))
  const description = front.match(/^description:\s*([^\n]*(?:\n[ \t]+[^\n]*)*)/m)?.[1]?.replace(/^[>|][-+]?\s*/, '').trim() || ''
  return {skill: name, scope, file, text, description, skill_sha: crypto.createHash('sha256').update(text).digest('hex').slice(0, 12)}
}
export function skillInventory(options, projectRoots = []) {
  const home = options.homeDir
  const roots = [path.join(options.rootDir,'.agents','skills'), path.join(options.rootDir,'skills'),
    path.join(home,'.agents','skills'), path.join(os.homedir(),'.agents','skills'),
    path.join(process.env.CODEX_HOME || path.join(os.homedir(),'.codex'),'skills'),
    path.join(process.env.CODEX_HOME || path.join(os.homedir(),'.codex'),'plugins','cache'),
    ...projectRoots.flatMap(root=>[path.join(root,'.agents','skills'),path.join(root,'.claude','skills')])]
  return [...new Set(roots.flatMap(root=>files(root,'/SKILL.md')))].map(file=>skillInfo(file,options,projectRoots)).filter(Boolean)
}
function header(file, provider) {
  let fd
  try {
    fd = fs.openSync(file,'r'); const buf = Buffer.alloc(65536)
    const text = buf.subarray(0,fs.readSync(fd,buf,0,buf.length,0)).toString('utf8')
    for (const line of text.split('\n')) {
      let row
      try { row = JSON.parse(line) } catch { continue }
      if (provider === 'codex' && row.type === 'session_meta') return row.payload
      if (provider === 'claude' && row.cwd && row.sessionId) return {id: row.sessionId, cwd: row.cwd, timestamp: row.timestamp, sidechain: row.isSidechain}
    }
  } catch { return null } finally { if(fd !== undefined) fs.closeSync(fd) }
  return null
}
function argumentsOf(input) { if(typeof input !== 'string') return input || {}; try { return JSON.parse(input) } catch { return {} } }
function resultOf(value, failed = false) {
  if (typeof value === 'string') {
    try { return resultOf(JSON.parse(value), failed) } catch {}
    const envelope = value.match(/^(?:Chunk ID:[^\n]*\n)?Wall time:[^\n]*\nProcess exited with code (\d+)\n(?:Final output:\n|Output:\n)([\s\S]*)$/)
    if (envelope) return resultOf(envelope[2], failed || envelope[1] !== '0')
    return {text:value, failed:failed || /Process exited with code [1-9]/.test(value), finished:!/(?:Process running with session ID|Script running with cell ID)/i.test(value), complete:!/(?:truncated|omitted \d+ lines)/i.test(value)}
  }
  if (Array.isArray(value)) {
    if (value.length === 1 && value[0].type === 'text') return resultOf(value[0].text, failed)
    return {text:'',failed,finished:false,complete:false}
  }
  if (value && typeof value === 'object') {
    const bad = failed || value.isError === true || (value.exit_code != null && value.exit_code !== 0)
    const result = resultOf(value.output ?? value.content ?? '', bad)
    const finished = result.finished && value.session_id == null && (Object.hasOwn(value,'exit_code') ? value.exit_code === 0 : Array.isArray(value.content))
    return {...result,finished,complete:result.complete && finished && !value.truncated}
  }
  return {text:'',failed,finished:false,complete:false}
}
// This deliberately accepts only a literal argument object, not JavaScript.
// Never evaluate transcript source or borrow the benchmark's command heuristic:
// a cmd property can occur in metadata or code that was never invoked.
function literalArguments(source) {
  let rest = source.trim()
  const take = pattern => { const m = rest.match(pattern); if (!m) throw new Error('unsupported literal'); rest = rest.slice(m[0].length).trimStart(); return m[0] }
  const string = () => {
    if (rest.startsWith('"')) return JSON.parse(take(/^"(?:[^"\\\r\n]|\\.)*"/))
    return take(/^'[^'\\\r\n]*'/).slice(1,-1)
  }
  const value = () => {
    if (/^["']/.test(rest)) return string()
    if (rest.startsWith('[')) {
      take(/^\[/); const values = []
      while (!rest.startsWith(']')) {
        values.push(string())
        if (!rest.startsWith(',')) break
        take(/^,/)
      }
      take(/^\]/); return values
    }
    return JSON.parse(take(/^(?:true|false|null|-?\d+(?:\.\d+)?)/))
  }
  try {
    const args = Object.create(null)
    take(/^\{/)
    while (!rest.startsWith('}')) {
      const key = /^["']/.test(rest) ? string() : take(/^[a-zA-Z_$][\w$]*/)
      if (Object.hasOwn(args,key)) return null
      take(/^:/); args[key] = value()
      if (!rest.startsWith(',')) break
      take(/^,/)
    }
    take(/^\}/)
    return rest ? null : args
  } catch { return null }
}
const SHELL_READ_TOOLS = new Set(['shell','shell_command','exec_command','local_shell'])
function readOperation(call) {
  let name = call.name.split('.').at(-1), args = argumentsOf(call.input)
  if (name === 'exec') {
    if (typeof call.input !== 'string') return null
    // A single awaited tool result emitted unchanged is the supported wrapper.
    const wrapper = call.input.match(/^\s*(?:\/\/ @exec:[^\n]*\n)?\s*text\s*\(\s*await\s+tools\.(exec_command|shell_command|shell|local_shell)\s*\(([\s\S]*)\)\s*\)\s*;?\s*$/)
    if (!wrapper) return null
    name = wrapper[1]; args = literalArguments(wrapper[2])
  }
  if (!args || typeof args !== 'object' || Array.isArray(args)) return null
  // A dynamic/invalid explicit directory must never fall back to launch cwd.
  const directory = args.workdir ?? args.cwd
  if (directory != null && (typeof directory !== 'string' || !directory || /[$`\\]/.test(directory))) return null
  if (name === 'read_file') return {paths:[args.path || args.file_path].filter(p=>typeof p === 'string').map(file=>({file,expandTilde:false})),whole:false,directory}
  if (!SHELL_READ_TOOLS.has(name)) return null
  if (args.command != null && args.cmd != null && args.command !== args.cmd) return null
  let command = args.command ?? args.cmd, words
  if (Array.isArray(command)) {
    if (!command.length || command.some(w=>typeof w !== 'string')) return null
    if (/^(bash|sh|zsh|dash)$/.test(path.basename(command[0])) && /^-[a-z]*c[a-z]*$/.test(command[1] || '')) {
      if (command.length !== 3) return null
      command = command[2]
    } else words = command.map(file=>({file,expandTilde:false}))
  }
  if (!words) {
    if (typeof command !== 'string' || !command || /[;|&<>`$\\\n]/.test(command)) return null
    const tokens = command.match(/"[^"\n]*"|'[^'\n]*'|[^\s"']+/g) || []
    if (tokens.join(' ').replace(/\s+/g,' ') !== command.trim().replace(/\s+/g,' ')) return null
    // Only a shell's unquoted leading tilde expands; argv/read_file are literal.
    words = tokens.map(t=>({file:t.replace(/^(['"])(.*)\1$/, '$2'),expandTilde:t.startsWith('~/')}))
  }
  const tool = words.shift()?.file
  if (['head','tail'].includes(tool) && words[0]?.file === '-n' && /^\d+$/.test(words[1]?.file || '')) words.splice(0,2)
  else if (tool === 'sed' && words[0]?.file === '-n' && /^\d+(?:,\d+)?p$/.test(words[1]?.file || '')) words.splice(0,2)
  else if (tool !== 'cat' && !['head','tail'].includes(tool)) return null
  if (words[0]?.file === '--') words.shift()
  if (!words.length || words.some(({file})=>!file || file.startsWith('-') || /[*?\[\]{}$`\\]/.test(file))) return null
  return {paths:words,whole:tool === 'cat' && words.length === 1,directory}
}
function parseLog(record) {
  const text = read(record.file)
  if (text === null) return null
  let offset = 0, turn = 0, lastRequest = null, cwd = record.cwd
  const events = [], calls = [], outputs = new Map()
  for (const line of text.split('\n')) {
    const byte = offset; offset += Buffer.byteLength(line)+1
    let row
    try { row = JSON.parse(line) } catch { continue }
    const p = row.payload || {}, at = row.timestamp || null
    if (record.provider === 'claude') {
      if (row.isSidechain) continue
      if (row.type === 'assistant') {
        const request = row.requestId || row.message?.id
        if (!request || request !== lastRequest) { turn++; lastRequest = request }
        for (const [i,b] of (Array.isArray(row.message?.content) ? row.message.content : []).entries()) {
          if (b.type !== 'tool_use') continue
          calls.push({name: b.name, input: b.input, turn, at, offset: `${byte}:${i}`, id: b.id})
          if (b.name === 'Skill' && SAFE_NAME.test(b.input?.skill || '')) events.push({skill:b.input.skill,source:'explicit',turn,at_utc:at,log_offset:`${byte}:${i}`,call_id:b.id})
        }
      }
      if (row.type === 'user' && Array.isArray(row.message?.content)) for (const b of row.message.content) {
        if (b.type === 'tool_result') outputs.set(b.tool_use_id, resultOf(b.content,b.is_error === true))
      }
    } else {
      if (row.type === 'session_meta' && typeof p.cwd === 'string' && path.isAbsolute(p.cwd)) cwd = p.cwd
      if (row.type === 'turn_context') {
        turn++
        if (typeof p.cwd === 'string' && path.isAbsolute(p.cwd)) cwd = p.cwd
      }
      if (row.type !== 'response_item') continue
      if (p.type === 'message' && p.role === 'user' && Array.isArray(p.content)) {
        let i = 0
        for (const b of p.content) if(b.type === 'input_text') {
          for (const m of (b.text || '').matchAll(/(?:^|\s)\$([a-zA-Z0-9][a-zA-Z0-9_.:-]*)\b/g)) events.push({skill:m[1],source:'explicit',turn:Math.max(1,turn),at_utc:at,log_offset:`${byte}:user:${i++}`})
        }
      }
      if (['function_call','custom_tool_call'].includes(p.type)) calls.push({name:p.name,input:p.arguments ?? p.input,turn:Math.max(1,turn),at,offset:`${byte}:0`,id:p.call_id,cwd})
      if (['function_call_output','custom_tool_call_output'].includes(p.type)) outputs.set(p.call_id,resultOf(p.output))
    }
  }
  // Only actual read interfaces/commands count; prose, echo and patch payloads
  // mentioning SKILL.md are never load evidence. Dynamic paths are unresolved.
  if (record.provider === 'codex') for (const call of calls) {
    const operation = readOperation(call)
    const result = outputs.get(call.id)
    if (!operation || !result?.finished || result.failed || !result.text.trim()) continue
    const seen = new Set()
    for (const {file:candidate,expandTilde} of operation.paths) {
      if (!/(?:^|\/)skills\/[^/]+\/SKILL\.md$/.test(candidate)) continue
      let file = candidate
      if (file.includes('$') || file.includes('\\')) continue
      const directory = operation.directory == null ? call.cwd : path.resolve(call.cwd,operation.directory)
      file = expandTilde && file.startsWith('~/') ? path.join(os.homedir(),file.slice(2)) : path.resolve(directory,file)
      if (seen.has(file)) continue
      seen.add(file)
      events.push({skill:path.basename(path.dirname(file)),source:'implicit',turn:call.turn,at_utc:call.at,log_offset:`${call.offset}:read:${seen.size}`,file,call_id:call.id,whole:operation.whole})
    }
  }
  return {events,calls,outputs,lastTurn:Math.max(1,turn)}
}
function useMatcher(calls, provider) {
  let turns
  return (event, terms) => {
    if (!terms.length) return false
    if (!turns) {
      turns = new Map()
      // Parsing preserves byte order within each turn. Index once per fold,
      // including when several events share a turn with many earlier calls.
      for (const call of calls) {
        const turn = call.turn
        if (!turns.has(turn)) turns.set(turn, [])
        turns.get(turn).push({call, byte:Number(call.offset.split(':')[0])})
      }
    }
    const byte = Number(event.log_offset.split(':')[0])
    for (let turn = event.turn; turn <= event.turn+3; turn++) {
      const window = turns.get(turn) || []
      let lo = 0, hi = window.length
      // All calls in the load's own record are excluded, even later blocks.
      while (lo < hi) {
        const mid = lo + Math.floor((hi-lo)/2)
        if (window[mid].byte <= byte) lo = mid+1
        else hi = mid
      }
      for (let i = lo; i < window.length; i++) {
        const c = window[i].call
        if (!['read','search'].includes(classifyTool(provider,c.name.split('.').at(-1),c.input)) && c.name !== 'Skill' &&
          terms.some(t=>JSON.stringify(c.input).toLowerCase().includes(t))) return true
      }
    }
    return false
  }
}
function foldRecord(record, options, inventory, projectRoots, cutoff) {
  const parsed = parseLog(record)
  if (!parsed) return null
  const matchesUse = useMatcher(parsed.calls, record.provider)
  return parsed.events.filter(e=>!cutoff || (e.at_utc && Date.parse(e.at_utc) >= Date.parse(cutoff))).map(event=>{
    const candidates = inventory.filter(s=>s.skill === event.skill)
    const contextual = candidates.filter(s=>inside(record.cwd,s.file))
    const resolved = contextual.length ? contextual : candidates
    const skill = event.file ? skillInfo(event.file,options,projectRoots) : resolved.length === 1 ? resolved[0] : null
    // Hash only content proven by a logged result, never today's file substituted
    // for an old version. Description is usable under the same evidence rule.
    const output = event.call_id && parsed.outputs.get(event.call_id)
    const observed = output && output.finished && !output.failed && output.complete &&
      (event.source === 'explicit' || event.whole) && /^---\r?\n[\s\S]*?\r?\n---(?:\r?\n|$)/.test(output.text) ? output.text : null
    const description = observed?.match(/^description:\s*([^\n]*(?:\n[ \t]+[^\n]*)*)/m)?.[1] || ''
    const terms = [...new Set(description.toLowerCase().match(/[a-z][a-z0-9_-]{3,}/g) || [])].filter(t=>!['this','that','with','from','before','after','when','skill','skills','execute','agent','only','load'].includes(t))
    const match = matchesUse(event, terms)
    return {...event, session_id:`${record.provider}:${record.id}`, evidence:`${record.file}#byte=${event.log_offset}`,scope:skill?.scope || 'local',scope_resolved:Boolean(skill),skill_sha:observed ? crypto.createHash('sha256').update(observed).digest('hex').slice(0,12) : null,
      followed_by_use:terms.length ? match ? true : parsed.lastTurn > event.turn+3 ? false : null : null,
      file:undefined,call_id:undefined,whole:undefined}
  })
}
// state/effort-skill-scan.json is a disposable ingestion accelerator: per
// transcript, the size and mtime last folded, so an incremental ingest parses
// only transcripts that changed. Deleting it costs one full re-parse; --rescan
// neither reads nor writes it.
const SCAN_SCHEMA = 'fm-effort-skill-scan.v1'
function version(file) {
  try { const s = fs.statSync(file); return {size:s.size, mtime_ms:s.mtimeMs} } catch { return null }
}
function scanCache(options, rescan) {
  const file = path.join(options.stateDir,'effort-skill-scan.json')
  const prior = rescan ? null : json(file)
  return {file, rescan, changed:false, next:new Map(),
    prior:new Map(prior?.schema === SCAN_SCHEMA ? Object.entries(prior.files || {}) : [])}
}
// A transcript is skipped only when it is byte-for-byte the version folded into
// this task's launch under this cutoff, and any events it yielded are still in
// the retained snapshot.
function unchanged(cache, file, seen, key, retained) {
  const old = cache.prior.get(file)
  if (cache.rescan || !seen || !old || old.task !== key.task || old.launch_at !== key.launch_at || old.cutoff !== key.cutoff) return false
  if (old.size !== seen.size || old.mtime_ms !== seen.mtime_ms || (old.events > 0 && !retained)) return false
  cache.next.set(file, old)
  return true
}
export function captureSkills(options, tasks, rescan = false) {
  const marker = path.join(options.dataDir,'skill-capture.json')
  let enabled = json(marker)?.enabled_at
  if (!rescan && !enabled) { enabled = new Date().toISOString(); save(marker,{enabled_at:enabled}) }
  const cache = scanCache(options, rescan)
  const cutoff = rescan ? null : enabled
  const projects = [...new Set(tasks.flatMap(t=>{
    const ledger = (read(path.join(options.dataDir,t.taskId,'sessions','launches.jsonl')) || '').split('\n').map(line=>{try{return JSON.parse(line)}catch{return null}}).filter(Boolean)
    const meta = read(path.join(options.stateDir,`${t.taskId}.meta`)) || ''
    return [t.raw?.project,t.raw?.worktree,meta.match(/^project=(.+)$/m)?.[1],...ledger.map(l=>l.worktree)].filter(Boolean)
  }))]
  const inventory = skillInventory(options,projects)
  const bound = new Set()
  const scans = new Map()
  for (const task of tasks) {
    let records = []
    try { records = sessionIndex(task.taskId, scans) } catch { /* Unavailable logs leave prior evidence intact. */ }
    for (const r of records) bound.add(r.file)
    const ledger = (read(path.join(options.dataDir,task.taskId,'sessions','launches.jsonl')) || '').split('\n').map(line=>{try{return JSON.parse(line)}catch{return null}}).filter(Boolean)
    const main = records.filter(r=>r.provider !== 'claude' || path.basename(r.file,'.jsonl') === r.stamp).map(r=>({...r,cwd:ledger.find(l=>l.stamp===r.stamp)?.worktree || options.homeDir}))
    captureTask(task.taskId, main, null, options, inventory, projects, cutoff, cache)
  }
  const stores = [ ['codex',path.join(process.env.CODEX_HOME || path.join(os.homedir(),'.codex'),'sessions')],
    ['claude',path.join(process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(),'.claude'),'projects')] ]
  for (const [provider,store] of stores) for (const file of files(store,'.jsonl')) {
    if (bound.has(file)) continue
    const seen = version(file)
    if (!rescan && (!seen || seen.mtime_ms < Date.parse(enabled))) continue
    // An unchanged transcript that is not a primary session stays skipped.
    if (unchanged(cache, file, seen, {task:null, launch_at:null, cutoff}, true)) continue
    const meta = header(file,provider)
    const date = (meta?.timestamp || '').slice(0,10)
    if (!meta || meta.sidechain || !meta.id || path.resolve(meta.cwd || '/') !== path.resolve(options.homeDir) || !/^\d{4}-\d{2}-\d{2}$/.test(date)) {
      if (seen) { cache.next.set(file,{task:null, launch_at:null, cutoff, ...seen, events:0}); cache.changed = true }
      continue
    }
    const id = `fm-session-${date}-${provider}-${crypto.createHash('sha256').update(meta.id).digest('hex').slice(0,16)}`
    captureTask(id,[{provider,id:meta.id,file,cwd:meta.cwd}],{kind:'primary-session',started_at:meta.timestamp},options,inventory,projects,cutoff,cache)
  }
  if (!rescan && (cache.changed || cache.next.size !== cache.prior.size)) {
    save(cache.file,{schema:SCAN_SCHEMA, files:Object.fromEntries([...cache.next].sort(([a],[b])=>a.localeCompare(b)))})
  }
}
function captureTask(id, records, identity, options, inventory, projects, cutoff, cache) {
  const file = path.join(options.dataDir,id,'skill-usage.json')
  const launchAt = json(path.join(options.dataDir,id,'sessions','identity.json'))?.spawned_at || identity?.started_at || null
  const prior = json(file)
  const previous = prior?.spawned_at === launchAt ? prior : null
  const retained = previous?.schema === SNAPSHOT_SCHEMA
  const events = new Map((retained ? previous.events : []).map(e=>[`${e.session_id}\0${e.log_offset}`,e]))
  const key = {task:id, launch_at:launchAt, cutoff}
  let available = false
  for (const record of records) {
    // Stat before reading, so a transcript that grows mid-parse is read again.
    const seen = version(record.file)
    if (unchanged(cache, record.file, seen, key, retained)) continue
    const rows = foldRecord(record,options,inventory,projects,cutoff)
    if (rows === null) continue
    available = true
    if (seen) { cache.next.set(record.file,{...key, ...seen, events:rows.length}); cache.changed = true }
    for (const e of rows) {
      const key = `${e.session_id}\0${e.log_offset}`, old = events.get(key)
      events.set(key,old ? {...e,scope:e.scope_resolved ? e.scope : old.scope,scope_resolved:e.scope_resolved || old.scope_resolved,skill_sha:e.skill_sha || old.skill_sha,followed_by_use:e.followed_by_use === true || old.followed_by_use === true ? true : e.followed_by_use} : e)
    }
  }
  if (available && (events.size || !identity)) save(file,{schema:SNAPSHOT_SCHEMA,task:id,spawned_at:launchAt,project_roots:projects,identity:identity || previous?.identity || null,
    events:[...events.values()].sort((a,b)=>a.session_id.localeCompare(b.session_id)||a.log_offset.localeCompare(b.log_offset))})
}
export function skillSnapshots(options) {
  let dirs
  try { dirs = fs.readdirSync(options.dataDir,{withFileTypes:true}) } catch { return [] }
  return dirs.filter(d=>d.isDirectory()).map(d=>json(path.join(options.dataDir,d.name,'skill-usage.json')))
    .filter(s=>{
      if (s?.schema !== SNAPSHOT_SCHEMA || !Array.isArray(s.events) || !SAFE_NAME.test(s.task)) return false
      const identity = json(path.join(options.dataDir,s.task,'sessions','identity.json'))
      return !identity || identity.spawned_at === s.spawned_at
    })
}
export function writeSkillRows(db, snapshots) {
  const available = new Set(snapshots.map(s=>s.task))
  const sourceInsert = db.prepare('INSERT INTO task_source VALUES (?,?,?,?)')
  for (const task of db.prepare('SELECT task_id FROM task').all()) sourceInsert.run(task.task_id,'skills',available.has(task.task_id) ? 'present' : 'missing',available.has(task.task_id) ? SNAPSHOT_SCHEMA+' deterministic snapshot' : 'no skill evidence was captured')
  const eventInsert = db.prepare('INSERT INTO task_skill_event (task_id,session_id,log_offset,skill,turn,at_utc,source,evidence,followed_by_use,scope,skill_sha) VALUES (?,?,?,?,?,?,?,?,?,?,?)')
  const usageInsert = db.prepare('INSERT INTO task_skill_usage VALUES (?,?,?,?,?,?,?,?)')
  for (const snapshot of snapshots) {
    if (snapshot.identity?.kind === 'primary-session') db.prepare('INSERT OR IGNORE INTO task (task_id,kind,started_at) VALUES (?,?,?)').run(snapshot.task,'primary-session',snapshot.identity.started_at)
    const groups = new Map()
    for (const event of snapshot.events) {
      eventInsert.run(snapshot.task,event.session_id,event.log_offset,event.skill,event.turn,event.at_utc,event.source,event.evidence,event.followed_by_use === null ? null : Number(event.followed_by_use),event.scope,event.skill_sha)
      const key = `${event.skill}\0${event.skill_sha || ''}`
      const group = groups.get(key) || {skill:event.skill,scope:event.scope,loads:0,explicit:0,implicit:0,first:event.turn,sha:event.skill_sha}
      group.loads++; group[event.source]++; group.first = Math.min(group.first,event.turn); groups.set(key,group)
    }
    for (const g of groups.values()) usageInsert.run(snapshot.task,g.skill,g.scope,g.loads,g.explicit,g.implicit,g.first,g.sha)
  }
}
export function skillsReport(db, options, argv) {
  let since = null, asJson = false, includePrimary = false
  for (let i=0;i<argv.length;i++) {
    if (argv[i] === '--json') asJson = true
    else if (argv[i] === '--include-primary') includePrimary = true
    else if (argv[i] === '--since' && /^\d+d$/.test(argv[i+1] || '')) since = new Date(Date.now()-Number(argv[++i].slice(0,-1))*86400000).toISOString()
    else throw new Error(`unknown skills option '${argv[i]}'`)
  }
  const projects = [...new Set([...db.prepare('SELECT DISTINCT project_path FROM task WHERE project_path IS NOT NULL').all().map(r=>r.project_path),...skillSnapshots(options).flatMap(s=>s.project_roots || [])])]
  const rows = new Map()
  for (const s of skillInventory(options,projects)) rows.set(`${s.skill}\0${s.scope}`,{skill:s.skill,scope:s.scope,loads:0,tasks:0,followed:0,not_followed:0,unknown:0,outcomes:{},exempt:EXEMPT.has(s.skill)})
  const events = db.prepare(`SELECT e.*, t.outcome FROM task_skill_event e JOIN task t USING(task_id) WHERE (? OR coalesce(t.kind,'') <> 'primary-session') AND (? IS NULL OR e.at_utc >= ?) ORDER BY e.skill,e.scope,e.task_id`).all(Number(includePrimary),since,since)
  const taskSets = new Map()
  for (const e of events) {
    const key = `${e.skill}\0${e.scope}`
    const r = rows.get(key) || {skill:e.skill,scope:e.scope,loads:0,tasks:0,followed:0,not_followed:0,unknown:0,outcomes:{},exempt:EXEMPT.has(e.skill)}
    r.loads++; r[e.followed_by_use === 1 ? 'followed' : e.followed_by_use === 0 ? 'not_followed' : 'unknown']++
    if (!taskSets.has(key)) taskSets.set(key,new Set())
    if (!taskSets.get(key).has(e.task_id)) { taskSets.get(key).add(e.task_id); r.tasks++; r.outcomes[e.outcome || 'unknown']=(r.outcomes[e.outcome || 'unknown'] || 0)+1 }
    rows.set(key,r)
  }
  const skills = [...rows.values()].sort((a,b)=>a.skill.localeCompare(b.skill)||a.scope.localeCompare(b.scope)).map(r=>({...r,never_loaded:r.loads === 0,percent_not_followed:r.followed+r.not_followed ? Math.round(r.not_followed/(r.followed+r.not_followed)*10000)/100 : null}))
  if (asJson) return JSON.stringify({since,include_primary:includePrimary,skills})+'\n'
  return ['SKILL | SCOPE | LOADS | TASKS | NOT FOLLOWED % (known loads) | UNKNOWN | OUTCOMES | FLAGS', ...skills.map(r=>`${r.skill} | ${r.scope} | ${r.loads} | ${r.tasks} | ${r.percent_not_followed ?? '-'} | ${r.unknown} | ${JSON.stringify(r.outcomes)} | ${[r.exempt?'exempt':'',r.never_loaded?'never-loaded':''].filter(Boolean).join(',')}`)].join('\n')+'\n'
}

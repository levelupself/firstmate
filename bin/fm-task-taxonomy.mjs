#!/usr/bin/env node
// Task taxonomy: resolve task ids to project/phase/area/milestone from the
// private map and report recorded usage grouped by them.
// Usage: fm-task-taxonomy.mjs classify <task-id>
//        fm-task-taxonomy.mjs report [--json] [<id-regex>]
// The map is $FM_HOME/data/usage-taxonomy.json (FM_DATA_OVERRIDE honored) and
// never lives in tracked files. Shape:
//   {"rules": [{"match": "<regex>", "project": "...", "phase": "...",
//               "area": "...", "milestone": "<optional milestone name>"}],
//    "milestones": {"<name>": {"estimate_usd": <optional number >= 0>}}}
// Rules are tried in order and the first regex matching the task id wins;
// "{1}" in area is replaced by the match's first capture group. Other
// top-level keys (such as "about") are ignored.
// classify prints taxonomy_project=, taxonomy_phase=, taxonomy_area=, and
// taxonomy_milestone= (only when the rule names one) as meta lines, and exits
// 0 classified, 3 unclassified, 4 no map, 2 invalid map or usage.
// report reads every data/<id>/usage.json and live state/<id>.meta (secondmates
// excluded). A recorded classification wins over the current map: the
// snapshot's "taxonomy" object first, then the live meta's taxonomy_* lines,
// then the map; without any, the task is unclassified. Live tasks with no
// snapshot are listed as not yet recorded. Cost is the snapshot's cost_usd and
// tokens are input plus output. --json emits schema fm-usage-report.v1:
//   {schema, total_usd, groups: [{project, phase, area, cost_usd, tokens, tasks}],
//    milestones: [{milestone, tasks, cost_usd, estimate_usd, delta_usd}],
//    unclassified: [id], not_recorded: [id]}
// delta_usd is actual minus estimate, null when the milestone has no estimate.
// Every milestone named in the map is listed, including ones with no tasks yet.
import fs from 'node:fs'
import path from 'node:path'
import {fileURLToPath} from 'node:url'

const root = process.env.FM_ROOT_OVERRIDE || path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..')
const home = process.env.FM_HOME || root
const data = process.env.FM_DATA_OVERRIDE || path.join(home, 'data')
const state = process.env.FM_STATE_OVERRIDE || path.join(home, 'state')
const mapPath = path.join(data, 'usage-taxonomy.json')
const FIELDS = ['project', 'phase', 'area']

class MapError extends Error {}
const label = value => typeof value === 'string' && value.trim() !== '' && !/[\x00-\x1f\x7f]/.test(value)

// Returns null when the map is absent; throws MapError when it is unusable.
export function loadMap(file = mapPath) {
  let raw
  try { raw = fs.readFileSync(file, 'utf8') } catch (e) {
    if (e.code === 'ENOENT') return null
    throw new MapError(`cannot read ${file}: ${e.code}`)
  }
  let map
  try { map = JSON.parse(raw) } catch (e) { throw new MapError(`${file} is not valid JSON: ${e.message}`) }
  if (!map || typeof map !== 'object' || !Array.isArray(map.rules)) throw new MapError(`${file} must hold a "rules" array`)
  const milestones = map.milestones ?? {}
  if (typeof milestones !== 'object' || Array.isArray(milestones)) throw new MapError(`${file} "milestones" must be an object`)
  for (const [name, m] of Object.entries(milestones)) {
    if (!label(name) || !m || typeof m !== 'object' || Array.isArray(m)) throw new MapError(`${file} milestone "${name}" must be an object`)
    const est = m.estimate_usd
    if (est !== undefined && (typeof est !== 'number' || !Number.isFinite(est) || est < 0)) throw new MapError(`${file} milestone "${name}" estimate_usd must be a non-negative number`)
  }
  const rules = map.rules.map((r, i) => {
    const where = `${file} rule ${i + 1}`
    if (!r || typeof r !== 'object' || typeof r.match !== 'string') throw new MapError(`${where} needs a "match" regex string`)
    let re
    try { re = new RegExp(r.match) } catch (e) { throw new MapError(`${where} has an invalid regex: ${e.message}`) }
    for (const f of FIELDS) if (!label(r[f])) throw new MapError(`${where} needs a non-empty "${f}"`)
    if (r.milestone !== undefined && !label(r.milestone)) throw new MapError(`${where} "milestone" must be a non-empty string`)
    if (r.milestone !== undefined && !(r.milestone in milestones)) throw new MapError(`${where} names milestone "${r.milestone}" absent from "milestones"`)
    return {...r, re}
  })
  return {rules, milestones}
}

export function classify(map, id) {
  for (const r of map.rules) {
    const m = r.re.exec(id)
    if (!m) continue
    const area = r.area.replace('{1}', m[1] ?? '')
    if (!label(area)) return null
    const t = {project: r.project, phase: r.phase, area}
    if (r.milestone !== undefined) t.milestone = r.milestone
    return t
  }
  return null
}

function metaOf(file) {
  const meta = {}
  for (const line of fs.readFileSync(file, 'utf8').split('\n')) {
    const at = line.indexOf('=')
    if (at > 0 && !(line.slice(0, at) in meta)) meta[line.slice(0, at)] = line.slice(at + 1)
  }
  return meta
}

function recorded(t) {
  if (!t || typeof t !== 'object' || !FIELDS.every(f => label(t[f]))) return null
  const out = {project: t.project, phase: t.phase, area: t.area}
  if (label(t.milestone)) out.milestone = t.milestone
  return out
}

function listDir(dir) {
  try { return fs.readdirSync(dir, {withFileTypes: true}) } catch (e) {
    if (e.code === 'ENOENT') return []
    throw new Error(`cannot read ${dir}: ${e.code}`)
  }
}

export function report(map, filter) {
  const tasks = new Map()
  const entry = id => tasks.get(id) || tasks.set(id, {id}).get(id)
  for (const d of listDir(data)) {
    if (!d.isDirectory()) continue
    const dir = path.join(data, d.name)
    const usageFile = path.join(dir, 'usage.json')
    if (fs.existsSync(usageFile)) {
      let u
      try { u = JSON.parse(fs.readFileSync(usageFile, 'utf8')) } catch (e) { throw new Error(`invalid or unreadable ${usageFile}: ${e.message}`) }
      Object.assign(entry(d.name), {usage: u})
    } else if (fs.existsSync(path.join(dir, 'brief.md'))) {
      entry(d.name)
    }
  }
  for (const f of listDir(state)) {
    if (!f.isFile() || !f.name.endsWith('.meta')) continue
    const meta = metaOf(path.join(state, f.name))
    const id = f.name.slice(0, -'.meta'.length)
    if (meta.kind === 'secondmate') { tasks.delete(id); continue }
    entry(id).meta = meta
  }
  const groups = new Map(), byMilestone = new Map()
  const unclassified = [], notRecorded = []
  let total = 0
  for (const id of [...tasks.keys()].sort()) {
    if (filter && !filter.test(id)) continue
    const t = tasks.get(id)
    if (!t.usage) { notRecorded.push(id); continue }
    const meta = t.meta
    const tax = recorded(t.usage.taxonomy)
      || recorded(meta && {project: meta.taxonomy_project, phase: meta.taxonomy_phase, area: meta.taxonomy_area, milestone: meta.taxonomy_milestone})
      || (map && classify(map, id))
    const cost = Number(t.usage.cost_usd) || 0
    const tok = t.usage.tokens || {}
    const tokens = (Number(tok.input) || 0) + (Number(tok.output) || 0)
    total += cost
    if (!tax) { unclassified.push(id); continue }
    const key = [tax.project, tax.phase, tax.area].join('\0')
    const g = groups.get(key) || groups.set(key, {project: tax.project, phase: tax.phase, area: tax.area, cost_usd: 0, tokens: 0, tasks: []}).get(key)
    g.cost_usd += cost; g.tokens += tokens; g.tasks.push(id)
    if (tax.milestone) {
      const m = byMilestone.get(tax.milestone) || byMilestone.set(tax.milestone, {cost: 0, tasks: []}).get(tax.milestone)
      m.cost += cost; m.tasks.push(id)
    }
  }
  const round = n => Math.round(n * 1e6) / 1e6
  const names = [...new Set([...Object.keys(map?.milestones || {}), ...byMilestone.keys()])]
  const milestones = names.map(name => {
    const m = byMilestone.get(name) || {cost: 0, tasks: []}
    const est = map?.milestones?.[name]?.estimate_usd
    const estimate = typeof est === 'number' ? est : null
    return {milestone: name, tasks: m.tasks, cost_usd: round(m.cost), estimate_usd: estimate, delta_usd: estimate === null ? null : round(m.cost - estimate)}
  })
  const sortKey = g => [g.project, g.phase, g.area].join('\0')
  return {
    schema: 'fm-usage-report.v1',
    total_usd: round(total),
    groups: [...groups.values()].map(g => ({...g, cost_usd: round(g.cost_usd)})).sort((a, b) => sortKey(a).localeCompare(sortKey(b))),
    milestones,
    unclassified,
    not_recorded: notRecorded,
  }
}

function render(r, mapPresent) {
  const out = []
  const usd = n => `$${n.toFixed(2)}`.padStart(10)
  out.push(`${'project'.padEnd(16)} ${'phase'.padEnd(14)} ${'area'.padEnd(24)} ${'cost'.padStart(10)} ${'tokens'.padStart(9)} ${'tasks'.padStart(5)}`)
  for (const g of r.groups) out.push(`${g.project.padEnd(16)} ${g.phase.padEnd(14)} ${g.area.padEnd(24)} ${usd(g.cost_usd)} ${(g.tokens / 1e6).toFixed(2).padStart(8)}M ${String(g.tasks.length).padStart(5)}`)
  out.push(`${'total'.padEnd(56)} ${usd(r.total_usd)}`)
  if (r.milestones.length) {
    out.push('')
    out.push(`${'milestone'.padEnd(24)} ${'tasks'.padStart(5)} ${'actual'.padStart(10)} ${'estimate'.padStart(10)} ${'delta'.padStart(10)} ${'used'.padStart(6)}`)
    for (const m of r.milestones) {
      const est = m.estimate_usd === null ? '-'.padStart(10) : usd(m.estimate_usd)
      const delta = m.delta_usd === null ? '-'.padStart(10) : usd(m.delta_usd)
      const used = m.estimate_usd ? `${Math.round(100 * m.cost_usd / m.estimate_usd)}%` : '-'
      out.push(`${m.milestone.padEnd(24)} ${String(m.tasks.length).padStart(5)} ${usd(m.cost_usd)} ${est} ${delta} ${used.padStart(6)}`)
    }
  }
  if (!mapPresent) out.push('', `no taxonomy map at ${mapPath}; only recorded classifications are grouped`)
  if (r.unclassified.length) out.push('', `unclassified (add a rule to ${mapPath}): ${r.unclassified.join(', ')}`)
  if (r.not_recorded.length) out.push('', `not yet recorded (live or never captured): ${r.not_recorded.join(', ')}`)
  return out.join('\n')
}

function main(argv) {
  const [cmd, ...rest] = argv
  if (cmd === 'classify') {
    const [id] = rest
    if (rest.length !== 1 || !/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(id)) {
      console.error('usage: fm-task-taxonomy.mjs classify <task-id>')
      return 2
    }
    let map
    try { map = loadMap() } catch (e) { console.error(e.message); return 2 }
    if (!map) return 4
    const t = classify(map, id)
    if (!t) return 3
    for (const f of [...FIELDS, 'milestone']) if (t[f] !== undefined) console.log(`taxonomy_${f}=${t[f]}`)
    return 0
  }
  if (cmd === 'report') {
    let json = false, filter = null
    for (const a of rest) {
      if (a === '--json') json = true
      else if (filter === null && !a.startsWith('-')) {
        try { filter = new RegExp(a) } catch (e) { console.error(`fm-usage-report: invalid id regex: ${e.message}`); return 2 }
      } else { console.error('usage: fm-usage-report.sh [--json] [<id-regex>]'); return 2 }
    }
    let map
    try { map = loadMap() } catch (e) { console.error(`fm-usage-report: ${e.message}`); return 1 }
    let r
    try { r = report(map, filter) } catch (e) { console.error(`fm-usage-report: ${e.message}`); return 1 }
    console.log(json ? JSON.stringify(r) : render(r, map !== null))
    return 0
  }
  console.error('usage: fm-task-taxonomy.mjs classify <task-id> | report [--json] [<id-regex>]')
  return 2
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) process.exitCode = main(process.argv.slice(2))

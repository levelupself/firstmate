// Controlled recovery interleavings through the sharedSessions public API.
import fs from 'node:fs'
import path from 'node:path'
import {spawn} from 'node:child_process'
import {fileURLToPath} from 'node:url'

const self = fileURLToPath(import.meta.url)
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms))
const pause = file => {
  while (!fs.existsSync(file)) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 10)
}

export async function scanner() {
  const {RACE_DIR: dir, RACE_ROLE: role} = process.env
  // Sealed history windows end before today; only the open window carries rows.
  const to = process.argv[process.argv.indexOf('--to') + 1]
  const sealed = to < new Date().toISOString().slice(0, 10)
  try { fs.mkdirSync(path.join(dir, 'inflight')) }
  catch { fs.appendFileSync(path.join(dir, 'overlaps'), role + '\n') }
  fs.appendFileSync(path.join(dir, 'events'), `start ${role}\n`)
  fs.writeFileSync(path.join(dir, role + '.scan'), '')
  pause(path.join(dir, role + '.finish'))
  fs.appendFileSync(path.join(dir, 'events'), `end ${role}\n`)
  fs.rmSync(path.join(dir, 'inflight'), {recursive: true, force: true})
  console.log(JSON.stringify(sealed ? [] : [{provider: 'race', sessionId: 's', value: role === 'A' ? 1 : role === 'B' ? 2 : 3}]))
}

if (process.argv[2] === 'worker') {
  const [module, dir, role, kind, minStartMs] = process.argv.slice(3)
  // Suspend a legacy reclaimer after its stale decision, and again while the
  // moved fresh lock leaves its acquisition pathname vacant. No source bytes
  // are inspected; implementations without pathname reclamation bypass these
  // preemptions and proceed to their first real scan instead.
  if (role === 'A') {
    const rename = fs.renameSync, read = fs.readFileSync
    fs.renameSync = function (from, to, ...args) {
      if (String(from) === path.join(dir, 'cache', 'scan.lock')) {
        fs.writeFileSync(path.join(dir, 'before-rename'), '')
        pause(path.join(dir, 'resume-rename'))
      }
      return rename.call(this, from, to, ...args)
    }
    fs.readFileSync = function (file, ...args) {
      if (kind === 'readable' && String(file).includes('scan.lock.stale.')) {
        fs.writeFileSync(path.join(dir, 'moved'), '')
        pause(path.join(dir, 'resume-moved'))
      }
      return read.call(this, file, ...args)
    }
  }
  const {sharedSessions} = await import(module)
  console.log(JSON.stringify(sharedSessions({minStartMs: Number(minStartMs), timeoutMs: 15000})))
} else if (process.argv[2] === 'run') {
  const [module, root] = process.argv.slice(3)
  const failures = []
  const waitFor = async (predicate, label) => {
    const end = Date.now() + 12000
    while (!predicate()) {
      if (Date.now() > end) throw new Error(`timed out: ${label}`)
      await sleep(10)
    }
  }
  for (const kind of ['partial', 'readable']) {
    const dir = path.join(root, kind), cache = path.join(dir, 'cache')
    fs.mkdirSync(cache, {recursive: true})
    const scannerBin = path.join(dir, 'scanner')
    fs.writeFileSync(scannerBin, `#!/usr/bin/env node\nimport {scanner} from ${JSON.stringify(self)}; await scanner()\n`, {mode: 0o700})
    const dead = spawn(process.execPath, ['-e', ''])
    await new Promise(resolve => dead.on('exit', resolve))
    const lock = path.join(cache, 'scan.lock')
    fs.writeFileSync(lock, kind === 'partial' ? '{' : JSON.stringify({pid: dead.pid, token: 'old', deadline_ms: 0}))
    fs.utimesSync(lock, new Date(0), new Date(0))
    const children = []
    const exists = name => fs.existsSync(path.join(dir, name))
    const release = name => fs.writeFileSync(path.join(dir, name), '')
    const start = (role, minStartMs = 0) => {
      const child = spawn(process.execPath, [self, 'worker', module, dir, role, kind, String(minStartMs)], {
        env: {...process.env, FM_CODEBURN_CACHE_DIR: cache, FM_CODEBURN_BIN: scannerBin, RACE_DIR: dir, RACE_ROLE: role},
      })
      let stdout = '', stderr = ''
      child.stdout.on('data', data => { stdout += data })
      child.stderr.on('data', data => { stderr += data })
      const result = new Promise(resolve => child.on('exit', code => resolve({code, stdout, stderr})))
      children.push({child, result})
    }
    try {
      start('A')
      await waitFor(() => exists('before-rename') || exists('A.scan'), `${kind}: first reader`)
      if (exists('before-rename')) {
        start('B')
        await waitFor(() => exists('B.scan'), `${kind}: fresh owner`)
        release('resume-rename')
        if (kind === 'readable') {
          await waitFor(() => exists('moved'), 'stale reader moved fresh lock')
          start('C')
          await waitFor(() => exists('C.scan'), 'third reader acquired vacant pathname')
          release('resume-moved')
          release('C.finish')
        } else {
          await waitFor(() => exists('A.scan'), 'late partial-lock reclaimer started scanning')
        }
        release('B.finish')
        // Ensure the newer owner has published before the stale scan finishes.
        await children[1].result
        release('A.finish')
      } else {
        await sleep(20)
        start('B', Date.now())
        if (kind === 'readable') start('C')
        await sleep(200)
        if (exists('B.scan') || exists('C.scan')) failures.push(`${kind}: contender scanned before the owner finished`)
        release('A.finish')
        await waitFor(() => exists('B.scan'), `${kind}: fresh scan after owner finished`)
        release('B.finish')
        release('C.finish')
      }
      for (const {result} of children) {
        const out = await result
        if (out.code !== 0) throw new Error(`reader failed: ${out.stderr}`)
      }
      let inflight = 0, max = 0
      for (const line of fs.readFileSync(path.join(dir, 'events'), 'utf8').trim().split('\n')) {
        inflight += line.startsWith('start') ? 1 : -1
        max = Math.max(max, inflight)
      }
      if (max !== 1 || exists('overlaps')) failures.push(`${kind}: maximum in-flight scanners was ${max}, expected 1`)
      if (kind === 'partial') {
        Object.assign(process.env, {FM_CODEBURN_CACHE_DIR: cache, FM_CODEBURN_BIN: scannerBin})
        const {sharedSessions} = await import(module)
        const stored = sharedSessions({minStartMs: 0, timeoutMs: 15000, keys: [{provider: 'race', id: 's'}]})
        if (stored.report[0]?.value !== 2) failures.push('partial: stale ingest overwrote the newer stored result')
      }
    } finally {
      for (const name of ['resume-rename', 'resume-moved', 'A.finish', 'B.finish', 'C.finish']) release(name)
      await Promise.all(children.map(({result}) => result))
    }
  }
  if (failures.length) throw new Error(failures.join('\n'))
  console.log('ok - partial-lock reclaimers and stale/fresh/third readers preserve scan exclusion and store order')
}

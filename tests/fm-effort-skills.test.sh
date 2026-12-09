#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.."
node --input-type=module <<'NODE'
import fs from 'node:fs'
import path from 'node:path'
import crypto from 'node:crypto'
import assert from 'node:assert/strict'
import {captureSkills,skillSnapshots} from './bin/fm-effort-skills.mjs'
const home=fs.mkdtempSync(path.resolve('.skill-test-'))
try {
  process.env.CODEX_HOME=home+'/codex'
  process.env.CLAUDE_CONFIG_DIR=home+'/claude'
  process.env.FM_HOME=home
  const file=home+'/project/.agents/skills/synthetic-demo/SKILL.md'
  fs.mkdirSync(path.dirname(file),{recursive:true})
  fs.mkdirSync(home+'/codex/sessions',{recursive:true})
  const short='---\nname: synthetic-demo\ndescription: Execute widget-build.\n---\nBody.\n'
  const historical=short+'Historical trailing section.\n'
  fs.writeFileSync(file,short)
  const rows=[{type:'session_meta',payload:{id:'synthetic-session',cwd:home,timestamp:'2026-01-01T00:00:00Z'}},{type:'turn_context'}]
  const call=(id,cmd,output)=>{
    rows.push({type:'response_item',payload:{type:'function_call',name:'exec_command',call_id:id,arguments:JSON.stringify({cmd})}})
    rows.push({type:'response_item',payload:{type:'function_call_output',call_id:id,output}})
  }
  call('whole',`cat '${file}'`,JSON.stringify({output:historical,exit_code:0}))
  call('false-load',`cat README.md; echo ${file}`,historical)
  call('failed',`cat '${file}'`,JSON.stringify({output:historical,exit_code:1}))
  call('partial',`head -n 5 '${file}'`,short)
  call('truncated',`cat '${file}'`,{output:short,truncated:true,exit_code:0})
  call('running',`cat '${file}'`,{output:historical,session_id:42,exit_code:null})
  call('running-json',`cat '${file}'`,JSON.stringify({output:'',session_id:43,exit_code:null}))
  call('pending-exit',`cat '${file}'`,{output:historical,exit_code:null})
  call('running-text',`cat '${file}'`,'Chunk ID: demo\nWall time: 0.1 seconds\nProcess running with session ID 44\nOutput:\n')
  rows.push({type:'turn_context'},{type:'turn_context'},{type:'turn_context'})
  const options={homeDir:home,rootDir:home,dataDir:home+'/data',stateDir:home+'/state'}
  const capture=()=>{
    fs.writeFileSync(home+'/codex/sessions/demo.jsonl',rows.map(r=>JSON.stringify(r)).join('\n')+'\n')
    captureSkills(options,[{taskId:'synthetic-task',raw:{project:home+'/project'}}],true)
    const snapshot=skillSnapshots(options).find(s=>s.identity?.kind==='primary-session')
    snapshot.events.sort((a,b)=>Number(a.log_offset.split(':')[0])-Number(b.log_offset.split(':')[0]))
    return snapshot
  }
  let snapshot=capture()
  assert.equal(snapshot.events.length,3)
  assert.equal(snapshot.events[0].skill_sha,crypto.createHash('sha256').update(historical).digest('hex').slice(0,12))
  assert.equal(snapshot.events[0].followed_by_use,null)
  assert.equal(snapshot.events[0].scope,'project')
  assert.equal(snapshot.events[1].skill_sha,null)
  assert.equal(snapshot.events[2].skill_sha,null)
  rows.push({type:'response_item',payload:{type:'function_call',name:'write_stdin',call_id:'continuation',arguments:JSON.stringify({session_id:42,chars:''})}})
  rows.push({type:'response_item',payload:{type:'function_call_output',call_id:'continuation',output:{output:'cat: missing file',exit_code:1}}})
  snapshot=capture()
  assert.equal(snapshot.events.length,3)
  const snapshotFile=home+'/data/'+snapshot.task+'/skill-usage.json'
  snapshot.events[0].followed_by_use=false
  fs.writeFileSync(snapshotFile,JSON.stringify(snapshot))
  call('use','widget-build','done')
  fs.rmSync(home+'/project',{recursive:true})
  snapshot=capture()
  assert.equal(snapshot.events[0].followed_by_use,true)
  assert.equal(snapshot.events[0].scope,'project')
  rows.splice(rows.length-2,2)
  rows.push({type:'turn_context'})
  fs.rmSync(snapshotFile)
  snapshot=capture()
  assert.equal(snapshot.events[0].followed_by_use,false)
  console.log('PASS: historical bytes, completed reads, use windows, and retained scope')
} finally {
  fs.rmSync(home,{recursive:true,force:true})
}
NODE

# Ingestion scale: one store walk per ingest whatever the task count, and an
# unchanged transcript is never parsed again by a later incremental ingest.
node --input-type=module <<'NODE'
import fs from 'node:fs'
import path from 'node:path'
import assert from 'node:assert/strict'
import {randomUUID} from 'node:crypto'
const home=fs.mkdtempSync(path.resolve('.skill-scale-test-'))
try {
  process.env.CODEX_HOME=home+'/codex'
  process.env.CLAUDE_CONFIG_DIR=home+'/claude'
  process.env.FM_HOME=home
  process.env.FM_DATA_OVERRIDE=home+'/data'
  const {captureSkills,skillSnapshots}=await import('./bin/fm-effort-skills.mjs')
  const store=home+'/codex/sessions'
  const worktree=home+'/wt'
  const skill=worktree+'/.agents/skills/synthetic-demo/SKILL.md'
  fs.mkdirSync(path.dirname(skill),{recursive:true})
  fs.writeFileSync(skill,'---\nname: synthetic-demo\ndescription: Execute widget-build.\n---\n')
  fs.mkdirSync(home+'/data',{recursive:true})
  fs.writeFileSync(home+'/data/skill-capture.json',JSON.stringify({enabled_at:'2026-01-01T00:00:00.000Z'}))
  const tasks=[], transcripts=[]
  const load=(id,at)=>[
    {type:'turn_context',timestamp:at},
    {type:'response_item',timestamp:at,payload:{type:'function_call',name:'exec_command',call_id:id,arguments:JSON.stringify({cmd:`cat '${skill}'`})}},
    {type:'response_item',timestamp:at,payload:{type:'function_call_output',call_id:id,output:JSON.stringify({output:'---\nname: synthetic-demo\n---\n',exit_code:0})}},
  ]
  for (let i=0;i<6;i++) {
    const taskId=`scale-task-${i}`, stamp=randomUUID()
    fs.mkdirSync(`${home}/data/${taskId}/sessions`,{recursive:true})
    fs.writeFileSync(`${home}/data/${taskId}/sessions/identity.json`,JSON.stringify({schema:'fm-task-sessions.v1',id:taskId,spawned_at:'2026-02-01T00:00:00Z'}))
    fs.writeFileSync(`${home}/data/${taskId}/sessions/launches.jsonl`,JSON.stringify({stamp,harness:'codex',store:home+'/codex',worktree})+'\n')
    const file=`${store}/2026/02/01/rollout-${i}.jsonl`
    fs.mkdirSync(path.dirname(file),{recursive:true})
    const rows=[{type:'session_meta',payload:{id:`scale-session-${i}`,originator:stamp,cwd:worktree,timestamp:'2026-02-01T00:00:00Z'}},...load(`load-${i}`,'2026-02-01T00:00:01Z')]
    fs.writeFileSync(file,rows.map(r=>JSON.stringify(r)).join('\n')+'\n')
    tasks.push({taskId,raw:{project:worktree,worktree}})
    transcripts.push(file)
  }
  const options={homeDir:home,rootDir:home,dataDir:home+'/data',stateDir:home+'/state'}
  const counted=(fn)=>{
    const walks=[], reads=[], writes=[]
    const {readdirSync,readFileSync,writeFileSync}=fs
    fs.readdirSync=(dir,...rest)=>{ if(path.resolve(String(dir))===store) walks.push(dir); return readdirSync(dir,...rest) }
    fs.readFileSync=(file,...rest)=>{ if(transcripts.includes(String(file))) reads.push(String(file)); return readFileSync(file,...rest) }
    fs.writeFileSync=(file,...rest)=>{ if(String(file).includes('skill-usage.json')) writes.push(String(file)); return writeFileSync(file,...rest) }
    try { fn() } finally { Object.assign(fs,{readdirSync,readFileSync,writeFileSync}) }
    return {walks:walks.length,reads,writes:writes.length}
  }
  const events=()=>Object.fromEntries(skillSnapshots(options).map(s=>[s.task,s.events.length]))
  let seen=counted(()=>captureSkills(options,tasks,false))
  assert.ok(seen.walks<=2,`ingest walked the session store ${seen.walks} times for ${tasks.length} tasks; the walk must not scale with the task count`)
  assert.equal(seen.reads.length,tasks.length)
  assert.deepEqual(events(),Object.fromEntries(tasks.map(t=>[t.taskId,1])))
  seen=counted(()=>captureSkills(options,tasks,false))
  assert.deepEqual(seen.reads,[],'an unchanged transcript was parsed again by an incremental ingest')
  assert.equal(seen.writes,0,'an unchanged snapshot was rewritten')
  assert.deepEqual(events(),Object.fromEntries(tasks.map(t=>[t.taskId,1])))
  fs.appendFileSync(transcripts[2],load('again','2026-02-01T00:00:05Z').map(r=>JSON.stringify(r)).join('\n')+'\n')
  seen=counted(()=>captureSkills(options,tasks,false))
  assert.deepEqual(seen.reads,[transcripts[2]])
  assert.equal(events()['scale-task-2'],2)
  seen=counted(()=>captureSkills(options,tasks,true))
  assert.equal(seen.reads.length,tasks.length,'--rescan re-derives every retained transcript')
  console.log('PASS: one store walk per ingest and unchanged transcripts are not parsed again')
} finally {
  fs.rmSync(home,{recursive:true,force:true})
}
NODE

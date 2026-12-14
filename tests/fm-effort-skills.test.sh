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

# Count accesses to parsed call fields through the public capture entry point.
# This catches whole-history candidate scans without a wall-clock threshold or
# assertions about implementation source. Expected windows use fixture facts.
node --input-type=module <<'NODE'
import fs from 'node:fs'
import path from 'node:path'
import assert from 'node:assert/strict'
const home=fs.mkdtempSync(path.resolve('.skill-window-test-'))
try {
  process.env.CODEX_HOME=home+'/codex'
  process.env.CLAUDE_CONFIG_DIR=home+'/claude'
  process.env.FM_HOME=home
  const {captureSkills,skillSnapshots}=await import('./bin/fm-effort-skills.mjs')
  const options={homeDir:home,rootDir:home,dataDir:home+'/data',stateDir:home+'/state'}
  const store=home+'/claude/projects'
  const file=store+'/window.jsonl'
  const skill=home+'/.agents/skills/window-demo/SKILL.md'
  fs.mkdirSync(path.dirname(skill),{recursive:true})
  fs.mkdirSync(store,{recursive:true})
  const content=description=>`---\nname: window-demo\ndescription: ${description}\n---\nBody.\n`
  fs.writeFileSync(skill,content('widget-build'))
  fs.mkdirSync(options.dataDir,{recursive:true})
  fs.writeFileSync(options.dataDir+'/skill-capture.json',JSON.stringify({enabled_at:'2026-01-01T00:00:00Z'}))
  const at='2026-02-01T00:00:00Z'
  const assistant=(requestId,blocks)=>({type:'assistant',requestId,timestamp:at,message:{content:blocks}})
  const bash=cmd=>({type:'tool_use',name:'Bash',id:cmd,input:{command:cmd}})
  const load=id=>({type:'tool_use',name:'Skill',id,input:{skill:'window-demo'}})
  const result=(id,description)=>({type:'tool_result',tool_use_id:id,content:content(description)})
  const write=rows=>fs.writeFileSync(file,rows.map(r=>JSON.stringify(r)).join('\n')+'\n')
  const events=()=>skillSnapshots(options).find(s=>s.identity?.kind==='primary-session').events
    .sort((a,b)=>Number(a.log_offset.split(':')[0])-Number(b.log_offset.split(':')[0])||a.log_offset.localeCompare(b.log_offset))
  const counted=()=>{
    let turnReads=0,inputReads=0,calls=0
    const push=Array.prototype.push
    Array.prototype.push=function(...values) {
      for(const value of values) if(value && typeof value==='object' &&
          Object.hasOwn(value,'offset') && Object.hasOwn(value,'name') && Object.hasOwn(value,'input')) {
        calls++
        const {turn,input}=value
        Object.defineProperty(value,'turn',{enumerable:true,get(){turnReads++;return turn}})
        Object.defineProperty(value,'input',{enumerable:true,get(){inputReads++;return input}})
      }
      return Reflect.apply(push,this,values)
    }
    try { captureSkills(options,[],false) } finally { Array.prototype.push=push }
    return {turnReads,inputReads,calls}
  }
  for(const size of [40,80]) for(const description of ['', 'widget-build']) {
    fs.rmSync(options.stateDir,{recursive:true,force:true})
    fs.rmSync(options.dataDir,{recursive:true,force:true})
    fs.mkdirSync(options.dataDir,{recursive:true})
    fs.writeFileSync(options.dataDir+'/skill-capture.json',JSON.stringify({enabled_at:'2026-01-01T00:00:00Z'}))
    const rows=[{type:'user',sessionId:'window',cwd:home,timestamp:at,message:{content:[]}}]
    const expected=[]
    for(let i=0;i<size;i++) {
      // Matching calls before the load or in its own record are ineligible.
      rows.push(assistant(`turn-${i}`,[bash('widget-build before'),load(`load-${i}`),bash('widget-build same-record')]))
      rows.push({type:'user',message:{content:[result(`load-${i}`,description)]}})
      rows.push(assistant(`turn-${i}`,[bash(i%2===0?'widget-build later-record':'echo unrelated')]))
      expected.push({turn:i+1,followed_by_use:description?(i<size-1||i%2===0?true:null):null})
    }
    write(rows)
    const counts=counted()
    const observed=events()
    assert.equal(observed.length,size,'every load must survive the optimized fold')
    assert.deepEqual(observed.map(e=>({turn:e.turn,followed_by_use:e.followed_by_use})),expected)
    assert.ok(observed.every(e=>e.scope==='local' && e.source==='explicit' && e.skill_sha))
    assert.equal(counts.calls,size*4,'the operation counter must observe every parsed call')
    assert.ok(counts.turnReads<=counts.calls*8,
      `whole-history candidate scan: ${counts.turnReads} turn reads for ${counts.calls} calls and ${size} loads`)
    assert.ok(counts.inputReads<=counts.calls*8,'use matching must visit only bounded candidate windows')
    if(!description) assert.equal(counts.inputReads,0,'no use candidates should be inspected without description terms')
    assert.deepEqual(counted(),{turnReads:0,inputReads:0,calls:0},'unchanged input must skip the fold')
    const before=JSON.stringify(events())
    captureSkills(options,[],true)
    assert.equal(JSON.stringify(events()),before,'rescan and incremental output must agree')
    console.log(`PASS: ${size} loads, ${counts.calls} calls, ${description?'observed terms':'no terms'}: ${counts.turnReads} turn reads, ${counts.inputReads} candidate input reads`)
  }

  // The final unmatched load stays unknown until a +3 call supplies use or a
  // +4 turn closes its window. Reads/searches/Skill calls never supply use.
  for(const delta of [3,4]) {
    fs.rmSync(options.stateDir,{recursive:true,force:true})
    fs.rmSync(options.dataDir,{recursive:true,force:true})
    fs.mkdirSync(options.dataDir,{recursive:true})
    fs.writeFileSync(options.dataDir+'/skill-capture.json',JSON.stringify({enabled_at:'2026-01-01T00:00:00Z'}))
    const rows=[{type:'user',sessionId:'window',cwd:home,timestamp:at,message:{content:[]}},
      assistant('first',[load('open')]),{type:'user',message:{content:[result('open','widget-build')]}}]
    write(rows)
    captureSkills(options,[],false)
    assert.equal(events()[0].followed_by_use,null)
    rows.push(assistant('first',[
      {type:'tool_use',name:'Read',id:'read',input:{file_path:'widget-build'}},
      {type:'tool_use',name:'Grep',id:'search',input:{pattern:'widget-build'}},
      {type:'tool_use',name:'Skill',id:'other',input:{skill:'widget-build'}}]))
    for(let i=1;i<=delta;i++) rows.push(assistant(`next-${i}`,[bash(i===delta?'widget-build':'echo unrelated')]))
    write(rows)
    captureSkills(options,[],false)
    const completed=events().find(e=>e.skill==='window-demo')
    assert.equal(completed.followed_by_use,delta===3,'appended calls must recompute prior unfinished windows')
    assert.equal(completed.scope,'local')
  }
  console.log('PASS: bounded per-transcript candidate visits, equivalent windows, empty terms, and appended completion')
} finally {
  fs.rmSync(home,{recursive:true,force:true})
}
NODE

# Ingestion scale: one shared task scan plus primary discovery, whatever the task count; an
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
  assert.equal(seen.walks,2,`ingest must share one task scan plus one primary discovery walk across ${tasks.length} tasks`)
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
  console.log('PASS: shared task scan plus primary discovery; unchanged transcripts are not parsed again')
} finally {
  fs.rmSync(home,{recursive:true,force:true})
}
NODE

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

# Strict read evidence must prove execution and resolve the actual per-call target.
node --input-type=module <<'NODE'
import fs from 'node:fs'
import path from 'node:path'
import assert from 'node:assert/strict'
import crypto from 'node:crypto'
import {spawnSync} from 'node:child_process'
import {captureSkills,skillSnapshots} from './bin/fm-effort-skills.mjs'
const home=fs.mkdtempSync(path.resolve('.skill-evidence-test-'))
try {
  process.env.CODEX_HOME=home+'/codex'
  process.env.CLAUDE_CONFIG_DIR=home+'/claude'
  process.env.FM_HOME=home
  const relative='.agents/skills/synthetic-demo/SKILL.md'
  const project=home+'/project'
  const launchFile=home+'/'+relative, target=project+'/'+relative
  const historical='---\nname: synthetic-demo\ndescription: Run project-build.\n---\nHistorical project bytes.\n'
  for (const file of [launchFile,target]) fs.mkdirSync(path.dirname(file),{recursive:true})
  fs.writeFileSync(launchFile,'---\nname: synthetic-demo\n---\nShared skill.\n')
  fs.writeFileSync(target,'---\nname: synthetic-demo\n---\nCurrent project bytes differ.\n')
  for (const args of [['init','-q'],['add',relative]]) {
    assert.equal(spawnSync('git',['-C',home,...args]).status,0)
  }
  fs.mkdirSync(home+'/codex/sessions',{recursive:true})
  const options={homeDir:home,rootDir:home,dataDir:home+'/data',stateDir:home+'/state'}
  const rows=[{type:'session_meta',payload:{id:'strict-evidence',cwd:home,timestamp:'2026-01-01T00:00:00Z'}},{type:'turn_context',payload:{cwd:home}}]
  const expected=[], rejected=[], issues=[]
  const call=(id,name,input,output,valid=false,scope='project',whole=true)=>{
    rows.push({type:'response_item',payload:{type:name==='exec'?'custom_tool_call':'function_call',name,call_id:id,...(name==='exec'?{input}:{arguments:JSON.stringify(input)})}})
    rows.push({type:'response_item',payload:{type:name==='exec'?'custom_tool_call_output':'function_call_output',call_id:id,output}})
    ;(valid?expected:rejected).push({id,offset:null,scope,whole})
  }
  const cmd='cat '+target
  call('printed-metadata','exec',`text({cmd: ${JSON.stringify(cmd)}});`,{cmd})
  call('uninvoked-function','exec',`async function read() { text(await tools.exec_command({cmd: ${JSON.stringify(cmd)}})); }`,'not invoked')
  call('caught-failure','exec',`try { text(await tools.exec_command({cmd: ${JSON.stringify(cmd)}})); } catch { text("ignored"); }`,'ignored')
  call('conditional','exec',`if (false) text(await tools.exec_command({cmd: ${JSON.stringify(cmd)}}));`,historical)
  call('dynamic-workdir','exec',`text(await tools.exec_command({cmd: "cat ${relative}", workdir: project}));`,{output:historical,exit_code:0})
  call('unknown-status','exec_command',{cmd},{output:historical})
  call('empty-read','exec_command',{cmd},{output:'',exit_code:0})
  call('failed-read','exec_command',{cmd},{output:historical,exit_code:1})
  call('unfinished-read','exec_command',{cmd},{output:historical,session_id:3,exit_code:null})
  call('workdir','exec_command',{cmd:'cat '+relative,workdir:project},{output:historical,exit_code:0},true)
  call('cwd','shell_command',{command:'cat '+relative,cwd:project},historical,true)
  call('wrapper','exec',`text(await tools.exec_command({cmd: "cat ${relative}", workdir: ${JSON.stringify(project)}, max_output_tokens: 1000}));`,JSON.stringify({output:historical,exit_code:0}),true)
  call('single-quoted-wrapper','exec',`text(await tools.exec_command({cmd: 'cat ${relative}', workdir: '${project}'}));`,historical,true)
  call('shell-array','shell',{command:['bash','-lc','cat '+relative],workdir:project},historical,true)
  call('partial','exec_command',{cmd:"sed -n '1,5p' "+relative,workdir:project},historical,true,'project',false)
  call('read-file','read_file',{path:relative,cwd:project},historical,true,'project',false)
  call('shared','exec_command',{cmd:'cat '+relative},historical,true,'shared')
  rows.push({type:'turn_context',payload:{cwd:project}})
  call('context-cwd','exec_command',{cmd:'cat '+relative},historical,true)
  let byte=0
  for (const row of rows) {
    const evidence=[...expected,...rejected].find(e=>e.id===row.payload?.call_id && ['function_call','custom_tool_call'].includes(row.payload?.type))
    if (evidence) evidence.offset=`${byte}:0:read:1`
    byte+=Buffer.byteLength(JSON.stringify(row))+1
  }
  const log=home+'/codex/sessions/strict.jsonl'
  fs.writeFileSync(log,rows.map(r=>JSON.stringify(r)).join('\n')+'\n')
  const capture=()=>{
    captureSkills(options,[{taskId:'synthetic-task',raw:{project}}],true)
    return skillSnapshots(options).find(s=>s.identity?.kind==='primary-session')
  }
  const snapshot=capture()
  const sha=crypto.createHash('sha256').update(historical).digest('hex').slice(0,12)
  for (const test of rejected) if (snapshot?.events.some(e=>e.log_offset===test.offset)) issues.push(`${test.id}: invented implicit load`)
  for (const test of expected) {
    const event=snapshot?.events.find(e=>e.log_offset===test.offset)
    if (!event) issues.push(`${test.id}: supported read missing`)
    else {
      if (event.scope!==test.scope) issues.push(`${test.id}: expected ${test.scope}, got ${event.scope}`)
      if (event.skill_sha!==(test.whole?sha:null)) issues.push(`${test.id}: incorrect observed version`)
    }
  }
  assert.deepEqual(issues,[],'only completed supported reads may establish loads at the actual target')
  // Existing historical rows are retained even when a transcript later loses a
  // supported read or contains a wrapper the strict parser cannot establish.
  const snapshotFile=home+'/data/'+snapshot.task+'/skill-usage.json'
  const retained={...snapshot.events[0],log_offset:'historical:read:1',skill_sha:'123456789abc'}
  snapshot.events.push(retained)
  fs.writeFileSync(snapshotFile,JSON.stringify(snapshot))
  assert.ok(capture().events.some(e=>e.log_offset===retained.log_offset && e.skill_sha===retained.skill_sha))
  fs.rmSync(log)
  assert.ok(capture().events.some(e=>e.log_offset===retained.log_offset && e.skill_sha===retained.skill_sha))
  console.log('PASS: strict execution evidence, per-call/context directories, and retained history')
} finally {
  fs.rmSync(home,{recursive:true,force:true})
}
NODE

# Shell quoting and direct argv preserve a literal tilde directory.
node --input-type=module <<'NODE'
import fs from 'node:fs'
import path from 'node:path'
import os from 'node:os'
import assert from 'node:assert/strict'
import crypto from 'node:crypto'
import {spawnSync} from 'node:child_process'
const home=fs.mkdtempSync(path.resolve('.skill-tilde-test-'))
try {
  process.env.HOME=home+'/user'
  process.env.CODEX_HOME=home+'/codex'
  process.env.CLAUDE_CONFIG_DIR=home+'/claude'
  process.env.FM_HOME=home
  const {captureSkills,skillSnapshots}=await import('./bin/fm-effort-skills.mjs')
  const project=home+'/project', operand='~/.agents/skills/tilde-demo/SKILL.md'
  const literal=project+'/'+operand, expanded=os.homedir()+'/'+operand.slice(2)
  const contents=new Map([[literal,'---\nname: tilde-demo\ndescription: Build literal.\n---\nLiteral skill.\n'],
    [expanded,'---\nname: tilde-demo\ndescription: Build home.\n---\nHome skill.\n']])
  for (const [file,body] of contents) {
    fs.mkdirSync(path.dirname(file),{recursive:true})
    fs.writeFileSync(file,body)
  }
  fs.mkdirSync(home+'/codex/sessions',{recursive:true})
  const rows=[{type:'session_meta',payload:{id:'tilde-evidence',cwd:home,timestamp:'2026-01-01T00:00:00Z'}}, {type:'turn_context',payload:{cwd:project}}]
  const cases=[
    ['single-quoted','exec_command',{cmd:`cat '${operand}'`},literal],
    ['double-quoted','exec_command',{cmd:`cat "${operand}"`},literal],
    ['argv','shell',{command:['cat',operand]},literal],
    ['read-file','read_file',{path:operand},literal],
    ['bare','exec_command',{cmd:`cat ${operand}`},expanded],
    ['shell-array','shell',{command:['bash','-c',`cat '${operand}'`]},literal],
  ]
  for (const [id,name,input,file] of cases) {
    const result=name==='read_file' ? {status:0,stdout:fs.readFileSync(file,'utf8')} :
      spawnSync(Array.isArray(input.command)?input.command[0]:'bash',
        Array.isArray(input.command)?input.command.slice(1):['-c',input.cmd],{cwd:project,encoding:'utf8'})
    assert.equal(result.status,0)
    assert.equal(result.stdout,contents.get(file))
    rows.push({type:'response_item',payload:{type:'function_call',name,call_id:id,arguments:JSON.stringify(input)}},
      {type:'response_item',payload:{type:'function_call_output',call_id:id,output:{output:result.stdout,exit_code:0}}})
  }
  const offsets=new Map()
  let byte=0
  for (const row of rows) {
    if (row.payload?.type==='function_call') offsets.set(row.payload.call_id,`${byte}:0:read:1`)
    byte+=Buffer.byteLength(JSON.stringify(row))+1
  }
  fs.writeFileSync(home+'/codex/sessions/tilde.jsonl',rows.map(r=>JSON.stringify(r)).join('\n')+'\n')
  captureSkills({homeDir:home,rootDir:home,dataDir:home+'/data',stateDir:home+'/state'},[{taskId:'tilde-task',raw:{project}}],true)
  const snapshot=skillSnapshots({dataDir:home+'/data'}).find(s=>s.identity?.kind==='primary-session')
  const issues=[]
  for (const [id,,,file] of cases) {
    const event=snapshot?.events.find(e=>e.log_offset===offsets.get(id))
    if (!event) { issues.push(`${id}: missing read`); continue }
    if (event.scope!==(file===literal?'project':'local')) issues.push(`${id}: wrong scope ${event.scope}`)
    const sha=id==='read-file'?null:crypto.createHash('sha256').update(contents.get(file)).digest('hex').slice(0,12)
    if (event.skill_sha!==sha) issues.push(`${id}: wrong observed version`)
  }
  assert.deepEqual(issues,[],'literal tilde reads must keep their exact target, scope and observed version')
  console.log('PASS: literal quoted/argv/read-file tilde and expanding shell tilde attribution')
} finally {
  fs.rmSync(home,{recursive:true,force:true})
}
NODE

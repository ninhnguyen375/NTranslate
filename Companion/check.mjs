import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import {spawn} from 'node:child_process';
import {fileURLToPath} from 'node:url';

const root=path.dirname(fileURLToPath(import.meta.url));
const temporary=fs.mkdtempSync(path.join(os.tmpdir(),'ntranslate-companion-'));
for(const name of ['server.mjs','provider.mjs']) fs.copyFileSync(path.join(root,name),path.join(temporary,name));
fs.writeFileSync(path.join(temporary,'settings.json'),JSON.stringify({token:'test-token',syncKey:'sync-secret',allowedOrigin:'https://mac.test.ts.net'}));
const port=18766;
let child;
async function start() {
  child=spawn(process.execPath,['--no-warnings',path.join(temporary,'server.mjs')],{env:{...process.env,PORT:String(port),TZ:'Asia/Ho_Chi_Minh',NTRANSLATE_POLL_MS:'400'},stdio:'inherit'});
  for(let attempt=0;attempt<100;attempt++) {try {await fetch(`http://127.0.0.1:${port}/health?t=test-token`);return;}catch{await new Promise(resolve=>setTimeout(resolve,50));}}
  throw new Error('Server did not start');
}
async function stop() {if(child&&child.exitCode===null) {const exit=new Promise(resolve=>child.once('exit',resolve));child.kill();await exit;}}
const key={'X-Companion-Key':'sync-secret'};
async function request(endpoint,body,headers={}) {return fetch(`http://127.0.0.1:${port}${endpoint}${endpoint.includes('?')?'&':'?'}t=test-token`,{method:body?'POST':'GET',headers,body:body?JSON.stringify(body):undefined});}
const push=value=>request('/companion/changes',value,key);
const ops=async(after=0)=>(await (await request('/companion/ops?after='+after,null,key)).json()).operations;
const id=crypto.randomUUID().toUpperCase();
const record={id,timestamp:'2026-01-01T00:00:00Z',updatedAt:'2026-01-01T00:00:00Z',mode:'learn',sourceText:'bravo',resultText:'Bravo',sourceLanguage:'English',targetLanguage:'Vietnamese',isSaved:true,interval:0,ease:2.5,repetitions:0,lapses:0,dueDate:'2026-01-02T00:00:00Z'};
const passageKey='a'.repeat(64);
const vocabulary=[{word:'delta',back:'Delta',level:'a1'},{word:'echo',back:'Echo',level:'a2'}];
const fullSync={epoch:'e1',full:true,generatedAt:new Date().toISOString(),vocabularyHash:'v1',vocabulary,receipts:{},known:[],skipped:[],provider:{},
  upsert:{record:{[id]:record},card:{[id]:{id,term:'bravo',back:'Bravo'}},history:{[id]:{id,source:'bravo',result:'Bravo',isSaved:true}},
    passage:{[passageKey]:{key:passageKey,detail:{title:'P',turns:[],isDone:false},raw:{words:[],text:'',generatedAt:1,count:0}}},summary:{[passageKey]:{key:passageKey,title:'P',count:0,isDone:false}}},remove:{}};
const delta=(extra={})=>({epoch:'e1',full:false,vocabularyHash:'v1',receipts:{},upsert:{},remove:{},...extra});
try {
  // Legacy single-file state: pending ops and receipts must survive the upgrade.
  const legacyOp=crypto.randomUUID();
  fs.mkdirSync(path.join(temporary,'data'));
  fs.writeFileSync(path.join(temporary,'data','state.json'),JSON.stringify({snapshot:null,operations:[{operationID:legacyOp,path:'/api/grade',body:''}],receipts:{[legacyOp]:'x'},conflicts:[]}));
  await start();
  assert.equal((await request('/health')).status,503);
  assert.equal((await (await request('/health')).json()).pending,1,'legacy op migrated');
  assert.ok(fs.existsSync(path.join(temporary,'data','state.json.migrated')));
  assert.equal((await request('/companion/changes',fullSync)).status,403,'sync key required');
  assert.equal((await request('/companion/changes',fullSync,{...key,Origin:'https://mac.test.ts.net'})).status,403,'browser cannot sync');
  assert.equal((await push(delta())).status,409,'delta before full sync needs resync');
  assert.equal((await push({...fullSync,vocabulary:undefined,vocabularyHash:'v0'})).status,409,'missing vocabulary');
  assert.equal((await push(fullSync)).status,200);
  assert.equal((await push(delta({receipts:{[legacyOp]:'applied'}}))).status,200);
  assert.equal((await (await request('/health')).json()).pending,0);
  assert.equal((await request('/health',null,{Origin:'https://evil.test'})).status,403);
  assert.equal((await request('/health',null,{Origin:'https://mac.test.ts.net'})).headers.get('access-control-allow-origin'),'https://mac.test.ts.net');
  assert.equal((await (await request('/api/cards')).json()).length,1);
  assert.equal((await (await request('/api/stats')).json()).dueToday,1);
  assert.equal((await (await request('/api/passages')).json()).length,1);

  // Long poll: waits while idle, wakes at once on a phone action.
  const idleStart=Date.now();
  assert.equal((await ops()).length,0);
  assert.ok(Date.now()-idleStart>=350,'idle poll waits');
  const waiting=ops();
  await new Promise(resolve=>setTimeout(resolve,50));
  const grade={id,grade:2,operationID:crypto.randomUUID()};
  const wakeStart=Date.now();
  assert.equal((await request('/api/grade',grade)).status,200);
  const woken=await waiting;
  assert.ok(Date.now()-wakeStart<300,'poll wakes immediately');
  assert.equal(woken.length,1);
  assert.equal(woken[0].resultRecord.repetitions,1);
  assert.equal(woken[0].resultRecord.interval,1);
  assert.ok(woken[0].seq>0);
  assert.equal((await ops(woken[0].seq)).length,0,'after= skips seen ops');
  assert.equal((await request('/api/grade',grade)).status,200,'idempotent replay');
  assert.equal((await request('/api/grade',{...grade,grade:0})).status,409,'operation id reuse');
  assert.equal((await (await request('/api/cards')).json()).length,0,'graded card no longer due');

  // A Mac delta that predates the op must not undo the phone grade.
  assert.equal((await push(delta({upsert:{record:{[id]:record}}}))).status,200);
  assert.equal((await (await request('/api/cards')).json()).length,0,'pending op replayed over delta');

  // Restart: SQLite keeps data, ops and receipts.
  await stop();await start();
  assert.equal((await (await request('/health')).json()).pending,1);
  assert.equal((await request('/api/grade',grade)).status,200);
  assert.equal((await (await request('/api/passages')).json()).length,1);
  const accepted={...woken[0].resultRecord};
  assert.equal((await push(delta({upsert:{record:{[id]:accepted}},receipts:{[grade.operationID]:'applied'}}))).status,200);
  assert.equal((await (await request('/health')).json()).pending,0);

  // New words, conflicts, deletion.
  const known={word:'delta',decision:'known',operationID:crypto.randomUUID()};
  assert.equal((await request('/api/newword',known)).status,200);
  const words=await (await request('/api/newwords')).json();
  assert.equal(words.knownCount,1);
  assert.deepEqual(words.words.map(item=>item.word),['echo']);
  assert.equal((await request('/api/newword',{word:'zulu',decision:'known',operationID:crypto.randomUUID()})).status,400);
  assert.equal((await request('/api/grade',{id,grade:99,operationID:crypto.randomUUID()})).status,400);
  assert.equal((await push(delta({receipts:{[known.operationID]:'conflict'}}))).status,200);
  assert.equal((await (await request('/health')).json()).conflicts,1);
  assert.equal((await request('/api/record',{id,action:'delete',operationID:crypto.randomUUID()})).status,200);
  assert.equal((await (await request('/api/history')).json()).length,0);

  // Learn creates a card once, survives restart, and two grades chain.
  const learn={word:'echo',decision:'learn',operationID:crypto.randomUUID()};
  assert.equal((await request('/api/newword',learn)).status,200);
  const learned=await (await request('/api/cards?all=1')).json();
  assert.equal(learned.length,1);
  assert.equal(learned[0].term,'echo');
  assert.equal((await request('/api/newword',learn)).status,200);
  assert.equal((await (await request('/api/cards?all=1')).json()).length,1);
  await stop();await start();
  assert.equal((await (await request('/api/cards?all=1')).json()).length,1);
  const first={id:learned[0].id,grade:2,operationID:crypto.randomUUID()};
  const second={id:learned[0].id,grade:1,operationID:crypto.randomUUID()};
  await request('/api/grade',first);await request('/api/grade',second);
  const all=await ops();
  assert.equal(all.find(item=>item.operationID===first.operationID).resultRecord.repetitions,1);
  assert.equal(all.find(item=>item.operationID===second.operationID).expectedRecord.repetitions,1);
  assert.equal(all.find(item=>item.operationID===second.operationID).resultRecord.repetitions,2);

  // Passage action, then a delta removal from the Mac.
  assert.equal((await request('/api/passage',{key:passageKey,action:'done',operationID:crypto.randomUUID()})).status,200);
  assert.equal((await (await request('/api/passages')).json())[0].count,1);
  assert.equal((await push(delta({remove:{passage:[passageKey],summary:[passageKey]}}))).status,200);
  // The pending passage op is replayed, so the phone still sees its own work until the Mac acks.
  assert.equal((await (await request('/api/passages')).json()).length,1);

  // Full resync with a new epoch drops what the Mac no longer has, keeps pending phone work.
  const resync={...fullSync,epoch:'e2',vocabulary:undefined,upsert:{record:{},card:{},history:{},passage:{},summary:{}}};
  assert.equal((await push(resync)).status,200);
  assert.equal((await push(delta())).status,409,'old epoch rejected');
  assert.equal((await (await request('/api/cards?all=1')).json()).length,1,'pending learn op survives resync');
  assert.equal((await (await request('/api/newwords?level=all')).json()).levels[0].count>=0,true);
  console.log('companion-check: auth, CORS, legacy migration, full and delta sync, long poll, SRS, replay, restart, receipts, conflicts, deletion, new words, passages, resync passed');
} finally {await stop();fs.rmSync(temporary,{recursive:true,force:true});}

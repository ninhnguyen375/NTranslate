import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import {fileURLToPath} from 'node:url';
import {DatabaseSync} from 'node:sqlite';
import {provider as callProvider} from './provider.mjs';

const root = path.dirname(fileURLToPath(import.meta.url));
const directory = process.env.NTRANSLATE_DATA || path.join(root, 'data');
fs.mkdirSync(directory, {recursive:true});
const settings = JSON.parse(fs.readFileSync(path.join(root, 'settings.json'), 'utf8'));
if (!settings.token || !settings.allowedOrigin?.startsWith('https://')) throw new Error('Missing companion credentials');

// SQLite is the durable store, one row per entity, so a phone action writes one row instead of the
// whole state. Reads are served from the in-memory maps below, never from SQL.
const db = new DatabaseSync(path.join(directory, 'companion.db'));
db.exec(`PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;
CREATE TABLE IF NOT EXISTS entity(kind TEXT NOT NULL, id TEXT NOT NULL, json TEXT NOT NULL, PRIMARY KEY(kind,id)) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS op(seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT UNIQUE NOT NULL, json TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS receipt(id TEXT PRIMARY KEY, fingerprint TEXT NOT NULL, result TEXT, at INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS conflict(id TEXT PRIMARY KEY, json TEXT NOT NULL);`);
const sql = {
  put: db.prepare('INSERT INTO entity(kind,id,json) VALUES(?,?,?) ON CONFLICT(kind,id) DO UPDATE SET json=excluded.json'),
  del: db.prepare('DELETE FROM entity WHERE kind=? AND id=?'),
  addOp: db.prepare('INSERT INTO op(id,json) VALUES(?,?)'),
  dropOp: db.prepare('DELETE FROM op WHERE id=?'),
  addReceipt: db.prepare('INSERT OR REPLACE INTO receipt(id,fingerprint,result,at) VALUES(?,?,?,?)'),
  receipt: db.prepare('SELECT fingerprint,result FROM receipt WHERE id=?'),
  addConflict: db.prepare('INSERT OR REPLACE INTO conflict(id,json) VALUES(?,?)'),
  conflicts: db.prepare('SELECT count(*) AS n FROM conflict'),
  prune: db.prepare('DELETE FROM receipt WHERE at<? AND id NOT IN (SELECT id FROM op)'),
};

const kinds = ['record','card','history','passage','summary'];
const data = Object.fromEntries(kinds.map(kind => [kind, new Map()]));
const version = Object.fromEntries(kinds.map(kind => [kind, 0]));
let meta = {}, known = new Set(), skipped = new Set(), vocabulary = [];
const pending = new Map(); // operationID -> {seq, op}
for (const row of db.prepare('SELECT kind,id,json FROM entity').iterate()) {
  const value = JSON.parse(row.json);
  if (row.kind === 'meta') meta[row.id] = value; else data[row.kind]?.set(row.id, value);
}
known = new Set(meta.known || []); skipped = new Set(meta.skipped || []); vocabulary = meta.vocabulary || [];
for (const row of db.prepare('SELECT seq,id,json FROM op ORDER BY seq').iterate()) pending.set(row.id, {seq:Number(row.seq), op:JSON.parse(row.json)});
let conflictCount = Number(sql.conflicts.get().n);

// Pending operations and receipts from the old single-file store survive the upgrade; the
// snapshot itself does not need to, the Mac sends a full sync on its first connect.
const legacy = path.join(directory, 'state.json');
if (fs.existsSync(legacy)) {
  const old = JSON.parse(fs.readFileSync(legacy, 'utf8'));
  db.exec('BEGIN');
  for (const [id, fingerprint] of Object.entries(old.receipts || {})) sql.addReceipt.run(id, fingerprint, old.results?.[id] ? JSON.stringify(old.results[id]) : null, Date.now());
  for (const op of old.operations || []) if (!pending.has(op.operationID)) pending.set(op.operationID, {seq:Number(sql.addOp.run(op.operationID, JSON.stringify(op)).lastInsertRowid), op});
  for (const op of old.conflicts || []) sql.addConflict.run(op.operationID, JSON.stringify(op));
  db.exec('COMMIT');
  conflictCount = Number(sql.conflicts.get().n);
  fs.renameSync(legacy, legacy + '.migrated');
}
const pruneReceipts = () => sql.prune.run(Date.now() - 30*86400000);
pruneReceipts(); setInterval(pruneReceipts, 86400000).unref();

const dirty = new Map();
function put(kind, id, value) { data[kind].set(id, value); version[kind]++; dirty.set(kind+'\0'+id, [kind, id, value]); }
function del(kind, id) { if (data[kind].delete(id)) { version[kind]++; dirty.set(kind+'\0'+id, [kind, id, null]); } }
function setMeta(id, value) { meta[id] = value; dirty.set('meta\0'+id, ['meta', id, value]); }
function flush(extra) {
  db.exec('BEGIN');
  try {
    for (const [kind, id, value] of dirty.values()) value == null ? sql.del.run(kind, id) : sql.put.run(kind, id, JSON.stringify(value));
    const result = extra?.();
    db.exec('COMMIT');
    dirty.clear();
    return result;
  } catch (error) {
    db.exec('ROLLBACK');
    // ponytail: memory is already ahead of disk here; exiting lets the scheduled task restart from
    // the last committed state. Add an undo log if disk errors ever become routine.
    console.error(error); process.exit(1);
  }
}

const normalize = word => word.trim().toLowerCase();
const date = value => new Date(value);
const clone = value => value === undefined ? undefined : structuredClone(value);
function day(value = new Date()) {
  const result = new Date(value); result.setHours(3,0,0,0);
  if (result > value) result.setDate(result.getDate()-1);
  return result;
}
function tomorrow(value = new Date()) { const result = day(value); result.setDate(result.getDate()+1); return result; }
function due(record, now = new Date()) {
  if (record.dueDate) { const value = date(record.dueDate); value.setHours(3,0,0,0); return value <= day(now); }
  return record.lastReviewedAt ? true : tomorrow(date(record.updatedAt)) <= day(now);
}
function grade(record, value) {
  const ease = record.ease > 1.3 ? record.ease : 2.5;
  let interval = value === 0 ? 1 : value === 1 ? (record.interval <= 1 ? 2 : Math.trunc(record.interval*1.2)) : record.interval === 0 ? 1 : record.interval === 1 ? 3 : Math.max(record.interval+1, Math.trunc(record.interval*ease));
  if (interval >= 3) interval = Math.max(3, Math.round(interval*(0.85+Math.random()*0.3)));
  record.interval = Math.min(365,Math.max(1,interval));
  record.ease = value === 0 ? Math.max(1.3,ease-0.2) : value === 1 ? Math.max(1.3,ease-0.15) : ease+0.1;
  record.repetitions = value === 0 ? 0 : (record.repetitions || 0)+1;
  record.lapses = (record.lapses || 0)+(value === 0 ? 1 : 0);
  record.lastReviewedAt = new Date().toISOString();
  const next = day(); next.setDate(next.getDate()+record.interval); record.dueDate = next.toISOString();
}
const liveRecord = id => { const record = data.record.get(id); return record && !record.deletedAt ? record : null; };
const learnRecord = word => { for (const item of data.record.values()) if (!item.deletedAt && item.mode === 'learn' && normalize(item.sourceText) === word) return item; };

// Derived read indexes, rebuilt only when their inputs change.
function cached(compute, ...keys) {
  let stamp, value;
  return () => { const next = keys.map(key => typeof key === 'function' ? key() : version[key]).join(); if (next !== stamp) { stamp = next; value = compute(); } return value; };
}
const levels = ['a1','a2','b1','b2','c1','c2','unranked'];
const vocabIndex = cached(() => {
  const entries = vocabulary.map(item => ({item, word:normalize(item.word)}));
  entries.sort((a,b) => levels.indexOf(a.item.level)-levels.indexOf(b.item.level) || a.item.word.localeCompare(b.item.word));
  return {entries, byWord:new Map(entries.map(entry => [entry.word, entry.item]))};
}, () => meta.vocabularyHash);
const historyOrder = cached(() => {
  const time = id => Date.parse(data.record.get(id)?.timestamp) || 0;
  return [...data.history.values()].sort((a,b) => time(b.id)-time(a.id));
}, 'history', 'record');
const summaryOrder = cached(() => {
  // Same rule as WeaveCache.studyOrder: generated passages newest first, then lessons in study order.
  const time = key => data.passage.get(key)?.raw?.generatedAt ?? 0;
  const lesson = s => s.group ? 1 : 0;
  return [...data.summary.values()].sort((a,b) => lesson(a)-lesson(b) || (lesson(a) ? time(a.key)-time(b.key) : time(b.key)-time(a.key)));
}, 'summary', 'passage');

function mutate(endpoint, body) {
  let record;
  if (['/api/grade','/api/record'].includes(endpoint)) {
    record = liveRecord(body.id);
    if (!record) throw Object.assign(new Error('Record not found'), {status:404});
    if (endpoint === '/api/grade') {
      if (![0,1,2].includes(body.grade)) throw new Error('Invalid grade');
      grade(record, body.grade);
    } else if (body.action === 'delete') record.deletedAt = new Date().toISOString();
    else if (['save','unsave'].includes(body.action)) {
      record.isSaved = body.action === 'save';
      if (record.isSaved && !record.dueDate && !record.lastReviewedAt) record.dueDate = tomorrow().toISOString();
    } else throw new Error('Invalid record action');
    record.updatedAt = new Date().toISOString();
    put('record', record.id, record);
    const history = data.history.get(record.id);
    if (history) { history.isSaved = record.isSaved; put('history', history.id, history); }
  } else if (endpoint === '/api/newword') {
    if (typeof body.word !== 'string' || !['known','unknown','skip','learn'].includes(body.decision)) throw new Error('Invalid word decision');
    const word = normalize(body.word);
    const entry = vocabIndex().byWord.get(word);
    if (!entry) throw new Error('Unknown word');
    if (body.decision !== 'skip') known.delete(word);
    if (body.decision === 'known') known.add(word);
    if (['known','learn'].includes(body.decision)) skipped.delete(word);
    if (body.decision === 'skip') skipped.add(word);
    setMeta('known', [...known]); setMeta('skipped', [...skipped]);
    if (body.decision === 'learn') {
      record = learnRecord(word);
      if (!record) {
        const now = new Date().toISOString();
        record = {id:body.createdID, timestamp:now, updatedAt:now, mode:'learn', sourceText:entry.word, resultText:entry.back, sourceLanguage:'English', targetLanguage:'Vietnamese', isSaved:true, interval:0, ease:2.5, repetitions:0, lapses:0, dueDate:tomorrow().toISOString()};
        put('card', record.id, {id:record.id, term:entry.word, back:entry.back, card:entry.card});
        put('history', record.id, {id:record.id, source:entry.word, result:entry.back, mode:'learn', target:'Vietnamese', isSaved:true, date:new Date().toLocaleString('en-US'), card:entry.card});
      } else { record.isSaved = true; record.updatedAt = new Date().toISOString(); }
      put('record', record.id, record);
      body.resolvedID = record.id;
    }
  } else if (endpoint === '/api/passage') {
    const entry = data.passage.get(body.key), summary = data.summary.get(body.key);
    if (!entry || !summary) throw new Error('Passage not found');
    if (body.action === 'delete') { del('passage', body.key); del('summary', body.key); return; }
    if (body.action === 'reset') summary.count = 0;
    else if (['done','undone'].includes(body.action)) {
      entry.detail.isDone = summary.isDone = body.action === 'done';
      if (summary.isDone) summary.count = (summary.count || 0)+1;
    } else throw new Error('Invalid passage action');
    put('passage', body.key, entry); put('summary', body.key, summary);
  } else throw Object.assign(new Error('Unsupported operation'), {status:404});
}

// Re-applies phone work the Mac has not confirmed yet on top of fresh Mac data.
function replay(op) {
  if (op.resultRecord) {
    put('record', op.resultRecord.id, clone(op.resultRecord));
    if (op.newCard && !data.card.has(op.newCard.id)) put('card', op.newCard.id, clone(op.newCard));
    if (op.newHistory && !data.history.has(op.newHistory.id)) put('history', op.newHistory.id, clone(op.newHistory));
  } else if (op.passageKey) {
    put('passage', op.passageKey, {key:op.passageKey, detail:clone(op.passageDetail), raw:JSON.parse(Buffer.from(op.passageData,'base64').toString())});
    put('summary', op.passageKey, clone(op.passageSummary));
  } else { try { mutate(op.path, JSON.parse(Buffer.from(op.body,'base64').toString())); } catch {} }
}

const waiters = new Set();
function opsAfter(seq) { return [...pending.values()].filter(item => item.seq > seq).map(item => ({...item.op, seq:item.seq})); }
function addOp(op, fingerprint, result) {
  const seq = flush(() => {
    const seq = Number(sql.addOp.run(op.operationID, JSON.stringify(op)).lastInsertRowid);
    sql.addReceipt.run(op.operationID, fingerprint, result ? JSON.stringify(result) : null, Date.now());
    return seq;
  });
  pending.set(op.operationID, {seq, op});
  for (const wake of waiters) wake();
}

function stats() {
  const saved = [...data.record.values()].filter(item => item.isSaved && !item.deletedAt);
  const counts = {Due:0,Learning:0,New:0,Mastered:0,Leech:0};
  for (const record of saved) counts[record.lapses >= 8 ? 'Leech' : !record.repetitions && !record.lastReviewedAt ? 'New' : due(record) ? 'Due' : record.interval >= 21 ? 'Mastered' : 'Learning']++;
  const reviewed = saved.filter(item => item.lastReviewedAt).map(item => day(date(item.lastReviewedAt)).getTime());
  const days = new Set(reviewed);
  const last7Days = Array.from({length:7},(_,index) => { const value = day(); value.setDate(value.getDate()-6+index); return reviewed.filter(time => time === value.getTime()).length; });
  let cursor = day(), dayStreak = 0, missed = 0;
  if (!days.has(cursor.getTime())) cursor.setDate(cursor.getDate()-1);
  while (missed < 3) { if (days.has(cursor.getTime())) { dayStreak++; missed=0; } else missed++; cursor.setDate(cursor.getDate()-1); }
  return {buckets:Object.entries(counts).map(([label,count]) => ({label,count,detail:({Due:'due for review',Learning:'still learning',New:'never reviewed',Mastered:'already known',Leech:'missed too often'})[label]})),dueToday:saved.filter(item=>due(item)).length,dueTomorrow:saved.filter(item=>!due(item)&&due(item,tomorrow())).length,dayStreak,last7Days,totalSaved:saved.length,knownWords:known.size};
}
async function body(request) {
  const chunks=[]; let size=0;
  for await (const chunk of request) { size+=chunk.length; if(size>64*1024*1024) throw Object.assign(new Error('Body too large'),{status:413}); chunks.push(chunk); }
  return JSON.parse(Buffer.concat(chunks).toString() || '{}');
}

function applyChanges(change) {
  if (!change.full && change.epoch !== meta.epoch) return [409, {error:'Resync required', resync:true}];
  if (change.vocabularyHash !== meta.vocabularyHash && !Array.isArray(change.vocabulary)) return [409, {error:'Vocabulary required', needVocabulary:true}];
  const upsert = change.upsert || {}, remove = change.remove || {};
  let touched = false;
  for (const kind of kinds) {
    if (change.full) for (const id of [...data[kind].keys()]) if (!upsert[kind] || !(id in upsert[kind])) { del(kind, id); touched = true; }
    for (const id of remove[kind] || []) { del(kind, id); touched = true; }
    for (const [id, value] of Object.entries(upsert[kind] || {})) { put(kind, id, value); touched = true; }
  }
  if (Array.isArray(change.vocabulary)) { vocabulary = change.vocabulary; setMeta('vocabulary', vocabulary); setMeta('vocabularyHash', change.vocabularyHash); }
  if (change.provider !== undefined) setMeta('provider', change.provider);
  if (Array.isArray(change.known)) { known = new Set(change.known); setMeta('known', change.known); touched = true; }
  if (Array.isArray(change.skipped)) { skipped = new Set(change.skipped); setMeta('skipped', change.skipped); touched = true; }
  const settled = [];
  for (const [id, status] of Object.entries(change.receipts || {})) {
    const item = pending.get(id);
    if (!item) continue;
    settled.push([id, status === 'conflict' ? item.op : null]);
    pending.delete(id);
  }
  if (touched) for (const {op} of pending.values()) replay(op);
  if (change.full) setMeta('epoch', change.epoch);
  if (change.generatedAt) setMeta('generatedAt', change.generatedAt);
  flush(() => { for (const [id, conflict] of settled) { sql.dropOp.run(id); if (conflict) sql.addConflict.run(id, JSON.stringify(conflict)); } });
  conflictCount += settled.filter(([, conflict]) => conflict).length;
  return [200, {ok:true, pending:pending.size}];
}

export const server = http.createServer(async (request,response) => {
  const origin = request.headers.origin;
  if (origin && origin !== settings.allowedOrigin) { response.writeHead(403); response.end('Forbidden origin'); return; }
  const headers = {'Cache-Control':'no-store','Content-Type':'application/json','Vary':'Origin'};
  if (origin) headers['Access-Control-Allow-Origin'] = origin;
  if (request.method === 'OPTIONS') { response.writeHead(204,{...headers,'Access-Control-Allow-Methods':'GET, POST, OPTIONS','Access-Control-Allow-Headers':'Content-Type'}); response.end(); return; }
  const send = (status,payload,type) => { if (response.writableEnded) return; response.writeHead(status,{...headers,...(type?{'Content-Type':type}:{})}); response.end(Buffer.isBuffer(payload)?payload:JSON.stringify(payload)); };
  try {
    const url = new URL(request.url,'http://localhost');
    if (url.searchParams.get('t') !== settings.token) return send(403,{error:'Forbidden'});
    const endpoint = url.pathname;
    if (endpoint.startsWith('/companion/')) {
      if (origin || !settings.syncKey || request.headers['x-companion-key'] !== settings.syncKey) return send(403,{error:'Forbidden sync'});
      if (endpoint === '/companion/changes' && request.method === 'POST') {
        const [status, reply] = applyChanges(await body(request));
        return send(status, reply);
      }
      if (endpoint === '/companion/ops' && request.method === 'GET') {
        // Long poll: the Mac waits here, so a phone action reaches it at once and an idle pair
        // costs one open request instead of a sync every few seconds.
        const after = Number(url.searchParams.get('after') || 0);
        const ready = opsAfter(after);
        if (ready.length) return send(200, {operations:ready});
        const finish = () => { waiters.delete(finish); clearTimeout(timer); send(200, {operations:opsAfter(after)}); };
        const timer = setTimeout(finish, Number(process.env.NTRANSLATE_POLL_MS || 25000));
        waiters.add(finish);
        request.once('close', () => { waiters.delete(finish); clearTimeout(timer); });
        return;
      }
      return send(404, {error:'Not found'});
    }
    if (endpoint === '/health') return send(meta.epoch ? 200 : 503,{ok:!!meta.epoch,syncedAt:meta.generatedAt,pending:pending.size,conflicts:conflictCount});
    if (!meta.epoch) return send(503,{error:'Waiting for first Mac sync'});
    const context = {provider:meta.provider};
    if (endpoint === '/api/audio' && request.method === 'GET') {
      const result = await callProvider(endpoint,Object.fromEntries(url.searchParams),context,directory);
      return send(200,result.audio,'audio/mpeg');
    }
    if (request.method === 'POST') {
      const payload = await body(request);
      if (!/^[a-f0-9-]{36}$/i.test(payload.operationID || '')) throw new Error('Missing operation ID');
      const fingerprint = crypto.createHash('sha256').update(endpoint+JSON.stringify(payload)).digest('hex');
      const receipt = sql.receipt.get(payload.operationID);
      if (receipt) {
        if (receipt.fingerprint !== fingerprint) return send(409,{error:'Operation ID reused'});
        return send(200,receipt.result ? JSON.parse(receipt.result) : {ok:true});
      }
      if (inFlight.has(payload.operationID)) return send(409,{error:'Operation still running'});
      if (['/api/translate','/api/ask','/api/ocr','/api/weave'].includes(endpoint)) {
        if (endpoint === '/api/translate' && payload.mode === 'learn' && typeof payload.text === 'string') {
          const entry = vocabIndex().byWord.get(normalize(payload.text));
          const existing = entry && learnRecord(normalize(entry.word));
          if (existing) return send(200,{text:existing.resultText,sourceLanguage:'English',card:entry.card,id:existing.id,isSaved:existing.isSaved});
        }
        inFlight.add(payload.operationID);
        let result;
        try { result = await callProvider(endpoint,payload,context,directory); }
        finally { inFlight.delete(payload.operationID); }
        if (endpoint === '/api/weave') {
          put('passage', result.key, {key:result.key, detail:result.detail, raw:result.passage});
          put('summary', result.key, result.summary);
          addOp({operationID:payload.operationID,path:endpoint,body:Buffer.from('{}').toString('base64'),passageKey:result.key,passageData:Buffer.from(JSON.stringify(result.passage)).toString('base64'),passageDetail:result.detail,passageSummary:result.summary}, fingerprint, {key:result.key});
          return send(200,{key:result.key});
        }
        if (endpoint === '/api/translate') {
          const now = new Date().toISOString();
          const record = {id:crypto.randomUUID().toUpperCase(),timestamp:now,updatedAt:now,openedAt:now,mode:payload.mode==='learn'?'learn':'translate',sourceText:payload.text,resultText:result.text,sourceLanguage:result.sourceLanguage,targetLanguage:payload.target||'Vietnamese',isSaved:false,interval:0,ease:2.5,repetitions:0,lapses:0};
          const history = {id:record.id,source:record.sourceText,result:record.resultText,mode:record.mode,target:record.targetLanguage,isSaved:false,date:new Date().toLocaleString('en-US')};
          const card = {id:record.id,term:record.sourceText,back:record.resultText};
          put('record', record.id, record); put('history', record.id, history); put('card', record.id, card);
          const reply = {...result,id:record.id,isSaved:false};
          addOp({operationID:payload.operationID,path:endpoint,body:Buffer.from('{}').toString('base64'),resultRecord:record,newHistory:history,newCard:card}, fingerprint, reply);
          return send(200,reply);
        }
        return send(200,result);
      }
      const record = data.record.get(payload.id) || (payload.decision === 'learn' && typeof payload.word === 'string' ? learnRecord(normalize(payload.word)) : undefined);
      const operation = {operationID:payload.operationID,path:endpoint,recordID:record?.id,expectedUpdatedAt:record?.updatedAt,expectedRecord:clone(record)};
      if (payload.decision === 'learn') payload.createdID = crypto.randomUUID().toUpperCase();
      operation.body = Buffer.from(JSON.stringify(payload)).toString('base64');
      if (endpoint === '/api/passage') {
        const passage = data.passage.get(payload.key);
        if (passage?.raw) operation.expectedPassageData = Buffer.from(JSON.stringify(passage.raw)).toString('base64');
      }
      try { mutate(endpoint,payload); } catch (error) { dirty.clear(); throw error; }
      if (endpoint === '/api/passage' && payload.action !== 'delete') {
        const passage = data.passage.get(payload.key), summary = data.summary.get(payload.key);
        if (passage?.raw) {
          passage.raw.isDone = passage.detail.isDone;
          passage.raw.count = summary.count;
          operation.passageKey = payload.key;
          operation.passageData = Buffer.from(JSON.stringify(passage.raw)).toString('base64');
          operation.passageDetail = passage.detail;
          operation.passageSummary = summary;
        }
      }
      if (record) operation.resultRecord = clone(data.record.get(record.id));
      if (payload.createdID) {
        const id = payload.resolvedID || payload.createdID;
        operation.resultRecord = clone(data.record.get(id));
        operation.newCard = clone(data.card.get(id));
        operation.newHistory = clone(data.history.get(id));
      }
      addOp(clone(operation), fingerprint);
      return send(200,{ok:true});
    }
    if (endpoint === '/version') return send(200,Buffer.from('companion'),'text/plain');
    if (endpoint === '/api/stats') return send(200,stats());
    if (endpoint === '/api/cards') {
      const all = url.searchParams.get('all') === '1', kind = url.searchParams.get('kind');
      const cards = [];
      for (const item of data.card.values()) {
        const record = data.record.get(item.id);
        if (record?.isSaved && !record.deletedAt && (all || due(record))) cards.push({...item,question:url.searchParams.has('kind')?(item.questions?.[kind]||null):item.question});
      }
      return send(200,cards);
    }
    if (endpoint === '/api/passages') return send(200,summaryOrder());
    if (endpoint === '/api/passage') { const item = data.passage.get(url.searchParams.get('key')); return send(item?200:404,item?.detail || {error:'Not found'}); }
    if (endpoint === '/api/record') {
      const id = url.searchParams.get('id'), item = liveRecord(id) && data.history.get(id);
      return send(item?200:404,item || {error:'Not found'});
    }
    if (endpoint === '/api/history') {
      const query = normalize(url.searchParams.get('q')||''), savedOnly = !!url.searchParams.get('saved');
      const items = [];
      for (const item of historyOrder()) {
        if (!liveRecord(item.id) || (savedOnly && !item.isSaved) || !normalize(item.source+' '+item.result).includes(query)) continue;
        items.push(item);
        if (items.length === 100) break;
      }
      return send(200,items);
    }
    if (endpoint === '/api/newwords') {
      const filter = url.searchParams.get('level') || 'all';
      const saved = new Set();
      for (const item of data.record.values()) if (item.isSaved && !item.deletedAt) saved.add(normalize(item.sourceText));
      const {entries} = vocabIndex();
      const remaining = entries.filter(entry => !known.has(entry.word) && !saved.has(entry.word));
      let queue;
      if (filter === 'known') queue = entries.filter(entry => known.has(entry.word)).sort((a,b) => a.item.word.localeCompare(b.item.word));
      else {
        const matching = remaining.filter(entry => filter === 'all' || entry.item.level === filter);
        queue = [...matching.filter(entry => !skipped.has(entry.word)), ...matching.filter(entry => skipped.has(entry.word))];
      }
      return send(200,{levels:[{id:'all',label:'All Levels',count:remaining.length},...levels.map(id=>({id,label:id==='unranked'?'Unranked':id.toUpperCase(),count:remaining.filter(entry=>entry.item.level===id).length})),{id:'known',label:'Known',count:known.size}],knownCount:known.size,total:queue.length,words:queue.slice(0,40).map(entry=>({...entry.item,level:entry.item.level.toUpperCase()}))});
    }
    if (endpoint === '/api/images') {
      const query = url.searchParams.get('term')||'';
      if (!query.trim() || query.length>200) return send(200,[]);
      const key = normalize(query);
      if (images.has(key)) return send(200,images.get(key));
      try {
        const headers = {'User-Agent':'NTranslate/1.5','Referer':'https://duckduckgo.com/'};
        const page = await fetch('https://duckduckgo.com/?q='+encodeURIComponent(query)+'&iax=images&ia=images',{headers,signal:AbortSignal.timeout(8000)}).then(r=>r.text());
        const token = page.match(/vqd=['"]([^'"]+)['"]/)?.[1];
        if (!token) return send(200,[]);
        const result = await fetch('https://duckduckgo.com/i.js?l=us-en&o=json&q='+encodeURIComponent(query)+'&vqd='+encodeURIComponent(token)+'&f=,,,,,&p=1',{headers,signal:AbortSignal.timeout(8000)}).then(r=>r.json());
        const urls = (result.results||[]).map(item=>item.thumbnail).filter(value=>typeof value==='string'&&value.startsWith('https://')).slice(0,2);
        if (images.size >= 2000) images.delete(images.keys().next().value);
        images.set(key, urls);
        return send(200,urls);
      } catch { return send(200,[]); }
    }
    return send(503,{error:'This feature is not yet available on companion'});
  } catch(error) { send(error.status || 400,{error:error.message}); }
});
const inFlight = new Set();
const images = new Map();
if (process.env.NTRANSLATE_NO_LISTEN !== '1') server.listen(Number(process.env.PORT || 8766),'127.0.0.1');

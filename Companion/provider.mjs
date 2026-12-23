import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

export function dialogue(text) {
  const blocks=text.trim().split(/\n\s*\n/).filter(Boolean);
  let topic='';
  if (/^topic:/i.test(blocks[0]||'') && !blocks[0].includes('\n')) topic=blocks.shift().replace(/^topic:\s*/i,'');
  const lines=block=>(block||'').split('\n').flatMap(line=>{const match=line.match(/^([\p{L}\p{N} ]{1,12}):\s*(.+)$/u);return match?[{speaker:match[1],text:match[2]}]:[];});
  const source=lines(blocks.shift()), translated=blocks.flatMap(lines);
  return {topic,turns:source.length<2?[]:source.map((line,index)=>({speaker:line.speaker,source:line.text,translation:translated[index]?.text||''}))};
}
export async function provider(endpoint,payload,snapshot,directory) {
  const provider=snapshot.provider, config=provider?.config;
  if (!config || !provider.apiKey) throw Object.assign(new Error('Companion AI provider is not configured'),{status:503});
  const target=payload.target||config.targetLang||'Vietnamese';
  const source=payload.source||payload.sourceLang||'English';
  const render=template=>(template||'').replaceAll('{{config.sourceLang}}',source).replaceAll('{{config.targetLang}}',target).replaceAll('{{config.nativeLang}}',config.nativeLang||target).replaceAll('{{sourceText}}',payload.source||'').replaceAll('{{translatedText}}',payload.result||'');
  if(endpoint==='/api/audio') {
    if(typeof payload.text!=='string'||!payload.text.trim()||payload.text.length>10000) throw new Error('Invalid speech text');
    const model=config.speechModels?.[payload.lang||'English']||config.speechFallbackModel;
    const key=crypto.createHash('sha256').update(model+'\n'+payload.text).digest('hex');
    const file=path.join(directory,key+'.audio');
    if(fs.existsSync(file)) return {audio:fs.readFileSync(file)};
    const response=await fetch(provider.speechURL,{method:'POST',headers:{'Authorization':'Bearer '+(provider.speechKey||provider.apiKey),'Content-Type':'application/json'},body:JSON.stringify({model,input:payload.text,speed:1,response_format:'mp3'}),signal:AbortSignal.timeout(120000)});
    if(!response.ok) throw Object.assign(new Error('Speech provider returned '+response.status),{status:502});
    const data=Buffer.from(await response.arrayBuffer());
    if(data.length<32 || (data[0]===123 && data.toString('utf8',0,100).includes('error'))) throw new Error('Invalid speech response');
    fs.writeFileSync(file,data,{mode:0o600});
    return {audio:data};
  }
  let system, user, model=config.model;
  if(endpoint==='/api/translate') {
    if(typeof payload.text!=='string'||!payload.text.trim()||payload.text.length>50000) throw new Error('Invalid translation text');
    const learn=payload.mode==='learn';
    system=render(learn?(payload.text.length<=40&&payload.text.trim().split(/\s+/).length<=2?config.learnPrompt:config.sentenceLearnPrompt):config.systemPrompt);
    model=(learn?config.learnModel:config.translateModel)||model;
    user=payload.text;
  } else if(endpoint==='/api/ask') {
    if(typeof payload.question!=='string'||!payload.question.trim()||payload.question.length>10000) throw new Error('Invalid question');
    system=render(config.qaPrompt);
    user=(payload.history||[]).slice(-20).map(turn=>'Q: '+turn.question+'\nA: '+turn.answer).join('\n\n')+'\n\n'+payload.question;
    model=config.askModel||model;
  } else if(endpoint==='/api/weave') {
    if(!Array.isArray(payload.words)||payload.words.length>100||payload.words.some(word=>typeof word!=='string'||word.length>100)) throw new Error('Invalid words');
    const words=[...new Set(payload.words.map(word=>word.trim()).filter(Boolean))].slice(0,12);
    if(!words.length&&!payload.scenario?.trim()) throw new Error('Add words or a scenario');
    const template=render(config.weavePrompt).replaceAll('{{words}}',words.join(', ')||'(no fixed list)');
    system=template+(payload.scenario?'\nScenario: '+payload.scenario:'');
    user=words.join(', ')||payload.scenario;
  } else if(endpoint==='/api/ocr') {
    if(typeof payload.image!=='string'||payload.image.length>8*1024*1024||!/^[A-Za-z0-9+/=]+$/.test(payload.image)) throw new Error('Invalid image');
    system='Read all visible text in this image. Preserve line order. Return only extracted text.';
    user=[{type:'text',text:'Extract text.'},{type:'image_url',image_url:{url:'data:image/jpeg;base64,'+payload.image}}];
  } else return null;
  const response=await fetch(provider.chatURL,{method:'POST',headers:{'Authorization':'Bearer '+provider.apiKey,'Content-Type':'application/json'},body:JSON.stringify({model,messages:[{role:'system',content:system},{role:'user',content:user}],stream:false}),signal:AbortSignal.timeout(120000)});
  if(!response.ok) throw Object.assign(new Error('AI provider returned '+response.status),{status:502});
  const text=(await response.json()).choices?.[0]?.message?.content;
  if(typeof text!=='string'||!text.trim()) throw Object.assign(new Error('Empty AI response'),{status:502});
  if(endpoint==='/api/translate') return {text,sourceLanguage:source};
  if(endpoint==='/api/ask'||endpoint==='/api/ocr') return {text};
  const words=[...new Set(payload.words.map(word=>word.trim()).filter(Boolean))].slice(0,12);
  const key=crypto.createHash('sha256').update(payload.operationID).digest('hex');
  const parsed=dialogue(text);
  const passage={words,text,promptVersion:'companion-1',generatedAt:Date.now()/1000-978307200,scenario:payload.scenario,count:0,isDone:false};
  const detail={title:parsed.topic||words.join(', '),turns:parsed.turns,text,words,scenario:payload.scenario,isDone:false};
  return {key,passage,detail,summary:{key,title:detail.title,subtitle:words.length+' words',count:0,isDone:false}};
}

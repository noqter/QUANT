'use strict';
const assert=require('node:assert/strict'),http=require('node:https'),rl=require('node:readline'),{spawn}=require('node:child_process');
async function exercise(cfg,mode){
  const child=spawn(process.execPath,['-e',cfg.script],{windowsHide:true,stdio:['pipe','pipe','inherit']});
  const iter=rl.createInterface({input:child.stdout})[Symbol.asyncIterator]();
  const next=async()=>JSON.parse((await iter.next()).value);
  const write=o=>child.stdin.write(JSON.stringify(o)+'\n');
  try{
    write({...cfg,script:null,mode});
    const {url,obs}=await next(),origin=new URL(url).origin;
    let api=url,revision,opened=()=>{};
    const get=(op,data='',status=200,id='c'.repeat(32),source=origin,headers={})=>new Promise((resolve,reject)=>{
      const req=http.request(op?api+op:url,{method:op&&op!=='free'?'POST':'GET',headers:{Origin:source,'X-QUANT':id,...headers},ca:cfg.cert},r=>{
        revision=r.headers['x-revision'];opened();
        const parts=[];r.on('data',x=>parts.push(x));r.on('end',()=>{if(r.statusCode!==status)reject(Error(op+' '+r.statusCode));else resolve(Buffer.concat(parts))});
      });req.on('error',reject);
      if(typeof data==='function')data(req);else req.end(data);
    });
    const page=(await get('')).toString();
    assert(page.includes("mode='"+mode+"'"));
    const route=page.match(/const api='([^']+)'/)[1];
    if(cfg.bookmark){
      assert.equal(new URL(url).pathname,'/open/'+cfg.bookmark+'/');
      assert.equal(new URL(url).port,'47658');
      assert.notEqual(route,cfg.previous);
      await get('pair','',404);
      if(cfg.previous){api=origin+cfg.previous;await get('pair','',404)}
      cfg.previous=route;
    }
    const free=status=>{const now=api;api=url;return get('free','',status).finally(()=>{api=now})};
    api=origin+route;
    new Function(page.split('<script>')[1].split('</script>')[0]);
    await get('get','',403);
    await get('pair','',403,'c'.repeat(32),'https://example.invalid');
    if(cfg.bookmark)await free(200);
    const code=(await get('pair')).toString();
    if(cfg.bookmark)await free(409);
    assert.equal((await next()).pair,code);
    await get('put','',403);
    if(mode==='wificam')await get('video','',403);
    await get('pair','',409,'d'.repeat(32));
    write({allow:'bad'});
    assert.equal((await get('pair')).toString(),code);
    // The relay answers in order, so it has read everything that was written before. A slow computer needs its time.
    const read=async()=>{write({allow:code});assert((await next()).ready)};
    await read();
    assert.equal((await get('pair')).toString(),'ok');
    await get('get','',409,'b'.repeat(32));
    if(mode==='deck'){
      await get('video','',404);
      write({deck:{page:0,title:'Test',keys:[{name:'Clip',icon:'C'}]}});
      await read();
      assert.equal(JSON.parse(await get('get')).title,'Test');
      await get('put','{"page":1,"slot":0}',400);
      await get('put','{"page":0,"slot":-1}',400);
      await get('put','{"page":0,"slot":0,"ignored":"no"}');
      assert.deepEqual((await next()).deck,{page:0,slot:0});
      await get('get');
      const held=get('get','',200,undefined,undefined,{'X-Revision':revision});
      await new Promise(r=>setTimeout(r,60));write({deck:{page:0,title:'Next',keys:[]}});
      assert.equal(JSON.parse(await held).title,'Next');
    }else if(mode==='portal'){
      const path=(await get('get')).toString();
      assert(path.startsWith(route+'p/'));
      const call=(op,body,status=200,source=origin)=>new Promise((resolve,reject)=>{
        const req=http.request(origin+path+op,{method:body?'POST':'GET',headers:{Origin:source,'X-QUANT':'1'},ca:cfg.cert},r=>{
          const parts=[];r.on('data',x=>parts.push(x));r.on('end',()=>r.statusCode===status?resolve(Buffer.concat(parts).toString()):reject(Error(op+' '+r.statusCode)));
        });req.on('error',reject);req.end(body);
      });
      assert.match(await call(''),/copyNote/);
      const list=JSON.parse(await call('files'));
      assert.equal(list.portal,'Here');
      assert.equal(list.files[0].name,'from.txt');
      assert.equal(await call('file/0'),'from PC');
      await call('note','to PC');
      await call('upload/phone.txt','hello',403,'https://example.invalid');
      await call('upload/phone.txt','hello',201);
      await call('other',null,404);
    }else if(mode==='clipboard'){
      await get('put','žluť');assert.equal((await next()).copy,'žluť');
      write({text:'PC to phone'});await read();
      assert.equal((await get('get')).toString(),'PC to phone');
      await get('get','',204,undefined,undefined,{'X-Revision':revision});
    }else if(mode==='touchpad'){
      await get('put','{"k":"move","x":10}');assert.equal((await next()).input.x,10);
      await get('get','',404);
    }else if(mode==='speaker'){
      await get('put','',404);write({sound:'eHl6'});await read();await get('get','',404);
      const open=new Promise(r=>opened=r),heard=get('listen');await open;
      for(const sound of ['YWJj','ZGVm'])write({sound});
      await read();
      const second=get('listen');assert.equal((await heard).toString(),'abcdef');
      second.catch(()=>{});
    }else if(mode==='second'){
      await get('put','',404);write({frame:'YWJj',size:1440});await read();
      assert.equal((await get('get')).toString(),'abc');
      const again=get('get','',204,undefined,undefined,{'X-Revision':revision}),pace=await next();
      assert(pace.size===1440&&pace.took>=0&&pace.took<5000);await again;
    }else if(mode==='wificam'){
      const jpg=Buffer.from(cfg.jpeg,'base64');
      await cameraVideo(get,next,write,read,obs,jpg);
      await get('put',jpg);assert.equal((await next()).jpeg,cfg.jpeg);
      assert.equal((await fetch(obs)).status,200);
      assert.deepEqual(Buffer.from(await (await fetch(obs+'/frame')).arrayBuffer()),jpg);
      const feed=await fetch(obs+'/stream');
      assert.match(feed.headers.get('content-type'),/multipart\/x-mixed-replace/);
      const consume=(async()=>{
        const reader=feed.body.getReader();let all=Buffer.alloc(0);
        while(true){
          const {value,done}=await reader.read();if(done)break;
          all=Buffer.concat([all,value]);
        }
        return all.toString('latin1').split('--quantframe').length-1
      })();
      for(let i=0;i<30;i++)await get('put',jpg);
      await get('clear');assert.equal(await consume,30);assert.equal((await fetch(obs+'/frame')).status,204);
    }else{
      await get('put',Buffer.from([1,0,2,0]));assert.equal((await next()).pcm,'AQACAA==');
    }
    await get('bye');
  }finally{if(child.exitCode===null&&child.signalCode===null){const exit=require('node:events').once(child,'exit');child.kill();await exit}}
}
// Stand in for the native decoder. The relay must wait for its response and
// publish the JPEG to OBS without sending it back down the decoder pipe.
async function cameraVideo(get,next,write,read,obs,jpg){
  const key=Buffer.from('0000000167420000000168ce0000016588','hex');
  const delta=Buffer.from('000001419a','hex');
  const post=(op,seq,data,status=200,headers={})=>
    get(op,data,status,undefined,undefined,{'X-Sequence':String(seq),...headers});
  const video=(seq,b,status)=>post('video',seq,b,status,{'X-Key':b===key?'1':'0'});
  const recover=(seq,status)=>post('video',seq,key,status,{'X-Key':'1','X-Reset':'1'});
  const sent=async(seq,b,obs=false)=>assert.deepEqual(await next(),{seq,key:b===key,h264:b.toString('base64'),obs});
  const checkFrame=async expected=>{
    const r=await fetch(obs+'/frame');
    assert.equal(r.status,expected?200:204);
    if(expected)assert.deepEqual(Buffer.from(await r.arrayBuffer()),expected);
  };
  const jpeg=jpg.toString('base64');
  await get('video',key,400,undefined,undefined,{'X-Key':'1'});
  await post('video',1,key,400);
  await post('video','1e2',key,400,{'X-Key':'1'});
  await video(0,key,400);
  await video(1,jpg,400);
  await video(1,Buffer.alloc(640001),413);

  const first=[video(3,delta),video(2,delta),video(1,key)];
  await sent(1,key);await sent(2,delta);await sent(3,delta);
  await video(3,delta,409);
  await post('video',4,delta,400,{'X-Key':'0','X-Reset':'1'});
  await checkFrame(null);
  for(const decoded of [1,2,3])write({decoded,ok:true});
  await Promise.all(first);
  const status=async()=>{
    const r=await fetch(obs+'/status');
    assert.equal(r.status,200);
    return r.headers.get('X-Generation');
  };
  const generation=await status();
  const pair=Promise.all([checkFrame(jpg),checkFrame(jpg)]);
  assert.deepEqual(await next(),{snapshot:true});
  write({snapshot:3,jpeg});await pair;
  await checkFrame(jpg);await read();

  const feed=await fetch(obs+'/stream');
  const stopped=video(4,delta,409);await sent(4,delta,true);
  await post('clear',5);await stopped;assert((await next()).clear);
  assert.equal((await feed.arrayBuffer()).byteLength,0);
  write({decoded:4,jpeg});await read();
  await video(4,key,409);
  await post('put',4,jpg);await checkFrame(null);

  const switched=video(6,key,409);await sent(6,key);
  await post('put',7,jpg);await switched;
  assert.deepEqual(await next(),{jpeg,fps:0,kbps:0});
  const other=Buffer.concat([jpg,Buffer.from([1])]).toString('base64');
  write({decoded:6,jpeg:other});await read();await checkFrame(jpg);
  assert.notEqual(await status(),generation);

  // A new keyframe can restart after lost requests. A delta cannot.
  const stream=await fetch(obs+'/stream');
  const previous=video(8,key,409);await sent(8,key,true);
  const restart=video(10,key);await sent(10,key,true);
  await previous;write({decoded:8,jpeg:other});await read();await checkFrame(jpg);
  write({decoded:10,jpeg});await restart;
  const rejected=video(11,delta,415);await sent(11,delta,true);
  write({decoded:11});await rejected;
  await video(12,delta,409);
  const timeout=video(13,key,504);await sent(13,key,true);await timeout;
  write({decoded:13,jpeg:other});await read();await checkFrame(jpg);
  await post('clear',14);assert((await next()).clear);
  assert(Buffer.from(await stream.arrayBuffer()).includes(jpg));

  // An old keyframe waiting for a gap must not outlive a stop.
  const queued=video(16,key,409);
  await post('clear',17);await queued;assert((await next()).clear);

  const preview=async seq=>{
    const request=video(seq,key);await sent(seq,key);
    write({decoded:seq,ok:true});await request;
  };
  await preview(18);
  const late=checkFrame(null);assert((await next()).snapshot);
  await post('clear',19);assert((await next()).clear);await late;
  await preview(20);
  const fresh=checkFrame(jpg);assert((await next()).snapshot);
  write({snapshot:18,jpeg:other});write({snapshot:20,jpeg});await fresh;
  await preview(21);
  const missing=checkFrame(null);assert((await next()).snapshot);
  write({snapshot:0});await missing;
  const cancelled=checkFrame(null);assert((await next()).snapshot);
  await post('put',22,jpg);await cancelled;assert.equal((await next()).jpeg,jpeg);
  write({snapshot:21,jpeg:other});await read();await checkFrame(jpg);
  await post('clear',23);assert((await next()).clear);

  // Even a full decoder queue must admit an explicit recovery keyframe.
  const blocked=[24,25,26,27,28].map(seq=>video(seq,seq===24?key:delta,409));
  await sent(24,key);
  for(const seq of [25,26,27,28])await sent(seq,delta);
  await video(29,delta,429);
  const recovered=recover(30);await sent(30,key);await Promise.all(blocked);
  write({decoded:24});write({decoded:28,ok:true});
  await post('clear',29);await post('clear',30);await read();
  write({decoded:30,ok:true});await recovered;
  await status();

  // A partial POST from the old encoder must not stall the next one.
  let finish;
  const slow=post('video',31,req=>{
    req.write(delta.subarray(0,3));
    finish=()=>req.end(delta.subarray(3));
  },409,{'X-Key':'0'});
  const ahead=video(34,delta),freshKey=recover(33);
  await sent(33,key);await sent(34,delta);
  finish();await slow;
  write({decoded:33,ok:true});write({decoded:34,ok:true});
  await Promise.all([freshKey,ahead]);
  await recover(32,409);
  await post('clear',35);assert((await next()).clear);
  await recover(35,409);await checkFrame(null);

  // JPEG bursts may arrive within 30 ms. Only known reasons reach the Mac.
  for(const reason of ['unavailable','probe','frame','encode','format','decode','upload','timeout','size']){
    await get('put',jpg,200,undefined,undefined,{'X-Fallback':reason});
    assert.equal((await next()).fallback,reason);
  }
  await get('put',jpg,200,undefined,undefined,{'X-Fallback':'unknown'});
  assert.equal((await next()).fallback,undefined);
  await new Promise(resolve=>setTimeout(resolve,2050));
  await get('put',jpg);assert.deepEqual(await next(),{jpeg,fps:0,kbps:0});
  await get('clear');assert((await next()).clear);
}
// The camera of the phone on a Wi-Fi that carries `speed` kB per second. Gives the pictures and the level of each second.
function film(Pace,speed,seconds){
  const pace=new Pace,sent=[],out=[];let free=0,shown=0;
  for(let now=0;now<seconds*1000;now+=16.7){
    const kb=speed(now/1000)/1000;
    while(sent[0]<=now)sent.shift();
    if(pace.take(now,sent.length>=3)){
      const [size,quality]=pace.steps[pace.level];
      free=Math.max(free,now)+90*size*size*(quality/.73)**1.4/kb;sent.push(free+10);shown++
    }
    if(Math.floor((now+16.7)/1000)>out.length){out.push([shown,pace.level]);shown=0}
  }
  return out
}
function cameraPace(html){
  const Pace=new Function(html.match(/class Pace\{[\s\S]*?\n\}/)[0]+';return Pace')();
  assert(film(Pace,()=>5000,20).every(([n,level])=>n>=29&&level===0));
  // 4 Mbit/s carries five of the best pictures in a second.
  const slow=film(Pace,()=>500,60).slice(4);
  assert(slow.every(([n])=>n>=20)&&slow.filter(([n])=>n>=28).length>slow.length*.85,JSON.stringify(slow));
  // The detail comes back with the Wi-Fi.
  assert.equal(film(Pace,s=>s<10?500:5000,60).at(-1)[1],0);
}
async function run(){
  const cfg=JSON.parse(require('node:fs').readFileSync(0,'utf8'));
  cameraPace(cfg.html);
  for(const mode of ['clipboard','touchpad','second','wificam','wifimic','speaker','deck','portal'])await exercise(cfg,mode);
  cfg.bookmark='a'.repeat(32);
  await exercise(cfg,'clipboard');
  await exercise(cfg,'second');
}
const timeout=setTimeout(()=>process.exit(2),60000);
run().then(()=>clearTimeout(timeout)).catch(e=>{console.error(e);process.exit(1)});


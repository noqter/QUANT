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
      });req.on('error',reject);req.end(data);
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
    await get('pair','',409,'d'.repeat(32));
    write({allow:'bad'});
    assert.equal((await get('pair')).toString(),code);
    // The relay answers in order, so it has read everything that was written before. A slow computer needs its time.
    const read=async()=>{write({allow:code});assert((await next()).ready)};
    await read();
    assert.equal((await get('pair')).toString(),'ok');
    await get('get','',409,'b'.repeat(32));
    if(mode==='deck'){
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
      await get('put','',404);write({frame:'YWJj'});await read();
      assert.equal((await get('get')).toString(),'abc');
      await get('get','',204,undefined,undefined,{'X-Revision':revision});
    }else if(mode==='wificam'){
      const jpg=Buffer.from(cfg.jpeg,'base64');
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
async function run(){
  const cfg=JSON.parse(require('node:fs').readFileSync(0,'utf8'));
  for(const mode of ['clipboard','touchpad','second','wificam','wifimic','speaker','deck','portal'])await exercise(cfg,mode);
  cfg.bookmark='a'.repeat(32);
  await exercise(cfg,'clipboard');
  await exercise(cfg,'second');
}
const timeout=setTimeout(()=>process.exit(2),60000);
run().then(()=>clearTimeout(timeout)).catch(e=>{console.error(e);process.exit(1)});


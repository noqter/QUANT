'use strict';
const test = require('node:test'), assert = require('node:assert/strict');
const fs = require('node:fs'), path = require('node:path'), vm = require('node:vm');
const read = file => fs.readFileSync(path.join(__dirname, file), 'utf8');
const source = read('camera.js');
const html = read('mobile.html');
const page = html.split('<script>')[1].split('</script>')[0]
  .replace('/*__CAMERA__*/', () => source).replace('__MODE__','wificam').replace('__API__','/');
const start = [0,0,0,1], sps = [0x67,66,192,40,9], pps = [0x68,51,18,25];
const idr = [0x65,128,42], delta = [0x41,128,41];
const keyBytes = new Uint8Array([...start,...sps,...start,...pps,...start,...idr]);
const deltaBytes = new Uint8Array([...start,...delta]);
const avcc = n => new Uint8Array([1,66,192,40,251+n,225,0,sps.length,...sps,1,0,pps.length,...pps]);
const length = (n,b) => [...new Array(n-1).fill(0),b.length,...b];

test('Safari AVCC length fields, cached SPS/PPS, malformed input and size bound', () => {
  const factory = vm.runInNewContext(source + '\nmakeAVCNormalizer', {Uint8Array});
  for (const n of [1,2,4]) {
    const normalize = factory();
    const meta = {decoderConfig:{description:avcc(n)}};
    assert.deepEqual(normalize(new Uint8Array(length(n,idr)),true,meta),keyBytes);
    assert.deepEqual(normalize(new Uint8Array(length(n,delta)),false),deltaBytes);
    assert.deepEqual(normalize(new Uint8Array([...length(n,sps),...length(n,pps),...length(n,idr)]),true),keyBytes);
    assert.throws(() => normalize(new Uint8Array(n),false));
    assert.throws(() => normalize(new Uint8Array(length(n,idr).slice(0,-1)),true));
  }
  for (const description of [avcc(3),avcc(4).slice(0,-1),new Uint8Array(0)])
    assert.throws(() => factory()(keyBytes,true,{decoderConfig:{description}}));
  const tooBig = new Uint8Array(640000);
  new DataView(tooBig.buffer).setUint32(0,tooBig.length-4);
  assert.throws(() => factory()(tooBig,true,{decoderConfig:{description:avcc(4)}}));
});

// Run the actual inline page with a deterministic clock, synthetic frames and
// an in-memory HTTPS endpoint. No camera, browser or network access required.
const settle = () => new Promise(resolve => setImmediate(resolve));
async function phone(opt = {}) {
  let now = 0, raf, nextID = 0, settings = opt.settings;
  const timers = new Map(), posts = [], configs = [], captures = [], elements = {};
  const el = id => elements[id] ??= {style:{},removeAttribute(){},classList:{toggle(){}}};
  const buttons = Array.from(html.matchAll(/data-size="(\d+)"/g), ([,size]) => ({...el(size),dataset:{size}}));
  const camera = Object.assign(el('camera'), {
    videoWidth:opt.width || 1920, videoHeight:opt.height || 1080, readyState:4,
    async play(){this.paused=false;if(opt.holdPlay)await new Promise(resolve=>{opt.resume=resolve;});},
    requestVideoFrameCallback:opt.callbacks ? fn=>{opt.fresh=fn;return 1;} : opt.silent ? () => 1 : undefined
  });
  const canvas = () => ({
    getContext:()=>({drawImage(){opt.painted=true;},
      getImageData:opt.staticScene ? ()=>({data:new Uint8Array(4)}) : undefined}),
    toBlob(done){if(opt.holdJpeg)opt.finish=done;else done({size:50000});}
  });
  class Encoder {
    static async isConfigSupported(config) {
      if(opt.holdProbe)await new Promise(resolve=>{opt.finish=resolve;});
      return {supported:!opt.unsupported && !(opt.realtimeOnly && config.latencyMode==='quality')};
    }
    constructor(callbacks) {this.callbacks=callbacks;this.encodeQueueSize=0;}
    configure(c) {
      if(opt.rejectReconfigure && this.config)throw Error('Rate change refused');
      configs.push(c);this.config=c;
    }
    close() {this.state='closed';}
    encode(frame,{keyFrame}) {
      if(opt.rejectDirect && frame.direct)throw Error();
      const data = opt.bytes || (keyFrame ? keyBytes : deltaBytes);
      if(opt.skip || (this.config.latencyMode==='quality' && opt.bufferQuality))return;
      const output = () => this.callbacks.output({timestamp:frame.timestamp,type:keyFrame?'key':'delta',byteLength:data.length,copyTo:b=>b.set(data)});
      if(opt.buffer)opt.buffer.push(output);else if(opt.holdFrame)opt.finish=output;else output();
    }
  }
  const doc = {documentElement:{lang:opt.language || 'en'},getElementById:el,createElement:canvas,
    querySelectorAll:sel=>sel.includes('data-size')?buttons:[]};
  const env = {
    crypto:require('node:crypto').webcrypto, Uint8Array, AbortController, document:doc, addEventListener(){}, location:{pathname:'/open/test/'},
    localStorage:{getItem:k=>k==='quant-camera'?JSON.stringify(settings):null,setItem(k,v){if(k==='quant-camera')settings=JSON.parse(v);}},
    performance:{now:()=>now}, setInterval(){},
    setTimeout(fn,delay){timers.set(++nextID,{at:now+delay,fn});return nextID;},
    clearTimeout:id=>timers.delete(id),
    requestAnimationFrame(fn){raf=fn;return ++nextID;},cancelAnimationFrame(){raf=null;},
    navigator:{mediaDevices:{async getUserMedia({video}){
      if(opt.denyCapture)throw Error('Permission denied');
      const track={readyState:'live',muted:false,stop(){this.readyState='ended';}};
      captures.push(video);return {getTracks:()=>[track],getVideoTracks:()=>[track]};
    }}},
    VideoEncoder:opt.noAPI?undefined:Encoder,
    VideoFrame:class {
      constructor(input,{timestamp}){this.timestamp=timestamp;this.direct=input===camera;this.codedWidth=camera.videoWidth;this.codedHeight=camera.videoHeight;}
      close(){}
    },
    async fetch(url,options){
      if(url==='/pair')return {ok:true,text:async()=>'ok'};
      const post={url,...options};posts.push(post);
      if((url==='/video' && opt.holdUpload) || (url==='/put' && opt.holdJPEGUpload))await new Promise(resolve=>{post.ack=resolve;});
      const status = url==='/video' ? (opt.status || 200) : 200;
      return {ok:status===200,status};
    }
  };
  vm.runInNewContext(page,env);
  await settle();
  const click = async id => { (buttons.find(b=>b.dataset.size===id) || el(id)).onclick();await settle(); };
  await click('run');
  async function tick(ms=34) {
    now+=ms;
    for(const [id,{at,fn}] of timers)if(at<=now){timers.delete(id);fn();}
    if(opt.callbacks)opt.fresh?.();
    if(!opt.rafPaused)raf?.();
    await settle();
  }
  async function run(n){for(let i=0;i<n;i++)await tick();}
  return {posts,configs,camera,captures,click,tick,run,status:()=>el('status').textContent,settings:()=>settings};
}

test('Auto requests Full HD and sends raw Annex B with a single shared session sequence', async()=>{
  const p = await phone();
  await p.run(31);
  assert.equal(p.captures[0].width.ideal,1920);
  assert.deepEqual(p.posts[0].body,keyBytes);
  assert.deepEqual(p.posts[1].body,deltaBytes);
  assert.equal(p.posts[0].headers['X-Key'],'1');
  assert.equal(p.posts[1].headers['X-Key'],'0');
  assert.match(p.status(),/H\.264 · 1280 × 720 · 29 FPS · .* Mbit\/s/);
  assert(Math.abs(p.configs[0].bitrate - 2400000)<10000);
  await p.run(44);
  assert.equal(p.configs.at(-1).width,1920);
  await p.click('run');await p.click('run');await p.tick();
  assert.equal(p.posts.at(-2).url,'/clear');
  assert.equal(p.posts.at(-1).headers['X-Key'],'1');
  p.posts.forEach(({method,headers},i)=>{
    assert.equal(method,'POST');
    assert.match(headers['X-QUANT'],/^[0-9a-f]{32}$/);
    assert.equal(headers['X-QUANT'],p.posts[0].headers['X-QUANT']);
    assert.equal(headers['X-Sequence'],String(i+1));
  });
});

test('Portrait rotation, no upscaling, area limit, front camera and remembered choices',async()=>{
  const p=await phone({settings:{resolution:1920,front:true},width:1080,height:1920,rejectDirect:true});
  await p.run(3);
  assert.equal(p.captures[0].facingMode,'user');
  assert.deepEqual([p.configs.at(-1).width,p.configs.at(-1).height],[1080,1920]);
  assert.equal(p.posts[0].headers['X-Key'],'1');
  p.camera.videoWidth=2048;p.camera.videoHeight=1536;await p.run(2);
  const c=p.configs.at(-1);
  assert(c.width*c.height<=2073600 && c.width%2===0 && c.height%2===0);
  assert.equal(p.posts.at(-1).headers['X-Key'],'1');
  await p.click('960');await p.click('flip');
  assert.deepEqual(p.settings(),{resolution:960,front:false});
  assert.equal(p.configs.at(-1).width,960);
  p.camera.videoWidth=320;p.camera.videoHeight=240;await p.run(2);
  assert.equal(p.configs.at(-1).width,320);
});

test('Five overlapping requests, missed inputs consume no sequence, lower bitrate before dimensions, recover',async()=>{
  const opt={holdUpload:true,settings:{resolution:1920}},p=await phone(opt);
  await p.run(18);
  assert.equal(p.posts.length,5);
  p.posts[0].ack();await settle();await p.run(2);
  assert.equal(p.posts.length,6);
  assert.equal(p.posts[5].headers['X-Sequence'],'6');
  assert(p.configs[1].bitrate<p.configs[0].bitrate);
  assert.equal(p.configs[1].width,p.configs[0].width);
  for(let i=0;i<3;i++){
    p.posts.slice(-5).forEach(post=>post.ack());
    await settle();await p.run(17);
  }
  opt.holdUpload=false;
  p.posts.slice(-5).forEach(post=>post.ack());await settle();await p.run(2);
  assert(p.configs.at(-1).width<1920);
  await p.run(510);
  assert.equal(p.configs.at(-1).bitrate,p.configs[0].bitrate);
});

test('JPEG takes over on unsupported API/profile, bad output, decoder refusal or timeout',async()=>{
  for(const opt of [{noAPI:true},{unsupported:true},{bytes:deltaBytes},{bytes:new Uint8Array(640001)},
                    {status:502},{status:415},{status:504},{status:429},{holdFrame:true},{holdUpload:true},{holdProbe:true}]){
    const p=await phone(opt);await p.run(opt.holdFrame || opt.holdUpload ? 111 : 80);
    assert.equal(p.posts.at(-1).url,'/put');
    assert.ok(p.posts.at(-1).headers['X-Fallback']);
    assert.match(p.status(),/JPEG · (1280 × 720|1024 × 576|844 × 474) · .* FPS · .* Mbit\/s\n.*H\.264/);
    if([415,502].includes(opt.status))assert.match(p.status(),/Mac rejected H\.264/);
    if(opt.status===504 || opt.holdFrame || opt.holdUpload || opt.holdProbe)assert.match(p.status(),/timed out/);
    const count=p.posts.length;
    opt.finish?.();p.posts[0].ack?.();await settle();
    assert.equal(p.posts.length,count);
    p.posts.forEach(({headers},i)=>assert.equal(headers['X-Sequence'],String(i+1)));
    if(opt.holdUpload)assert(p.posts[0].signal.aborted);
  }
});

test('Safari refresh path, stale frame callbacks, stopped uploads and late JPEG',async()=>{
  const opt={silent:true,holdFrame:true},p=await phone(opt);
  await p.run(7);const late=opt.finish;
  opt.holdFrame=false;opt.holdUpload=true;await p.click('flip');
  late();await p.run(9);
  assert.equal(p.posts.length,6);
  await p.click('run');
  for(const post of p.posts.slice(1,6)){assert(post.signal.aborted);post.ack();}
  await p.tick(2000);
  assert.deepEqual(p.posts.map(post=>post.url),['/clear','/video','/video','/video','/video','/video','/clear']);
  const jpg={noAPI:true,holdJpeg:true,language:'cs'},j=await phone(jpg);
  assert.match(j.status(),/Telefon nepodporuje/);
  await j.click('run');jpg.finish({size:1000});await j.tick();
  assert.deepEqual(j.posts.map(post=>post.url),['/clear']);
});

test('A failed flip clears the last frame and leaves the camera ready to retry',async()=>{
  const opt={holdUpload:true},p=await phone(opt);
  await p.tick();
  opt.denyCapture=true;await p.click('flip');
  assert.match(p.status(),/Permission denied/);
  assert(p.posts[0].signal.aborted);
  assert.equal(p.posts.at(-1).url,'/clear');
  p.posts[0].ack();await p.tick(3000);
  assert.equal(p.posts.length,2);
  opt.holdUpload=opt.denyCapture=false;
  await p.click('run');await p.tick();
  assert.equal(p.posts.at(-1).headers['X-Sequence'],'3');
  assert.equal(p.posts.at(-1).headers['X-Key'],'1');
});

test('Camera interruption cancels uploads, clears once and permits a manual restart',async()=>{
  for(const event of ['ended','mute','pause']){
    const opt={holdUpload:true},p=await phone(opt);
    await p.tick();
    const track=p.camera.srcObject.getVideoTracks()[0];
    if(event==='ended'){track.readyState='ended';track.onended();}
    if(event==='mute'){track.muted=true;track.onmute();}
    if(event==='pause'){p.camera.paused=true;p.camera.onpause();}
    assert.equal(p.camera.srcObject,null);
    assert.equal(track.readyState,'ended');
    assert(p.posts[0].signal.aborted);
    assert.match(p.status(),/Tap Start/);
    track.onended();p.posts[0].ack();await p.tick(3000);
    assert.deepEqual(p.posts.map(post=>post.url),['/video','/clear']);
    opt.holdUpload=false;await p.click('run');
    track.onended();track.onmute();await p.tick();
    assert.equal(p.posts.at(-1).headers['X-Sequence'],'3');
    assert.equal(p.posts.at(-1).headers['X-Key'],'1');
  }
});

test('Interrupted startup and paused video cannot upload a delayed frame',async()=>{
  const opt={holdPlay:true},p=await phone(opt);
  p.camera.srcObject.getVideoTracks()[0].onended();
  opt.holdPlay=false;await p.click('run');
  opt.resume();await p.tick();
  assert.deepEqual(p.posts.map(post=>post.url),['/clear','/video']);
  for(const delayed of [{holdFrame:true},{noAPI:true,holdJpeg:true}]){
    const q=await phone(delayed);
    await q.tick();q.camera.paused=true;
    delayed.finish({size:50000});await q.tick();
    assert.deepEqual(q.posts.map(post=>post.url),['/clear']);
  }
});

test('Real video timestamps survive jitter and missing WebKit encoder outputs',async()=>{
  const opt={callbacks:true},p=await phone(opt);
  await p.run(5);
  assert.equal(p.configs[0].latencyMode,'quality');
  for(let i=0;i<20;i++){
    opt.skip=i===4||i===5;
    await p.tick(i%2?16:50);
  }
  assert.equal(p.posts.length,22);
  assert.equal(p.configs.length,1);
  p.posts.forEach((post,i)=>{
    assert.equal(post.url,'/video');
    assert.equal(post.headers['X-Sequence'],String(i+1));
  });
});

test('Buffered or unsupported quality profile switches to real-time H.264',async()=>{
  for(const opt of [{realtimeOnly:true},{bufferQuality:true}]){
    const p=await phone(opt);
    await p.run(46);
    assert.equal(p.configs.at(-1).latencyMode,'realtime');
    assert(p.posts.length>=15);
    assert.equal(p.posts[0].headers['X-Key'],'1');
    assert(p.posts.every(x=>x.url==='/video'));
  }
});

test('A lost upload cancels dependents and resumes with a new independent key',async()=>{
  for(const code of [409,415,429,504]){
    const opt={holdUpload:true},p=await phone(opt);
    await p.run(6);
    opt.status=code;
    const batch=p.posts.slice();
    batch[0].ack();await settle();
    assert(batch.every(post=>post.signal.aborted));
    opt.holdUpload=false;opt.status=200;
    await p.run(3);
    const key=p.posts[batch.length];
    assert.equal(key.headers['X-Reset'],'1');
    assert.equal(key.headers['X-Key'],'1');
    assert.equal(p.posts.at(-1).headers['X-Reset'],undefined);
    batch.slice(1).forEach(post=>post.ack());
    await p.run(60);
    assert(p.posts.every(post=>post.url==='/video'));
    assert.match(p.status(),/^H\.264/);
  }
});

test('A sustained outage allows JPEG and a single H.264 reprobe after recovery',async()=>{
  const opt={status:504},p=await phone(opt);
  await p.run(65);
  assert.equal(p.posts.at(-1).headers['X-Fallback'],'upload');
  opt.status=200;await p.run(115);
  const resumed=p.posts.findIndex((post,i)=>i>0&&post.url==='/video'&&p.posts[i-1].url==='/put');
  assert(resumed>0);
  assert.equal(p.posts[resumed].headers['X-Reset'],'1');
  assert.equal(p.posts[resumed].headers['X-Key'],'1');
  assert.match(p.status(),/^H\.264/);
});

test('JPEG recovers from a stalled conversion or network without publishing late data',async()=>{
  const opt={noAPI:true,holdJpeg:true},p=await phone(opt);
  const finish=opt.finish;
  opt.holdJpeg=false;
  await p.run(20);
  assert(p.posts.length);
  const n=p.posts.length;
  finish({size:1000});await settle();
  assert.equal(p.posts.length,n);
  opt.holdJPEGUpload=true;await p.run(10);
  const first=p.posts[n];
  opt.holdJPEGUpload=false;await p.run(42);
  assert(first.signal.aborted);
  assert(p.posts.length>n+4);
  assert(p.posts.every(post=>post.headers['X-Fallback']==='unavailable'));
});

test('A slow large first key bounds startup traffic and cuts the next frame size',async()=>{
  const large=new Uint8Array(71000);
  large.set(keyBytes);
  const opt={holdUpload:true,bytes:large},p=await phone(opt);
  await p.run(10);
  assert.equal(p.posts.length,1);
  opt.holdUpload=false;opt.bytes=null;
  p.posts[0].ack();await settle();await p.run(6);
  assert(p.configs.at(-1).width<1280);
  assert.equal(p.posts[1].headers['X-Key'],'1');
  assert.equal(p.posts[1].headers['X-Sequence'],'2');
  assert(p.posts.every(post=>post.url==='/video'));
});

test('Safari polling sends the first static frame even if configuration consumes a draw',async()=>{
  const p=await phone({staticScene:true,silent:true});
  await p.run(90);
  assert.equal(p.posts.length,1);
  assert.equal(p.posts[0].headers['X-Key'],'1');
});

test('Late real-time output does not consume slots for newer frames',async()=>{
  const buffer=[],p=await phone({buffer,realtimeOnly:true,holdUpload:true});
  await p.run(5);
  assert.equal(buffer.length,4);
  for(const emit of buffer)emit();
  assert.equal(p.posts.length,4);
  assert(p.posts.every(x=>!x.signal.aborted));
  p.posts.forEach(x=>x.ack());
  await settle();
  await p.click('run');
});

test('A delayed start on a fast link keeps Auto in HD and reaches Full HD', async()=>{
  const first=new Uint8Array(30545);
  first.set(keyBytes);
  const opt={callbacks:true,width:1080,height:1920,holdUpload:true,bytes:first};
  const p=await phone(opt);
  await p.run(2);
  assert.equal(p.posts[0].body.byteLength,first.length);
  opt.bytes=null;
  await p.run(8);
  assert.equal(p.posts.length,5);
  opt.holdUpload=false;
  for(const post of p.posts){post.ack();await settle();}
  await p.run(85);
  assert(p.configs.every(c=>c.width>=720));
  assert.equal(p.configs.at(-1).width,1080);
  assert(p.posts.every(post=>post.url==='/video'));
});

test('After sustained congestion Auto recovers from low resolution as the queue drains',async()=>{
  const opt={callbacks:true,holdUpload:true},p=await phone(opt);
  for(let n=0;n<5;n++){
    await p.run(17);
    for(const post of p.posts.slice(-5))post.ack();
    await settle();
  }
  opt.holdUpload=false;
  await p.run(2);
  assert(p.configs.at(-1).width<=720);
  // Include two seconds at the floor before testing higher rates again.
  await p.run(60);
  assert(p.configs.at(-1).width<1280);
  await p.run(85);
  assert(p.configs.at(-1).width>=1280);
  await p.run(120);
  assert.equal(p.configs.at(-1).width,1920);
  assert(p.posts.every(post=>post.url==='/video'));
});

test('A bitrate-only change does not explicitly request another large keyframe',async()=>{
  for (const rejectReconfigure of [false,true]) {
    const opt={holdUpload:true,settings:{resolution:1920},rejectReconfigure},p=await phone(opt);
    await p.run(18);
    assert.equal(p.posts.length,5);
    p.posts[0].ack();await settle();await p.run(2);
    assert.equal(p.posts.length,6);
    assert.equal(p.configs[0].width,p.configs[1].width);
    assert(p.configs[1].bitrate<p.configs[0].bitrate);
    assert.equal(p.posts[5].headers['X-Key'],rejectReconfigure?'1':'0');
    // Reopen only when the encoder refuses to apply the new rate in place.
    assert.equal(p.posts[5].headers['X-Sequence'],'6');
    await p.click('run');
  }
});

test('A large in-flight picture also limits capture after the initial key',async()=>{
  const opt={callbacks:true},p=await phone(opt);
  await p.run(8);
  const initial=p.posts.length;
  assert(initial>3);
  opt.holdUpload=true;
  opt.bytes=new Uint8Array(100*1024);opt.bytes.set(deltaBytes);
  await p.run(5);
  assert.equal(p.posts.length,initial+1);
  opt.bytes=null;opt.holdUpload=false;
  p.posts.at(-1).ack();await settle();await p.tick();
  assert.equal(p.posts.length,initial+2);
  assert.equal(p.posts.at(-1).headers['X-Sequence'],String(initial+2));
  assert.equal(p.posts.at(-1).headers['X-Key'],'0');
});

test('Sparse real video callbacks take over if the animation clock stops',async()=>{
  const opt={callbacks:true},p=await phone(opt);
  await p.run(7);
  opt.callbacks=false;
  await p.tick(150);
  const before=p.posts.length;
  opt.callbacks=true;opt.rafPaused=true;
  for(let i=0;i<8;i++)await p.tick(130);
  assert.equal(p.posts.length,before+8);
  opt.rafPaused=false;
  await p.run(15);
  assert(p.posts.length>=before+20);
  p.posts.forEach((post,i)=>assert.equal(post.headers['X-Sequence'],String(i+1)));
});

test('Periodic refreshes continue with one delayed output and do not pile up',async()=>{
  const opt={buffer:[],callbacks:true,settings:{resolution:1920}},p=await phone(opt);
  for(let i=0;i<270;i++){
    await p.tick();
    if(opt.buffer.length>1)opt.buffer.shift()();
    await settle();
  }
  const keys=p.posts.filter(post=>post.headers['X-Key']==='1');
  assert.equal(p.configs.length,1);
  assert.equal(keys.length,3);
  assert(keys.every((post,i)=>i===0||Number(post.headers['X-Sequence'])-Number(keys[i-1].headers['X-Sequence'])>115));
});

test('Auto waits for headroom before probing Full HD and expires old estimates',async()=>{
  const large=new Uint8Array(68047);
  large.set(keyBytes);
  const opt={callbacks:true,holdUpload:true,bytes:large},p=await phone(opt);
  await p.run(2);
  assert.equal(p.posts.length,1);
  // 68 kB in 150 ms. Enough for 720p, little room for a Full HD burst.
  await p.tick(150);
  opt.holdUpload=false;opt.bytes=null;
  p.posts[0].ack();await settle();
  await p.run(99);
  assert(p.configs.every(c=>c.width===1280));
  // With no new large samples, a recovered link may try the next size.
  await p.run(70);
  assert.equal(p.configs.at(-1).width,1920);
});

test('Slow acknowledgements back off before another large key enters the queue',async()=>{
  const opt={callbacks:true},p=await phone(opt);
  await p.run(85);
  assert.equal(p.configs.at(-1).width,1920);
  const first=p.posts.length;
  opt.holdUpload=true;
  opt.bytes=new Uint8Array(20000);
  opt.bytes.set(deltaBytes);
  await p.run(8);
  assert.equal(p.posts.length,first+5);
  for(let n=0;n<3;n++){
    p.posts[first+n].ack();
    await settle();await p.tick(89);
  }
  assert(p.posts.slice(first).every(post=>post.headers['X-Key']==='0'));
  opt.holdUpload=false;opt.bytes=null;
  p.posts.slice(first+3).forEach(post=>post.ack?.());await settle();
  await p.run(3);
  assert(p.configs.at(-1).width<=960);
  assert(p.posts.slice(first).some(post=>post.headers['X-Key']==='1'));
  assert(p.posts.every(post=>post.url==='/video'));
});

test('A deferred resize on a static scene retries after the previous upload clears',async()=>{
  const opt={staticScene:true,callbacks:true},p=await phone(opt);
  await p.run(6);
  opt.holdUpload=true;
  opt.bytes=new Uint8Array(28000);opt.bytes.set(deltaBytes);
  await p.tick();
  const old=p.posts.length;
  opt.callbacks=false;
  p.camera.videoWidth=1080;p.camera.videoHeight=1920;
  await p.tick(140);
  assert.equal(p.configs.length,1);
  opt.bytes=null;opt.holdUpload=false;
  p.posts.at(-1).ack();await settle();
  await p.run(9);
  assert.equal(p.configs.at(-1).width,720);
  assert.equal(p.configs.at(-1).height,1280);
  assert.equal(p.posts.length,old+1);
  assert.equal(p.posts.at(-1).headers['X-Key'],'1');
});

'use strict';
// A single capability, one phone and an explicit desktop approval per process.
const crypto = require('node:crypto'), https = require('node:https'), http = require('node:http');
const lines = require('node:readline').createInterface({ input: process.stdin });
const send = data => process.stdout.write(JSON.stringify(data) + '\n');
let config, client, code, approved=false, last=Date.now(), frame, text='', obs='', origin='';
const route = '/' + crypto.randomBytes(20).toString('base64url') + '/';
const audio=[];
const speakerStates=new Set(['starting','waiting','silent','playing','interrupted','failed','stopped']);
let speakerSequence=0;
// Diagnostics are optional and scoped to the paired Mac speaker. Only pass
// a fixed status and bounded numbers to the desktop, never browser strings.
function speakerReport(res,body){
  try{
    const {state,peak,bufferMs,seq}=JSON.parse(body.toString());
    if(!speakerStates.has(state)||!Number.isInteger(peak)||peak<0||peak>100||
       !Number.isInteger(bufferMs)||bufferMs<0||bufferMs>1000||
       !Number.isInteger(seq)||seq<1||seq>2147483647)return reply(res,400);
    if(seq>speakerSequence){
      speakerSequence=seq;
      send({speaker:{state,peak,bufferMs,seq}})
    }
    return reply(res,204)
  }catch{return reply(res,400)}
}
const watchers=new Set();
let latest=0,fps=0,lastPreview=-Infinity;
const arrivals=[];
let jpegReason='';
const jpegReasons=new Set(['api','setup','profile','startup','input','encoder','output','bitstream',
  'timeout','stalled','slow','network','decoder','order','transport','extension']);
// Only the Mac opts into binary preview packets. A big-endian length (whose
// first byte is always zero) and one fps byte precede the original JPEG.
// Keep at most one waiting frame when the pipe is busy. OBS runs independently.
let pendingPreview=null;
function writePreview(image){
  if(process.stdout.writableNeedDrain){pendingPreview=image;return}
  const header=Buffer.allocUnsafe(5);
  header.writeUInt32BE(image.length);header[4]=fps;
  process.stdout.write(Buffer.concat([header,image]));
}
process.stdout.on('drain',()=>{
  if(pendingPreview){
    const next=pendingPreview;pendingPreview=null;
    writePreview(next)
  }
});
function countArrival(){
  const now=performance.now();
  arrivals.push(now);
  while(now-arrivals[0]>1500||arrivals.length>180)arrivals.shift();
  const elapsed=now-arrivals[0];
  fps=elapsed>=600?Math.round((arrivals.length-1)*1000/elapsed):0;
}
function publishOBS(image){
  frame=image;
  for(const res of watchers){
    if(res.writableNeedDrain||res.destroyed)continue;
    res.write('--quantframe\r\nContent-Type: image/jpeg\r\nContent-Length: '+image.length+'\r\n\r\n');
    res.write(image);res.write('\r\n');
  }
}
function publish(image){
  if(videoLive||waitingVideo.size)resetVideo();
  publishOBS(image);
  countArrival();
  const now=performance.now();
  if(config.binaryPreview)writePreview(image);
  else if(process.stdout.writableLength<100000&&now-lastPreview>=30){
    send({jpeg:image.toString('base64'),fps});lastPreview=now
  }
}
// The Mac decoder consumes predictive pictures in order. Never discard an
// individual delta frame. Fail back to independent JPEGs if decoding fails.
let videoLive=false,videoFailed=false,videoSession=0;
const waitingVideo=new Map(),snapshots=new Set();
function resetVideo(){
  videoLive=videoFailed=false;
  videoSession=(videoSession+1)>>>0;
  for(const finish of snapshots)finish(null);
  // A new camera can already have an out-of-order delta in flight when
  // the previous camera's delayed clear finally arrives.
  for(const [previous,entry] of waitingVideo)if(previous<=latest)entry.finish(200);
}
function snapshot(res){
  if(snapshots.size>=6)return reply(res,429);
  const timeout=setTimeout(()=>finish(null),900);
  function finish(data){
    if(!snapshots.delete(finish))return;
    clearTimeout(timeout);
    if(!res.destroyed)reply(res,data?200:204,data||'', 'image/jpeg')
  }
  snapshots.add(finish);
  res.once('close',()=>finish(null));
  if(snapshots.size===1)send({snapshot:videoSession});
}
function acceptVideo(req,res,bytes){
  const seq=Number(req.headers['x-sequence']),previous=Number(req.headers['x-previous']||0);
  if(!Number.isSafeInteger(seq)||seq<1||!Number.isSafeInteger(previous)||previous<0||previous>=seq)return reply(res,400);
  if(seq<=latest)return reply(res,200);
  const units=[];
  for(let offset=0;offset<bytes.length;){
    if(units.length===4||bytes.length-offset<5)return reply(res,400);
    const kind=bytes[offset],size=bytes.readUInt32BE(offset+1);
    offset+=5;
    if((kind!==1&&kind!==2)||size<4||size>640000||size>bytes.length-offset)return reply(res,400);
    units.push({kind,data:bytes.subarray(offset,offset+size)});
    offset+=size
  }
  if(!units.length)return reply(res,400);
  if(videoFailed)return reply(res,415);
  if(previous>latest){
    // Concurrent HTTPS requests can finish out of order on different sockets.
    if(waitingVideo.size>=3||waitingVideo.has(previous))return reply(res,429);
    const timeout=setTimeout(()=>finish(409),500);
    function finish(status){
      if(!waitingVideo.delete(previous))return;
      clearTimeout(timeout);
      if(!res.destroyed)reply(res,status)
    }
    waitingVideo.set(previous,{finish,resume(){
      waitingVideo.delete(previous);clearTimeout(timeout);
      if(!res.destroyed)acceptVideo(req,res,bytes)
    }});
    res.once('close',()=>{if(waitingVideo.get(previous)?.finish===finish)finish(409)});
    return
  }
  if(previous&&previous!==latest)return reply(res,409);
  if(!videoLive&&units[0].kind!==1)return reply(res,415);
  if(process.stdout.writableLength>1048576)return reply(res,429);
  if(!videoLive){
    jpegReason='';videoLive=true;frame=pendingPreview=null;
    videoSession=(videoSession+1)>>>0;
    arrivals.length=0
  }
  latest=seq;
  for(const {kind,data} of units){
    countArrival();
    const header=Buffer.allocUnsafe(9);
    header.writeUInt32BE(data.length);
    header[0]=kind|(watchers.size?4:0);
    header[4]=fps;
    header.writeUInt32BE(videoSession,5);
    process.stdout.write(Buffer.concat([header,data]))
  }
  reply(res,200);
  waitingVideo.get(seq)?.resume()
}
const limits = { deck:512, portal:0, speaker:0,  wificam:640000, wifimic:16384, clipboard:65536, second:0, touchpad:2048 };
function reply(res, status, data='', type='text/plain; charset=utf-8'){
  res.writeHead(status, {'Content-Type':type, 'Cache-Control':'no-store', 'Referrer-Policy':'no-referrer',
    'X-Content-Type-Options':'nosniff', 'X-Frame-Options':'DENY',
    'Content-Security-Policy':"default-src 'none'; script-src 'unsafe-inline'; worker-src blob:; style-src 'unsafe-inline'; img-src 'self' blob:; media-src blob:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'"});
  res.end(data);
}
let tick=0,hits=0,entry,revision=0,deck=null;
const portalPath=route+'p/'+crypto.randomBytes(24).toString('hex')+'/';
function portal(req,res){
  const suffix=req.url.slice(portalPath.length);
  const post=req.method==='POST';
  if(!approved||!config.portal||!/^http:\/\/127\.0\.0\.1:[0-9]+\/[a-f0-9]{32}\/$/.test(config.portal))return reply(res,403);
  const headers={};
  if(post){
    if(req.headers.origin!==origin||req.headers['x-quant']!=='1'||!(/^(note|upload\/[^/?#]+)$/.test(suffix)))return reply(res,403);
    const len=Number(req.headers['content-length']);
    if(!Number.isSafeInteger(len)||len<0||len>2147483648)return reply(res,413);
    headers['content-length']=len;headers['x-quant']='1';
  }else if(req.method!=='GET'||!/^($|files$|file\/[0-9]+$)/.test(suffix))return reply(res,404);
  if(/^\d+$/.test(req.headers['x-revision']))headers['x-revision']=req.headers['x-revision'];
  last=Date.now();
  const upstream=http.request(config.portal+suffix,{method:req.method,headers},r=>{
    res.writeHead(r.statusCode,r.headers);
    r.on('error',()=>res.destroy());
    r.on('data',()=>{last=Date.now()});
    r.pipe(res);
  });
  upstream.on('error',()=>{if(res.headersSent)res.destroy();else reply(res,502)});
  res.on('close',()=>upstream.destroy());
  req.on('data',()=>{last=Date.now()});
  req.pipe(upstream);
}
// The phone asks for a fresh key when it starts or becomes visible.
// A new generation also prevents late writes from a previous codec switch.
const mirrorPackets=[];
let mirrorGeneration=0,mirrorCounter=0,mirrorGap=false,mirrorFailed=false,mirrorStarting=false;
function selectMirror(video){
  waiting?.(false);
  frame=null;
  mirrorPackets.length=0;
  mirrorGap=mirrorFailed=mirrorStarting=false;
  mirrorGeneration=video?++mirrorCounter:0;
  send({mirror:mirrorGeneration})
}
function queueMirror(message){
  if(!mirrorGeneration||mirrorGap||mirrorFailed)return;
  const [generation,kind,encoded]=message.split(':');
  if(Number(generation)!==mirrorGeneration||!encoded||!['1','2'].includes(kind))return;
  const data=Buffer.from(encoded,'base64');
  if(kind==='1'){mirrorPackets.length=0;mirrorStarting=true}
  // A large key can take longer to transfer than eight frame intervals.
  // Keep the small dependent pictures while it travels, or every poll on
  // a slow link would trigger another large key. Bound both bytes and time.
  if(mirrorPackets.length>=(mirrorStarting?24:8)||
     mirrorPackets.reduce((sum,p)=>sum+p.length,data.length+5)>1048576){
    mirrorPackets.length=0;mirrorGap=true;return
  }
  const header=Buffer.allocUnsafe(5);
  header[0]=Number(kind);header.writeUInt32BE(data.length,1);
  mirrorPackets.push(Buffer.concat([header,data]));
  waiting?.(true)
}
// One long poll per approved phone. Wake on production, not on a polling
// interval added to every round trip. Old clients still get an immediate 204.
let waiting=null;
function deliver(res){
  if(config.mode==='speaker'){
    if(!audio.length)return false;
    reply(res,200,Buffer.concat(audio.splice(0)),'application/octet-stream');
  }else if(mirrorGeneration){
    if(mirrorFailed){reply(res,415);return true}
    if(!mirrorPackets.length)return false;
    const batch=mirrorPackets.splice(0,8);
    // Restore the short queue after the first delta-only batch catches up.
    if(!mirrorPackets.length&&batch[0][0]===2)mirrorStarting=false;
    reply(res,200,Buffer.concat(batch),'application/octet-stream');
  }else{
    if(!frame)return false;
    res.setHeader('X-Revision',String(revision));
    reply(res,200,frame,'image/jpeg');
  }
  return true;
}
function waitForMedia(res){
  if(waiting)waiting(false);
  const timeout=setTimeout(()=>finish(false),180);
  function finish(ready){
    if(waiting!==finish)return;
    clearTimeout(timeout);waiting=null;
    if(!res.destroyed&&(!ready||!deliver(res)))reply(res,204);
  }
  waiting=finish;
  res.once('close',()=>finish(false));
}
function receive(req,res){
  const done=(...args)=>reply(res,...args);
  if('https://'+req.headers.host!==origin)return done(404);
  const mode=config.mode;
  // Only the landing page can be bookmarked. A stale page cannot post to a new session.
  if(req.method==='GET' && req.url===entry)return done(200,config.html.replace('__MODE__',mode).replace('__LANG__',config.en?'en':'cs').replace('__API__',route),'text/html; charset=utf-8');
  if(mode==='portal'&&req.url.startsWith(portalPath))return portal(req,res);
  if(!req.url.startsWith(route))return done(404);
  const action=req.url.slice(route.length);
  const id=req.headers['x-quant'];
  if(req.method!=='POST'||req.headers.origin!==origin||typeof id!=='string'||!/^[a-f0-9]{32}$/.test(id))return done(403);
  if(action==='pair'&&!client){
    client=id; code=String(crypto.randomInt(100000,1000000));
    const device=req.headers['x-device'];
    const browser=config.bookmark&&/^[a-f0-9]{32}$/.test(device)?crypto.createHash('sha256').update(device).digest('hex'):'';
    send({pair:code,ip:req.socket.remoteAddress,browser}); last=Date.now();
  }
  if(!client)return done(403);
  if(client!==id)return done(409);
  if(action==='bye'){done(200);return setImmediate(()=>process.exit())}
  if(action==='pair'){if(approved)last=Date.now();return done(200,approved?'ok':code)}
  if(!approved)return done(403);
  last=Date.now();
  if(Math.floor(last/1000)!==tick){tick=Math.floor(last/1000);hits=0}
  if(++hits>150)return done(429);
  if(action==='get'&&mode==='portal')return done(200,portalPath);
  if(action==='get'&&mode==='deck')return done(200,JSON.stringify(deck),'application/json');
  if(action==='get'&&(mode==='speaker'||mode==='second')){
    if(mode==='second'){
      const video=req.headers['x-video'];
      if(video){
        if(!config.videoMirror||!['1','key'].includes(video))return done(415);
        if(!mirrorGeneration||video==='key'||mirrorGap)selectMirror(true)
      }else if(mirrorGeneration)selectMirror(false)
    }
    if((mode==='speaker'||mirrorGeneration||req.headers['x-revision']!==String(revision))&&deliver(res))return;
    if(req.headers['x-wait']==='1')return waitForMedia(res);
    return done(204)
  }
  if(action==='get'&&mode==='clipboard'){
    if(req.headers['x-revision']===String(revision))return done(204);
    res.setHeader('X-Revision',String(revision));
    return done(200,text)
  }
  if(action==='ping')return done(200);
  if(action==='clear'&&mode==='wificam'){
    const seq=Number(req.headers['x-sequence']??latest+1);
    if(!Number.isSafeInteger(seq)||seq<0)return done(400);
    if(seq<=latest)return done(200);
    latest=seq;frame=pendingPreview=null;resetVideo();
    arrivals.length=0;fps=0;lastPreview=-Infinity;jpegReason='';
    for(const res of watchers)res.end();
    send({clear:true});return done(200)
  }
  const video=mode==='wificam'&&action==='video'&&config.binaryPreview;
  const report=mode==='speaker'&&action==='speaker'&&config.shortAudio;
  if(!video&&!report&&(action!=='put'||mode==='second'||mode==='speaker'))return done(404);
  const max=video?640005:report?192:limits[mode],chunks=[];let n=0;
  req.on('data',b=>{n+=b.length;if(n<=max)chunks.push(b);else req.destroy()});
  req.on('end',()=>{
    if(n>max||(mode!=='wificam'&&process.stdout.writableLength>1048576))return done(429);
    const b=Buffer.concat(chunks);
    if(report)return speakerReport(res,b);
    if(video)return acceptVideo(req,res,b);
    if(mode==='deck'){
      try{
        const {page,slot}=JSON.parse(b.toString());
        if(!Number.isInteger(page)||!Number.isInteger(slot)||page!==deck?.page||slot<0||slot>=deck.keys.length)return done(400);
        send({deck:{page,slot}});
      }catch{return done(400)}
    }else if(mode==='portal')return done(404);
    else if(mode==='wificam'){
      if(n<4||b.readUInt16BE()!==0xffd8)return done(400);
      const seq=Number(req.headers['x-sequence']||latest+1);
      if(Number.isSafeInteger(seq)&&seq>latest){
        latest=seq;
        // Only relay a fixed, local diagnostic on a mode change. Never copy
        // browser errors, arbitrary headers or device identifiers to the UI.
        const reason=req.headers['x-camera-fallback']||(config.cameraExtensionMissing?'extension':'');
        if(config.binaryPreview&&jpegReasons.has(reason)&&jpegReason!==reason){
          jpegReason=reason;send({jpegReason:reason})
        }
        publish(b)
      }
    }else if(mode==='wifimic'){
      if(n%2!==0)return done(400);
      send({pcm:b.toString('base64')});
    }else if(mode==='clipboard') send({copy:b.toString()});
    else if(mode==='touchpad'){
      try{send({input:JSON.parse(b.toString())})}catch{return done(400)}
    }
    done(200);
  });
}
function start(){
  const {ip,cert,key,mode}=config;
  if(!Object.hasOwn(limits,mode))process.exit(1);
  function listen(){
    const s=https.createServer({key,cert,minVersion:'TLSv1.2',requestTimeout:mode==='portal'?7200000:10000,headersTimeout:8000},receive);
    s.maxConnections=16;
    const reusable=/^[0-9a-f]{32}$/.test(config.bookmark||'');
    entry=reusable?'/open/'+config.bookmark+'/':route;
    s.listen(reusable?47658:0,ip,()=>{
      origin='https://'+ip+':'+s.address().port;
      send({url:origin+entry,obs,fingerprint:new crypto.X509Certificate(cert).fingerprint256});
    });
  }
  if(mode!=='wificam')return listen();
  const view='/'+crypto.randomBytes(24).toString('hex');
  const local=http.createServer((req,res)=>{
    if(req.headers.host!=='127.0.0.1:'+local.address().port||req.method!=='GET')return reply(res,404);
    if(req.url===view)return reply(res,200,'<!doctype html><style>body{background:black;margin:0}img{width:100%;height:100%;object-fit:contain;position:fixed;inset:0}</style><img alt=""><script>const img=document.querySelector("img");function connect(){img.src=location.pathname+"/stream"}img.onerror=()=>{img.removeAttribute("src");setTimeout(connect,900)};connect();setInterval(async()=>{try{const r=await fetch(location.pathname+"/status");if(r.status===204){img.removeAttribute("src")}else if(!img.hasAttribute("src")){connect()}}catch{img.removeAttribute("src")}},750)</script>','text/html');
    const fresh=arrivals.length&&performance.now()-arrivals.at(-1)<1500;
    if(req.url===view+'/status')return reply(res,fresh&&(frame||videoLive)?200:204);
    if(req.url===view+'/frame'&&!fresh)return reply(res,204);
    if(req.url===view+'/stream'){
      if(watchers.size>=6)return reply(res,429);
      res.writeHead(200,{'Content-Type':'multipart/x-mixed-replace; boundary=quantframe','Cache-Control':'no-store'});
      res.flushHeaders();
      watchers.add(res);res.on('close',()=>watchers.delete(res));return;
    }
    if(req.url===view+'/frame'&&videoLive)return snapshot(res);
    if(req.url===view+'/frame')return frame?reply(res,200,frame,'image/jpeg'):reply(res,204);
    reply(res,404);
  });
  local.listen(0,'127.0.0.1',()=>{obs='http://127.0.0.1:'+local.address().port+view;listen()});
}
lines.on('line',line=>{
  const msg=JSON.parse(line);
  if(!config){config=msg;start();return}
  if(client&&msg.allow===code){approved=true;last=Date.now();send({ready:true})}
  if(approved&&videoLive&&msg.videoError===String(videoSession))videoFailed=true;
  if(approved&&videoLive&&typeof msg.obsFrame==='string'&&msg.obsFrame.startsWith(videoSession+':')){
    const jpeg=Buffer.from(msg.obsFrame.slice(msg.obsFrame.indexOf(':')+1),'base64');
    publishOBS(jpeg);
    for(const finish of snapshots)finish(jpeg)
  }
  if(approved&&msg.deck)deck=msg.deck;
  if(approved&&config.mode==='speaker'&&msg.sound){
    audio.push(Buffer.from(msg.sound,'base64'));
    if(audio.length>4)audio.shift();
    if(config.shortAudio){
      const size=audio.reduce((n,block)=>n+block.length,0);
      if(size>15360)audio.splice(0,audio.length,Buffer.concat(audio).subarray(size-15360));
    }
    waiting?.(true)
  }
  if(approved&&config.mode==='second'&&msg.mirrorVideo)queueMirror(msg.mirrorVideo);
  if(approved&&mirrorGeneration&&msg.mirrorError===String(mirrorGeneration)){
    mirrorFailed=true;waiting?.(true)
  }
  if(approved&&config.mode==='second'&&!mirrorGeneration&&msg.frame){
    frame=Buffer.from(msg.frame,'base64');revision++;waiting?.(true)
  }
  if(approved&&typeof msg.text==='string'){text=msg.text;revision++}
});
lines.on('close',()=>process.exit());
setInterval(()=>{if(Date.now()-last>(approved&&config?.mode!=='portal'?20000:180000))process.exit()},1000);
setTimeout(()=>process.exit(),7200000);


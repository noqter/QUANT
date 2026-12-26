'use strict';
// A single capability, one phone and an explicit desktop approval per process.
const crypto = require('node:crypto'), https = require('node:https'), http = require('node:http');
const lines = require('node:readline').createInterface({ input: process.stdin });
const send = data => process.stdout.write(JSON.stringify(data) + '\n');
let config, client, code, approved=false, last=Date.now(), frame, text='', obs='', origin='';
const route = '/' + crypto.randomBytes(20).toString('base64url') + '/';
let listener=null,held=null;
function changed(){revision++;held?.(true)}
const watchers=new Set();
let latest=0,frames=0,since=Date.now(),fps=0;
function publish(image){
  frame=image;
  const now=Date.now();
  if(++frames && now-since>=1000){fps=Math.round(1000*frames/(now-since));frames=0;since=now}
  for(const res of watchers){
    if(res.writableNeedDrain||res.destroyed)continue;
    res.write('--quantframe\r\nContent-Type: image/jpeg\r\nContent-Length: '+image.length+'\r\n\r\n');
    res.write(image);res.write('\r\n');
  }
  if(process.stdout.writableLength<100000&&now-(receive.sent||0)>=30){
    send({jpeg:image.toString('base64'),fps});receive.sent=now
  }
}
const limits = { deck:512, portal:0, speaker:0,  wificam:640000, wifimic:16384, clipboard:65536, second:0, touchpad:2048 };
function head(res, status, type){
  res.writeHead(status, {'Content-Type':type, 'Cache-Control':'no-store', 'Referrer-Policy':'no-referrer',
    'X-Content-Type-Options':'nosniff', 'X-Frame-Options':'DENY',
    'Content-Security-Policy':"default-src 'none'; script-src 'unsafe-inline' blob:; worker-src blob:; style-src 'unsafe-inline'; img-src 'self' blob:; media-src blob:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'"});
}
function reply(res, status, data='', type='text/plain; charset=utf-8'){
  head(res,status,type);res.end(data);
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
function receive(req,res){
  const done=(...args)=>reply(res,...args);
  if('https://'+req.headers.host!==origin)return done(404);
  const mode=config.mode;
  // Only the landing page can be bookmarked. A stale page cannot post to a new session.
  if(req.method==='GET' && req.url===entry)return done(200,config.html.replace('__MODE__',mode).replace('__LANG__',config.en?'en':'cs').replace('__API__',route),'text/html; charset=utf-8');
  // A page left over from the last session asks whether a new one waits for a phone.
  if(req.method==='GET' && config.bookmark && req.url===entry+'free')return done(client?409:200);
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
  if(action==='listen'&&mode==='speaker'){
    listener?.end();listener=res;
    head(res,200,'application/octet-stream');res.flushHeaders();
    return res.on('close',()=>{if(listener===res)listener=null})
  }
  if(action==='get'&&(mode==='second'||mode==='clipboard'||mode==='deck')){
    const answer=()=>{
      res.setHeader('X-Revision',String(revision));
      if(mode==='deck')return done(200,JSON.stringify(deck),'application/json');
      if(mode==='clipboard')return done(200,text);
      return frame?done(200,frame,'image/jpeg'):done(204)
    };
    if(req.headers['x-revision']!==String(revision))return answer();
    // The phone waits here for the next change and gets it at once.
    held?.(false);
    const timer=setTimeout(()=>finish(false),1000);
    const finish=held=news=>{clearTimeout(timer);if(held===finish)held=null;news?answer():done(204)};
    return
  }
  if(action==='ping')return done(200);
  if(action==='clear'&&mode==='wificam'){
    latest=Math.max(latest,Number(req.headers['x-sequence'])||0);frame=null;
    for(const res of watchers)res.end();
    send({clear:true});return done(200)
  }
  if(action!=='put'||(mode==='second'||mode==='speaker'))return done(404);
  const max=limits[mode],chunks=[];let n=0;
  req.on('data',b=>{n+=b.length;if(n<=max)chunks.push(b);else req.destroy()});
  req.on('end',()=>{
    if(n>max||process.stdout.writableLength>1048576)return done(429);
    const b=Buffer.concat(chunks);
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
      if(Number.isSafeInteger(seq)&&seq>latest){latest=seq;publish(b)}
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
    if(req.url===view+'/status')return reply(res,frame?200:204);
    if(req.url===view+'/stream'){
      if(watchers.size>=6)return reply(res,429);
      res.writeHead(200,{'Content-Type':'multipart/x-mixed-replace; boundary=quantframe','Cache-Control':'no-store'});
      res.flushHeaders();
      watchers.add(res);res.on('close',()=>watchers.delete(res));return;
    }
    if(req.url===view+'/frame')return frame?reply(res,200,frame,'image/jpeg'):reply(res,204);
    reply(res,404);
  });
  local.listen(0,'127.0.0.1',()=>{obs='http://127.0.0.1:'+local.address().port+view;listen()});
}
lines.on('line',line=>{
  const msg=JSON.parse(line);
  if(!config){config=msg;start();return}
  if(client&&msg.allow===code){approved=true;last=Date.now();send({ready:true})}
  if(approved&&msg.deck){deck=msg.deck;changed()}
  // 200 ms at most wait here for a slow Wi-Fi. Older sound would only add delay.
  if(approved&&msg.sound&&listener&&listener.writableLength<38400)listener.write(Buffer.from(msg.sound,'base64'));
  if(approved&&msg.frame){frame=Buffer.from(msg.frame,'base64');changed()}
  if(approved&&typeof msg.text==='string'){text=msg.text;changed()}
});
lines.on('close',()=>process.exit());
setInterval(()=>{if(Date.now()-last>(approved&&config?.mode!=='portal'?20000:180000))process.exit()},1000);
setTimeout(()=>process.exit(),7200000);


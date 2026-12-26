'use strict';
// Run the shipped phone page against a virtual clock, fake HTTPS and a silent
// Web Audio implementation. No browser, network, devices or user files.
const assert=require('node:assert/strict'),vm=require('node:vm');
const html=require('node:fs').readFileSync(process.argv[2]||require('node:path').join(__dirname,'../../ui/mobile.html'),'utf8');
const script=html.split('<script>')[1].split('</script>')[0];
const settle=()=>new Promise(resolve=>setImmediate(resolve));
function packet(left=0,right=0,blocks=1){
  const bytes=new ArrayBuffer(7680*blocks),view=new DataView(bytes);
  for(let i=0;i<bytes.byteLength;i+=4){
    view.setInt16(i,left,true);view.setInt16(i+2,right,true)
  }
  return bytes
}
async function phone({mac=true,lang='en',session={type:'auto'},mode='speaker'}={}){
  const nodes={},pending=[],reports=[],contexts=[],timers=new Map(),events={};
  let now=0,id=0;
  const node=key=>nodes[key]??={style:{},removeAttribute(k){delete this[k]}};
  const document={
    documentElement:{lang},querySelectorAll:()=>[],getElementById:node,
    addEventListener:(key,fn)=>events[key]=fn,removeEventListener:key=>delete events[key]
  };
  const set=(fn,ms,repeat=false)=>{timers.set(++id,{fn,at:now+ms,period:repeat?ms:0});return id};
  const clear=key=>timers.delete(key);
  async function advance(ms,frozen=false){
    const until=now+ms;
    for(;;){
      const [key,job]=[...timers].filter(([,v])=>v.at<=until).sort((a,b)=>a[1].at-b[1].at)[0]||[];
      const next=job?job.at:until;
      for(const context of contexts)if(!frozen&&context.state==='running')context.currentTime+=(next-now)/1000;
      now=next;
      if(!job)break;
      if(job.period)job.at+=job.period;else clear(key);
      job.fn();await settle()
    }
  }
  let resume;
  class AudioContext{
    constructor(){
      this.initial=session?.type;this.currentTime=1.5;this.state='suspended';
      this.started=[];this.sampleRate=44100;contexts.push(this)
    }
    async resume(){
      if(resume)return resume(this);
      this.state='running';this.onstatechange?.()
    }
    async close(){this.state='closed'}
    createBuffer(ch,frames,sampleRate){
      const channels=Array.from({length:ch},()=>new Float32Array(frames));
      return {duration:frames/sampleRate,sampleRate,channels,getChannelData:i=>channels[i]}
    }
    createBufferSource(){
      const ac=this;
      return {connect(){},disconnect(){this.disconnected=true},start(at){this.at=at;ac.started.push(this)},stop(){this.stopped=true}}
    }
  }
  async function fetch(url,options){
    const action=url.split('/').pop();
    if(action==='get'){
      return new Promise(resolve=>pending.push({resolve,options}))
    }
    if(action==='speaker'){
      reports.push(JSON.parse(options.body));
      // Diagnostics must be best effort even if the bridge rejects a report.
      return {ok:false,status:404}
    }
    return {ok:true,status:200,text:async()=>'ok'}
  }
  const env={document,location:{pathname:'/'},navigator:{audioSession:session},
    Date:{now:()=>now},crypto:{getRandomValues:a=>a},AudioContext,AbortController,fetch,
    setInterval:(fn,ms)=>set(fn,ms,true),setTimeout:set,clearInterval:clear,clearTimeout:clear,
    addEventListener:(key,fn)=>events[key]=fn};
  let source=script.replace('__API__','/').replace('__MODE__',mode);
  if(mac)source=source.replace('__SPEAKER_STATUS__','1').replace(/\bPC\b/g,'Mac');
  vm.runInNewContext(source,env);
  await settle();
  const tap=async key=>{nodes[key].onclick();await settle()};
  async function deliver(bytes,status=200){
    assert.ok(pending.length,'expected one long poll');
    const {resolve,options}=pending.shift();
    assert.equal(options.headers['X-Wait'],'1');
    resolve({ok:status<300,status,arrayBuffer:async()=>bytes});
    await settle()
  }
  return {nodes,contexts,reports,events,document,session,timers,pending,advance,deliver,
    play:()=>tap('listen'),tone:()=>tap('testTone'),end:()=>tap('end'),onResume:fn=>resume=fn}
}
async function playback(){
  const p=await phone(),{nodes:n,reports:r}=p;
  assert.equal(p.contexts.length,0);assert.equal(n.listen.textContent,'Play');
  assert.match(n.soundHelp.textContent,/Bluetooth/);
  await p.play();
  const [ac]=p.contexts;
  assert.equal(ac.initial,'playback');assert.equal(n.listen.textContent,'Stop');
  assert.equal(r.at(-1).state,'waiting');
  await p.deliver(null,204);
  await p.deliver(packet(-32768,32767));
  await p.deliver(packet(4096,-8192));
  assert.equal(ac.started.length,2);
  const [a,b]=ac.started;
  assert.equal(a.buffer.sampleRate,48000);assert.equal(a.buffer.channels[0].length,1920);
  assert.equal(a.buffer.channels[0][1919],-1);assert.equal(a.buffer.channels[1][0],32767/32768);
  assert.equal(b.buffer.channels[0][0],.125);assert.equal(b.buffer.channels[1][1919],-.25);
  assert.equal(a.at,1.57);assert.equal(b.at,a.at+.04);
  await p.advance(250,true);assert.equal(r.at(-1).state,'waiting');
  await p.advance(250);
  assert.equal(r.at(-1).state,'playing');assert.equal(r.at(-1).peak,100);
  await p.deliver(packet(16384,0));assert.equal(ac.started.at(-1).at,ac.currentTime+.07);
  const count=r.length;
  for(let i=0;i<25;i++){await p.advance(40);await p.deliver(packet(16384,0))}
  assert.equal(r.length,count+1);assert.equal(r.at(-1).peak,50);
  assert.ok(r.at(-1).bufferMs>0&&r.at(-1).bufferMs<=320);
  for(let i=0;i<25;i++){await p.advance(40);await p.deliver(packet())}
  assert.equal(r.at(-1).state,'silent');assert.match(n.status.textContent,/sending silence/);
  await p.advance(1250);assert.equal(r.at(-1).state,'waiting');
  // The next check is inside the 70 ms lead after a source gap. Don't report
  // a silent packet before the fresh signal reaches its start time.
  await p.advance(200);await p.deliver(packet(18000));await p.advance(50);
  assert.equal(r.at(-1).state,'waiting');await p.advance(250);
  assert.equal(r.at(-1).state,'playing');
  const before=ac.started.length;
  await p.play();
  assert.ok(p.pending[0].options.signal.aborted);
  await p.deliver(packet(30000));assert.equal(ac.started.length,before);
  assert.equal(ac.state,'closed');assert.equal(p.session.type,'auto');
  assert.equal(r.at(-1).state,'stopped');assert.equal(n.listen.textContent,'Play');
  assert.deepEqual(r.map(x=>x.seq),r.map((_,i)=>i+1));
  await p.end();assert.equal(p.timers.size,0)
}
async function tone(){
  const p=await phone();await p.tone();
  const [ac]=p.contexts,[local]=ac.started;
  assert.equal(p.pending.length+p.reports.length,0);
  assert.equal(local.buffer.duration,.35);
  const [wave]=local.buffer.channels;
  assert.equal(wave[0],0);assert.ok(Math.abs(wave.at(-1))===0);
  assert.ok(Math.max(...wave)>.15&&Math.max(...wave)<.17);
  await p.advance(350);local.onended();
  assert.match(p.nodes.toneResult.textContent,/finished/);
  assert.equal(ac.state,'closed');assert.equal(p.session.type,'auto');
  await p.play();await p.tone();
  assert.equal(p.contexts.length,2);assert.equal(p.contexts[1].started.length,1);
  await p.advance(350);p.contexts[1].started[0].onended();
  assert.equal(p.contexts[1].state,'running');assert.equal(p.reports.at(-1).state,'waiting');
  await p.end();assert.equal(p.session.type,'auto');assert.equal(p.timers.size,0);
  const q=await phone();q.onResume(()=>new Promise(()=>{}));await q.tone();
  await q.advance(2000);assert.equal(q.nodes.listen.disabled,false);
  assert.ok(q.contexts[0].started[0].disconnected);assert.equal(q.session.type,'auto');
  assert.equal(q.reports.length,0);await q.end()
}
async function interruptions(){
  const p=await phone();await p.play();await p.deliver(packet(8192));
  const [ac]=p.contexts;
  p.document.hidden=true;ac.state='interrupted';ac.onstatechange();
  assert.equal(p.reports.at(-1).state,'interrupted');assert.ok(ac.started[0].stopped);
  assert.ok(p.pending[0].options.signal.aborted);
  await p.advance(5000);
  await p.deliver(packet(32767));assert.equal(ac.started.length,1);
  p.document.hidden=false;p.events.visibilitychange();await p.advance(100);
  await p.deliver(packet(-10000));await p.advance(400);
  assert.equal(p.reports.at(-1).state,'playing');
  await p.advance(2000,true);
  assert.equal(p.reports.at(-1).state,'interrupted');assert.match(p.nodes.status.textContent,/Tap Play/);
  assert.equal(ac.state,'closed');await p.end();
  const q=await phone();let release;
  q.onResume(()=>new Promise(resolve=>release=resolve));
  await q.play();await q.play();release();await settle();
  assert.equal(q.pending.length,0);assert.equal(q.nodes.listen.textContent,'Play');
  await q.play();await q.advance(3000);assert.equal(q.reports.at(-1).state,'failed');
  release();await settle();assert.equal(q.pending.length,0);
  q.onResume(()=>Promise.reject(Error('denied')));
  await q.play();assert.match(q.nodes.status.textContent,/retry/);await q.end()
}
async function recovery(){
  const p=await phone();await p.play();
  await p.deliver(null,503);await p.advance(180);
  await p.deliver(packet(10000));await p.advance(350);
  assert.equal(p.reports.at(-1).state,'playing');
  await p.deliver(new ArrayBuffer(7));assert.equal(p.reports.at(-1).state,'failed');
  assert.equal(p.nodes.listen.textContent,'Play');assert.equal(p.nodes.main.hidden,false);
  await p.play();await p.advance(4500);assert.equal(p.reports.at(-1).state,'failed');
  assert.ok(p.pending[0].options.signal.aborted);await p.end();
  const other=await phone({mac:false,lang:'cs',session:null});
  assert.equal(other.nodes.listen.textContent,'Přehrát');
  await other.play();await other.deliver(packet(0,20000,4));
  assert.equal(other.pending.length,0);await other.advance(250);
  assert.equal(other.pending.length,1);assert.equal(other.reports.length,0);
  assert.match(other.nodes.status.textContent,/PC/);await other.end();
  const pad=await phone({mode:'touchpad'});
  assert.equal(pad.contexts.length+pad.reports.length,0);await pad.end()
}
async function shortPackets(){
  const p=await phone();await p.play();await p.advance(80);
  const half=packet(1234,-2345).slice(0,3840);
  await p.deliver(half);await p.deliver(half);
  const [a,b]=p.contexts[0].started;
  assert.equal(a.buffer.duration,.02);assert.equal(b.at,a.at+.02);
  await p.advance(1200);
  assert.equal(p.reports.at(-1).state,'waiting');
  assert.ok(p.reports.some(x=>x.state==='playing'));
  assert.ok(!p.reports.some(x=>x.state==='silent'));
  await p.deliver(packet(0,0,2));await p.advance(250);
  assert.equal(p.reports.at(-1).state,'silent');await p.end()
}
(async()=>{
  await playback();await shortPackets();await tone();await interruptions();await recovery();
  console.log('Speaker client: PCM timing, clock progress, silence, bounded reports, opt-in tone, interruption and retry passed')
})().catch(error=>{console.error(error);process.exitCode=1});

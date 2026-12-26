'use strict';
// Browser-independent format and compatibility tests for the shipped camera script.
const vm=require('node:vm'),assert=require('node:assert/strict'),fs=require('node:fs');
const sandbox={Uint8Array,ArrayBuffer};
vm.runInNewContext(fs.readFileSync(process.argv[2],'utf8'),sandbox);
const sps=[0x67,66,192,31,9],pps=[0x68,0x33,0x12,0x19],idr=[0x65,0x80,0x2a],delta=[0x41,0x80,0x29],start=[0,0,0,1];
const desc=(field)=>new Uint8Array([1,66,192,31,252+field-1,225,0,sps.length,...sps,1,0,pps.length,...pps]);
const meta=(d)=>({decoderConfig:{description:d}});
const length=(n,b)=>[...new Array(n-1).fill(0),b.length,...b];
for(const n of [1,2,4]) {
 const normalize=sandbox.makeAVCNormalizer();
 const prefix=new Uint8Array([...start,...sps,...start,...pps,...start,...idr]);
 assert.deepEqual(normalize(new Uint8Array(length(n,idr)),true,meta(desc(n))),prefix);
 assert.deepEqual(normalize(new Uint8Array(length(n,delta)),false),new Uint8Array([...start,...delta]));
 assert.deepEqual(normalize(new Uint8Array([...length(n,sps),...length(n,pps),...length(n,idr)]),true),prefix);
 assert.throws(()=>normalize(new Uint8Array(n),false));
 assert.throws(()=>normalize(new Uint8Array([...new Array(n-1).fill(0),9,0x41]),false));
}
const f=sandbox.makeAVCNormalizer();
assert.throws(()=>f(new Uint8Array(),true,meta(desc(3))));
assert.throws(()=>f(new Uint8Array(),true,meta(desc(4).slice(0,14))));
assert.throws(()=>f(new Uint8Array(),true,meta(new Uint8Array([1,2]))));
const a=new Uint8Array([...start,...sps,...start,...pps,...start,...idr]);
assert.equal(f(a,true,{}),a);


async function checkSender(problem) {
  let reason, frame, last, canvas = false, delivered = 0, closed = 0, attempts = 0;
  Object.assign(sandbox, {
    resolution: 0, performance: {now: () => 0}, setTimeout, clearTimeout,
    document: {createElement: () => ({getContext: () => ({drawImage() { canvas = true; }})})},
    VideoFrame: class {
      constructor() { this.codedWidth = 540; this.codedHeight = 960; }
      close() { closed++; }
    },
    VideoEncoder: class {
      static async isConfigSupported(c) {
        return {supported: problem !== 'avc' || c.avc.format === 'avc'};
      }
      constructor(callbacks) { attempts++; last = this; this.callbacks = callbacks; }
      configure(c) {
        if (this.config && problem === 'rate') throw Error('Rate change rejected');
        this.config = c;
      }
      encode(value) {
        if (problem === 'unavailable' || (problem === 'direct' && !canvas)) throw Error('Rejected');
        frame = value;
      }
      close() { this.state = 'closed'; }
    }
  });
  const camera = sandbox.startAVCCamera({
    video: {videoWidth:540, videoHeight:960, readyState:4},
    running: () => true, send: (bytes,key) => {
      assert(key);
      assert.deepEqual(bytes, a);
      delivered++;
      return true;
    },
    fallback: value => { reason = value; }
  });
  const draw = async time => {
    camera.draw(time);
    await new Promise(resolve => setImmediate(resolve));
  };
  const emit = () => {
    const isAVC = last.config.avc.format === 'avc';
    const bytes = isAVC ? new Uint8Array(length(4, idr)) : a;
    assert(frame);
    last.callbacks.output({type:'key', byteLength:bytes.length, copyTo: output => output.set(bytes)},
      isAVC ? meta(desc(4)) : undefined);
  };
  try {
    await draw(0); await draw(33);
    if (problem === 'direct' || problem === 'unavailable') await draw(66);
    if (problem === 'unavailable') {
      assert.equal(reason,'encoder'); assert.equal(attempts,2); assert.equal(closed,2);
      return;
    }
    emit();
    if (problem === 'rate') {
      await draw(99); await draw(132); emit();
    }
    assert.equal(reason,undefined);
    assert.equal(delivered,problem === 'rate' ? 2 : 1);
    assert.equal(attempts,problem === 'avc' ? 1 : 2);
    assert.equal(canvas,problem !== 'avc');
  } finally { camera.stop(); }
}
(async () => {
  for (const test of ['avc','direct','rate','unavailable']) await checkSender(test);
  console.log('AVC and Annex B, portrait, canvas retry, fixed rate and JPEG fallback passed.');
})().catch(error => { console.error(error); process.exitCode = 1; });

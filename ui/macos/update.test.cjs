'use strict';
const test=require('node:test'),assert=require('node:assert'),vm=require('node:vm'),fs=require('node:fs'),path=require('node:path');
const code=fs.readFileSync(path.join(__dirname,'update.cjs'),'utf8');
async function feed(release){
  let out='';
  const process={argv:['node'],stdout:{write:s=>out+=s},exitCode:0};
  const fetch=async()=>({ok:true,json:async()=>release});
  vm.runInNewContext(code,{require,process,fetch,Buffer,AbortSignal});
  await new Promise(done=>setTimeout(done,20));
  return [out,process.exitCode];
}
const release=assets=>({tag_name:'v9.0.0',draft:false,prerelease:false,body:'QUANT-macOS-Signature: AAAA',assets});
test('a release without a macOS package is reported, not failed',async()=>{
  assert.deepStrictEqual(await feed(release([{name:'QUANT-Setup.exe',state:'uploaded'}])),['v9.0.0 nomac',0]);
});
test('a macOS package with a wrong signature is refused',async()=>{
  const asset={name:'QUANT-macOS.zip',state:'uploaded',size:1,digest:'sha256:'+'0'.repeat(64)};
  assert.deepStrictEqual(await feed(release([asset])),['',1]);
});

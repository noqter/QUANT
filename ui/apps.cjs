'use strict';
// Releases, README and Windows installers of trusted open-source apps.
// The files always come from GitHub Releases. This script never hosts a file.
const fs=require('node:fs'),path=require('node:path');
const UA='QUANT-Apps';
const API='https://api.github.com/repos/';
const headers={'User-Agent':UA,'Accept':'application/vnd.github+json'};
const BIG=3*1024*1024*1024;
const OTHER=/(macos|darwin|osx|linux|ubuntu|freebsd|android|ios|apple)/i;
function isFile(name){
  return /\.(exe|msi|msixbundle|appx|zip|7z)$/i.test(name)
    &&!OTHER.test(name)
    &&!/\.(sha256|sha512|asc|sig|txt|json|blockmap|yml)$/i.test(name);
}
// The best file for Windows comes first. Small numbers are worse.
function score(a){
  const n=a.name.toLowerCase();
  let s=0;
  if(/\.(exe|msi|msixbundle|appx)$/.test(n))s+=8;
  if(/x64|x86_64|amd64|win64|64-bit|64bit/.test(n))s+=6;
  if(/arm64|aarch64/.test(n))s-=40;
  if(/ia32|i386|x86[-_.]?32/.test(n))s-=20;
  if(/debug|symbols|\.pdb|source|\.src/.test(n))s-=30;
  if(/windows|win64|win32|x64/.test(n))s+=3;
  if(/portable|noinstall/.test(n))s-=3;
  if(/\.(zip|7z)$/.test(n))s-=4;
  return s;
}
function win(assets){
  return (assets||[])
    .filter(a=>a.state==='uploaded'&&isFile(a.name)&&a.size>0&&a.size<BIG
      &&/^https:\/\//.test(a.browser_download_url))
    .sort((a,b)=>score(b)-score(a));
}
async function json(url,ms=20000){
  const r=await fetch(url,{headers,signal:AbortSignal.timeout(ms)});
  if(!r.ok)throw Error('HTTP '+r.status);
  return r.json();
}
function release(r){
  const assets=win(r.assets);
  if(!assets.length)return null;
  return {
    tag:r.tag_name,
    name:r.name||r.tag_name,
    date:(r.published_at||'').slice(0,10),
    pre:!!r.prerelease,
    assets:assets.map(a=>({name:a.name,size:a.size,url:a.browser_download_url})),
  };
}
async function list(repo){
  const all=await json(API+repo+'/releases?per_page=30');
  const out=[];
  for(const r of all){
    if(r.draft)continue;
    const item=release(r);
    if(item)out.push(item);
  }
  return out;
}
async function readme(repo){
  const r=await fetch(API+repo+'/readme',
    {headers:{...headers,Accept:'application/vnd.github.raw'},signal:AbortSignal.timeout(20000)});
  if(!r.ok)throw Error('HTTP '+r.status);
  return (await r.text()).slice(0,120000);
}
async function save(url,folder,size){
  const u=new URL(url);
  if(!/(^|\.)github\.com$|(^|\.)githubusercontent\.com$/.test(u.hostname))throw Error('Bad host');
  const name=decodeURIComponent(u.pathname.split('/').pop()||'');
  if(!/^[A-Za-z0-9._ +()-]{1,180}$/.test(name))throw Error('Bad name');
  fs.mkdirSync(folder,{recursive:true});
  const target=path.join(folder,name);
  const part=target+'.part';
  const res=await fetch(url,{headers:{'User-Agent':UA},signal:AbortSignal.timeout(1800000)});
  if(!res.ok||!res.url.startsWith('https://'))throw Error('Unavailable');
  const file=fs.openSync(part,'w');
  let bytes=0,last=-1;
  try{
    for await(const chunk of res.body){
      bytes+=chunk.length;
      if(size&&bytes>size)throw Error('Length mismatch');
      if(fs.writeSync(file,chunk)!==chunk.length)throw Error('Short write');
      const p=size?Math.min(99,Math.floor(bytes*100/size)):99;
      if(p>last){process.stdout.write('p:'+p+'\n');last=p;}
    }
  }finally{fs.closeSync(file)}
  if(size&&bytes!==size)throw Error('Length mismatch');
  fs.renameSync(part,target);
  return target;
}
function out(data){process.stdout.write(JSON.stringify(data)+'\n')}
(async()=>{
  const mode=process.argv[1];
  try{
    if(mode==='list'){
      out({ok:true,releases:await list(process.argv[2])});
    }else if(mode==='readme'){
      out({ok:true,text:await readme(process.argv[2])});
    }else if(mode==='get'){
      const repo=process.argv[2],tag=process.argv[3]||'',want=process.argv[4]||'',folder=process.argv[5];
      if(!folder)throw Error('No folder');
      const url=tag?API+repo+'/releases/tags/'+encodeURIComponent(tag):API+repo+'/releases/latest';
      const r=await json(url);
      if(r.draft||(r.prerelease&&!tag))throw Error('Invalid release');
      const assets=win(r.assets);
      const a=want?assets.find(x=>x.name===want):assets[0];
      if(!a)throw Error('No Windows file');
      out({ok:true,path:await save(a.browser_download_url,folder,a.size)});
    }else{
      throw Error('Unknown mode');
    }
  }catch(e){
    out({ok:false,error:String((e&&e.message)||e)});
    process.exitCode=1;
  }
})();

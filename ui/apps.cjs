'use strict';
// Releases, README and Windows installers of trusted open-source apps.
// The files always come from GitHub Releases. This script never hosts a file.
const fs=require('node:fs'),path=require('node:path');
const UA='QUANT-Apps';
const API='https://api.github.com/repos/';
const headers={'User-Agent':UA,'Accept':'application/vnd.github+json'};
const BIG=3*1024*1024*1024;
const OTHER=/(macos|darwin|osx|linux|ubuntu|freebsd|android|ios|apple)/i;
const EXT=/\.(exe|msi|msixbundle|appx|zip|7z)$/i;
const REPO=/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]{1,100}$/;
function isFile(name){
  return EXT.test(name)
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
      &&/^https:\/\/github\.com\//.test(a.browser_download_url))
    .sort((a,b)=>score(b)-score(a));
}
// GitHub keeps its files on github.com and on githubusercontent.com only.
function github(url){
  let u;
  try{u=new URL(url)}catch{return false}
  return u.protocol==='https:'&&/(^|\.)github\.com$|(^|\.)githubusercontent\.com$/.test(u.hostname);
}
// A file name from the network may not pick the folder or an existing file.
function target(folder,name){
  if(typeof name!=='string'||!name||name.length>180)return null;
  if(/[\x00-\x1f]/.test(name))return null;
  if(name.includes('..')||name.startsWith('.'))return null;
  if(/[. ]$/.test(name))return null;
  if(/^(con|prn|aux|nul|com\d|lpt\d)(\.|$)/i.test(name))return null;
  if(!EXT.test(name))return null;
  const root=path.resolve(folder);
  const file=path.resolve(root,name);
  if(path.dirname(file)!==root)return null;
  return file;
}
// Never overwrite a file that is already in the folder.
function free(file){
  if(!fs.existsSync(file))return file;
  const ext=path.extname(file),base=path.basename(file,ext),dir=path.dirname(file);
  for(let n=2;n<1000;n++){
    const next=path.join(dir,base+' ('+n+')'+ext);
    if(!fs.existsSync(next))return next;
  }
  throw Error('Name in use');
}
async function json(url,ms=20000){
  if(!github(url))throw Error('Bad host');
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
  if(!REPO.test(repo))throw Error('Bad repo');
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
  if(!REPO.test(repo))throw Error('Bad repo');
  const r=await fetch(API+repo+'/readme',
    {headers:{...headers,Accept:'application/vnd.github.raw'},signal:AbortSignal.timeout(20000)});
  if(!r.ok)throw Error('HTTP '+r.status);
  return (await r.text()).slice(0,120000);
}
async function save(url,folder,size,write=process.stdout.write.bind(process.stdout)){
  if(!github(url))throw Error('Bad host');
  const u=new URL(url);
  let name;
  try{name=decodeURIComponent(u.pathname.split('/').pop()||'')}catch{throw Error('Bad name')}
  const file=target(folder,name);
  if(!file)throw Error('Bad name');
  if(!(size>0)||size>=BIG)throw Error('Length mismatch');
  fs.mkdirSync(folder,{recursive:true});
  const dest=free(file);
  const part=dest+'.part';
  const res=await fetch(url,{headers:{'User-Agent':UA},signal:AbortSignal.timeout(1800000)});
  if(!res.ok||!github(res.url))throw Error('Unavailable');
  if(/text\/html/i.test(res.headers.get('content-type')||''))throw Error('Unavailable');
  const fd=fs.openSync(part,'wx');
  let bytes=0,last=-1,ok=false;
  try{
    for await(const chunk of res.body){
      bytes+=chunk.length;
      if(bytes>size)throw Error('Length mismatch');
      if(fs.writeSync(fd,chunk)!==chunk.length)throw Error('Short write');
      const p=Math.min(99,Math.floor(bytes*100/size));
      if(p>last){write('p:'+p+'\n');last=p;}
    }
    if(bytes!==size)throw Error('Length mismatch');
    fs.fsyncSync(fd);
    ok=true;
  }finally{
    fs.closeSync(fd);
    if(!ok)try{fs.unlinkSync(part)}catch{}
  }
  fs.renameSync(part,dest);
  return dest;
}
function out(data){process.stdout.write(JSON.stringify(data)+'\n')}
async function start(argv){
  const mode=argv[0];
  try{
    if(mode==='list'){
      out({ok:true,releases:await list(argv[1])});
    }else if(mode==='readme'){
      out({ok:true,text:await readme(argv[1])});
    }else if(mode==='get'){
      const repo=argv[1],tag=argv[2]||'',want=argv[3]||'',folder=argv[4];
      if(!REPO.test(repo))throw Error('Bad repo');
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
}
if(process.env.QUANT_APPS_TEST){
  module.exports={github,target,free,isFile,win,score,EXT};
}else{
  start(process.argv.slice(1));
}

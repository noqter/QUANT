'use strict';
// Signs in to an AI account in the browser and lists the models of an account.
// ChatGPT: https://developers.openai.com/siwc/token-sharing-open-source
// OpenRouter: https://openrouter.ai/docs/guides/overview/auth/oauth
const crypto=require('node:crypto'),http=require('node:http');
const ISSUER='https://auth.openai.com',API='https://api.openai.com/v1';
const TOKEN=ISSUER+'/api/accounts/oauth/token',PLAN='chatgpt.tokens.use.direct';
const random=()=>crypto.randomBytes(32).toString('base64url');
const fail=code=>{throw Error(code);};
const deadline=()=>({redirect:'error',signal:AbortSignal.timeout(25000)});
async function json(request,url,options) {
  let result;
  try{result=await request(url,{...deadline(),...options});}catch{fail('network');}
  // A broken connection in the middle of an answer says nothing about the account.
  const body=await result.json().catch(()=>result.ok?fail('network'):{});
  if(!result.ok) {
    const code=typeof body.error==='string'?body.error:body.error?.code;
    if(result.status===401||/^(invalid_grant|invalid_refresh_token|token_expired|refresh_token_\w+)$/.test(code))fail('signin');
    fail('HTTP '+result.status);
  }
  return body;
}
const form=fields=>({method:'POST',headers:{'content-type':'application/x-www-form-urlencoded'},body:new URLSearchParams(fields)});

// Checks signature, issuer, audience, time and nonce. Returns the claims.
async function identity(token,client,nonce,request) {
  const parts=String(token).split('.');
  const read=i=>JSON.parse(Buffer.from(parts[i],'base64url'));
  let head,claims;
  try{head=read(0);claims=read(1);}catch{fail('identity');}
  const {keys}=await json(request,ISSUER+'/.well-known/jwks.json');
  const jwk=keys?.find(k=>k.kid===head.kid&&k.kty==='RSA');
  if(parts.length!==3||head.alg!=='RS256'||!jwk)fail('identity');
  const key=crypto.createPublicKey({key:jwk,format:'jwk'});
  const signed=crypto.verify('RSA-SHA256',Buffer.from(parts[0]+'.'+parts[1]),key,Buffer.from(parts[2],'base64url'));
  const now=Date.now()/1000;
  if(!signed||claims.iss!==ISSUER||![].concat(claims.aud).includes(client)||!(claims.exp>now-60)||claims.nonce!==nonce||!claims.sub)fail('identity');
  return claims;
}
// Waits on this PC for the browser to come back. Only the exact path counts.
function callback(host,path) {
  let done;
  const answer=new Promise((resolve,reject)=>{done={resolve,reject};});
  answer.catch(()=>{});
  const server=http.createServer((req,res)=>{
    const url=URL.parse(req.url,'http://localhost');
    if(req.method!=='GET'||url?.pathname!==path){res.writeHead(404).end();return;}
    res.writeHead(200,{'content-type':'text/html; charset=utf-8','content-security-policy':"default-src 'none'",'referrer-policy':'no-referrer','connection':'close'});
    res.end('<!doctype html><title>QUANT</title><p>You can close this tab and return to QUANT.</p>');
    done.resolve(url.searchParams);
  });
  return new Promise((resolve,reject)=>{
    server.once('error',()=>reject(Error('network')));
    server.listen(0,host,()=>{
      const timer=setTimeout(()=>done.reject(Error('timeout')),300000);
      resolve({url:`http://${host}:${server.address().port}${path}`,answer,close(){
        clearTimeout(timer);server.close();
        // Browsers keep spare connections open, which would hold this process for minutes.
        setTimeout(()=>server.closeAllConnections(),500).unref();
      }});
    });
  });
}
function tokens(body,old={}) {
  if(!body.access_token)fail('signin');
  return {
    ...old,key:body.access_token,refresh:body.refresh_token||old.refresh||'',identity:body.id_token||old.identity||'',
    expires:Math.floor(Date.now()/1000)+(Number(body.expires_in)||3600)
  };
}
async function chatgpt(saved,show,request) {
  const known=saved.client||'',host=saved.host||'urn:uuid:'+crypto.randomUUID();
  const state=random(),nonce=random(),verifier=random();
  const back=await callback('127.0.0.1','/auth/callback');
  try {
    const query={
      client_id:known||'dynamic_agent_client',ext_agent_host_id:host,response_type:'code',redirect_uri:back.url,
      scope:'openid profile email offline_access resource.invoke '+PLAN,resource:API,state,nonce,
      code_challenge_method:'S256',code_challenge:crypto.createHash('sha256').update(verifier).digest('base64url')
    };
    if(!known)query.agent_name_hint='QUANT';
    show(ISSUER+'/api/accounts/authorize?'+new URLSearchParams(query));
    const got=await back.answer;
    if(got.get('state')!==state)fail('identity');
    if(got.get('error'))fail(got.get('error')==='access_denied'?'denied':'signin');
    const client=got.get('client_id')||known;
    if(!client||client==='dynamic_agent_client'||(known&&client!==known))fail('identity');
    const body=await json(request,TOKEN,form({grant_type:'authorization_code',client_id:client,code:got.get('code')||'',code_verifier:verifier,redirect_uri:back.url,resource:API}));
    const claims=await identity(body.id_token,client,nonce,request);
    if(known&&saved.subject&&claims.sub!==saved.subject)fail('other');
    if(!String(body.scope).split(' ').includes(PLAN))fail('plan');
    return tokens(body,{client,host,subject:claims.sub,name:String(claims.email||'')});
  }finally{back.close();}
}
async function openrouter(show,request) {
  const verifier=random(),back=await callback('localhost','/'+random());
  try {
    show('https://openrouter.ai/auth?'+new URLSearchParams({
      callback_url:back.url,code_challenge:crypto.createHash('sha256').update(verifier).digest('base64url'),code_challenge_method:'S256'
    }));
    const code=(await back.answer).get('code');
    if(!code)fail('denied');
    const body=await json(request,'https://openrouter.ai/api/v1/auth/keys',{
      method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify({code,code_verifier:verifier,code_challenge_method:'S256'})
    });
    if(!body.key)fail('signin');
    return {key:body.key};
  }finally{back.close();}
}
async function refresh(saved,request) {
  const body=await json(request,TOKEN,form({grant_type:'refresh_token',client_id:saved.client,refresh_token:saved.refresh,resource:API}));
  return tokens(body,saved);
}
// Text models that can call functions, the best first choice on top.
async function models(service,key,request) {
  const bearer={headers:{authorization:'Bearer '+key}};
  const list=async(url,options=bearer)=>(await json(request,url,options)).data||[];
  const newest=data=>data.sort((a,b)=>(b.created||0)-(a.created||0)).map(m=>m.id);
  const other=/audio|realtime|image|imagine|video|voice|live|tts|transcri|search|instruct|embedding|codex|research|moderation/;
  let ids=[];
  if(service==='chatgpt')ids=((await json(request,API+'/models',bearer)).models||[]).filter(m=>m.visibility==='list').map(m=>m.slug);
  if(service==='claude') {
    ids=(await list('https://api.anthropic.com/v1/models?limit=50',{headers:{'x-api-key':key,'anthropic-version':'2023-06-01'}})).map(m=>m.id);
    ids.sort((a,b)=>b.includes('sonnet')-a.includes('sonnet'));
  }
  if(service==='openai')ids=newest(await list(API+'/models')).filter(id=>/^(gpt-|o\d|chat)/.test(id)&&!other.test(id));
  if(service==='grok')ids=newest(await list('https://api.x.ai/v1/models')).filter(id=>/^grok/.test(id)&&!other.test(id));
  if(service==='gemini')ids=(await list('https://generativelanguage.googleapis.com/v1beta/openai/models')).map(m=>m.id.replace(/^models\//,'')).filter(id=>/^gemini/.test(id)&&!other.test(id)).reverse();
  if(service==='openrouter') {
    const known=/^~?(anthropic|openai|x-ai|google|deepseek|mistralai|qwen)\//;
    ids=['openrouter/auto',...newest((await list('https://openrouter.ai/api/v1/models')).filter(m=>known.test(m.id)&&m.supported_parameters?.includes('tools')))];
  }
  if(service==='aiapi') {
    ids=(await list('https://api.aiapi.network/v1/models')).filter(m=>m.type==='text'&&m.features?.includes('tools')).map(m=>m.id);
    ids.sort((a,b)=>(b==='glm-5.3-flash')-(a==='glm-5.3-flash'));
  }
  if(!ids.length)fail('empty');
  return ids.map(String).slice(0,80);
}
async function run(input,show,request=fetch) {
  const saved=input.account||{};
  if(input.do==='login')return {account:input.service==='chatgpt'?await chatgpt(saved,show,request):await openrouter(show,request)};
  if(input.do==='refresh')return {account:await refresh(saved,request)};
  if(input.do==='models')return {models:await models(input.service,saved.key,request)};
  if(input.do==='logout') {
    await json(request,ISSUER+'/api/accounts/oauth/revoke',form({token:saved.refresh,token_type_hint:'refresh_token',client_id:saved.client}));
    return {};
  }
  fail('network');
}
module.exports=run;
if(!module.parent) {
  const line=data=>process.stdout.write(JSON.stringify(data)+'\n');
  const input=JSON.parse(require('node:fs').readFileSync(0,'utf8'));
  run(input,open=>line({open})).then(line).catch(e=>{
    line({error:/^(HTTP \d+|signin|denied|identity|other|plan|empty|timeout)$/.test(e.message)?e.message:'network'});
  });
}

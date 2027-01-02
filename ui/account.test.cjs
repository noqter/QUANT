const test=require('node:test'),assert=require('node:assert/strict'),crypto=require('node:crypto');
const run=require('./account.cjs');
const {publicKey,privateKey}=crypto.generateKeyPairSync('rsa',{modulusLength:2048});
const jwk={...publicKey.export({format:'jwk'}),kid:'one'};
const answer=(body,status=200)=>({ok:status<400,status,json:async()=>body});
const part=data=>Buffer.from(JSON.stringify(data)).toString('base64url');
function signed(claims,key=privateKey) {
  const text=part({alg:'RS256',kid:'one'})+'.'+part(claims);
  return text+'.'+crypto.sign('RSA-SHA256',Buffer.from(text),key).toString('base64url');
}
// Plays the browser and the sign-in service.
async function login({account={},back={},claims={},key,scope='openid chatgpt.tokens.use.direct'}={}) {
  let query,exchange;
  const show=url=>{
    query=Object.fromEntries(new URL(url).searchParams);
    const home=new URL(query.redirect_uri);
    home.search=new URLSearchParams({code:'c',state:query.state,client_id:'oaiapp_1',...back});
    fetch(new URL('/favicon.ico',home)).then(()=>fetch(home));
  };
  const out=await run({do:'login',service:'chatgpt',account},show,async(url,o)=>{
    if(url.endsWith('jwks.json'))return answer({keys:[jwk]});
    exchange=Object.fromEntries(o.body);
    const all={iss:'https://auth.openai.com',aud:'oaiapp_1',exp:Date.now()/1000+60,nonce:query.nonce,sub:'user',email:'a@example.test',...claims};
    return answer({access_token:'at',refresh_token:'rt',id_token:signed(all,key),expires_in:3600,scope});
  });
  return {query,exchange,account:out.account};
}
test('Signs in to ChatGPT and keeps the issued client',async()=>{
  const {query,exchange,account}=await login();
  assert.equal(query.client_id,'dynamic_agent_client');assert.equal(query.agent_name_hint,'QUANT');
  assert.match(query.redirect_uri,/^http:\/\/127\.0\.0\.1:\d+\/auth\/callback$/);
  assert.equal(crypto.createHash('sha256').update(exchange.code_verifier).digest('base64url'),query.code_challenge);
  assert.equal(exchange.client_id,'oaiapp_1');assert.equal(exchange.redirect_uri,query.redirect_uri);
  assert.equal(account.key,'at');assert.equal(account.refresh,'rt');assert.equal(account.name,'a@example.test');
  assert.match(account.host,/^urn:uuid:/);
  const again=await login({account});
  assert.equal(again.query.client_id,'oaiapp_1');assert.equal(again.query.agent_name_hint,undefined);
  assert.equal(again.query.ext_agent_host_id,account.host);
});
test('Refuses a sign-in that does not fit',async()=>{
  const wrong=crypto.generateKeyPairSync('rsa',{modulusLength:2048}).privateKey;
  for(const [input,want] of [
    [{back:{state:'other'}},'identity'],[{back:{error:'access_denied'}},'denied'],[{scope:'openid'},'plan'],[{key:wrong},'identity'],
    [{claims:{nonce:'x'}},'identity'],[{claims:{aud:'x'}},'identity'],[{claims:{iss:'x'}},'identity'],[{claims:{exp:1}},'identity'],
    [{account:{client:'oaiapp_1',subject:'someone else'}},'other'],[{account:{client:'oaiapp_2'}},'identity']
  ])await assert.rejects(login(input),{message:want},JSON.stringify(input));
});
test('Signs in to OpenRouter',async()=>{
  let query,sent;
  const out=await run({do:'login',service:'openrouter'},url=>{
    query=Object.fromEntries(new URL(url).searchParams);fetch(query.callback_url+'?code=c');
  },async(url,o)=>{sent=JSON.parse(o.body);return answer({key:'k'});});
  assert.deepEqual(out,{account:{key:'k'}});
  assert.equal(crypto.createHash('sha256').update(sent.code_verifier).digest('base64url'),query.code_challenge);
});
test('A strange request or a spare connection does not disturb the sign-in',async()=>{
  const http=require('node:http'),net=require('node:net');
  let spare;
  const closed=new Promise(resolve=>{
    run({do:'login',service:'openrouter'},url=>{
      const back=new URL(new URL(url).searchParams.get('callback_url'));
      spare=net.connect(back.port,'localhost');spare.on('error',()=>{});spare.on('close',resolve);
      http.get({host:'localhost',port:back.port,path:'//'},res=>{assert.equal(res.statusCode,404);res.resume();fetch(back+'?code=c');});
    },async()=>answer({key:'k'}));
  });
  const start=Date.now();await closed;
  assert.ok(Date.now()-start<3000);
});
test('A refresh keeps the account and replaces both tokens',async()=>{
  const account={key:'a',refresh:'b',client:'c',host:'h',subject:'s',name:'n',identity:'i'};
  const out=await run({do:'refresh',account},null,async()=>answer({access_token:'a2',refresh_token:'b2',expires_in:3600}));
  assert.deepEqual({...out.account,expires:0},{...account,key:'a2',refresh:'b2',expires:0});
  await assert.rejects(run({do:'refresh',account},null,async()=>answer({error:'invalid_grant'},400)),{message:'signin'});
  await assert.rejects(run({do:'refresh',account},null,async()=>answer({},503)),{message:'HTTP 503'});
  await assert.rejects(run({do:'refresh',account},null,async()=>({ok:true,status:200,json:async()=>{throw Error('cut');}})),{message:'network'});
});
test('Lists only models that can chat',async()=>{
  const list=(service,body)=>run({do:'models',service,account:{key:'k'}},null,async()=>answer(body)).then(o=>o.models);
  assert.deepEqual(await list('chatgpt',{models:[{slug:'a',visibility:'list'},{slug:'b',visibility:'hide'}]}),['a']);
  assert.deepEqual(await list('claude',{data:[{id:'claude-opus-1'},{id:'claude-sonnet-1'}]}),['claude-sonnet-1','claude-opus-1']);
  assert.deepEqual(await list('openai',{data:[{id:'gpt-1',created:1},{id:'gpt-2',created:2},{id:'gpt-2-audio',created:3},{id:'dall-e',created:4}]}),['gpt-2','gpt-1']);
  assert.deepEqual(await list('openrouter',{data:[{id:'x-ai/grok',supported_parameters:['tools']},{id:'openai/old',supported_parameters:[]}]}),['openrouter/auto','x-ai/grok']);
  assert.deepEqual(await list('aiapi',{data:[{id:'gpt-a',type:'text',features:['tools']},{id:'glm-5.3-flash',type:'text',features:['tools']},{id:'plain',type:'text',features:[]},{id:'picture',type:'image'}]}),['glm-5.3-flash','gpt-a']);
  await assert.rejects(list('grok',{data:[]}),{message:'empty'});
});

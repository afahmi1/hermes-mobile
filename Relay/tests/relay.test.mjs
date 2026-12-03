import test from 'node:test';
import assert from 'node:assert/strict';
import {generateKeyPairSync, sign, verify} from 'node:crypto';
import worker, {Device} from '../worker.mjs';
import {signJWT} from '../apns.mjs';

const keys = generateKeyPairSync('ec', {namedCurve:'P-256'});
const env = {AUTH_KEY:Buffer.alloc(32,17).toString('base64'), ROUTING_KEY:Buffer.alloc(32,42).toString('base64'), APPLE_TEAM:'team', APNS_KEY_ID:'key', APNS_KEY:keys.privateKey.export({format:'pem',type:'pkcs8'})};
test('ES256 provider token uses a raw P-256 signature', async () => {
  const [header, payload, signature] = (await signJWT(env, 123)).split('.');
  assert.deepEqual(JSON.parse(Buffer.from(header,'base64url')), {alg:'ES256',kid:'key'});
  assert.deepEqual(JSON.parse(Buffer.from(payload,'base64url')), {iss:'team',iat:123});
  assert.ok(verify('sha256', Buffer.from(header+'.'+payload),
    {key:keys.publicKey,dsaEncoding:'ieee-p1363'},Buffer.from(signature,'base64url')));
});

test('device possession, send limits, priority, retries and invalidation', async () => {
  const values = new Map();
  const storage = {list:({prefix})=>new Map([...values].filter(([k])=>k.startsWith(prefix))), get:k=>values.get(k), put:(k,v)=>values.set(k,v), delete:k=>values.delete(k),
    transaction:fn=>fn(storage),getAlarm:()=>null,setAlarm:()=>{}};
  const jobs = [];
  let last, collapse, status = 200;
  const device = new Device({storage}, {...env, URGENT:{send:j=>jobs.push(j)},
    DEVICES:{idFromName:k=>k,get:()=>({fetch:()=>new Response()})},
    APNS_STUB:{fetch:async req=>{last=await req.json();collapse=req.headers.get("apns-collapse-id");return Response.json({}, {status});}}});
  const post = (path,data,key='') => device.fetch(new Request('https://example'+path, {
    method:'POST',headers:{authorization:'Bearer '+key},body:JSON.stringify(data)}));
  const id = 'a'.repeat(64), nonce = 'b'.repeat(64);
  const jwk = keys.publicKey.export({format:'jwk'});
  const signingKey = Buffer.concat([Buffer.from([4]),Buffer.from(jwk.x,'base64url'),Buffer.from(jwk.y,'base64url')]).toString('base64');
  assert.equal((await post('/register',{id,token:id,scope:id,nonce,signingKey,environment:'sandbox'})).status,202);
  assert.equal((await post('/confirm',{nonce,proof:'wrong'})).status,403);
  const proof = last.relayChallenge;
  const signature = sign('sha256',Buffer.from([id,nonce,proof].join('/')),
    {key:keys.privateKey,dsaEncoding:'ieee-p1363'}).toString('base64');
  assert.equal((await post('/confirm',{id,nonce,proof,signature:'bad'})).status,403);
  const {send,revoke} = await (await post('/confirm',{id,nonce,proof,signature})).json();
  assert.ok(send && revoke);
  const data = {id, message:id, urgent:true, sealed:'A'.repeat(120)};
  assert.equal((await post('/send',data,'wrong')).status,403);
  assert.equal((await post('/send',{...data,sealed:'B'.repeat(4100)},send)).status,413);
  for(let i=0;i<60;i++) assert.equal((await post('/send',{...data,message:i.toString(16).padStart(3,'0')+'1'.repeat(61)},send)).status,202);
  assert.equal((await post('/send',data,send)).status,429);
  const day = Math.floor(Date.now()/86400000);
  values.delete('device');
  for (const key of values.keys()) if (key.startsWith('limit:')) values.delete(key);
  for (const [lane, count] of [['urgent',100],['ordinary',300]]) {
    values.set('daily:'+lane,{day,count});
    const response = await post('/send',{...data,urgent:lane==='urgent'},send);
    assert.equal(response.status,429);
    assert.equal((await response.json()).reason,'device_daily_limit');
  }
  values.set('daily:urgent',{day:day-1,count:100});
  assert.equal((await post('/send',data,send)).status,202);
  const edgeEnv = {...env, REQUEST_LIMIT:{limit:()=>({success:true})}, DEVICES:{
    idFromName:id=>id,get:()=>({fetch:(url,options)=>device.fetch(new Request(url,options))})}};
  const edge = (path,id,token,e=edgeEnv)=>worker.fetch(new Request('https://example'+path,{
    method:'POST',headers:{authorization:'Bearer '+token},body:JSON.stringify({id})}),e);
  assert.equal((await edge('/verify',id,send)).status,200);
  const noObject = {...edgeEnv,DEVICES:null};
  for (const [path,route,key] of [['/verify',id,''],['/send','f'.repeat(64),send],
    ['/revoke',id,send],['/verify',id,revoke],['/confirm',id,''],['/send',id,'0'.repeat(72)]])
    assert.equal((await edge(path,route,key,noObject)).status,403);
  const unread = {url:'https://example/register',method:'POST',headers:new Headers(),
    get body(){throw Error('read before IP limit')}};
  assert.equal((await worker.fetch(unread,{REQUEST_LIMIT:{limit:()=>({success:false})}})).status,429);
  status=429;
  assert.equal((await post('/deliver',jobs[0])).status,503);
  status=503;
  assert.equal((await post('/deliver',jobs[0])).status,503);
  status=410;
  await post('/deliver',jobs[0]);
  assert.equal(last.aps.alert.body,'New activity in Prometheus');
  assert.equal(last.sealed,data.sealed);
  assert.equal(collapse,jobs[0].message);
  assert.equal((await post('/send',data,send)).status,403);
  assert.ok(![...values.keys()].some(key => key.startsWith('send:')));
  assert.equal((await worker.fetch(new Request('https://example/deliver',{method:'POST',body:'{}'}),{REQUEST_LIMIT:{limit:()=>({success:true})}})).status,404);
});

test('daily budget reserves queue operations for approvals and questions', async () => {
  const values = new Map();
  const tx = {get:k=>values.get(k),put:(k,v)=>values.set(k,v)};
  const meter = new Device({storage:{transaction:fn=>fn(tx)}},{});
  const take = async (units, urgent, id='device') => (await meter.fetch(new Request('https://device/budget',{
    method:'POST',body:JSON.stringify({units,urgent,id})
  }))).status;
  assert.equal(await take(8100,false),200);
  assert.equal(await take(3,false),429);
  assert.equal(await take(30,true),200);
  assert.equal(await take(1,true),429);
  for(let i=0;i<29;i++) assert.equal(await take(30,true,String(i)),200);
  assert.equal(await take(1,true),429);
});
test('queue acknowledges success and delays transient failures', async () => {
  const outcomes=[];
  const env={DEVICES:{idFromName:id=>id,get:()=>({fetch:path=>new Response(null,{
    status:path.endsWith('/budget')?200:503
  })})}};
  const message={body:{id:'test',urgent:true},attempts:2,retry:delay=>outcomes.push(delay),ack:()=>outcomes.push('ack')};
  await worker.queue({messages:[message]},env);
  env.DEVICES.get=()=>({fetch:()=>new Response()});
  await worker.queue({messages:[message]},env);
  assert.deepEqual(outcomes,[{delaySeconds:4},'ack']);
});

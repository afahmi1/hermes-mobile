import test from 'node:test';
import assert from 'node:assert/strict';
import {generateKeyPairSync, sign, verify} from 'node:crypto';
import worker, {Device} from '../worker.mjs';
import {deliver, signJWT} from '../apns.mjs';

const keys = generateKeyPairSync('ec', {namedCurve:'P-256'});
const env = {AUTH_KEY:Buffer.alloc(32,17).toString('base64'), ROUTING_KEY:Buffer.alloc(32,42).toString('base64'), APPLE_TEAM:'team', APNS_KEY_ID:'key', APNS_KEY:keys.privateKey.export({format:'pem',type:'pkcs8'})};
test('ES256 provider token uses a raw P-256 signature', async () => {
  const [header, payload, signature] = (await signJWT(env, 123)).split('.');
  assert.deepEqual(JSON.parse(Buffer.from(header,'base64url')), {alg:'ES256',kid:'key'});
  assert.deepEqual(JSON.parse(Buffer.from(payload,'base64url')), {iss:'team',iat:123});
  assert.ok(verify('sha256', Buffer.from(header+'.'+payload),
    {key:keys.publicKey,dsaEncoding:'ieee-p1363'},Buffer.from(signature,'base64url')));
});

test('APNs delivery caches a token for its signing identity and refreshes an expired token once', async () => {
  const headers = [];
  const expirations = [];
  let expire = false;
  const stub = {fetch: req => {
    headers.push(req.headers.get('authorization'));
    expirations.push(Number(req.headers.get('apns-expiration')));
    if (expire) {
      expire = false;
      return Response.json({reason:'ExpiredProviderToken'}, {status:403});
    }
    return new Response();
  }};
  const first = {...env, APNS_STUB:stub};
  const longExpiry = Math.floor(Date.now() / 1000) + 86400;
  await deliver(first, 'device', 'sandbox', {}, false, null, longExpiry);
  assert.ok(expirations[0] <= Math.floor(Date.now() / 1000) + 600);
  await deliver(first, 'device', 'sandbox', {});
  assert.equal(headers[0], headers[1]);
  expire = true;
  assert.equal((await deliver(first, 'device', 'sandbox', {})).status, 200);
  assert.equal(headers[2], headers[0]);
  assert.notEqual(headers[3], headers[2]);
  await deliver({...first, APNS_KEY_ID:'replacement'}, 'device', 'sandbox', {});
  const [, jwt] = headers[4].split(' ');
  assert.equal(JSON.parse(Buffer.from(jwt.split('.')[0], 'base64url')).kid, 'replacement');
});

test('device possession, send limits, priority, retries and invalidation', async t => {
  const now = Date.now();
  t.mock.method(Date, 'now', () => now);
  const values = new Map();
  const storage = {list:({prefix})=>new Map([...values].filter(([k])=>k.startsWith(prefix))), get:k=>values.get(k), put:(k,v)=>values.set(k,v), delete:k=>values.delete(k),
    transaction:fn=>fn(storage),getAlarm:()=>null,setAlarm:()=>{}};
  const jobs = [];
  let last, collapse, expiration, status = 200, posts = 0, rejectAdmission = false, failQueue = false;
  let started, blocked;
  const device = new Device({storage}, {...env, URGENT:{send:j=>jobs.push(j)},
    NORMAL:{send: job => { if (failQueue) throw Error('queue unavailable'); jobs.push(job); }},
    DEVICES:{idFromName:k=>k,get:()=>({fetch:()=>rejectAdmission ?
      Response.json({reason:'queue_daily_limit'}, {status:429}) : new Response()})},
    APNS_STUB:{fetch:async req=>{
      posts++;
      last = await req.json();
      collapse = req.headers.get('apns-collapse-id');
      expiration = req.headers.get('apns-expiration');
      if (blocked) { started(); await blocked; }
      return Response.json({}, {status});
    }}});
  const post = (path,data,key='') => device.fetch(new Request('https://example'+path, {
    method:'POST',headers:{authorization:'Bearer '+key},body:JSON.stringify(data)}));
  const id = 'a'.repeat(64), nonce = 'b'.repeat(64);
  const jwk = keys.publicKey.export({format:'jwk'});
  const signingKey = Buffer.concat([Buffer.from([4]),Buffer.from(jwk.x,'base64url'),Buffer.from(jwk.y,'base64url')]).toString('base64');
  assert.equal((await post('/register',{id,token:id,scope:id,nonce,signingKey:'A'.repeat(87)+'=',environment:'sandbox'})).status,400);
  assert.equal(posts, 0);
  assert.equal(values.size, 0);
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
  assert.equal((await post('/send',{...data,sealed:'A'.repeat(121)},send)).status,413);
  assert.equal((await post('/send',{...data,urgent:'false'},send)).status,400);
  assert.equal((await post('/send',{...data,ttl:0},send)).status,400);
  rejectAdmission = true;
  const rejected = await post('/send',data,send);
  assert.equal(rejected.status, 429);
  assert.equal((await rejected.json()).reason, 'queue_daily_limit');
  rejectAdmission = false;
  failQueue = true;
  assert.equal((await post('/send',{...data,urgent:false},send)).status,503);
  assert.equal(values.get('daily:ordinary').count, 0);
  assert.equal(values.get('daily:urgent').count, 0);
  failQueue = false;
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
  assert.equal((await post('/send',{...data,ttl:20},send)).status,202);
  const fresh = jobs.at(-1);
  assert.equal(fresh.expires, (Math.floor(now / 1000) + 20) * 1000);
  const before = posts;
  assert.equal((await post('/deliver',{...fresh,created:now-1})).status,200);
  assert.equal(posts, before);
  let unblock;
  blocked = new Promise(resolve => { unblock = resolve; });
  const reachedAPNs = new Promise(resolve => { started = resolve; });
  const first = post('/deliver',fresh);
  await reachedAPNs;
  const duplicate = post('/deliver',fresh);
  // Let the duplicate enter while the first APNs request is still outstanding.
  await new Promise(resolve => setImmediate(resolve));
  unblock();
  assert.deepEqual((await Promise.all([first,duplicate])).map(r => r.status), [200,200]);
  assert.equal(posts, before + 1);
  assert.equal(expiration, String(Math.floor(now / 1000) + 20));
  blocked = null;
  const edgeEnv = {...env, REQUEST_LIMIT:{limit:()=>({success:true})}, DEVICES:{
    idFromName:id=>id,get:()=>({fetch:(url,options)=>device.fetch(new Request(url,options))})}};
  const edge = (path,id,token,e=edgeEnv)=>worker.fetch(new Request('https://example'+path,{
    method:'POST',headers:{authorization:'Bearer '+token},body:JSON.stringify({id})}),e);
  assert.equal((await edge('/verify',id,send)).status,200);
  const noObject = {...edgeEnv,DEVICES:null};
  const register = body => worker.fetch(new Request('https://example/register',{method:'POST',body}),
    {...noObject,REGISTRATION_LIMIT:{limit:()=>({success:true})}});
  assert.equal((await register('[]')).status,400);
  assert.equal((await register(JSON.stringify({token:id, scope:[id], nonce, signingKey, environment:'sandbox'}))).status,400);
  assert.equal((await register(JSON.stringify({token:id, scope:id, nonce:[nonce], signingKey, environment:'sandbox'}))).status,400);
  const malformed = Buffer.from(JSON.stringify({token:id, scope:id, nonce, signingKey, environment:'sandbox', extra:'x'}));
  malformed[malformed.length-3] = 0xff;
  assert.equal((await register(malformed)).status,400);
  for (const [path,route,key] of [['/verify',id,''],['/send','f'.repeat(64),send],
    ['/revoke',id,send],['/verify',id,revoke],['/confirm',id,''],['/send',id,'0'.repeat(72)]])
    assert.equal((await edge(path,route,key,noObject)).status,403);
  const unread = {url:'https://example/register',method:'POST',headers:new Headers(),
    get body(){throw Error('read before IP limit')}};
  assert.equal((await worker.fetch(unread,{REQUEST_LIMIT:{limit:()=>({success:false})}})).status,429);
  const legacyJob = {...jobs[0], expires:jobs[0].created + 600000};
  delete legacyJob.created;
  delete legacyJob.expiration;
  status=429;
  assert.equal((await post('/deliver',legacyJob)).status,503);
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

test('a stalled phone does not block other phones or reorder its own batch', async () => {
  let release;
  const stalled = new Promise(resolve => { release = resolve; });
  const started = [], outcomes = [];
  let active = 0, peak = 0;
  const env = {DEVICES:{idFromName:id => id, get:id => ({
    async fetch(path, options) {
      if (path.endsWith('/budget')) return new Response();
      const job = JSON.parse(options.body);
      started.push(job.index);
      peak = Math.max(peak, ++active);
      if (id === 'slow') await stalled;
      active--;
      if (id === 'lost') throw Error('unavailable');
      return new Response();
    }
  })}};
  const messages = ['slow','slow','fast','lost','a','b','c','d','e','f'].map((id, index) => ({
    body:{id,index}, attempts:1,
    ack:() => outcomes.push(index),
    retry:({delaySeconds}) => outcomes.push([index,delaySeconds])
  }));
  const work = worker.queue({messages}, env);
  await new Promise(resolve => setImmediate(resolve));
  const beforeRelease = started.slice();
  release();
  await work;
  assert.ok(beforeRelease.includes(2), 'fast device waited for slow device');
  assert.ok(!beforeRelease.includes(1), 'same device raced its first job');
  assert.ok(peak <= 4);
  assert.equal(outcomes.length, messages.length);
  assert.ok(outcomes.indexOf(0) < outcomes.indexOf(1));
  assert.deepEqual(outcomes.filter(Array.isArray), [[3,2]]);
});

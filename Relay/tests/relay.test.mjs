import test from 'node:test';
import assert from 'node:assert/strict';
import {generateKeyPairSync, sign, verify} from 'node:crypto';
import worker, {Device} from '../worker.mjs';
import {signJWT} from '../apns.mjs';

const keys = generateKeyPairSync('ec', {namedCurve:'P-256'});
const env = {ROUTING_KEY:Buffer.alloc(32,42).toString('base64'), APPLE_TEAM:'team', APNS_KEY_ID:'key', APNS_KEY:keys.privateKey.export({format:'pem',type:'pkcs8'})};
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
    transaction:fn=>fn(storage),setAlarm:()=>{}};
  const jobs = [];
  let last, status = 200;
  const device = new Device({storage}, {...env, URGENT:{send:j=>jobs.push(j)},
    APNS_STUB:{fetch:async req=>{last=await req.json();return Response.json({}, {status});}}});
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
  const data = {id, urgent:true, sealed:'A'.repeat(120)};
  assert.equal((await post('/send',data,'wrong')).status,403);
  assert.equal((await post('/send',{...data,sealed:'B'.repeat(4100)},send)).status,413);
  for(let i=0;i<60;i++) assert.equal((await post('/send',data,send)).status,202);
  assert.equal((await post('/send',data,send)).status,429);
  status=429;
  assert.equal((await post('/deliver',jobs[0])).status,503);
  status=503;
  assert.equal((await post('/deliver',jobs[0])).status,503);
  status=410;
  await post('/deliver',jobs[0]);
  assert.equal(last.aps.alert.body,'New activity in Prometheus');
  assert.equal(last.sealed,data.sealed);
  assert.equal((await post('/send',data,send)).status,403);
  assert.ok(![...values.keys()].some(key => key.startsWith('send:')));
  assert.equal((await worker.fetch(new Request('https://example/deliver',{method:'POST',body:'{}'}),{})).status,404);
});

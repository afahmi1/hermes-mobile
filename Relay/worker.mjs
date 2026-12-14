import {protect, recover} from './routing.mjs';
import {deliver} from './apns.mjs';

const reply = (status, value = {}) => Response.json(value, {status, headers: {'cache-control': 'no-store'}});
const digest = async value => Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256',
  new TextEncoder().encode(value))), b => b.toString(16).padStart(2, '0')).join('');
const fallback = sealed => ({aps: {alert: {title: 'Prometheus', body: 'New activity in Prometheus'},
  'mutable-content': 1}, sealed});

const hex = bytes => Array.from(bytes, b => b.toString(16).padStart(2, '0')).join('');
const utf8 = new TextEncoder();
const raw = encoded => Uint8Array.from(atob(encoded), c => c.charCodeAt(0));
const registrationKey = encoded => crypto.subtle.importKey('raw', raw(encoded),
  {name:'ECDSA', namedCurve:'P-256'}, false, ['verify']);
const credentialFormat = /^[0-9a-f]{72}$/;
const dayLength = 86400000;
const deliveryWindow = 600000;
async function signature(env, id, purpose, nonce) {
  const key = await crypto.subtle.importKey('raw', raw(env.AUTH_KEY), {name:'HMAC', hash:'SHA-256'}, false, ['sign']);
  const mac = await crypto.subtle.sign('HMAC', key, new TextEncoder().encode([id,purpose,nonce].join('/')));
  return hex(new Uint8Array(mac, 0, 16));
}
async function issue(env, id, purpose) {
  const nonce = hex(crypto.getRandomValues(new Uint8Array(20)));
  return nonce + await signature(env, id, purpose, nonce);
}
async function authentic(env, id, purpose, token) {
  if (typeof token !== 'string' || !credentialFormat.test(token)) return false;
  const expected = await signature(env, id, purpose, token.slice(0,40));
  const actual = token.slice(40);
  if (crypto.subtle.timingSafeEqual) return crypto.subtle.timingSafeEqual(utf8.encode(expected), utf8.encode(actual));
  let difference = 0;
  for (let i = 0; i < expected.length; i++) difference |= expected.charCodeAt(i) ^ actual.charCodeAt(i);
  return difference === 0;
}

async function readBody(request) {
  const reader = request.body?.getReader();
  if (!reader) return null;
  const buf = new Uint8Array(8192);
  let length = 0;
  while (true) {
    const {done, value} = await reader.read();
    if (done) break;
    if (length + value.length > buf.length) { await reader.cancel(); return null; }
    buf.set(value, length);
    length += value.length;
  }
  try { return JSON.parse(new TextDecoder('utf-8', {fatal:true}).decode(buf.subarray(0, length))); } catch { return null; }
}

// Queue operations are shared by both lanes. Reserve 10% for urgent work and
// leave 1,000 of the provider's daily operations for redelivery and UTC rollover.
async function budget(env, units, urgent, id) {
  const meter = env.DEVICES.get(env.DEVICES.idFromName('queue-budget-v1'));
  const response = await meter.fetch('https://device/budget', {
    method: 'POST', body: JSON.stringify({units, urgent, id})
  });
  return response.ok ? null : (await response.json()).reason;
}

export default {
  async fetch(request, env) {
    const path = new URL(request.url).pathname;
    const ip = request.headers.get('CF-Connecting-IP') || 'local';
    if (!(await env.REQUEST_LIMIT.limit({key: ip})).success) return reply(429, {reason:'ip_limit'});
    if (path === '/health' && request.method === 'GET') return reply(200, {version: 1});
    if (request.method !== 'POST') return reply(405);
    if (!['/register','/confirm','/send','/revoke','/verify'].includes(path)) return reply(404);
    const protectedPath = ['/send','/verify','/revoke'].includes(path);
    const token = request.headers.get('authorization')?.match(/^Bearer ([0-9a-f]{72})$/)?.[1];
    if (protectedPath && !token) return reply(403);
    if (path === '/register' && !(await env.REGISTRATION_LIMIT.limit({key: ip})).success) return reply(429);
    const data = await readBody(request);
    if (!data || typeof data !== 'object' || Array.isArray(data)) return reply(400);
    let id = data.id;
    if (path === '/register') {
      if (typeof data.token !== 'string' || !/^(?:[a-f0-9]{2}){16,256}$/.test(data.token) ||
          !['sandbox', 'production'].includes(data.environment) ||
          typeof data.signingKey !== 'string' || !/^[A-Za-z0-9+/]{87}=$/.test(data.signingKey) ||
          typeof data.scope !== 'string' || !/^[a-f0-9]{64}$/.test(data.scope) ||
          typeof data.nonce !== 'string' || !/^[a-f0-9]{64}$/.test(data.nonce)) return reply(400);
      id = await digest(data.environment + '/' + data.token);
    } else {
      if (typeof id !== 'string' || !/^[a-f0-9]{64}$/.test(id)) return reply(404);
      const purpose = path === '/verify' ? 'send' : path.slice(1);
      if (!await authentic(env, id, purpose, protectedPath ? token : data.proof)) return reply(403);
    }
    return env.DEVICES.get(env.DEVICES.idFromName(id)).fetch('https://device' + path, {
      method: 'POST', headers: {authorization: request.headers.get('authorization') || ''},
      body: JSON.stringify({...data, id})
    });
  },
  async queue(batch, env) {
    // Keep a device's jobs ordered in this batch while other phones make progress.
    const devices = new Map();
    for (const message of batch.messages) {
      const id = message.body.id;
      if (!devices.has(id)) devices.set(id, []);
      devices.get(id).push(message);
    }
    const pending = devices.values();
    async function drain() {
      for (const messages of pending) {
        for (const message of messages) await deliverMessage(message, env);
      }
    }
    await Promise.all(Array.from({length: Math.min(4, devices.size)}, drain));
  }
};

async function deliverMessage(message, env) {
  const job = message.body;
  const device = env.DEVICES.get(env.DEVICES.idFromName(job.id));
  let response;
  try {
    response = await device.fetch('https://device/deliver', {method: 'POST', body: JSON.stringify(job)});
  } catch { /* Transport errors take the same backoff as transient APNs failures. */ }
  if ((!response || response.status >= 500) && message.attempts <= 8 &&
      !await budget(env, 1, job.urgent, job.id).catch(() => 'unavailable')) {
    message.retry({delaySeconds: Math.min(300, 2 ** message.attempts)});
  } else {
    message.ack();
  }
}

export class Device {
  constructor(state, env) { this.storage = state.storage; this.env = env; this.delivering = new Map(); }
  async limit(key, max, period) {
    const bucket = Math.floor(Date.now() / period);
    return this.storage.transaction(async tx => {
      const old = await tx.get(key);
      const count = old?.bucket === bucket ? old.count : 0;
      if (count >= max) return false;
      await tx.put(key, {bucket, count: count + 1});
      return true;
    });
  }
  async schedule(tx, at) {
    const alarm = await tx.getAlarm();
    if (alarm === null || alarm > at) await tx.setAlarm(at);
  }

  async fetch(request) {
    const data = await request.json();
    const path = new URL(request.url).pathname;
    if (path === '/budget') {
      const day = Math.floor(Date.now() / dayLength);
      const allowed = await this.storage.transaction(async tx => {
        const entry = await tx.get('queue-operations');
        const used = entry?.day === day ? entry.used : 0;
        if (used + data.units > (data.urgent ? 9000 : 8100)) return 'queue_daily_limit';
        const reserved = Math.max(0, used + data.units - Math.max(used, 8100));
        if (reserved) {
          const key = 'reserve:' + data.id;
          const record = await tx.get(key);
          const count = record?.day === day ? record.count : 0;
          if (count + reserved > 30) return 'device_urgent_reserve_limit';
          await tx.put(key, {day, count:count + reserved});
        }
        await tx.put('queue-operations', {day, used: used + data.units});
        return null;
      });
      return allowed ? reply(429, {reason:allowed}) : reply(200);
    }
    if (path === '/register') {
      try { await registrationKey(data.signingKey); } catch { return reply(400); }
      if (!await this.limit('registrations', 5, 3600000)) return reply(429);
      const proof = await issue(this.env, data.id, 'confirm');
      const pending = {proof: await digest(proof), nonce: data.nonce, scope: data.scope, signingKey: data.signingKey,
        ticket: await protect(this.env, data.token), environment: data.environment, expires: Date.now() + deliveryWindow};
      await this.storage.transaction(async tx => {
        await tx.put('pending', pending);
        await this.schedule(tx, pending.expires);
      });
      const response = await deliver(this.env, data.token, data.environment,
        {aps: {'content-available': 1}, relayChallenge: proof, relayNonce: data.nonce}, true);
      return response.ok ? reply(202, {id: data.id}) : reply(503);
    }
    if (path === '/confirm') {
      const proof = await digest(String(data.proof));
      const pending = await this.storage.get('pending');
      if (!pending || pending.expires <= Date.now() || pending.proof !== proof || pending.nonce !== data.nonce) return reply(403);
      try {
        const key = await registrationKey(pending.signingKey);
        const signed = new TextEncoder().encode([data.id, data.nonce, data.proof].join('/'));
        if (!await crypto.subtle.verify({name: 'ECDSA', hash: 'SHA-256'}, key, raw(data.signature), signed))
          return reply(403);
      } catch { return reply(403); }
      const send = await issue(this.env, data.id, 'send'), revoke = await issue(this.env, data.id, 'revoke');
      const registration = {send: await digest(send), revoke: await digest(revoke)};
      const success = await this.storage.transaction(async tx => {
        const p = await tx.get('pending');
        if (!p || p.expires <= Date.now() || p.proof !== proof || p.nonce !== data.nonce) return false;
        const previous = await tx.get('scope:' + p.scope);
        if (previous) await this.erase(tx, previous);
        const record = {...registration, scope: p.scope, ticket: p.ticket, environment: p.environment};
        await tx.put('scope:' + p.scope, record.send);
        await tx.put('revoke:' + record.revoke, record.send);
        await tx.put('send:' + record.send, record);
        await tx.delete('pending');
        return true;
      });
      return success ? reply(200, {send, revoke}) : reply(403);
    }

    if (path === '/deliver') {
      // Concurrent queue redeliveries share the APNs result, even while network I/O opens the input gate.
      const key = data.receipt + ':' + data.expires;
      let delivery = this.delivering.get(key);
      if (!delivery) {
        delivery = this.deliver(data).finally(() => this.delivering.delete(key));
        this.delivering.set(key, delivery);
      }
      return reply(await delivery);
    }
    const credential = await digest(request.headers.get('authorization')?.replace(/^Bearer /, '') || '');
    if (path === '/revoke') {
      await this.storage.transaction(async tx => {
        const generation = await tx.get('revoke:' + credential);
        if (generation) await this.erase(tx, generation);
      });
      return reply(200);
    }
    const r = await this.storage.get('send:' + credential);
    if (r?.send !== credential) return reply(403);
    if (path === '/verify') return reply(200);
    if (path !== '/send') return reply(404);
    if (typeof data.sealed !== 'string' || data.sealed.length < 84 || data.sealed.length % 4 !== 0 ||
        JSON.stringify(fallback(data.sealed)).length > 4096 || !/^[A-Za-z0-9+/]+={0,2}$/.test(data.sealed)) return reply(413);
    if (typeof data.message !== 'string' || !/^[0-9a-f]{64}$/.test(data.message)) return reply(400);
    if (data.ttl !== undefined && (!Number.isInteger(data.ttl) || data.ttl < 1 || data.ttl > 86400)) return reply(400);
    if (data.urgent !== undefined && typeof data.urgent !== 'boolean') return reply(400);
    const receipt = 'result:' + credential + ':' + data.message;
    const now = Date.now();
    const expiration = Math.floor(now / 1000) + (data.ttl ?? 600);
    const expires = now + dayLength;
    const expiryKey = 'expiry:' + expires + ':' + receipt;
    const bucket = Math.floor(now / 60000);
    const senderKey = 'limit:' + credential;
    const dailyKey = data.urgent === true ? 'daily:urgent' : 'daily:ordinary';
    const day = Math.floor(now / dayLength);
    const status = await this.storage.transaction(async tx => {
      if (!await tx.get('send:' + credential)) return 403;
      const previous = await tx.get(receipt);
      if (previous && previous.expires > now && (previous.status !== 202 || now - previous.created < deliveryWindow)) {
        if (previous.status === 202 && now - previous.created > 30000) return 503;
        return previous.status;
      }
      const device = await tx.get('device');
      const sender = await tx.get(senderKey);
      const deviceCount = device?.bucket === bucket ? device.count : 0;
      const senderCount = sender?.bucket === bucket ? sender.count : 0;
      if (deviceCount >= 90 || senderCount >= 60) return 429;
      const daily = await tx.get(dailyKey);
      const count = daily?.day === day ? daily.count : 0;
      if (count >= (data.urgent === true ? 100 : 300)) return 'device_daily_limit';
      await tx.put(dailyKey, {day, count:count + 1});
      await tx.put('device', {bucket, count: deviceCount + 1});
      await tx.put(senderKey, {bucket, count: senderCount + 1});
      await tx.put(receipt, {message: data.message, created: now, expires, status: 202});
      await tx.put(expiryKey, receipt);
      await this.schedule(tx, expires);
      return 0;
    });
    if (status === 'device_daily_limit') return reply(429, {reason:status});
    if (status) return reply(status, status === 200 ? {apns: 200} : {});
    const queue = data.urgent === true ? this.env.URGENT : this.env.NORMAL;
    let rejection;
    try {
      rejection = await budget(this.env, 3, data.urgent === true, data.id);
      if (!rejection) {
        await queue.send({id: data.id, urgent: data.urgent === true, generation: r.send, sealed: data.sealed, message: data.message,
          receipt, created: now, expires: Math.min(now + deliveryWindow, expiration * 1000), expiration});
        return reply(202);
      }
    } catch { /* Failed queue admissions don't count against this device's limits. */ }
    await this.storage.transaction(async tx => {
      if ((await tx.get(receipt))?.created !== now) return;
      await tx.delete(receipt);
      await tx.delete(expiryKey);
      for (const key of ['device', senderKey]) {
        const record = await tx.get(key);
        if (record?.bucket === bucket) await tx.put(key, {bucket, count: record.count - 1});
      }
      const daily = await tx.get(dailyKey);
      if (daily?.day === day) await tx.put(dailyKey, {day, count: daily.count - 1});
    });
    return rejection ? reply(429, {reason: rejection}) : reply(503);
  }
  async deliver(data) {
    const created = data.created ?? data.expires - deliveryWindow; // already-queued jobs from v1
    const existing = await this.storage.get(data.receipt);
    if (existing?.created !== created || existing.message !== data.message || existing.status !== 202) return 200;
    const r = await this.storage.get('send:' + data.generation);
    if (!r || Date.now() >= data.expires) return 200;
    const token = await recover(this.env, r.ticket);
    if (Date.now() >= data.expires || !await this.storage.get('send:' + data.generation)) return 200;
    const response = await deliver(this.env, token, r.environment, fallback(data.sealed), false, data.message, data.expiration);
    if (response.status === 429 || response.status >= 500) return 503;
    const reason = response.ok ? '' : (await response.json().catch(() => ({})))?.reason;
    await this.storage.transaction(async tx => {
      if ((await tx.get(data.receipt))?.created !== created) return;
      if ((response.status === 410 || reason === 'BadDeviceToken') && await tx.get('send:' + r.send)) {
        for (const generation of (await tx.list({prefix: 'scope:'})).values()) await this.erase(tx, generation);
      }
      await tx.put(data.receipt, {...existing, status: response.ok ? 200 : 422});
    });
    return 200;
  }
  async erase(tx, generation) {
    const r = await tx.get('send:' + generation);
    if (!r) return;
    for (const key of ['scope:' + r.scope, 'send:' + generation, 'revoke:' + r.revoke, 'limit:' + generation])
      await tx.delete(key);
  }
  async alarm() {
    await this.storage.transaction(async tx => {
      const p = await tx.get('pending');
      const now = Date.now();
      if (p && p.expires <= now) await tx.delete('pending');
      else if (p) await this.schedule(tx, p.expires);
      const entries = await tx.list({prefix: 'expiry:', limit: 128});
      for (const [key, receipt] of entries) {
        const expiry = Number(key.split(':')[1]);
        if (expiry > now) { await this.schedule(tx, expiry); return; }
        if ((await tx.get(receipt))?.expires <= now) await tx.delete(receipt);
        await tx.delete(key);
      }
      if (entries.size === 128) await this.schedule(tx, now + 1000);
    });
  }
}

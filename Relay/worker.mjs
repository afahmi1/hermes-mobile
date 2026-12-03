import {protect, recover} from './routing.mjs';
import {deliver} from './apns.mjs';

const reply = (status, value = {}) => Response.json(value, {status, headers: {'cache-control': 'no-store'}});
const random = () => crypto.randomUUID() + crypto.randomUUID();
const digest = async value => Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256',
  new TextEncoder().encode(value))), b => b.toString(16).padStart(2, '0')).join('');
const fallback = sealed => ({aps: {alert: {title: 'Prometheus', body: 'New activity in Prometheus'},
  'mutable-content': 1}, sealed});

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
  try { return JSON.parse(new TextDecoder().decode(buf.subarray(0, length))); } catch { return null; }
}

export default {
  async fetch(request, env) {
    const path = new URL(request.url).pathname;
    if (path === '/health' && request.method === 'GET') return reply(200, {version: 1});
    if (request.method !== 'POST') return reply(405);
    const data = await readBody(request);
    if (!data || typeof data !== 'object') return reply(400);
    let id = data.id;
    if (path === '/register') {
      if (typeof data.token !== 'string' || !/^(?:[a-f0-9]{2}){16,256}$/.test(data.token) ||
          !['sandbox', 'production'].includes(data.environment) ||
          typeof data.signingKey !== 'string' || !/^[A-Za-z0-9+/]{87}=$/.test(data.signingKey) ||
          !/^[a-f0-9]{64}$/.test(data.scope) || !/^[a-f0-9]{64}$/.test(data.nonce)) return reply(400);
      if (!(await env.REGISTRATION_LIMIT.limit({key: request.headers.get('CF-Connecting-IP') || 'local'})).success)
        return reply(429);
      id = await digest(data.environment + '/' + data.token);
    } else if (!['/confirm','/send','/revoke','/verify'].includes(path) || !/^[a-f0-9]{64}$/.test(id)) return reply(404);
    return env.DEVICES.get(env.DEVICES.idFromName(id)).fetch('https://device' + path, {
      method: 'POST', headers: {authorization: request.headers.get('authorization') || ''},
      body: JSON.stringify({...data, id})
    });
  },
  async queue(batch, env) {
    for (const message of batch.messages) {
      const job = message.body;
      const device = env.DEVICES.get(env.DEVICES.idFromName(job.id));
      let response;
      try {
        response = await device.fetch('https://device/deliver', {method: 'POST', body: JSON.stringify(job)});
      } catch { /* Transport errors take the same backoff as transient APNs failures. */ }
      if (!response || response.status >= 500) message.retry({delaySeconds: Math.min(300, 2 ** message.attempts)});
      else message.ack();
    }
  }
};

export class Device {
  constructor(state, env) { this.storage = state.storage; this.env = env; this.state = state; }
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
  async fetch(request) {
    const data = await request.json();
    const path = new URL(request.url).pathname;
    if (path === '/register') {
      if (!await this.limit('registrations', 5, 3600000)) return reply(429);
      const proof = random();
      await this.storage.put('pending', {proof: await digest(proof), nonce: data.nonce, scope: data.scope, signingKey: data.signingKey, ticket: await protect(this.env, data.token),
        environment: data.environment, expires: Date.now() + 600000});
      await this.storage.setAlarm(Date.now() + 600000);
      const response = await deliver(this.env, data.token, data.environment,
        {aps: {'content-available': 1}, relayChallenge: proof, relayNonce: data.nonce}, true);
      return response.ok ? reply(202, {id: data.id}) : reply(503);
    }
    if (path === '/confirm') {
      const proof = await digest(String(data.proof));
      const pending = await this.storage.get('pending');
      if (!pending || pending.proof !== proof || pending.nonce !== data.nonce) return reply(403);
      try {
        const raw = encoded => Uint8Array.from(atob(encoded), c => c.charCodeAt(0));
        const key = await crypto.subtle.importKey('raw', raw(pending.signingKey),
          {name: 'ECDSA', namedCurve: 'P-256'}, false, ['verify']);
        const signed = new TextEncoder().encode([data.id, data.nonce, data.proof].join('/'));
        if (!await crypto.subtle.verify({name: 'ECDSA', hash: 'SHA-256'}, key, raw(data.signature), signed))
          return reply(403);
      } catch { return reply(403); }
      const send = random(), revoke = random();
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
      const r = await this.storage.get('send:' + data.generation);
      if (!r || data.generation !== r.send || Date.now() >= data.expires) return reply(200);
      const response = await deliver(this.env, await recover(this.env, r.ticket), r.environment, fallback(data.sealed));
      if (response.status === 429 || response.status >= 500) return reply(503);
      const reason = response.ok ? '' : (await response.json().catch(() => ({}))).reason;
      if (response.status === 410 || reason === 'BadDeviceToken') {
        await this.storage.transaction(async tx => {
          if (!await tx.get('send:' + r.send)) return;
          for (const generation of (await tx.list({prefix: 'scope:'})).values()) await this.erase(tx, generation);
        });
      }
      return reply(200);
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
    if (typeof data.sealed !== 'string' || !/^[A-Za-z0-9+/]+={0,2}$/.test(data.sealed) ||
        data.sealed.length < 80 || JSON.stringify(fallback(data.sealed)).length > 4096) return reply(413);
    if (!await this.limit('device', 90, 60000) || !await this.limit('limit:' + credential, 60, 60000)) return reply(429);
    const queue = data.urgent === true ? this.env.URGENT : this.env.NORMAL;
    await queue.send({id: data.id, generation: r.send, sealed: data.sealed, expires: Date.now() + 600000});
    return reply(202);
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
      if (p && p.expires <= Date.now()) await tx.delete('pending');
    });
  }
}

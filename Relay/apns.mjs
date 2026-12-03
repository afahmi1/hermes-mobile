const utf8 = new TextEncoder();
const url64 = bytes => btoa(String.fromCharCode(...new Uint8Array(bytes)))
  .replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '');
export async function signJWT(env, now) {
  const der = atob(env.APNS_KEY.replace(/-----[^-]+-----|\s/g, ''));
  const key = await crypto.subtle.importKey('pkcs8', Uint8Array.from(der, c => c.charCodeAt(0)),
    {name: 'ECDSA', namedCurve: 'P-256'}, false, ['sign']);
  const parts = [{alg: 'ES256', kid: env.APNS_KEY_ID}, {iss: env.APPLE_TEAM, iat: now}]
    .map(value => url64(utf8.encode(JSON.stringify(value)))).join('.');
  const signature = await crypto.subtle.sign({name: 'ECDSA', hash: 'SHA-256'}, key, utf8.encode(parts));
  return parts + '.' + url64(signature);
}
let cached;
export async function deliver(env, token, environment, body, background = false, message = null) {
  const now = Math.floor(Date.now() / 1000);
  if (!cached || now - cached.at >= 3000) cached = {at: now, jwt: signJWT(env, now)};
  let jwt;
  try { jwt = await cached.jwt; } catch (error) { cached = undefined; throw error; }
  const host = environment === 'production' ? 'api.push.apple.com' : 'api.sandbox.push.apple.com';
  return (env.APNS_STUB || globalThis).fetch(new Request('https://' + host + '/3/device/' + token, {
    method: 'POST', redirect: 'manual', headers: {authorization: 'bearer ' + jwt,
      ...(message ? {'apns-collapse-id': message} : {}),
      'apns-topic': 'wtf.zayd.hermesmobile', 'apns-push-type': background ? 'background' : 'alert',
      'apns-priority': background ? '5' : '10', 'apns-expiration': String(now + 600)},
    body: JSON.stringify(body)
  }));
}

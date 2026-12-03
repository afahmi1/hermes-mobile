// Only the relay can recover an APNs destination from durable storage.
async function key(env) {
  const raw = Uint8Array.from(atob(env.ROUTING_KEY), c => c.charCodeAt(0));
  if (raw.length !== 32) throw new Error('Invalid routing key configuration');
  return crypto.subtle.importKey('raw', raw, 'AES-GCM', false, ['encrypt', 'decrypt']);
}
export async function protect(env, token) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const bytes = await crypto.subtle.encrypt({name:'AES-GCM',iv}, await key(env), new TextEncoder().encode(token));
  return btoa(String.fromCharCode(...iv,...new Uint8Array(bytes)));
}
export async function recover(env, ticket) {
  const bytes = Uint8Array.from(atob(ticket), c => c.charCodeAt(0));
  return new TextDecoder().decode(await crypto.subtle.decrypt({name:'AES-GCM',iv:bytes.slice(0,12)},
    await key(env), bytes.slice(12)));
}

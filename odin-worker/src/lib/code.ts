const CROCKFORD = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

export function randomBytes(n: number): Uint8Array {
  return crypto.getRandomValues(new Uint8Array(n));
}

export function crockford(n: number): string {
  return Array.from(randomBytes(n), b => CROCKFORD[b & 31]).join('');
}

export async function newId(kv: KVNamespace, candidate = () => crockford(8)): Promise<string> {
  for (let i = 0; i < 5; i++) {
    const id = candidate();
    if ((await kv.get(id)) === null) return id;
  }
  throw new Error('id collision after 5 tries');
}

export function b64url(bytes: Uint8Array): string {
  let s = '';
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

export function fromB64url(s: string): Uint8Array {
  const bin = atob(s.replace(/-/g, '+').replace(/_/g, '/'));
  return Uint8Array.from(bin, c => c.charCodeAt(0));
}

export function hex(bytes: Uint8Array): string {
  return Array.from(bytes, b => b.toString(16).padStart(2, '0')).join('');
}

export function newOwnerSecret(): string {
  return b64url(randomBytes(32));
}

export async function hashSecret(secret: string): Promise<string> {
  return b64url(new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(secret))));
}

export async function secretMatches(secret: string, hash: string): Promise<boolean> {
  const a = new TextEncoder().encode(await hashSecret(secret));
  const b = new TextEncoder().encode(hash);
  return a.byteLength === b.byteLength && crypto.subtle.timingSafeEqual(a, b);
}

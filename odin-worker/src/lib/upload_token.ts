import { b64url, fromB64url } from './code';

export interface UploadClaims {
  id: string;
  r2Key: string;
  uploadId: string;
  ctSize: number;
  partCount: number;
  exp: number;
}

const KEY_CACHE_MAX = 4;
const keyCache = new Map<string, Promise<CryptoKey>>();

function hmacKey(secret: string): Promise<CryptoKey> {
  if (typeof secret !== 'string' || secret.length === 0) {
    return Promise.reject(new Error('UPLOAD_TOKEN_KEY is empty'));
  }
  let pending = keyCache.get(secret);
  if (pending) return pending;
  pending = crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign', 'verify'],
  );
  pending.catch(() => keyCache.delete(secret));
  if (keyCache.size >= KEY_CACHE_MAX) {
    const oldest = keyCache.keys().next().value;
    if (oldest !== undefined) keyCache.delete(oldest);
  }
  keyCache.set(secret, pending);
  return pending;
}

export async function signUploadToken(claims: UploadClaims, secret: string): Promise<string> {
  const body = b64url(new TextEncoder().encode(JSON.stringify(claims)));
  const sig = await crypto.subtle.sign('HMAC', await hmacKey(secret), new TextEncoder().encode(body));
  return `${body}.${b64url(new Uint8Array(sig))}`;
}

export async function verifyUploadToken(
  token: string,
  secret: string,
  now = Date.now(),
): Promise<UploadClaims | null> {
  const [body, sig, extra] = token.split('.');
  if (!body || !sig || extra !== undefined) return null;
  try {
    const ok = await crypto.subtle.verify(
      'HMAC',
      await hmacKey(secret),
      fromB64url(sig),
      new TextEncoder().encode(body),
    );
    if (!ok) return null;
    const claims = JSON.parse(new TextDecoder().decode(fromB64url(body))) as UploadClaims;
    return claims.exp * 1000 > now ? claims : null;
  } catch {
    return null;
  }
}

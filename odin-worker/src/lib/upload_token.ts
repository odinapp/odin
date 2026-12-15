import { b64url, fromB64url } from './code';

export interface UploadClaims {
  id: string;
  r2Key: string;
  uploadId: string;
  ctSize: number;
  partCount: number;
  exp: number;
}

async function hmacKey(secret: string): Promise<CryptoKey> {
  return crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign', 'verify'],
  );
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

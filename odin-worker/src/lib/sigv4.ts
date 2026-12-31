import { hex } from './code';

const enc = new TextEncoder();

async function sha256Hex(data: string): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', enc.encode(data));
  return hex(new Uint8Array(digest));
}

async function hmacSha256(key: string | Uint8Array, data: string): Promise<Uint8Array> {
  const raw = typeof key === 'string' ? enc.encode(key) : key;
  const cryptoKey = await crypto.subtle.importKey('raw', raw, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return new Uint8Array(await crypto.subtle.sign('HMAC', cryptoKey, enc.encode(data)));
}

export interface PresignR2Params {
  accountId: string;
  bucket: string;
  key: string;
  accessKeyId: string;
  secretAccessKey: string;
  method: 'PUT' | 'GET';
  expiresIn?: number;
  /** Locks the exact byte length of a presigned PUT at R2's edge via X-Amz-SignedHeaders. */
  contentLength?: number;
  now?: Date;
}

/**
 * Zero-dependency WebCrypto AWS S3 / Cloudflare R2 SigV4 presigned URL signer.
 */
export async function presignR2Url({
  accountId,
  bucket,
  key,
  accessKeyId,
  secretAccessKey,
  method,
  expiresIn = 900,
  contentLength,
  now = new Date(),
}: PresignR2Params): Promise<string> {
  const host = `${accountId}.r2.cloudflarestorage.com`;
  const amzDate = now.toISOString().replace(/[:-]|\.\d{3}/g, '');
  const dateStamp = amzDate.slice(0, 8);
  const scope = `${dateStamp}/auto/s3/aws4_request`;
  const signedHeaders = contentLength !== undefined ? 'content-length;host' : 'host';
  const query = new URLSearchParams([
    ['X-Amz-Algorithm', 'AWS4-HMAC-SHA256'],
    ['X-Amz-Credential', `${accessKeyId}/${scope}`],
    ['X-Amz-Date', amzDate],
    ['X-Amz-Expires', String(expiresIn)],
    ['X-Amz-SignedHeaders', signedHeaders],
  ]);
  query.sort();

  const canonicalPath = `/${encodeURIComponent(bucket)}/${key.split('/').map(encodeURIComponent).join('/')}`;
  const canonicalHeaders =
    contentLength !== undefined ? `content-length:${contentLength}\nhost:${host}\n` : `host:${host}\n`;
  const canonicalReq = [
    method,
    canonicalPath,
    query.toString(),
    canonicalHeaders,
    signedHeaders,
    'UNSIGNED-PAYLOAD',
  ].join('\n');

  const stringToSign = ['AWS4-HMAC-SHA256', amzDate, scope, await sha256Hex(canonicalReq)].join('\n');
  const kDate = await hmacSha256(`AWS4${secretAccessKey}`, dateStamp);
  const kRegion = await hmacSha256(kDate, 'auto');
  const kService = await hmacSha256(kRegion, 's3');
  const kSigning = await hmacSha256(kService, 'aws4_request');
  const signature = hex(await hmacSha256(kSigning, stringToSign));
  query.set('X-Amz-Signature', signature);
  return `https://${host}${canonicalPath}?${query.toString()}`;
}

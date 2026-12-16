import type { Env, FileRecord } from '../types';
import { PART_SIZE, UPLOAD_TTL_S, ctLen, partCountFor, partLength } from '../lib/v3';
import { TIERS, resolveTier } from '../lib/tier';
import { hashSecret, hex, newId, newOwnerSecret, randomBytes, secretMatches } from '../lib/code';
import { signUploadToken, verifyUploadToken, type UploadClaims } from '../lib/upload_token';
import { rateLimited } from '../lib/ratelimit';
import { jsonError } from '../lib/response';
import { isBelowMin } from '../lib/version';
import { minAppVersion } from './config';

const B64URL = /^[A-Za-z0-9_-]+$/;
const MAX_MANIFEST_B64 = Math.ceil((64 * 1024 * 4) / 3);
const MAX_JSON_BODY = 128 * 1024;

// Checked before req.json(), which would otherwise buffer up to the platform's 100 MB limit.
function bodyTooLarge(req: Request): Response | null {
  const cl = req.headers.get('Content-Length');
  if (cl === null) return jsonError(411, 'Content-Length required');
  if (!/^\d+$/.test(cl) || Number(cl) > MAX_JSON_BODY) return jsonError(413, 'request body too large');
  return null;
}

function bearer(req: Request): string {
  const h = req.headers.get('Authorization') ?? '';
  return h.startsWith('Bearer ') ? h.slice(7).trim() : '';
}

async function claimsFor(req: Request, env: Env, id: string): Promise<UploadClaims | null> {
  const claims = await verifyUploadToken(bearer(req), env.UPLOAD_TOKEN_KEY);
  return claims && claims.id === id ? claims : null;
}

function unavailable(message: string): Response {
  const res = jsonError(503, message);
  res.headers.set('Retry-After', '2');
  return res;
}

export async function handleInit(req: Request, env: Env): Promise<Response> {
  const limited = await rateLimited(env.RL_INIT, req);
  if (limited) return limited;

  // The apps send their plain version ("2.0.1"). The CLI's "odin-cli/..." and a missing header never parse, so they pass.
  const min = minAppVersion(env);
  if (min && isBelowMin(req.headers.get('X-App-Version'), min)) {
    return Response.json(
      { error: 'update_required', minAppVersion: min },
      { status: 426, headers: { 'Cache-Control': 'no-store' } },
    );
  }

  const tooLarge = bodyTooLarge(req);
  if (tooLarge) return tooLarge;

  let body: { ctSize?: unknown; expiryDays?: unknown; salt?: unknown; manifest?: unknown };
  try {
    body = await req.json();
  } catch {
    return jsonError(400, 'invalid JSON');
  }
  const { ctSize, expiryDays, salt, manifest } = body ?? {};
  if (typeof ctSize !== 'number' || !Number.isSafeInteger(ctSize) || ctSize < 16) {
    return jsonError(400, 'invalid ctSize');
  }
  if (typeof expiryDays !== 'number') return jsonError(400, 'invalid expiryDays');
  if (typeof salt !== 'string' || salt.length !== 22 || !B64URL.test(salt)) {
    return jsonError(400, 'invalid salt');
  }
  if (typeof manifest !== 'string' || manifest.length > MAX_MANIFEST_B64 || !B64URL.test(manifest)) {
    return jsonError(400, 'invalid manifest');
  }

  const tierName = await resolveTier(req, env);
  const tier = TIERS[tierName];
  if (ctSize > ctLen(tier.maxBytes)) return jsonError(413, 'file too large for tier');
  if (!(tier.expiryDays as readonly number[]).includes(expiryDays)) {
    return jsonError(400, 'expiryDays not allowed for tier');
  }

  const id = await newId(env.KV_METADATA);
  const r2Key = `d${expiryDays}/${id}/${hex(randomBytes(8))}`;
  const { uploadId } = await env.R2_BUCKET.createMultipartUpload(r2Key);
  const partCount = partCountFor(ctSize);
  const ownerSecret = newOwnerSecret();
  const record: FileRecord = {
    status: 'uploading',
    r2Key,
    uploadId,
    ctSize,
    partCount,
    salt,
    manifest,
    ownerHash: await hashSecret(ownerSecret),
    tier: tierName,
    expiryDays,
    createdAt: new Date().toISOString(),
  };
  await env.KV_METADATA.put(id, JSON.stringify(record), { expirationTtl: UPLOAD_TTL_S });
  const uploadToken = await signUploadToken(
    { id, r2Key, uploadId, ctSize, partCount, exp: Math.floor(Date.now() / 1000) + UPLOAD_TTL_S },
    env.UPLOAD_TOKEN_KEY,
  );
  return Response.json({ id, ownerSecret, uploadToken, partSize: PART_SIZE, partCount });
}

export async function handlePart(req: Request, env: Env, id: string, nStr: string): Promise<Response> {
  const claims = await claimsFor(req, env, id);
  if (!claims) return jsonError(401, 'invalid upload token');
  const limited = env.RL_PART && (await rateLimited(env.RL_PART, req));
  if (limited) return limited;
  const n = Number(nStr);
  if (!Number.isInteger(n) || n < 1 || n > claims.partCount) return jsonError(400, 'invalid part number');

  const cl = req.headers.get('Content-Length');
  if (cl === null) return jsonError(411, 'Content-Length required');
  const expected = partLength(claims.ctSize, claims.partCount, n);
  if (!/^\d+$/.test(cl) || Number(cl) !== expected || !req.body) {
    return jsonError(400, `part ${n} must be exactly ${expected} bytes`);
  }

  try {
    const part = await env.R2_BUCKET.resumeMultipartUpload(claims.r2Key, claims.uploadId).uploadPart(n, req.body);
    return Response.json({ n, etag: part.etag });
  } catch {
    // The length and token checked out. A deleted upload is final (404); anything else is R2 failing, so retry.
    if ((await env.KV_METADATA.get(id).catch(() => undefined)) === null) return jsonError(404, 'not found');
    return unavailable('part upload failed, try again');
  }
}

export async function handleComplete(req: Request, env: Env, id: string): Promise<Response> {
  const claims = await claimsFor(req, env, id);
  if (!claims) return jsonError(401, 'invalid upload token');
  const limited = env.RL_PART && (await rateLimited(env.RL_PART, req));
  if (limited) return limited;
  const tooLarge = bodyTooLarge(req);
  if (tooLarge) return tooLarge;

  let parts: R2UploadedPart[];
  try {
    const body = (await req.json()) as { parts?: { n?: unknown; etag?: unknown }[] };
    if (!Array.isArray(body?.parts) || body.parts.length === 0) throw new Error();
    parts = body.parts.map(p => {
      if (!Number.isInteger(p?.n) || typeof p?.etag !== 'string' || p.etag.length === 0 || p.etag.length > 256) {
        throw new Error();
      }
      return { partNumber: p.n as number, etag: p.etag };
    });
  } catch {
    return jsonError(400, 'invalid parts');
  }
  // R2 would happily complete a short or reordered list; a short one then fails the size check and deletes
  // an upload the client could still have finished.
  if (parts.length !== claims.partCount || parts.some((p, i) => p.partNumber !== i + 1)) {
    return jsonError(400, 'parts must be 1..partCount in order');
  }

  const rec = await env.KV_METADATA.get<FileRecord>(id, 'json');
  if (!rec || rec.uploadId !== claims.uploadId) return jsonError(404, 'not found');
  if (rec.status === 'complete') return Response.json({ id, expiresAt: rec.expiresAt });

  let completedNow = false;
  let obj: R2Object | null = await env.R2_BUCKET.head(rec.r2Key);
  if (!obj) {
    try {
      obj = await env.R2_BUCKET.resumeMultipartUpload(rec.r2Key, rec.uploadId).complete(parts);
      completedNow = true;
    } catch {
      obj = await env.R2_BUCKET.head(rec.r2Key).catch(() => null);
      if (!obj) {
        // Gone (deleted or expired meanwhile) is final; anything else may be a transient R2 error.
        if ((await env.KV_METADATA.get(id).catch(() => undefined)) === null) return jsonError(404, 'not found');
        return unavailable('could not complete upload, try again');
      }
    }
  }
  if (obj.size !== rec.ctSize) {
    await env.R2_BUCKET.delete(rec.r2Key);
    await env.KV_METADATA.delete(id);
    return jsonError(422, `stored ${obj.size} bytes, expected ${rec.ctSize}`);
  }

  // A DELETE that ran during mp.complete removed the object (it deletes R2 before KV). Check before
  // writing KV to avoid a rapid put+delete (1-write/sec/key limit) and edge cache poisoning.
  if (completedNow && !(await env.R2_BUCKET.head(rec.r2Key))) {
    return jsonError(404, 'not found');
  }

  const expiration = Math.floor(Date.now() / 1000) + rec.expiryDays * 86400;
  const done: FileRecord = { ...rec, status: 'complete', expiresAt: new Date(expiration * 1000).toISOString() };
  await env.KV_METADATA.put(id, JSON.stringify(done), { expiration });
  // Catch the narrower race where DELETE lands during KV_METADATA.put.
  if (!(await env.R2_BUCKET.head(rec.r2Key))) {
    await env.KV_METADATA.delete(id).catch(() => {});
    return jsonError(404, 'not found');
  }
  return Response.json({ id, expiresAt: done.expiresAt });
}

export async function handleDelete(req: Request, env: Env, id: string): Promise<Response> {
  const limited = await rateLimited(env.RL_READ, req);
  if (limited) return limited;
  const rec = await env.KV_METADATA.get<FileRecord>(id, 'json');
  if (!rec) return jsonError(404, 'not found');
  if (!(await secretMatches(bearer(req), rec.ownerHash))) return jsonError(403, 'invalid owner secret');

  if (rec.status === 'uploading') {
    await env.R2_BUCKET.resumeMultipartUpload(rec.r2Key, rec.uploadId).abort().catch(() => {});
  }
  await env.R2_BUCKET.delete(rec.r2Key);
  await env.KV_METADATA.delete(id);
  return new Response(null, { status: 204 });
}

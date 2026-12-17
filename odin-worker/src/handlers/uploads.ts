import type { Env, FileRecord } from '../types';
import { PART_SIZE, UPLOAD_TTL_S, ctLen, partCountFor, partLength } from '../lib/v3';
import { TIERS, resolveTier, type TierName } from '../lib/tier';
import { hashSecret, hex, newId, newOwnerSecret, randomBytes, secretMatches } from '../lib/code';
import { signUploadToken, verifyUploadToken, type UploadClaims } from '../lib/upload_token';
import { rateLimited } from '../lib/ratelimit';
import { jsonError } from '../lib/response';
import { isBelowMin } from '../lib/version';
import { minAppVersion } from './config';

const B64URL = /^[A-Za-z0-9_-]+$/;
const WORDS_ID = /^[0-9A-HJKMNP-TV-Z]{16}$/;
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

const R2_CLIENT_ERRORS = new Set([10011, 10025, 10029, 10037, 100100]);

function r2ErrorCode(err: unknown): number | null {
  if (typeof err === 'object' && err !== null) {
    const code = (err as { code?: unknown }).code;
    if (typeof code === 'number' && Number.isInteger(code)) return code;
  }
  const msg = err instanceof Error ? err.message : typeof err === 'string' ? err : '';
  const m = /\((\d+)\)\s*$/.exec(msg);
  return m ? Number(m[1]) : null;
}

async function r2Head(bucket: R2Bucket, key: string): Promise<{ ok: true; obj: R2Object | null } | { ok: false }> {
  try {
    return { ok: true, obj: await bucket.head(key) };
  } catch {
    return { ok: false };
  }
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

  let body: { id?: unknown; ctSize?: unknown; expiryDays?: unknown; salt?: unknown; manifest?: unknown };
  try {
    body = await req.json();
  } catch {
    return jsonError(400, 'invalid JSON');
  }
  const { id: wantedId, ctSize, expiryDays, salt, manifest } = body ?? {};
  // Words codes: the client derives the id from the words, so a receiver can find it from them alone.
  if (wantedId !== undefined && (typeof wantedId !== 'string' || !WORDS_ID.test(wantedId))) {
    return jsonError(400, 'invalid id');
  }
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

  const tooBigFor = (t: TierName) => ctSize > ctLen(TIERS[t].maxBytes);
  const badExpiryFor = (t: TierName) => !(TIERS[t].expiryDays as readonly number[]).includes(expiryDays);
  const { tier: tierName, unavailable } = await resolveTier(req, env, (t) => !tooBigFor(t) && !badExpiryFor(t));
  const tooBig = tooBigFor(tierName);
  const badExpiry = badExpiryFor(tierName);
  // RevenueCat was down: only a request that needs a paid tier has to wait; free-sized ones go ahead.
  if (unavailable && (tooBig || badExpiry)) {
    const res = jsonError(503, 'billing_unavailable');
    res.headers.set('Retry-After', '30');
    return res;
  }
  if (tooBig) return jsonError(413, 'file too large for tier');
  if (badExpiry) {
    return jsonError(400, 'expiryDays not allowed for tier');
  }

  if (typeof wantedId === 'string') {
    const taken = await env.KV_METADATA.get<FileRecord>(wantedId, 'json');
    // The same client asking again after it never got the first reply: without this its job could never
    // start, because its words always give this id. Salt and manifest are not served while a file is still
    // uploading, so only the client that sent them can repeat them. The new record replaces the old one.
    const sameClient = taken?.status === 'uploading' && taken.salt === salt && taken.manifest === manifest;
    if (taken !== null && !sameClient) return jsonError(409, 'id taken');
    if (taken) await env.R2_BUCKET.resumeMultipartUpload(taken.r2Key, taken.uploadId).abort().catch(() => {});
  }
  const id = typeof wantedId === 'string' ? wantedId : await newId(env.KV_METADATA);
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
  } catch (err) {
    const rec = await env.KV_METADATA.get<FileRecord>(id, 'json').catch(() => undefined);
    if (rec === null || (rec !== undefined && rec.uploadId !== claims.uploadId)) {
      return jsonError(404, 'not found');
    }
    if (rec !== undefined && rec.status === 'complete') {
      return jsonError(400, 'upload already complete');
    }
    const code = r2ErrorCode(err);
    if (code === 10024) return jsonError(404, 'not found');
    if (code !== null && R2_CLIENT_ERRORS.has(code)) return jsonError(400, 'part upload failed');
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
  const initial = await r2Head(env.R2_BUCKET, rec.r2Key);
  if (!initial.ok) return unavailable('could not complete upload, try again');
  let obj = initial.obj;
  if (!obj) {
    try {
      obj = await env.R2_BUCKET.resumeMultipartUpload(rec.r2Key, rec.uploadId).complete(parts);
      completedNow = true;
    } catch (err) {
      const raced = await r2Head(env.R2_BUCKET, rec.r2Key);
      obj = raced.ok ? raced.obj : null;
      if (!obj) {
        const latest = await env.KV_METADATA.get<FileRecord>(id, 'json').catch(() => undefined);
        if (latest === null || (latest !== undefined && latest.uploadId !== claims.uploadId)) {
          return jsonError(404, 'not found');
        }
        if (latest !== undefined && latest.status === 'complete') {
          return Response.json({ id, expiresAt: latest.expiresAt });
        }
        if (!raced.ok) return unavailable('could not complete upload, try again');
        const code = r2ErrorCode(err);
        if (code === 10024) return jsonError(404, 'not found');
        if (code !== null && R2_CLIENT_ERRORS.has(code)) return jsonError(400, 'could not complete upload');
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
  if (completedNow) {
    const check = await r2Head(env.R2_BUCKET, rec.r2Key);
    if (!check.ok) return unavailable('could not complete upload, try again');
    if (!check.obj) return jsonError(404, 'not found');
  }

  const expiration = Math.floor(Date.now() / 1000) + rec.expiryDays * 86400;
  const done: FileRecord = { ...rec, status: 'complete', expiresAt: new Date(expiration * 1000).toISOString() };
  await env.KV_METADATA.put(id, JSON.stringify(done), { expiration });
  // Catch the narrower race where DELETE lands during KV_METADATA.put.
  const check = await r2Head(env.R2_BUCKET, rec.r2Key);
  if (!check.ok) return unavailable('could not complete upload, try again');
  if (!check.obj) {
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

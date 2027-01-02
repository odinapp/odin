import type { Env, FileRecord } from '../types';
import { UPLOAD_TTL_S, ctLen } from '../lib/v3';
import { V4_PART_SIZE, v4PartCountFor, v4PartKey, v4PartLength } from '../lib/v4';
import { presignR2Url } from '../lib/sigv4';
import { resolveTier, tiersFor, type TierName } from '../lib/tier';
import { takeFreeQuota } from '../lib/quota';
import { count } from '../lib/metrics';
import { fromB64url, hashSecret, hex, newOwnerSecret, randomBytes } from '../lib/code';
import { decompressPoint } from '../lib/oprf';
import { signUploadToken, verifyUploadToken } from '../lib/upload_token';
import { downloadLimited, rateLimited } from '../lib/ratelimit';
import { shareDO } from '../lib/share_do';
import { allocateId } from '../lib/share_store';
import { jsonError } from '../lib/response';
import { isBelowMin } from '../lib/version';
import { minAppVersion } from './config';
import { parseRange, reportServed } from './files';

const B64URL = /^[A-Za-z0-9_-]+$/;
const WORDS_ID = /^[0-9A-HJKMNP-TV-Z]{16}$/;
const TOKEN = /^[A-Za-z0-9_-]{16,64}$/;
const MAX_MANIFEST_B64 = Math.ceil((64 * 1024 * 4) / 3);
const MAX_JSON_BODY = 128 * 1024;
const PRESIGN_EXPIRES_S = 900;

function bearer(req: Request): string {
  const h = req.headers.get('Authorization') ?? '';
  return h.startsWith('Bearer ') ? h.slice(7).trim() : '';
}

function downloadToken(req: Request): string {
  const token = req.headers.get('X-Odin-Download') ?? '';
  return TOKEN.test(token) ? token : '';
}

function hasR2S3Creds(env: Env): boolean {
  return Boolean(
    env.R2_ACCOUNT_ID?.trim() &&
      env.R2_BUCKET_NAME?.trim() &&
      env.R2_ACCESS_KEY_ID?.trim() &&
      env.R2_SECRET_ACCESS_KEY?.trim(),
  );
}

/**
 * `POST /api/v4/shares`
 * Initializes a v4 raw-extent cut-through share in ShareDO. Returns immediately
 * (<50ms) so the sender can share the link BEFORE uploading part 0.
 * When R2 S3 credentials are configured, also returns `content-length`-signed
 * direct R2 presigned PUT URLs for each part (zero Worker data-plane proxy).
 */
export async function handleV4Init(req: Request, env: Env, ctx?: ExecutionContext): Promise<Response> {
  if (!env.SHARE_DO) return jsonError(503, 'v4 shares require SHARE_DO binding');
  const limited = await rateLimited(env.RL_INIT, req);
  if (limited) return limited;

  const min = minAppVersion(env);
  if (min && isBelowMin(req.headers.get('X-App-Version'), min)) {
    return Response.json(
      { error: 'update_required', minAppVersion: min },
      { status: 426, headers: { 'Cache-Control': 'no-store' } },
    );
  }

  const cl = req.headers.get('Content-Length');
  if (cl === null) return jsonError(411, 'Content-Length required');
  if (!/^\d+$/.test(cl) || Number(cl) > MAX_JSON_BODY) return jsonError(413, 'request body too large');

  let raw: unknown;
  try {
    raw = await req.json();
  } catch {
    return jsonError(400, 'invalid JSON');
  }
  if (typeof raw !== 'object' || raw === null || Array.isArray(raw)) {
    return jsonError(400, 'invalid JSON');
  }
  const { id: wantedId, ctSize, expiryDays, salt, manifest, once, layout, oprf, blinded } = raw as Record<
    string,
    unknown
  >;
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
  if (once !== undefined && typeof once !== 'boolean') return jsonError(400, 'invalid once');
  if (oprf !== undefined && typeof oprf !== 'boolean') return jsonError(400, 'invalid oprf');
  if (blinded !== undefined && oprf !== true) return jsonError(400, 'blinded requires oprf');
  let senderBlinded: string | undefined;
  let initialManifest = '';
  if (oprf === true) {
    if (manifest !== undefined) {
      return jsonError(400, 'manifest must be committed after OPRF init');
    }
    if (typeof blinded !== 'string' || blinded.length !== 44 || !B64URL.test(blinded)) {
      return jsonError(400, 'invalid blinded point');
    }
    try {
      decompressPoint(fromB64url(blinded));
    } catch {
      return jsonError(400, 'invalid blinded point');
    }
    senderBlinded = blinded;
  } else {
    if (
      typeof manifest !== 'string' ||
      manifest.length === 0 ||
      manifest.length > MAX_MANIFEST_B64 ||
      !B64URL.test(manifest)
    ) {
      return jsonError(400, 'invalid manifest');
    }
    initialManifest = manifest;
  }
  if (layout !== undefined && layout !== 'extent' && layout !== 'zip') {
    return jsonError(400, 'invalid layout');
  }
  const shareLayout: 'extent' | 'zip' = layout === 'zip' ? 'zip' : 'extent';

  const tiers = tiersFor(env);
  const tooBigFor = (t: TierName) => ctSize > ctLen(tiers[t].maxBytes);
  const badExpiryFor = (t: TierName) => !tiers[t].expiryDays.includes(expiryDays);
  const { tier: tierName, unavailable: billingDown } = await resolveTier(
    req,
    env,
    (t) => !tooBigFor(t) && !badExpiryFor(t),
    ctx,
  );
  const tooBig = tooBigFor(tierName);
  const badExpiry = badExpiryFor(tierName);
  if (billingDown && (tooBig || badExpiry)) {
    const res = jsonError(503, 'billing_unavailable');
    res.headers.set('Retry-After', '30');
    return res;
  }
  if (tooBig) {
    count(req, env, 'refused', { size: ctSize, tier: tierName, detail: 'too_large' });
    return jsonError(413, 'file too large for tier');
  }
  if (badExpiry) return jsonError(400, 'expiryDays not allowed for tier');

  if (typeof wantedId === 'string') {
    const [legacy, activeDo] = await Promise.all([
      env.KV_METADATA.get<FileRecord>(wantedId, 'json'),
      shareDO(env, wantedId)!.getRecord(),
    ]);
    if (legacy || activeDo) return jsonError(409, 'id taken');
  }

  if (tierName === 'free') {
    const over = await takeFreeQuota(req, env, ctSize);
    if (over) {
      if (billingDown) {
        const res = jsonError(503, 'billing_unavailable');
        res.headers.set('Retry-After', '30');
        return res;
      }
      count(req, env, 'refused', { size: ctSize, tier: tierName, detail: 'daily_limit' });
      return over;
    }
  }

  const id = typeof wantedId === 'string' ? wantedId : await allocateId(env);
  const r2Prefix = `d${expiryDays}/${id}/${hex(randomBytes(8))}`;
  const partSize = V4_PART_SIZE;
  const partCount = v4PartCountFor(ctSize, partSize);
  const uploadId = hex(randomBytes(12));
  const ownerSecret = newOwnerSecret();
  const ownerHash = await hashSecret(ownerSecret);
  const expiresAt = new Date(Date.now() + expiryDays * 86_400_000).toISOString();

  const partKeys = Array.from({ length: partCount }, (_, p) => v4PartKey(r2Prefix, p));
  const record: FileRecord = {
    v: 4,
    layout: shareLayout,
    partSize,
    status: 'uploading',
    r2Key: r2Prefix,
    uploadId,
    ctSize,
    partCount,
    salt,
    manifest: initialManifest,
    ownerHash,
    tier: tierName,
    expiryDays,
    ...(once === true && { once: true }),
    ...(oprf === true && { oprf: true }),
    createdAt: new Date().toISOString(),
    expiresAt,
  };

  const willPresignPut = hasR2S3Creds(env) && partCount <= 160;
  const initNow = Date.now();
  const presignedPutUntil = willPresignPut ? initNow + PRESIGN_EXPIRES_S * 1000 : undefined;

  const doStub = shareDO(env, id)!;
  const [stored, uploadToken] = await Promise.all([
    doStub.initV4(record, partKeys, initNow, presignedPutUntil, oprf === true, senderBlinded),
    signUploadToken(
      { id, r2Key: r2Prefix, uploadId, ctSize, partCount, exp: Math.floor(initNow / 1000) + UPLOAD_TTL_S },
      env.UPLOAD_TOKEN_KEY,
    ),
  ]);
  if (!stored.ok) {
    return stored.reason === 'invalid_point' ? jsonError(400, 'invalid blinded point') : jsonError(409, 'id taken');
  }
  if (stored.cleanupTargets.length > 0) {
    for (const t of stored.cleanupTargets) {
      if (t.uploadId) {
        await env.R2_BUCKET.resumeMultipartUpload(t.r2Key, t.uploadId).abort().catch(() => {});
      }
      if (t.r2Key) await env.R2_BUCKET.delete(t.r2Key).catch(() => {});
      if (t.r2PartKeys && t.r2PartKeys.length > 0) {
        for (let i = 0; i < t.r2PartKeys.length; i += 1000) {
          await env.R2_BUCKET.delete(t.r2PartKeys.slice(i, i + 1000)).catch(() => {});
        }
      }
    }
  }

  let presignedPutUrls: string[] | undefined;
  if (willPresignPut) {
    presignedPutUrls = await Promise.all(
      partKeys.map((key, idx) =>
        presignR2Url({
          accountId: env.R2_ACCOUNT_ID!.trim(),
          bucket: env.R2_BUCKET_NAME!.trim(),
          key,
          accessKeyId: env.R2_ACCESS_KEY_ID!.trim(),
          secretAccessKey: env.R2_SECRET_ACCESS_KEY!.trim(),
          method: 'PUT',
          expiresIn: PRESIGN_EXPIRES_S,
          contentLength: v4PartLength(ctSize, partCount, idx, partSize),
        }),
      ),
    );
  }

  return Response.json({
    v: 4,
    id,
    ownerSecret,
    uploadToken,
    layout: shareLayout,
    partSize,
    partCount,
    expiresAt,
    ...(oprf === true ? { oprf: true } : {}),
    ...(stored.oprfEvaluated ? { oprfEvaluated: stored.oprfEvaluated } : {}),
    ...(presignedPutUrls ? { presignedPutUrls } : {}),
  });
}

/**
 * `PUT /api/v4/shares/:id/manifest`
 * Commits the encrypted manifest once after the sender derives OPRF keys from `oprfEvaluated`.
 */
export async function handleV4ManifestPut(req: Request, env: Env, id: string): Promise<Response> {
  if (!env.SHARE_DO) return jsonError(503, 'v4 shares unavailable');
  const claims = await verifyUploadToken(bearer(req), env.UPLOAD_TOKEN_KEY);
  if (!claims || claims.id !== id) return jsonError(401, 'invalid upload token');

  const cl = req.headers.get('Content-Length');
  if (cl === null) return jsonError(411, 'Content-Length required');
  if (!/^\d+$/.test(cl) || Number(cl) > MAX_JSON_BODY) return jsonError(413, 'request body too large');

  let raw: unknown;
  try {
    raw = await req.json();
  } catch {
    return jsonError(400, 'invalid JSON');
  }
  if (typeof raw !== 'object' || raw === null || Array.isArray(raw)) {
    return jsonError(400, 'invalid JSON');
  }
  const { manifest } = raw as Record<string, unknown>;
  if (typeof manifest !== 'string' || manifest.length === 0 || manifest.length > MAX_MANIFEST_B64 || !B64URL.test(manifest)) {
    return jsonError(400, 'invalid manifest');
  }

  const res = await shareDO(env, id)!.setV4Manifest(claims.uploadId, manifest, Date.now());
  if (!res.ok) {
    return res.reason === 'already_set' ? jsonError(409, 'manifest already set') : jsonError(404, 'not found');
  }
  return new Response(null, { status: 204 });
}

/**
 * `POST /api/v4/shares/:id/oprf`
 * Evaluates a blinded P-256 OPRF point using this share's ephemeral key (max 10
 * attempts total before ShareDO shreds the key permanently).
 */
export async function handleV4Oprf(req: Request, env: Env, id: string): Promise<Response> {
  if (!env.SHARE_DO) return jsonError(404, 'not found');
  const limited = await rateLimited(env.RL_READ, req);
  if (limited) return limited;

  const cl = req.headers.get('Content-Length');
  if (cl === null) return jsonError(411, 'Content-Length required');
  if (!/^\d+$/.test(cl) || Number(cl) > 256) return jsonError(413, 'request body too large');

  let raw: unknown;
  try {
    raw = await req.json();
  } catch {
    return jsonError(400, 'invalid JSON');
  }
  if (typeof raw !== 'object' || raw === null || Array.isArray(raw)) {
    return jsonError(400, 'invalid JSON');
  }
  const { blinded } = raw as Record<string, unknown>;
  if (typeof blinded !== 'string' || blinded.length !== 44 || !B64URL.test(blinded)) {
    return jsonError(400, 'invalid blinded point');
  }

  const res = await shareDO(env, id)!.evaluateOprf(blinded, Date.now());
  if (!res.ok) {
    if (res.reason === 'invalid_point') return jsonError(400, 'invalid blinded point');
    if (res.reason === 'locked') return jsonError(429, 'oprf_locked');
    return jsonError(404, 'not found');
  }
  return Response.json(
    { evaluated: res.evaluated, remaining: res.remaining },
    { headers: { 'Cache-Control': 'no-store' } },
  );
}

/** `PUT /api/v4/shares/:id/parts/:p` — Worker-proxied part upload (0-based `p`) into independent R2 object. */
export async function handleV4PartPut(req: Request, env: Env, id: string, pStr: string): Promise<Response> {
  if (!env.SHARE_DO) return jsonError(503, 'v4 shares unavailable');
  const claims = await verifyUploadToken(bearer(req), env.UPLOAD_TOKEN_KEY);
  if (!claims || claims.id !== id) return jsonError(401, 'invalid upload token');
  const limited = env.RL_PART && (await rateLimited(env.RL_PART, req));
  if (limited) return limited;

  const partIndex = Number(pStr);
  if (!Number.isInteger(partIndex) || partIndex < 0 || partIndex >= claims.partCount) {
    return jsonError(400, 'invalid part index');
  }
  const cl = req.headers.get('Content-Length');
  if (cl === null) return jsonError(411, 'Content-Length required');
  const expected = v4PartLength(claims.ctSize, claims.partCount, partIndex, V4_PART_SIZE);
  if (!/^\d+$/.test(cl) || Number(cl) !== expected || !req.body) {
    return jsonError(400, `part ${partIndex} must be exactly ${expected} bytes`);
  }

  const key = v4PartKey(claims.r2Key, partIndex);
  const obj = await env.R2_BUCKET.put(key, req.body);
  if (!obj || obj.size !== expected) {
    if (obj) await env.R2_BUCKET.delete(key).catch(() => {});
    return jsonError(422, `stored ${obj?.size ?? 0} bytes, expected ${expected}`);
  }

  const ack = await shareDO(env, id)!.markV4PartReady(claims.uploadId, partIndex, Date.now());
  if (!ack.ok) {
    await env.R2_BUCKET.delete(key).catch(() => {});
    return jsonError(404, 'not found');
  }
  if (ack.completedNow) {
    count(req, env, 'upload', { size: claims.ctSize, tier: ack.tier, expiryDays: ack.expiryDays });
  }
  return Response.json({ part: partIndex, status: ack.status, uploadedCount: ack.uploadedCount });
}

/** `POST /api/v4/shares/:id/parts/:p/ack` — Verifies direct R2 presigned PUT via head() and broadcasts readiness. */
export async function handleV4PartAck(req: Request, env: Env, id: string, pStr: string): Promise<Response> {
  if (!env.SHARE_DO) return jsonError(503, 'v4 shares unavailable');
  const claims = await verifyUploadToken(bearer(req), env.UPLOAD_TOKEN_KEY);
  if (!claims || claims.id !== id) return jsonError(401, 'invalid upload token');
  const limited = env.RL_PART && (await rateLimited(env.RL_PART, req));
  if (limited) return limited;

  const partIndex = Number(pStr);
  if (!Number.isInteger(partIndex) || partIndex < 0 || partIndex >= claims.partCount) {
    return jsonError(400, 'invalid part index');
  }
  const expected = v4PartLength(claims.ctSize, claims.partCount, partIndex, V4_PART_SIZE);
  const key = v4PartKey(claims.r2Key, partIndex);
  const obj = await env.R2_BUCKET.head(key);
  if (!obj || obj.size !== expected) {
    return jsonError(422, `stored ${obj?.size ?? 0} bytes, expected ${expected}`);
  }
  const ack = await shareDO(env, id)!.markV4PartReady(claims.uploadId, partIndex, Date.now());
  if (!ack.ok) {
    await env.R2_BUCKET.delete(key).catch(() => {});
    return jsonError(404, 'not found');
  }
  if (ack.completedNow) {
    count(req, env, 'upload', { size: claims.ctSize, tier: ack.tier, expiryDays: ack.expiryDays });
  }
  return Response.json({ part: partIndex, status: ack.status, uploadedCount: ack.uploadedCount });
}

/** `GET /api/v4/shares/:id` — Returns share metadata even while uploading (cut-through!). */
export async function handleV4Info(req: Request, env: Env, id: string): Promise<Response> {
  if (!env.SHARE_DO) return jsonError(404, 'not found');
  const limited = await rateLimited(env.RL_READ, req);
  if (limited) return limited;

  const token = downloadToken(req);
  const opened = await shareDO(env, id)!.openV4(token, Date.now());
  if (!opened.ok) {
    if (opened.reason === 'not_found') return jsonError(404, 'not found');
    if (opened.reason === 'used') return jsonError(404, 'used');
    const res = jsonError(429, 'in_use');
    res.headers.set('Retry-After', String(Math.ceil(opened.waitMs / 1000)));
    return res;
  }

  const rec = opened.record;
  const uploadedParts = opened.uploadedParts ?? [];
  const partSize = rec.partSize ?? V4_PART_SIZE;
  let presignedGetUrls: Record<number, string> | undefined;
  // Direct R2 presigned GET URLs for non-once shares (clamped strictly to share expiry).
  const remainingSec = rec.expiresAt ? Math.floor((Date.parse(rec.expiresAt) - Date.now()) / 1000) : 0;
  const getExpiresIn = Math.min(PRESIGN_EXPIRES_S, remainingSec);
  if (!rec.once && hasR2S3Creds(env) && uploadedParts.length > 0 && uploadedParts.length <= 160 && getExpiresIn > 5) {
    const entries = await Promise.all(
      uploadedParts.map(async (p) => [
        p,
        await presignR2Url({
          accountId: env.R2_ACCOUNT_ID!.trim(),
          bucket: env.R2_BUCKET_NAME!.trim(),
          key: v4PartKey(rec.r2Key, p),
          accessKeyId: env.R2_ACCESS_KEY_ID!.trim(),
          secretAccessKey: env.R2_SECRET_ACCESS_KEY!.trim(),
          method: 'GET',
          expiresIn: getExpiresIn,
        }),
      ]),
    );
    presignedGetUrls = Object.fromEntries(entries);
  }

  return Response.json(
    {
      v: 4,
      status: rec.status,
      layout: rec.layout ?? 'extent',
      salt: rec.salt,
      manifest: rec.manifest,
      ctSize: rec.ctSize,
      partSize,
      partCount: rec.partCount,
      uploadedParts,
      expiresAt: rec.expiresAt,
      ...(rec.once && { once: true }),
      ...(rec.oprf && { oprf: true }),
      ...(presignedGetUrls ? { presignedGetUrls } : {}),
    },
    { headers: { 'Cache-Control': 'no-store' } },
  );
}

/** `GET /api/v4/shares/:id/parts/:p` — Streams one part (supports Range inside part for O(1) selective file download). */
export async function handleV4PartGet(
  req: Request,
  env: Env,
  ctx: ExecutionContext,
  id: string,
  pStr: string,
): Promise<Response> {
  if (!env.SHARE_DO) return jsonError(404, 'not found');
  const limited = await downloadLimited(env, req);
  if (limited) return limited;

  const partIndex = Number(pStr);
  if (!Number.isInteger(partIndex) || partIndex < 0) return jsonError(400, 'invalid part index');

  const token = downloadToken(req);
  const doStub = shareDO(env, id)!;
  const claimed = await doStub.claimV4Part(token, partIndex, req.headers.get('Range'), Date.now());
  if (!claimed.ok) {
    if (claimed.reason === 'not_found') return jsonError(404, 'not found');
    if (claimed.reason === 'part_pending') return jsonError(404, 'part_pending');
    if (claimed.reason === 'used') return jsonError(404, 'used');
    if (claimed.reason === 'unsatisfiable') {
      return new Response(null, {
        status: 416,
        headers: { 'Content-Range': `bytes */${claimed.partLen}`, 'Cache-Control': 'no-store' },
      });
    }
    const res = jsonError(429, 'in_use');
    res.headers.set('Retry-After', String(Math.ceil(claimed.waitMs / 1000)));
    return res;
  }

  const rec = claimed.record;
  const partSize = rec.partSize ?? V4_PART_SIZE;
  const expectedLen = v4PartLength(rec.ctSize, rec.partCount, partIndex, partSize);
  const range = parseRange(req.headers.get('Range'), expectedLen);
  const headers = new Headers({
    'Content-Type': 'application/octet-stream',
    'Accept-Ranges': 'bytes',
    'Cache-Control': 'no-store',
    'X-Content-Type-Options': 'nosniff',
  });
  if (range === 'unsatisfiable') {
    headers.set('Content-Range', `bytes */${expectedLen}`);
    return new Response(null, { status: 416, headers });
  }

  const key = v4PartKey(rec.r2Key, partIndex);
  const obj = await env.R2_BUCKET.get(key, range ? { range } : {});
  if (!obj) return jsonError(404, 'not found');

  const partBaseOffset = partIndex * partSize;
  const from = partBaseOffset + (range?.offset ?? 0);
  const length = range?.length ?? expectedLen;
  const body = rec.once
    ? reportServed(obj.body, ctx, length, (sent) => doStub.served(token, rec.r2Key, [from, from + sent], Date.now()))
    : obj.body;

  if (req.method === 'GET' && partIndex === 0 && (!range || range.offset === 0)) {
    count(req, env, 'download', { size: rec.ctSize, tier: rec.tier, expiryDays: rec.expiryDays });
  }
  if (!range) {
    headers.set('Content-Length', String(expectedLen));
    return new Response(body, { status: 200, headers });
  }
  headers.set('Content-Length', String(range.length));
  headers.set('Content-Range', `bytes ${range.offset}-${range.offset + range.length - 1}/${expectedLen}`);
  return new Response(body, { status: 206, headers });
}

/** `GET /api/v4/shares/:id/events` — Hibernating WebSocket for live cut-through part readiness notifications. */
export async function handleV4Events(req: Request, env: Env, id: string): Promise<Response> {
  if (!env.SHARE_DO) return jsonError(404, 'not found');
  const limited = await rateLimited(env.RL_READ, req);
  if (limited) return limited;
  if (req.headers.get('Upgrade')?.toLowerCase() !== 'websocket') {
    return jsonError(426, 'websocket upgrade required');
  }
  return shareDO(env, id)!.fetch(req);
}

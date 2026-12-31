import type { Env, FileRecord } from '../types';
import { PART_SIZE, UPLOAD_TTL_S, ctLen, partCountFor, partLength } from '../lib/v3';
import { resolveTier, tiersFor, type TierName } from '../lib/tier';
import { takeFreeQuota } from '../lib/quota';
import { count } from '../lib/metrics';
import { fromB64url, hashSecret, hex, newOwnerSecret, randomBytes, secretMatches } from '../lib/code';
import { signUploadToken, verifyUploadToken, type UploadClaims } from '../lib/upload_token';
import { downloadLimited, rateLimited } from '../lib/ratelimit';
import { shareDO, type R2CleanupTarget } from '../lib/share_do';
import { shareState } from '../lib/share_state';
import { allocateId, getShareRecord } from '../lib/share_store';
import { jsonError } from '../lib/response';
import { isBelowMin } from '../lib/version';
import { minAppVersion } from './config';

const B64URL = /^[A-Za-z0-9_-]+$/;
const B64URL_PADDED = /^[A-Za-z0-9_-]+={0,2}$/;
const WORDS_ID = /^[0-9A-HJKMNP-TV-Z]{16}$/;
const MAX_MANIFEST_B64 = Math.ceil((64 * 1024 * 4) / 3);
const MAX_JSON_BODY = 128 * 1024;
const MAX_SINGLE_META_HEADER = 12 * 1024;

interface ValidatedMeta {
  wantedId: string | undefined;
  ctSize: number;
  expiryDays: number;
  salt: string;
  manifest: string;
  ownerSecret: string | undefined;
  once: boolean;
}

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

async function cleanR2Targets(bucket: R2Bucket, targets: R2CleanupTarget[]): Promise<void> {
  for (const t of targets) {
    if (t.uploadId) {
      await bucket.resumeMultipartUpload(t.r2Key, t.uploadId).abort().catch(() => {});
    }
    if (t.r2Key) {
      await bucket.delete(t.r2Key).catch(() => {});
    }
    if (t.r2PartKeys && t.r2PartKeys.length > 0) {
      for (let i = 0; i < t.r2PartKeys.length; i += 1000) {
        await bucket.delete(t.r2PartKeys.slice(i, i + 1000)).catch(() => {});
      }
    }
  }
}

function unavailable(message: string): Response {
  const res = jsonError(503, message);
  res.headers.set('Retry-After', '2');
  return res;
}

function billingUnavailable(): Response {
  const res = jsonError(503, 'billing_unavailable');
  res.headers.set('Retry-After', '30');
  return res;
}

async function checkUploadEntry(req: Request, env: Env): Promise<Response | null> {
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
  return null;
}

function validateMeta(
  raw: unknown,
  oneDownload: boolean,
  singleMaxBytes?: number,
): { ok: true; meta: ValidatedMeta } | { ok: false; res: Response } {
  if (typeof raw !== 'object' || raw === null || Array.isArray(raw)) {
    return { ok: false, res: jsonError(400, 'invalid JSON') };
  }
  const { id: wantedId, ctSize, expiryDays, salt, manifest, ownerSecret, once } = raw as {
    id?: unknown;
    ctSize?: unknown;
    expiryDays?: unknown;
    salt?: unknown;
    manifest?: unknown;
    ownerSecret?: unknown;
    once?: unknown;
  };
  // Words codes: the client derives the id from the words, so a receiver can find it from them alone.
  if (wantedId !== undefined && (typeof wantedId !== 'string' || !WORDS_ID.test(wantedId))) {
    return { ok: false, res: jsonError(400, 'invalid id') };
  }
  if (typeof ctSize !== 'number' || !Number.isSafeInteger(ctSize) || ctSize < 16) {
    return { ok: false, res: jsonError(400, 'invalid ctSize') };
  }
  if (singleMaxBytes !== undefined && ctSize > singleMaxBytes) {
    return { ok: false, res: jsonError(413, 'single upload exceeds maximum part size') };
  }
  if (typeof expiryDays !== 'number') {
    return { ok: false, res: jsonError(400, 'invalid expiryDays') };
  }
  if (typeof salt !== 'string' || salt.length !== 22 || !B64URL.test(salt)) {
    return { ok: false, res: jsonError(400, 'invalid salt') };
  }
  if (typeof manifest !== 'string' || manifest.length > MAX_MANIFEST_B64 || !B64URL.test(manifest)) {
    return { ok: false, res: jsonError(400, 'invalid manifest') };
  }
  if (
    ownerSecret !== undefined &&
    (typeof ownerSecret !== 'string' ||
      ownerSecret.length < 32 ||
      ownerSecret.length > 128 ||
      !B64URL.test(ownerSecret))
  ) {
    return { ok: false, res: jsonError(400, 'invalid ownerSecret') };
  }
  if (once !== undefined && typeof once !== 'boolean') return { ok: false, res: jsonError(400, 'invalid once') };
  // Making a normal link instead would let everyone who gets it download.
  if (once && !oneDownload) return { ok: false, res: jsonError(400, 'one-download links are not available') };
  return { ok: true, meta: { wantedId, ctSize, expiryDays, salt, manifest, ownerSecret, once: once === true } };
}

interface SingleReplay {
  id: string;
  ownerSecret: string;
  expiresAt: string;
}

async function authorizeAndCheckId(
  req: Request,
  env: Env,
  meta: ValidatedMeta,
  ctx?: ExecutionContext,
  allowIdempotentComplete = false,
): Promise<{ ok: true; tierName: TierName; replay?: SingleReplay; replacedLegacyKv?: boolean } | { ok: false; res: Response }> {
  const { wantedId, ctSize, expiryDays, salt, manifest, ownerSecret, once } = meta;
  const tiers = tiersFor(env);
  const tooBigFor = (t: TierName) => ctSize > ctLen(tiers[t].maxBytes);
  const badExpiryFor = (t: TierName) => !tiers[t].expiryDays.includes(expiryDays);

  const doStub = typeof wantedId === 'string' ? shareDO(env, wantedId) : null;
  const ownerHash = typeof ownerSecret === 'string' ? await hashSecret(ownerSecret) : undefined;

  const [{ tier: tierName, unavailable: billingDown }, doCheck, kvTaken] = await Promise.all([
    resolveTier(req, env, (t) => !tooBigFor(t) && !badExpiryFor(t), ctx),
    doStub
      ? doStub.checkWantedId({ salt, manifest, ctSize, expiryDays, once, ownerHash }, allowIdempotentComplete)
      : Promise.resolve(null),
    typeof wantedId === 'string' ? env.KV_METADATA.get<FileRecord>(wantedId, 'json') : Promise.resolve(null),
  ]);

  const tooBig = tooBigFor(tierName);
  const badExpiry = badExpiryFor(tierName);
  // RevenueCat was down: only a request that needs a paid tier has to wait; free-sized ones go ahead.
  if (billingDown && (tooBig || badExpiry)) {
    return { ok: false, res: billingUnavailable() };
  }
  if (tooBig) {
    count(req, env, 'refused', { size: ctSize, tier: tierName, detail: 'too_large' });
    return { ok: false, res: jsonError(413, 'file too large for tier') };
  }
  if (badExpiry) return { ok: false, res: jsonError(400, 'expiryDays not allowed for tier') };

  if (typeof wantedId === 'string') {
    if (doCheck) {
      if (!doCheck.ok) return { ok: false, res: jsonError(409, 'id taken') };
      if (doCheck.action === 'replay' && typeof ownerSecret === 'string') {
        return { ok: true, tierName, replay: { id: wantedId, ownerSecret, expiresAt: doCheck.expiresAt } };
      }
      if (doCheck.action === 'proceed' && (doCheck.existingToAbort || doCheck.alreadyCountedFree)) {
        const refused = doCheck.alreadyCountedFree ? null : await overFreeQuota(req, env, tierName, billingDown, ctSize);
        if (refused) return { ok: false, res: refused };
        if (doCheck.existingToAbort) {
          await env.R2_BUCKET.resumeMultipartUpload(
            doCheck.existingToAbort.r2Key,
            doCheck.existingToAbort.uploadId,
          )
            .abort()
            .catch(() => {});
        }
        return { ok: true, tierName };
      }
    }

    const taken = kvTaken;
    // Lost-reply replay of a single-shot upload that already committed: salt and manifest are
    // public once complete, so we also require the client's ownerSecret to match ownerHash.
    if (
      allowIdempotentComplete &&
      taken?.status === 'complete' &&
      taken.salt === salt &&
      taken.manifest === manifest &&
      taken.ctSize === ctSize &&
      taken.expiryDays === expiryDays &&
      (taken.once === true) === once &&
      taken.expiresAt &&
      Date.parse(taken.expiresAt) > Date.now() &&
      typeof ownerSecret === 'string' &&
      (await secretMatches(ownerSecret, taken.ownerHash))
    ) {
      return { ok: true, tierName, replay: { id: wantedId, ownerSecret, expiresAt: taken.expiresAt } };
    }
    // The same client asking again after it never got the first reply: without this its job could never
    // start, because its words always give this id. Salt and manifest are not served while a file is still
    // uploading, so only the client that sent them can repeat them. The new record replaces the old one.
    const sameClient = taken?.status === 'uploading' && taken.salt === salt && taken.manifest === manifest;
    if (taken !== null && !sameClient) return { ok: false, res: jsonError(409, 'id taken') };
    // A repeat of an init that already counted against the allowance. A bigger size counts again.
    const counted = sameClient && taken.tier === 'free' && ctSize <= taken.ctSize;
    const refused = counted ? null : await overFreeQuota(req, env, tierName, billingDown, ctSize);
    if (refused) return { ok: false, res: refused };
    if (taken && taken.uploadId) {
      await env.R2_BUCKET.resumeMultipartUpload(taken.r2Key, taken.uploadId).abort().catch(() => {});
    }
    // Defer deleting the superseded legacy KV uploading record until after ShareDO commits,
    // so a racing legacy complete linearizes strictly on ShareDO.putLegacyComplete().
    return { ok: true, tierName, replacedLegacyKv: Boolean(doStub && taken && sameClient) };
  } else {
    const refused = await overFreeQuota(req, env, tierName, billingDown, ctSize);
    if (refused) return { ok: false, res: refused };
  }
  return { ok: true, tierName };
}

/** The refusal for a free upload past the network's daily allowance, or null. Paid uploads never count. */
async function overFreeQuota(
  req: Request,
  env: Env,
  tierName: TierName,
  billingDown: boolean,
  ctSize: number,
): Promise<Response | null> {
  if (tierName !== 'free') return null;
  const over = await takeFreeQuota(req, env, ctSize);
  if (!over) return null;
  // This may be a paying customer we could not look up: ask them to retry, not to come back tomorrow.
  if (billingDown) return billingUnavailable();
  count(req, env, 'refused', { size: ctSize, tier: tierName, detail: 'daily_limit' });
  return over;
}

export async function handleInit(req: Request, env: Env, ctx?: ExecutionContext): Promise<Response> {
  const blocked = await checkUploadEntry(req, env);
  if (blocked) return blocked;

  const tooLarge = bodyTooLarge(req);
  if (tooLarge) return tooLarge;

  let raw: unknown;
  try {
    raw = await req.json();
  } catch {
    return jsonError(400, 'invalid JSON');
  }
  const validated = validateMeta(raw, env.SHARE_DO !== undefined || env.SHARE_STATE !== undefined);
  if (!validated.ok) return validated.res;
  const { wantedId, ctSize, expiryDays, salt, manifest, once } = validated.meta;

  const auth = await authorizeAndCheckId(req, env, validated.meta, ctx);
  if (!auth.ok) return auth.res;
  const { tierName } = auth;

  const id = typeof wantedId === 'string' ? wantedId : await allocateId(env);
  const r2Key = `d${expiryDays}/${id}/${hex(randomBytes(8))}`;
  const partCount = partCountFor(ctSize);
  const ownerSecret = newOwnerSecret();
  const [{ uploadId }, ownerHash] = await Promise.all([
    env.R2_BUCKET.createMultipartUpload(r2Key),
    hashSecret(ownerSecret),
  ]);
  const record: FileRecord = {
    status: 'uploading',
    r2Key,
    uploadId,
    ctSize,
    partCount,
    salt,
    manifest,
    ownerHash,
    tier: tierName,
    expiryDays,
    ...(once && { once }),
    createdAt: new Date().toISOString(),
  };
  const doStub = shareDO(env, id);
  if (doStub) {
    const [stored, uploadToken] = await Promise.all([
      doStub.putUploading(record, Date.now(), Boolean(auth.replacedLegacyKv)),
      signUploadToken(
        { id, r2Key, uploadId, ctSize, partCount, exp: Math.floor(Date.now() / 1000) + UPLOAD_TTL_S },
        env.UPLOAD_TOKEN_KEY,
      ),
    ]);
    if (!stored.ok) {
      await env.R2_BUCKET.resumeMultipartUpload(r2Key, uploadId).abort().catch(() => {});
      return jsonError(409, 'id taken');
    }
    if (auth.replacedLegacyKv) {
      await env.KV_METADATA.delete(id).catch(() => {});
    }
    if (stored.cleanupTargets.length > 0) {
      await cleanR2Targets(env.R2_BUCKET, stored.cleanupTargets);
    }
    return Response.json({ id, ownerSecret, uploadToken, partSize: PART_SIZE, partCount });
  }
  const [, uploadToken] = await Promise.all([
    env.KV_METADATA.put(id, JSON.stringify(record), { expirationTtl: UPLOAD_TTL_S }),
    signUploadToken(
      { id, r2Key, uploadId, ctSize, partCount, exp: Math.floor(Date.now() / 1000) + UPLOAD_TTL_S },
      env.UPLOAD_TOKEN_KEY,
    ),
  ]);
  return Response.json({ id, ownerSecret, uploadToken, partSize: PART_SIZE, partCount });
}

export async function handleSingleUpload(req: Request, env: Env, ctx?: ExecutionContext): Promise<Response> {
  const blocked = await checkUploadEntry(req, env);
  if (blocked) return blocked;

  const metaHeader = req.headers.get('X-Odin-Meta');
  if (!metaHeader || metaHeader.length > MAX_SINGLE_META_HEADER || !B64URL_PADDED.test(metaHeader)) {
    return jsonError(400, 'invalid X-Odin-Meta');
  }
  let raw: unknown;
  try {
    const decoded = new TextDecoder('utf-8', { fatal: true, ignoreBOM: false }).decode(fromB64url(metaHeader));
    raw = JSON.parse(decoded);
  } catch {
    return jsonError(400, 'invalid X-Odin-Meta');
  }

  const validated = validateMeta(raw, env.SHARE_DO !== undefined || env.SHARE_STATE !== undefined, PART_SIZE);
  if (!validated.ok) return validated.res;
  const { wantedId, ctSize, expiryDays, salt, manifest, once } = validated.meta;

  const cl = req.headers.get('Content-Length');
  if (cl === null) return jsonError(411, 'Content-Length required');
  if (!/^\d+$/.test(cl) || Number(cl) !== ctSize || !req.body) {
    return jsonError(400, `body must be exactly ${ctSize} bytes`);
  }

  const auth = await authorizeAndCheckId(req, env, validated.meta, ctx, true);
  if (!auth.ok) return auth.res;
  if (auth.replay) {
    await req.body.cancel().catch(() => {});
    return Response.json(auth.replay);
  }
  const { tierName } = auth;

  const id = typeof wantedId === 'string' ? wantedId : await allocateId(env);
  const r2Key = `d${expiryDays}/${id}/${hex(randomBytes(8))}`;
  const ownerSecret = validated.meta.ownerSecret ?? newOwnerSecret();

  let obj: R2Object | null;
  let ownerHash: string;
  try {
    [obj, ownerHash] = await Promise.all([env.R2_BUCKET.put(r2Key, req.body), hashSecret(ownerSecret)]);
  } catch (err) {
    const code = r2ErrorCode(err);
    if (code !== null && R2_CLIENT_ERRORS.has(code)) return jsonError(400, 'upload failed');
    return unavailable('upload failed, try again');
  }
  if (!obj || obj.size !== ctSize) {
    if (obj) await env.R2_BUCKET.delete(r2Key).catch(() => {});
    return jsonError(422, `stored ${obj?.size ?? 0} bytes, expected ${ctSize}`);
  }

  const expiration = Math.floor(Date.now() / 1000) + expiryDays * 86400;
  const done: FileRecord = {
    status: 'complete',
    r2Key,
    uploadId: '',
    ctSize,
    partCount: 1,
    salt,
    manifest,
    ownerHash,
    tier: tierName,
    expiryDays,
    ...(once && { once }),
    createdAt: new Date().toISOString(),
    expiresAt: new Date(expiration * 1000).toISOString(),
  };
  const doStub = shareDO(env, id);
  try {
    if (doStub) {
      const stored = await doStub.putComplete(done, Date.now(), Boolean(auth.replacedLegacyKv));
      if (!stored.ok) {
        await env.R2_BUCKET.delete(r2Key).catch(() => {});
        return jsonError(409, 'id taken');
      }
      if (auth.replacedLegacyKv) {
        await env.KV_METADATA.delete(id).catch(() => {});
      }
      if (stored.cleanupTargets.length > 0) {
        await cleanR2Targets(env.R2_BUCKET, stored.cleanupTargets);
      }
    } else {
      await env.KV_METADATA.put(id, JSON.stringify(done), { expiration });
    }
  } catch (err) {
    // Only delete R2 when we can confirm the metadata write did NOT commit;
    // an ambiguous RPC failure after ShareDO committed must never destroy live bytes.
    if (doStub) {
      const committed = await doStub.getRecord().catch(() => undefined);
      if (committed !== undefined && committed?.r2Key !== r2Key) {
        await env.R2_BUCKET.delete(r2Key).catch(() => {});
      }
    } else {
      await env.R2_BUCKET.delete(r2Key).catch(() => {});
    }
    throw err;
  }
  count(req, env, 'upload', { size: ctSize, tier: tierName, expiryDays });
  return Response.json({ id, ownerSecret, expiresAt: done.expiresAt });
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
    const found = await getShareRecord(env, id).catch(() => undefined);
    const rec = found === undefined ? undefined : found?.record ?? null;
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

  const [jsonRes, found] = await Promise.all([
    req.json().then(
      (value) => ({ ok: true as const, value }),
      () => ({ ok: false as const }),
    ),
    getShareRecord(env, id),
  ]);
  const rec = found?.record ?? null;
  const source = found?.source ?? 'kv';

  let parts: R2UploadedPart[];
  try {
    if (!jsonRes.ok) throw new Error();
    const body = jsonRes.value as { parts?: { n?: unknown; etag?: unknown }[] };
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

  if (!rec || rec.uploadId !== claims.uploadId) return jsonError(404, 'not found');
  if (rec.status === 'complete') return Response.json({ id, expiresAt: rec.expiresAt });

  let completedNow = false;
  let obj: R2Object | null = null;
  try {
    obj = await env.R2_BUCKET.resumeMultipartUpload(rec.r2Key, rec.uploadId).complete(parts);
    completedNow = true;
  } catch (err) {
    const raced = await r2Head(env.R2_BUCKET, rec.r2Key);
    obj = raced.ok ? raced.obj : null;
    if (!obj) {
      const latestFound = await getShareRecord(env, id).catch(() => undefined);
      const latest = latestFound === undefined ? undefined : latestFound?.record ?? null;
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
  if (obj.size !== rec.ctSize) {
    await env.R2_BUCKET.delete(rec.r2Key);
    if (source === 'do') await shareDO(env, id)?.deleteRecord(rec.r2Key);
    else await env.KV_METADATA.delete(id);
    return jsonError(422, `stored ${obj.size} bytes, expected ${rec.ctSize}`);
  }

  const expiration = Math.floor(Date.now() / 1000) + rec.expiryDays * 86400;
  const expiresAt = new Date(expiration * 1000).toISOString();

  if (source === 'do') {
    // Strongly consistent linearizable transition inside ShareDO: if DELETE raced during
    // mp.complete, ShareDO is already empty and markComplete returns not_found.
    const committed = await shareDO(env, id)!.markComplete(claims.uploadId, expiresAt);
    if (!committed.ok) {
      await env.R2_BUCKET.delete(rec.r2Key).catch(() => {});
      return jsonError(404, 'not found');
    }
    if (committed.transitioned) {
      count(req, env, 'upload', { size: rec.ctSize, tier: rec.tier, expiryDays: rec.expiryDays });
    }
    return Response.json({ id, expiresAt: committed.record.expiresAt });
  }

  // Legacy KV path: a DELETE that ran during mp.complete removed the object (it deletes R2 before KV).
  if (completedNow) {
    const check = await r2Head(env.R2_BUCKET, rec.r2Key);
    if (!check.ok) return unavailable('could not complete upload, try again');
    if (!check.obj) return jsonError(404, 'not found');
  }

  const done: FileRecord = { ...rec, status: 'complete', expiresAt };
  const doCheck = shareDO(env, id);
  if (doCheck) {
    // Promote legacy KV completion directly into ShareDO so racing replacements and
    // legacy completions linearize on one actor and never leave dual KV+DO records.
    const promoted = await doCheck.putLegacyComplete(done);
    if (!promoted.ok) {
      await env.R2_BUCKET.delete(rec.r2Key).catch(() => {});
      return jsonError(404, 'not found');
    }
    await env.KV_METADATA.delete(id).catch(() => {});
    const check = await r2Head(env.R2_BUCKET, rec.r2Key);
    if (!check.ok) return unavailable('could not complete upload, try again');
    if (!check.obj) {
      await doCheck.deleteRecord(done.r2Key).catch(() => {});
      return jsonError(404, 'not found');
    }
    if (promoted.transitioned) {
      count(req, env, 'upload', { size: rec.ctSize, tier: rec.tier, expiryDays: rec.expiryDays });
    }
    return Response.json({ id, expiresAt: promoted.record.expiresAt });
  }

  await env.KV_METADATA.put(id, JSON.stringify(done), { expiration });
  // Catch the narrower race where DELETE lands during KV_METADATA.put.
  const check = await r2Head(env.R2_BUCKET, rec.r2Key);
  if (!check.ok) return unavailable('could not complete upload, try again');
  if (!check.obj) {
    await env.KV_METADATA.delete(id).catch(() => {});
    return jsonError(404, 'not found');
  }
  count(req, env, 'upload', { size: rec.ctSize, tier: rec.tier, expiryDays: rec.expiryDays });
  return Response.json({ id, expiresAt: done.expiresAt });
}

/** For the sender: whether the link was opened and the files downloaded. Yes or no, never who, when or how often. */
export async function handleStatus(req: Request, env: Env, id: string): Promise<Response> {
  const limited = await downloadLimited(env, req);
  if (limited) return limited;
  const doStub = shareDO(env, id);
  if (doStub) {
    const doStatus = await doStub.status();
    if (doStatus) {
      if (!(await secretMatches(bearer(req), doStatus.record.ownerHash))) return jsonError(403, 'invalid owner secret');
      return Response.json(
        { opened: doStatus.opened, downloaded: doStatus.downloaded },
        { headers: { 'Cache-Control': 'no-store' } },
      );
    }
  }
  const rec = await env.KV_METADATA.get<FileRecord>(id, 'json');
  if (!rec) return jsonError(404, 'not found');
  if (!(await secretMatches(bearer(req), rec.ownerHash))) return jsonError(403, 'invalid owner secret');
  const status = (await shareState(env, rec)?.status()) ?? {};
  return Response.json(status, { headers: { 'Cache-Control': 'no-store' } });
}

export async function handleDelete(req: Request, env: Env, id: string): Promise<Response> {
  const limited = await rateLimited(env.RL_READ, req);
  if (limited) return limited;
  const found = await getShareRecord(env, id);
  if (!found) return jsonError(404, 'not found');
  const { record: rec, source } = found;
  if (!(await secretMatches(bearer(req), rec.ownerHash))) return jsonError(403, 'invalid owner secret');

  if (source === 'do') {
    // Atomically mark `deleting` with generation CAS (`rec.r2Key`) so readers
    // immediately get 404 while preserving an alarm to retry if R2 cleanup fails.
    const removing = await shareDO(env, id)!.markDeleting(rec.r2Key);
    if (!removing) return jsonError(404, 'not found');
    try {
      if (removing.v !== 4 && removing.status === 'uploading' && removing.uploadId) {
        try {
          await env.R2_BUCKET.resumeMultipartUpload(removing.r2Key, removing.uploadId).abort();
        } catch (err) {
          if (r2ErrorCode(err) !== 10024) throw err;
        }
      }
      await env.R2_BUCKET.delete(removing.r2Key);
      if (removing.r2PartKeys && removing.r2PartKeys.length > 0) {
        for (let i = 0; i < removing.r2PartKeys.length; i += 1000) {
          await env.R2_BUCKET.delete(removing.r2PartKeys.slice(i, i + 1000));
        }
      }
    } catch (err) {
      console.error('r2 delete failed, alarm will retry', err);
      return unavailable('delete failed, try again');
    }
    await shareDO(env, id)!.deleteRecord(removing.r2Key);
  } else {
    if (rec.status === 'uploading') {
      await Promise.all([
        env.R2_BUCKET.resumeMultipartUpload(rec.r2Key, rec.uploadId).abort().catch(() => {}),
        env.R2_BUCKET.delete(rec.r2Key),
      ]);
    } else {
      await env.R2_BUCKET.delete(rec.r2Key);
    }
    await Promise.all([
      env.KV_METADATA.delete(id),
      shareState(env, rec)?.forget().catch((e) => console.error('share state', e)),
    ]);
  }
  return new Response(null, { status: 204 });
}

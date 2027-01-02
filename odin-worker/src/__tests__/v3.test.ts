import { describe, it, expect } from 'vitest';
import { createExecutionContext, env, SELF } from 'cloudflare:test';
import { PART_SIZE, ctLen, partCountFor } from '../lib/v3';
import { signUploadToken, verifyUploadToken } from '../lib/upload_token';
import { fromB64url, b64url } from '../lib/code';
import { clientKey } from '../lib/ratelimit';
import { parseRange } from '../handlers/files';
import { handleComplete, handleDelete, handleInit, handlePart, handleSingleUpload } from '../handlers/uploads';
import { getShareRecord } from '../lib/share_store';
import worker from '../index';
import { TIERS } from '../lib/tier';
import lifecycle from '../../r2-lifecycle.json';
import type { FileRecord } from '../types';

const BASE = 'https://odin.test';
const SALT = b64url(new Uint8Array(16).fill(7));
const MANIFEST = b64url(new Uint8Array(64).fill(9));
const OTHER_SALT = b64url(new Uint8Array(16).fill(6));
let ipSeq = 0;
const freshIp = () => `10.0.${Math.floor(++ipSeq / 250)}.${ipSeq % 250}`;

async function sha(b: ArrayBuffer | Uint8Array): Promise<string> {
  return b64url(new Uint8Array(await crypto.subtle.digest('SHA-256', b)));
}

function bytes(len: number, seed = 1): Uint8Array {
  const out = new Uint8Array(len);
  for (let i = 0; i < len; i++) out[i] = (i * 31 + seed) & 0xff;
  return out;
}

async function init(body: Record<string, unknown>, ip = freshIp()) {
  return SELF.fetch(`${BASE}/api/v3/uploads`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', 'CF-Connecting-IP': ip },
    body: JSON.stringify({ salt: SALT, manifest: MANIFEST, expiryDays: 1, ...body }),
  });
}

type InitRes = { id: string; ownerSecret: string; uploadToken: string; partSize: number; partCount: number };

async function start(ctSize: number): Promise<InitRes> {
  const res = await init({ ctSize });
  expect(res.status).toBe(200);
  return res.json();
}

function putPart(u: InitRes, n: number, body: BodyInit, token = u.uploadToken) {
  return SELF.fetch(`${BASE}/api/v3/uploads/${u.id}/parts/${n}`, {
    method: 'PUT',
    headers: { Authorization: `Bearer ${token}`, 'CF-Connecting-IP': freshIp() },
    body,
  });
}

function complete(u: InitRes, parts: { n: number; etag: string }[]) {
  return SELF.fetch(`${BASE}/api/v3/uploads/${u.id}/complete`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${u.uploadToken}`, 'Content-Type': 'application/json', 'CF-Connecting-IP': freshIp() },
    body: JSON.stringify({ parts }),
  });
}

function get(path: string, headers: Record<string, string> = {}) {
  return SELF.fetch(`${BASE}${path}`, { headers: { 'CF-Connecting-IP': freshIp(), ...headers } });
}

function del(id: string, secret: string) {
  return SELF.fetch(`${BASE}/api/v3/uploads/${id}`, {
    method: 'DELETE',
    headers: { Authorization: `Bearer ${secret}`, 'CF-Connecting-IP': freshIp() },
  });
}

async function uploadAll(ct: Uint8Array): Promise<{ u: InitRes; parts: { n: number; etag: string }[] }> {
  const u = await start(ct.length);
  const parts = [];
  for (let n = 1; n <= u.partCount; n++) {
    const res = await putPart(u, n, ct.slice((n - 1) * PART_SIZE, n * PART_SIZE));
    expect(res.status).toBe(200);
    parts.push((await res.json()) as { n: number; etag: string });
  }
  return { u, parts };
}

async function uploadSmall(ct = bytes(1000)) {
  const { u, parts } = await uploadAll(ct);
  expect((await complete(u, parts)).status).toBe(200);
  return u;
}

describe('constants', () => {
  it('match the spec table', () => {
    expect(PART_SIZE).toBe(8_388_736);
    expect(ctLen(0)).toBe(16);
    expect(ctLen(1048577)).toBe(1048577 + 32);
    expect(partCountFor(ctLen(5 * 1024 ** 3))).toBe(640);
    expect(partCountFor(ctLen(100 * 1024 ** 2))).toBe(13);
  });
});

describe('GET /api/v3/config', () => {
  it('returns tiers, chunk, part, singleUploadMaxBytes and minAppVersion', async () => {
    const body = (await (await SELF.fetch(`${BASE}/api/v3/config`)).json()) as Record<string, any>;
    expect(Object.keys(body).sort()).toEqual([
      'chunkSize',
      'cutThrough',
      'minAppVersion',
      'oneDownload',
      'oprf',
      'partSize',
      'singleUploadMaxBytes',
      'splitKey',
      'tiers',
      'v4',
      'v4PartSize',
    ]);
    expect(body.v4).toBe(true);
    expect(body.cutThrough).toBe(true);
    expect(body.splitKey).toBe(true);
    expect(body.oprf).toBe(true);
    expect(body.tiers.free).toEqual({ maxBytes: 1024 ** 3, expiryDays: [1] });
    expect(body.chunkSize).toBe(1048576);
    expect(body.partSize).toBe(PART_SIZE);
    expect(body.singleUploadMaxBytes).toBe(PART_SIZE);
  });

  it('unknown routes return 404', async () => {
    expect((await SELF.fetch(`${BASE}/api/v3/nope`)).status).toBe(404);
  });
});

describe('POST /api/v3/uploads', () => {
  it('returns an 8-symbol Crockford id and stores only the owner secret hash', async () => {
    const u = await start(100);
    expect(u.id).toMatch(/^[0-9A-HJKMNP-TV-Z]{8}$/);
    expect(u.partCount).toBe(1);
    expect(u.partSize).toBe(PART_SIZE);
    expect(fromB64url(u.ownerSecret)).toHaveLength(32);
    const rec = (await getShareRecord(env, u.id))!.record;
    expect(rec.status).toBe('uploading');
    expect(rec.r2Key).toMatch(new RegExp(`^d1/${u.id}/[0-9a-f]{16}$`));
    expect(JSON.stringify(rec)).not.toContain(u.ownerSecret);
  });

  it('takes a words-code id from the client, once', async () => {
    const id = 'X15TE2ZAVB6C688G';
    const res = await init({ ctSize: 100, id });
    expect(res.status).toBe(200);
    const u: InitRes = await res.json();
    expect(u.id).toBe(id);
    expect((await getShareRecord(env, id))!.record.status).toBe('uploading');
    expect((await init({ ctSize: 100, id, salt: OTHER_SALT })).status).toBe(409);
    expect((await putPart(u, 1, bytes(100))).status).toBe(200);
    expect((await SELF.fetch(`${BASE}/api/v3/files/${id}`, { headers: { 'CF-Connecting-IP': freshIp() } })).status).toBe(404);
  });

  it('lets the same client init a words-code id again after a lost reply, until it completes', async () => {
    const id = 'X15TE2ZAVB6C688H';
    const lost: InitRes = await (await init({ ctSize: 100, id })).json();
    // Someone else (other salt or manifest) is refused.
    expect((await init({ ctSize: 100, id, salt: OTHER_SALT })).status).toBe(409);
    expect((await init({ ctSize: 100, id, manifest: b64url(new Uint8Array(64).fill(8)) })).status).toBe(409);
    const again = await init({ ctSize: 100, id });
    expect(again.status).toBe(200);
    const u: InitRes = await again.json();
    expect(u.id).toBe(id);
    expect(u.uploadToken).not.toBe(lost.uploadToken);
    // The first try's upload is gone: its token can no longer finish the file.
    const part = await putPart(u, 1, bytes(100));
    const { etag } = await part.json<{ etag: string }>();
    expect((await complete(lost, [{ n: 1, etag }])).status).toBe(404);
    expect((await complete(u, [{ n: 1, etag }])).status).toBe(200);
    // A finished file is never replaced, even by the same salt and manifest.
    expect((await init({ ctSize: 100, id })).status).toBe(409);
    expect((await getShareRecord(env, id))!.record.status).toBe('complete');
  });

  it('400 for a malformed client id', async () => {
    for (const id of ['K7QM3XPA', 'X15TE2ZAVB6C688U', 'x15te2zavb6c688g', 'X15TE2ZAVB6C688GG', 42, null]) {
      expect((await init({ ctSize: 100, id })).status, String(id)).toBe(400);
    }
  });

  it('413 when ctSize exceeds the tier', async () => {
    expect((await init({ ctSize: ctLen(1024 ** 3) })).status).toBe(200);
    expect((await init({ ctSize: ctLen(1024 ** 3) + 1 })).status).toBe(413);
  });

  it('400 when expiryDays is not allowed for the tier', async () => {
    expect((await init({ ctSize: 100, expiryDays: 7 })).status).toBe(400);
  });

  it('400 on bad ctSize, salt or manifest', async () => {
    expect((await init({ ctSize: 15 })).status).toBe(400);
    expect((await init({ ctSize: 1.5 })).status).toBe(400);
    expect((await init({ ctSize: 100, salt: 'short' })).status).toBe(400);
    expect((await init({ ctSize: 100, manifest: 'not b64url!' })).status).toBe(400);
  });

  it('413 on an oversized body and 411 without Content-Length, before parsing', async () => {
    expect((await init({ ctSize: 100, manifest: 'A'.repeat(200_000) })).status).toBe(413);
    const json = JSON.stringify({ ctSize: 100, expiryDays: 1, salt: SALT, manifest: MANIFEST });
    const stream = new ReadableStream({
      start(c) {
        c.enqueue(new TextEncoder().encode(json));
        c.close();
      },
    });
    const res = await SELF.fetch(`${BASE}/api/v3/uploads`, {
      method: 'POST',
      headers: { 'CF-Connecting-IP': freshIp() },
      body: stream,
    });
    expect(res.status).toBe(411);
  });

  it('429 with Retry-After past 5 per minute per IP', async () => {
    const ip = '203.0.113.9';
    for (let i = 0; i < 5; i++) expect((await init({ ctSize: 100 }, ip)).status).toBe(200);
    const res = await init({ ctSize: 100 }, ip);
    expect(res.status).toBe(429);
    expect(res.headers.get('Retry-After')).toBe('60');
  });
});

describe('PUT /api/v3/uploads/:id/parts/:n', () => {
  it('400 on a wrong part length', async () => {
    const u = await start(1000);
    expect((await putPart(u, 1, bytes(999))).status).toBe(400);
  });

  it('411 when Content-Length is missing', async () => {
    const u = await start(1000);
    const stream = new ReadableStream({
      start(c) {
        c.enqueue(bytes(1000));
        c.close();
      },
    });
    expect((await putPart(u, 1, stream)).status).toBe(411);
  });

  it('400 on a part number out of range', async () => {
    const u = await start(1000);
    expect((await putPart(u, 2, bytes(1000))).status).toBe(400);
  });

  it('401 on a tampered, expired or other-id token', async () => {
    const u = await start(1000);
    const [body, sig] = u.uploadToken.split('.');
    const flipped = `${body}.${sig[0] === 'A' ? 'B' : 'A'}${sig.slice(1)}`;
    expect((await putPart(u, 1, bytes(1000), flipped)).status).toBe(401);

    const claims = (await verifyUploadToken(u.uploadToken, env.UPLOAD_TOKEN_KEY))!;
    const expired = await signUploadToken({ ...claims, exp: Math.floor(Date.now() / 1000) - 1 }, env.UPLOAD_TOKEN_KEY);
    expect((await putPart(u, 1, bytes(1000), expired)).status).toBe(401);

    const forged = await signUploadToken(claims, 'some-other-key');
    expect((await putPart(u, 1, bytes(1000), forged)).status).toBe(401);

    const other = await start(1000);
    expect((await putPart(other, 1, bytes(1000), u.uploadToken)).status).toBe(401);
  });
});

describe('round trip', () => {
  it('2 real 8 MiB parts, complete, info, payload byte-identical', async () => {
    const ct = bytes(PART_SIZE + 4321, 5);
    const { u, parts } = await uploadAll(ct);
    expect(u.partCount).toBe(2);

    expect((await get(`/api/v3/files/${u.id}`)).status).toBe(404);

    const done = await complete(u, parts);
    expect(done.status).toBe(200);
    const rec = (await getShareRecord(env, u.id))!.record;
    expect(rec.status).toBe('complete');
    const expiresMs = Date.parse(rec.expiresAt!);
    expect(Math.abs(expiresMs - Date.now() - 86400_000)).toBeLessThan(10_000);

    const info = await get(`/api/v3/files/${u.id}`);
    expect(info.status).toBe(200);
    expect(await info.json()).toEqual({ v: 3, salt: SALT, manifest: MANIFEST, ctSize: ct.length, expiresAt: rec.expiresAt });

    const payload = await get(`/api/v3/files/${u.id}/payload`);
    expect(payload.status).toBe(200);
    expect(payload.headers.get('Accept-Ranges')).toBe('bytes');
    expect(payload.headers.get('Cache-Control')).toBe('no-store');
    expect(payload.headers.get('Content-Length')).toBe(String(ct.length));
    expect(payload.headers.get('X-Content-Type-Options')).toBe('nosniff');
    const got = await payload.arrayBuffer();
    expect(got.byteLength).toBe(ct.length);
    expect(await sha(got)).toBe(await sha(ct));

    const ranged = await get(`/api/v3/files/${u.id}/payload`, { Range: `bytes=${PART_SIZE - 10}-${PART_SIZE + 9}` });
    expect(ranged.status).toBe(206);
    expect(ranged.headers.get('Content-Range')).toBe(`bytes ${PART_SIZE - 10}-${PART_SIZE + 9}/${ct.length}`);
    expect(ranged.headers.get('Content-Length')).toBe('20');
    expect(ranged.headers.get('Accept-Ranges')).toBe('bytes');
    expect(ranged.headers.get('Cache-Control')).toBe('no-store');
    expect(ranged.headers.get('X-Content-Type-Options')).toBe('nosniff');
    expect(new Uint8Array(await ranged.arrayBuffer())).toEqual(ct.slice(PART_SIZE - 10, PART_SIZE + 10));

    const open = await get(`/api/v3/files/${u.id}/payload`, { Range: `bytes=${PART_SIZE}-` });
    expect(open.status).toBe(206);
    expect(await sha(await open.arrayBuffer())).toBe(await sha(ct.slice(PART_SIZE)));

    const bad = await get(`/api/v3/files/${u.id}/payload`, { Range: `bytes=${ct.length}-` });
    expect(bad.status).toBe(416);
    expect(bad.headers.get('Content-Range')).toBe(`bytes */${ct.length}`);
  });

  it('413 on an oversized complete body', async () => {
    const u = await start(1000);
    const parts = Array.from({ length: 5000 }, (_, i) => ({ n: i + 1, etag: 'e'.repeat(32) }));
    expect((await complete(u, parts)).status).toBe(413);
  });

  it('a repeated complete returns 200', async () => {
    const { u, parts } = await uploadAll(bytes(500));
    expect((await complete(u, parts)).status).toBe(200);
    expect((await complete(u, parts)).status).toBe(200);
  });

  it('a complete that loses the race to another complete still returns 200', async () => {
    const { u, parts } = await uploadAll(bytes(500));
    const claims = (await verifyUploadToken(u.uploadToken, env.UPLOAD_TOKEN_KEY))!;
    const bucket = env.R2_BUCKET;
    // Another request's R2 complete lands right before ours calls mp.complete, forcing ours into catch -> head recovery.
    const racing = {
      head: (key: string) => bucket.head(key),
      resumeMultipartUpload: (key: string, id: string) => {
        const mp = bucket.resumeMultipartUpload(key, id);
        return {
          abort: () => mp.abort(),
          complete: async (ps: R2UploadedPart[]) => {
            await bucket
              .resumeMultipartUpload(claims.r2Key, claims.uploadId)
              .complete(parts.map(p => ({ partNumber: p.n, etag: p.etag })));
            return mp.complete(ps);
          },
        };
      },
    } as unknown as R2Bucket;
    const json = JSON.stringify({ parts });
    const req = new Request(`${BASE}/api/v3/uploads/${u.id}/complete`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${u.uploadToken}`, 'Content-Length': String(json.length) },
      body: json,
    });
    const res = await handleComplete(req, { ...env, R2_BUCKET: racing }, u.id);
    expect(res.status).toBe(200);
    expect((await get(`/api/v3/files/${u.id}`)).status).toBe(200);
  });

  it('finishes the job when R2 completed but the KV write did not', async () => {
    const { u, parts } = await uploadAll(bytes(500));
    const claims = (await verifyUploadToken(u.uploadToken, env.UPLOAD_TOKEN_KEY))!;
    await env.R2_BUCKET.resumeMultipartUpload(claims.r2Key, claims.uploadId).complete(
      parts.map(p => ({ partNumber: p.n, etag: p.etag })),
    );
    expect((await complete(u, parts)).status).toBe(200);
    expect((await get(`/api/v3/files/${u.id}`)).status).toBe(200);
  });

  it('422 and deletes the upload when the stored size does not match ctSize', async () => {
    const ct = bytes(PART_SIZE + 100);
    const { u, parts } = await uploadAll(ct);
    // complete() itself refuses a short list, so complete R2 with part 1 only behind its back.
    const claims = (await verifyUploadToken(u.uploadToken, env.UPLOAD_TOKEN_KEY))!;
    await env.R2_BUCKET.resumeMultipartUpload(claims.r2Key, claims.uploadId).complete([
      { partNumber: 1, etag: parts[0].etag },
    ]);
    const res = await complete(u, parts);
    expect(res.status).toBe(422);
    expect(await env.R2_BUCKET.head(claims.r2Key)).toBeNull();
    expect(await getShareRecord(env, u.id)).toBeNull();
  });
});

describe('fail closed', () => {
  it('an empty UPLOAD_TOKEN_KEY signs and verifies nothing', async () => {
    const claims = { id: 'ZZZZZZZZ', r2Key: 'd1/x', uploadId: 'u', ctSize: 16, partCount: 1, exp: 4102444800 };
    const body = b64url(new TextEncoder().encode(JSON.stringify(claims)));
    const mac = async (key: Uint8Array) => {
      const k = await crypto.subtle.importKey('raw', key, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
      return b64url(new Uint8Array(await crypto.subtle.sign('HMAC', k, new TextEncoder().encode(body))));
    };
    // HMAC zero-pads its key, so one zero byte forges what an empty key would sign.
    expect(await verifyUploadToken(`${body}.${await mac(new Uint8Array(1))}`, '')).toBeNull();
    await expect(signUploadToken(claims, '')).rejects.toThrow();
    await expect(signUploadToken(claims, undefined as unknown as string)).rejects.toThrow();
  });

  it('a complete record without expiresAt serves nothing', async () => {
    const rec = { status: 'complete', r2Key: 'd1/NOEXP000/x', ctSize: 16, salt: SALT, manifest: MANIFEST };
    await env.KV_METADATA.put('N0EXP000', JSON.stringify(rec));
    expect((await get('/api/v3/files/N0EXP000')).status).toBe(404);
    expect((await get('/api/v3/files/N0EXP000/payload')).status).toBe(404);
  });
});

describe('DELETE /api/v3/uploads/:id', () => {
  it('rejects a wrong owner secret, then delete, then delete is 404', async () => {
    const u = await uploadSmall();
    expect((await del(u.id, 'wrong')).status).toBe(403);
    expect((await del(u.id, u.ownerSecret)).status).toBe(204);
    expect((await del(u.id, u.ownerSecret)).status).toBe(404);
    expect((await get(`/api/v3/files/${u.id}`)).status).toBe(404);
    expect((await get(`/api/v3/files/${u.id}/payload`)).status).toBe(404);
  });

  it('aborts an upload in progress', async () => {
    const u = await start(1000);
    expect((await del(u.id, u.ownerSecret)).status).toBe(204);
    expect((await putPart(u, 1, bytes(1000))).status).toBe(404);
  });
});

describe('RL_READ', () => {
  it('429 past 60 deletes per minute per IP', async () => {
    const statuses = [];
    for (let i = 0; i < 61; i++) {
      const res = await SELF.fetch(`${BASE}/api/v3/uploads/ZZZZZZZZ`, {
        method: 'DELETE',
        headers: { 'CF-Connecting-IP': '203.0.113.77', Authorization: 'Bearer x' },
      });
      statuses.push(res.status);
    }
    expect(statuses.slice(0, 60).every(s => s === 404)).toBe(true);
    expect(statuses[60]).toBe(429);
  });

  it('429 past 60 reads per minute per /64', async () => {
    const statuses = [];
    for (let i = 0; i < 61; i++) {
      const res = await SELF.fetch(`${BASE}/api/v3/files/ZZZZZZZZ`, {
        headers: { 'CF-Connecting-IP': `2001:db8:1:2::${i.toString(16)}` },
      });
      statuses.push(res.status);
    }
    expect(statuses.slice(0, 60).every(s => s === 404)).toBe(true);
    expect(statuses[60]).toBe(429);
  });
});

describe('helpers', () => {
  it('clientKey truncates IPv6 to /64', () => {
    const k = (ip: string) => clientKey(new Request(BASE, { headers: { 'CF-Connecting-IP': ip } }));
    expect(k('1.2.3.4')).toBe('1.2.3.4');
    expect(k('2001:db8::1')).toBe('2001:db8:0:0::/64');
    expect(k('2001:0db8:0001:0002:aaaa:bbbb:cccc:dddd')).toBe('2001:db8:1:2::/64');
    expect(k('2001:db8:1:2::')).toBe('2001:db8:1:2::/64');
    expect(k('::ffff:1.2.3.4')).toBe('1.2.3.4');
    expect(k('::ffff:5.6.7.8')).toBe('5.6.7.8');
  });

  it('r2-lifecycle.json outlives every tier expiry and leaves no key without a rule', () => {
    const age = (prefix: string | undefined) =>
      lifecycle.rules.find(r => r.deleteObjectsTransition && (r.conditions as { prefix?: string }).prefix === prefix)
        ?.deleteObjectsTransition?.condition.maxAge;
    const days = [...new Set(Object.values(TIERS).flatMap(t => [...t.expiryDays]))];
    for (const d of days) expect(age(`d${d}/`), `d${d}/`).toBe((d + 1) * 86400);
    expect(age(undefined)).toBeGreaterThanOrEqual((Math.max(...days) + 1) * 86400);
  });

  it('parseRange', () => {
    expect(parseRange(null, 100)).toBeNull();
    expect(parseRange('bytes=0-9', 100)).toEqual({ offset: 0, length: 10 });
    expect(parseRange('bytes=90-200', 100)).toEqual({ offset: 90, length: 10 });
    expect(parseRange('bytes=-10', 100)).toEqual({ offset: 90, length: 10 });
    expect(parseRange('bytes=-500', 100)).toEqual({ offset: 0, length: 100 });
    expect(parseRange('bytes=100-', 100)).toBe('unsatisfiable');
    expect(parseRange('bytes=0-1,5-6', 100)).toBeNull();
    expect(parseRange('bytes=9-1', 100)).toBeNull();
    expect(parseRange('bytes=-0', 100)).toBe('unsatisfiable');
    expect(parseRange(`bytes=${'9'.repeat(400)}-`, 100)).toBe('unsatisfiable');
    expect(parseRange(`bytes=5-${'9'.repeat(400)}`, 100)).toEqual({ offset: 5, length: 95 });
  });
});

describe('swarm hardening', () => {
  it('a DELETE that lands while complete runs leaves no record and skips KV.put', async () => {
    const { u, parts } = await uploadAll(bytes(500));
    const bucket = env.R2_BUCKET;
    let putCalls = 0;
    const kv = {
      get: (key: string, type?: 'json') => env.KV_METADATA.get(key, type as 'json'),
      put: (key: string, value: string, options?: KVNamespacePutOptions) => {
        putCalls++;
        return env.KV_METADATA.put(key, value, options);
      },
      delete: (key: string) => env.KV_METADATA.delete(key),
    } as unknown as KVNamespace;
    // R2 complete succeeds, then the owner's DELETE runs before complete writes the record.
    const racing = {
      head: (key: string) => bucket.head(key),
      delete: (key: string) => bucket.delete(key),
      resumeMultipartUpload: (key: string, id: string) => {
        const mp = bucket.resumeMultipartUpload(key, id);
        return {
          abort: () => mp.abort(),
          complete: async (ps: R2UploadedPart[]) => {
            const obj = await mp.complete(ps);
            const d = await handleDelete(
              new Request(`${BASE}/api/v3/uploads/${u.id}`, {
                method: 'DELETE',
                headers: { Authorization: `Bearer ${u.ownerSecret}`, 'CF-Connecting-IP': freshIp() },
              }),
              env,
              u.id,
            );
            expect(d.status).toBe(204);
            return obj;
          },
        };
      },
    } as unknown as R2Bucket;
    const json = JSON.stringify({ parts });
    const req = new Request(`${BASE}/api/v3/uploads/${u.id}/complete`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${u.uploadToken}`, 'Content-Length': String(json.length) },
      body: json,
    });
    const res = await handleComplete(req, { ...env, R2_BUCKET: racing, KV_METADATA: kv }, u.id);
    expect(res.status).toBe(404);
    expect(putCalls).toBe(0);
    expect(await env.KV_METADATA.get(u.id)).toBeNull();
    expect((await get(`/api/v3/files/${u.id}`)).status).toBe(404);
  });

  it('a DELETE that lands during KV_METADATA.put rolls back the KV write and returns 404', async () => {
    const legacyEnv = { ...env, SHARE_DO: undefined };
    const initJson = JSON.stringify({ ctSize: 500, expiryDays: 1, salt: SALT, manifest: MANIFEST });
    const u: InitRes = await (
      await handleInit(
        new Request(`${BASE}/api/v3/uploads`, {
          method: 'POST',
          headers: { 'Content-Length': String(initJson.length), 'CF-Connecting-IP': freshIp() },
          body: initJson,
        }),
        legacyEnv,
      )
    ).json();
    const pRes = await handlePart(
      new Request(`${BASE}/api/v3/uploads/${u.id}/parts/1`, {
        method: 'PUT',
        headers: { Authorization: `Bearer ${u.uploadToken}`, 'Content-Length': '500', 'CF-Connecting-IP': freshIp() },
        body: bytes(500),
      }),
      legacyEnv,
      u.id,
      '1',
    );
    const parts = [(await pRes.json()) as { n: number; etag: string }];
    let putCalls = 0;
    const kv = {
      get: (key: string, type?: 'json') => env.KV_METADATA.get(key, type as 'json'),
      put: async (key: string, value: string, options?: KVNamespacePutOptions) => {
        putCalls++;
        const d = await handleDelete(
          new Request(`${BASE}/api/v3/uploads/${u.id}`, {
            method: 'DELETE',
            headers: { Authorization: `Bearer ${u.ownerSecret}`, 'CF-Connecting-IP': freshIp() },
          }),
          legacyEnv,
          u.id,
        );
        expect(d.status).toBe(204);
        return env.KV_METADATA.put(key, value, options);
      },
      delete: (key: string) => env.KV_METADATA.delete(key),
    } as unknown as KVNamespace;
    const json = JSON.stringify({ parts });
    const req = new Request(`${BASE}/api/v3/uploads/${u.id}/complete`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${u.uploadToken}`, 'Content-Length': String(json.length) },
      body: json,
    });
    const res = await handleComplete(req, { ...legacyEnv, KV_METADATA: kv }, u.id);
    expect(res.status).toBe(404);
    expect(putCalls).toBe(1);
    expect(await env.KV_METADATA.get(u.id)).toBeNull();
    expect((await get(`/api/v3/files/${u.id}`)).status).toBe(404);
  });

  it('a DELETE during KV_METADATA.put still returns 404 if the rollback KV delete throws', async () => {
    const legacyEnv = { ...env, SHARE_DO: undefined };
    const initJson = JSON.stringify({ ctSize: 500, expiryDays: 1, salt: SALT, manifest: MANIFEST });
    const u: InitRes = await (
      await handleInit(
        new Request(`${BASE}/api/v3/uploads`, {
          method: 'POST',
          headers: { 'Content-Length': String(initJson.length), 'CF-Connecting-IP': freshIp() },
          body: initJson,
        }),
        legacyEnv,
      )
    ).json();
    const pRes = await handlePart(
      new Request(`${BASE}/api/v3/uploads/${u.id}/parts/1`, {
        method: 'PUT',
        headers: { Authorization: `Bearer ${u.uploadToken}`, 'Content-Length': '500', 'CF-Connecting-IP': freshIp() },
        body: bytes(500),
      }),
      legacyEnv,
      u.id,
      '1',
    );
    const parts = [(await pRes.json()) as { n: number; etag: string }];
    const kv = {
      get: (key: string, type?: 'json') => env.KV_METADATA.get(key, type as 'json'),
      put: async (key: string, value: string, options?: KVNamespacePutOptions) => {
        const d = await handleDelete(
          new Request(`${BASE}/api/v3/uploads/${u.id}`, {
            method: 'DELETE',
            headers: { Authorization: `Bearer ${u.ownerSecret}`, 'CF-Connecting-IP': freshIp() },
          }),
          legacyEnv,
          u.id,
        );
        expect(d.status).toBe(204);
        return env.KV_METADATA.put(key, value, options);
      },
      delete: () => Promise.reject(new Error('429 too many writes to key')),
    } as unknown as KVNamespace;
    const json = JSON.stringify({ parts });
    const req = new Request(`${BASE}/api/v3/uploads/${u.id}/complete`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${u.uploadToken}`, 'Content-Length': String(json.length) },
      body: json,
    });
    const res = await handleComplete(req, { ...legacyEnv, KV_METADATA: kv }, u.id);
    expect(res.status).toBe(404);
    await env.KV_METADATA.delete(u.id);
  });

  it('complete rejects empty and oversized etags with 400', async () => {
    const { u, parts } = await uploadAll(bytes(500));
    expect((await complete(u, [{ n: 1, etag: '' }])).status).toBe(400);
    expect((await complete(u, [{ n: 1, etag: 'e'.repeat(257) }])).status).toBe(400);
    expect((await complete(u, parts)).status).toBe(200);
  });

  it('complete takes only parts 1..partCount in order, and a bad list keeps the upload alive', async () => {
    const { u, parts } = await uploadAll(bytes(PART_SIZE * 2 + 50));
    const [p1, p2, p3] = parts;
    for (const bad of [[p2, p1, p3], [p1, p2], [p1, p1, p2, p3], [p1, p2, p3, { n: 4, etag: p3.etag }], [p1, p3, p2]]) {
      expect((await complete(u, bad)).status, JSON.stringify(bad.map(p => p.n))).toBe(400);
    }
    expect((await complete(u, parts)).status).toBe(200);
    expect((await get(`/api/v3/files/${u.id}`)).status).toBe(200);
  });

  it('429 past the RL_PART limit on part PUTs and completes from one IP', async () => {
    const u = await start(100);
    const ip = freshIp();
    const statuses: number[] = [];
    for (let i = 0; i < 31; i++) {
      const res = await SELF.fetch(`${BASE}/api/v3/uploads/${u.id}/parts/1`, {
        method: 'PUT',
        headers: { Authorization: `Bearer ${u.uploadToken}`, 'CF-Connecting-IP': ip },
        body: bytes(100),
      });
      statuses.push(res.status);
    }
    expect(statuses.slice(0, 30).every(s => s === 200)).toBe(true);
    expect(statuses[30]).toBe(429);
    const c = await SELF.fetch(`${BASE}/api/v3/uploads/${u.id}/complete`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${u.uploadToken}`, 'CF-Connecting-IP': ip, 'Content-Type': 'application/json' },
      body: JSON.stringify({ parts: [{ n: 1, etag: 'x' }] }),
    });
    expect(c.status).toBe(429);
    expect(c.headers.get('Retry-After')).toBe('60');
  });

  it('an exception becomes a JSON 500 with the security headers', async () => {
    const broken = {
      ...env,
      KV_METADATA: { get: () => Promise.reject(new Error('kv down')) } as unknown as KVNamespace,
    };
    const res = await worker.fetch(new Request(`${BASE}/api/v3/files/ABCDEFGH`), broken, createExecutionContext());
    expect(res.status).toBe(500);
    expect(await res.json()).toEqual({ error: 'internal error' });
    expect(res.headers.get('X-Content-Type-Options')).toBe('nosniff');
    expect(res.headers.get('Content-Security-Policy')).toBe("default-src 'none'; frame-ancestors 'none'");
  });

  it('answers HEAD /d/:id (link unfurlers) like GET, with no body', async () => {
    const head = await SELF.fetch(`${BASE}/d/ABCDEFGH`, { method: 'HEAD' });
    expect(head.status).toBe(200);
    expect(head.headers.get('Content-Type')).toContain('text/html');
    expect(await head.text()).toBe('');
  });

  it('unauthenticated part PUTs and completes return 401 and do not exhaust RL_PART for that IP', async () => {
    const u = await start(100);
    const ip = freshIp();
    for (let i = 0; i < 35; i++) {
      const partRes = await SELF.fetch(`${BASE}/api/v3/uploads/${u.id}/parts/1`, {
        method: 'PUT',
        headers: { Authorization: 'Bearer invalid.token', 'CF-Connecting-IP': ip },
        body: bytes(100),
      });
      expect(partRes.status).toBe(401);
      const completeRes = await SELF.fetch(`${BASE}/api/v3/uploads/${u.id}/complete`, {
        method: 'POST',
        headers: { Authorization: 'Bearer invalid.token', 'CF-Connecting-IP': ip, 'Content-Type': 'application/json' },
        body: JSON.stringify({ parts: [{ n: 1, etag: 'x' }] }),
      });
      expect(completeRes.status).toBe(401);
    }

    const validPart = await SELF.fetch(`${BASE}/api/v3/uploads/${u.id}/parts/1`, {
      method: 'PUT',
      headers: { Authorization: `Bearer ${u.uploadToken}`, 'CF-Connecting-IP': ip },
      body: bytes(100),
    });
    expect(validPart.status).toBe(200);
    const uploaded = (await validPart.json()) as { n: number; etag: string };

    const validComplete = await SELF.fetch(`${BASE}/api/v3/uploads/${u.id}/complete`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${u.uploadToken}`, 'CF-Connecting-IP': ip, 'Content-Type': 'application/json' },
      body: JSON.stringify({ parts: [uploaded] }),
    });
    expect(validComplete.status).toBe(200);
  });

  it('an R2 error on a part PUT is a retryable 503', async () => {
    const u = await start(100);
    const boom = {
      resumeMultipartUpload: () => ({
        uploadPart: async () => {
          throw new Error('r2 down');
        },
      }),
    } as unknown as R2Bucket;
    const req = new Request(`${BASE}/api/v3/uploads/${u.id}/parts/1`, {
      method: 'PUT',
      headers: { Authorization: `Bearer ${u.uploadToken}`, 'Content-Length': '100' },
      body: bytes(100),
    });
    const res = await handlePart(req, { ...env, R2_BUCKET: boom }, u.id, '1');
    expect(res.status).toBe(503);
    expect(res.headers.get('Retry-After')).toBe('2');
    expect(((await res.json()) as { error: string }).error).toBeTruthy();
  });

  it('PUT part after upload completion returns 400 (not 503)', async () => {
    const u = await uploadSmall();
    const res = await putPart(u, 1, bytes(1000));
    expect(res.status).toBe(400);
  });

  it('PUT part with mismatched uploadId in KV returns 404', async () => {
    const legacyEnv = { ...env, SHARE_DO: undefined };
    const initJson = JSON.stringify({ ctSize: 100, expiryDays: 1, salt: SALT, manifest: MANIFEST });
    const u: InitRes = await (
      await handleInit(
        new Request(`${BASE}/api/v3/uploads`, {
          method: 'POST',
          headers: { 'Content-Length': String(initJson.length), 'CF-Connecting-IP': freshIp() },
          body: initJson,
        }),
        legacyEnv,
      )
    ).json();
    const rec = (await env.KV_METADATA.get<FileRecord>(u.id, 'json'))!;
    await env.KV_METADATA.put(u.id, JSON.stringify({ ...rec, uploadId: 'different-upload-id' }));
    const boom = {
      resumeMultipartUpload: () => ({
        uploadPart: async () => {
          throw new Error('r2 down');
        },
      }),
    } as unknown as R2Bucket;
    const req = new Request(`${BASE}/api/v3/uploads/${u.id}/parts/1`, {
      method: 'PUT',
      headers: { Authorization: `Bearer ${u.uploadToken}`, 'Content-Length': '100' },
      body: bytes(100),
    });
    const res = await handlePart(req, { ...legacyEnv, R2_BUCKET: boom }, u.id, '1');
    expect(res.status).toBe(404);
  });

  it('PUT part classifies R2 error codes (10024 -> 404, client -> 400, transient -> 503)', async () => {
    const u = await start(100);
    const runWith = async (err: Error) => {
      const r2 = {
        resumeMultipartUpload: () => ({
          uploadPart: async () => {
            throw err;
          },
        }),
      } as unknown as R2Bucket;
      const req = new Request(`${BASE}/api/v3/uploads/${u.id}/parts/1`, {
        method: 'PUT',
        headers: { Authorization: `Bearer ${u.uploadToken}`, 'Content-Length': '100' },
        body: bytes(100),
      });
      return handlePart(req, { ...env, R2_BUCKET: r2 }, u.id, '1');
    };

    expect((await runWith(new Error('uploadPart: NoSuchUpload (10024)'))).status).toBe(404);
    for (const code of [10011, 10025, 10029, 10037, 100100]) {
      expect((await runWith(new Error(`uploadPart: client error (${code})`))).status, String(code)).toBe(400);
    }
    for (const code of [10001, 10048]) {
      const res = await runWith(new Error(`uploadPart: transient error (${code})`));
      expect(res.status, String(code)).toBe(503);
      expect(res.headers.get('Retry-After')).toBe('2');
    }
  });

  it('complete with a wrong etag returns 400 and keeps the upload alive', async () => {
    const { u, parts } = await uploadAll(bytes(500));
    const bad = await complete(u, [{ n: 1, etag: 'bogus' }]);
    expect(bad.status).toBe(400);
    expect((await complete(u, parts)).status).toBe(200);
  });

  it('complete with an unuploaded part returns 400', async () => {
    const u = await start(500);
    const bad = await complete(u, [{ n: 1, etag: 'bogus' }]);
    expect(bad.status).toBe(400);
  });

  describe('complete when R2 fails', () => {
    const failing = (err: Error = new Error('r2 down')): R2Bucket =>
      ({
        head: async () => null,
        resumeMultipartUpload: () => ({
          complete: async () => {
            throw err;
          },
        }),
      }) as unknown as R2Bucket;
    const completeReq = (u: InitRes, parts: { n: number; etag: string }[]) => {
      const json = JSON.stringify({ parts });
      return new Request(`${BASE}/api/v3/uploads/${u.id}/complete`, {
        method: 'POST',
        headers: { Authorization: `Bearer ${u.uploadToken}`, 'Content-Length': String(json.length) },
        body: json,
      });
    };

    it('is a retryable 503 while the record still exists', async () => {
      const { u, parts } = await uploadAll(bytes(500));
      const res = await handleComplete(completeReq(u, parts), { ...env, R2_BUCKET: failing() }, u.id);
      expect(res.status).toBe(503);
      expect(res.headers.get('Retry-After')).toBe('2');
    });

    it('classifies R2 error codes (10024 -> 404, client -> 400, transient -> 503)', async () => {
      const { u, parts } = await uploadAll(bytes(500));
      expect(
        (await handleComplete(completeReq(u, parts), { ...env, R2_BUCKET: failing(new Error('completeMultipartUpload: NoSuchUpload (10024)')) }, u.id)).status,
      ).toBe(404);
      for (const code of [10011, 10025, 10029, 10037, 100100]) {
        const res = await handleComplete(
          completeReq(u, parts),
          { ...env, R2_BUCKET: failing(new Error(`completeMultipartUpload: client error (${code})`)) },
          u.id,
        );
        expect(res.status, String(code)).toBe(400);
      }
      for (const code of [10001, 10048]) {
        const res = await handleComplete(
          completeReq(u, parts),
          { ...env, R2_BUCKET: failing(new Error(`completeMultipartUpload: transient error (${code})`)) },
          u.id,
        );
        expect(res.status, String(code)).toBe(503);
        expect(res.headers.get('Retry-After')).toBe('2');
      }
    });

    const uploadAllLegacy = async (ct: Uint8Array) => {
      const legacyEnv = { ...env, SHARE_DO: undefined };
      const initJson = JSON.stringify({ ctSize: ct.length, expiryDays: 1, salt: SALT, manifest: MANIFEST });
      const u: InitRes = await (
        await handleInit(
          new Request(`${BASE}/api/v3/uploads`, {
            method: 'POST',
            headers: { 'Content-Length': String(initJson.length), 'CF-Connecting-IP': freshIp() },
            body: initJson,
          }),
          legacyEnv,
        )
      ).json();
      const pRes = await handlePart(
        new Request(`${BASE}/api/v3/uploads/${u.id}/parts/1`, {
          method: 'PUT',
          headers: { Authorization: `Bearer ${u.uploadToken}`, 'Content-Length': String(ct.length), 'CF-Connecting-IP': freshIp() },
          body: ct,
        }),
        legacyEnv,
        u.id,
        '1',
      );
      return { u, parts: [(await pRes.json()) as { n: number; etag: string }], legacyEnv };
    };

    it('is a 404 when the record is gone', async () => {
      const { u, parts, legacyEnv } = await uploadAllLegacy(bytes(500));
      // The record vanishes (deleted) after the first read, before the fallback check.
      let reads = 0;
      const kv = {
        get: async (key: string, type?: string) => {
          if (reads++ === 0) return env.KV_METADATA.get(key, type as 'json');
          return null;
        },
      } as unknown as KVNamespace;
      const res = await handleComplete(completeReq(u, parts), { ...legacyEnv, R2_BUCKET: failing(), KV_METADATA: kv }, u.id);
      expect(res.status).toBe(404);
    });

    it('is a 404 when the fallback KV record has a mismatched uploadId', async () => {
      const { u, parts, legacyEnv } = await uploadAllLegacy(bytes(500));
      let reads = 0;
      const kv = {
        get: async (key: string, type?: string) => {
          const rec = await env.KV_METADATA.get<FileRecord>(key, type as 'json');
          if (reads++ === 0) return rec;
          return rec ? { ...rec, uploadId: 'other-upload-id' } : null;
        },
      } as unknown as KVNamespace;
      const res = await handleComplete(completeReq(u, parts), { ...legacyEnv, R2_BUCKET: failing(), KV_METADATA: kv }, u.id);
      expect(res.status).toBe(404);
    });

    it('is a 200 when the fallback KV record is already complete', async () => {
      const { u, parts, legacyEnv } = await uploadAllLegacy(bytes(500));
      const expiresAt = new Date(Date.now() + 86400_000).toISOString();
      let reads = 0;
      const kv = {
        get: async (key: string, type?: string) => {
          const rec = await env.KV_METADATA.get<FileRecord>(key, type as 'json');
          if (reads++ === 0) return rec;
          return rec ? { ...rec, status: 'complete', expiresAt } : null;
        },
      } as unknown as KVNamespace;
      const res = await handleComplete(completeReq(u, parts), { ...legacyEnv, R2_BUCKET: failing(), KV_METADATA: kv }, u.id);
      expect(res.status).toBe(200);
      expect(await res.json()).toEqual({ id: u.id, expiresAt });
    });

    it('is a retryable 503 when head() throws at any stage of complete', async () => {
      // Stage 1: head() throws in catch recovery after complete() throws.
      const { u: u1, parts: p1, legacyEnv } = await uploadAllLegacy(bytes(500));
      const failCatchHead = {
        head: async () => {
          throw new Error('r2 head down');
        },
        resumeMultipartUpload: () => ({
          complete: async () => {
            throw new Error('r2 transient');
          },
        }),
      } as unknown as R2Bucket;
      const r1 = await handleComplete(completeReq(u1, p1), { ...legacyEnv, R2_BUCKET: failCatchHead }, u1.id);
      expect(r1.status).toBe(503);
      expect(r1.headers.get('Retry-After')).toBe('2');

      // Stage 2: head() throws pre-KV-put (1st head call on happy path, right after complete() succeeds).
      const { u: u2, parts: p2 } = await uploadAllLegacy(bytes(500));
      const failPrePutHead = {
        head: async () => {
          throw new Error('r2 head down');
        },
        resumeMultipartUpload: (key: string, id: string) => env.R2_BUCKET.resumeMultipartUpload(key, id),
      } as unknown as R2Bucket;
      const r2 = await handleComplete(completeReq(u2, p2), { ...legacyEnv, R2_BUCKET: failPrePutHead }, u2.id);
      expect(r2.status).toBe(503);
      expect(r2.headers.get('Retry-After')).toBe('2');
      expect((await env.KV_METADATA.get<FileRecord>(u2.id, 'json'))?.status).toBe('uploading');

      // Stage 3: head() throws post-KV-put (2nd head call on happy path, right after KV_METADATA.put).
      const { u: u3, parts: p3 } = await uploadAllLegacy(bytes(500));
      let h3 = 0;
      const failPostPutHead = {
        head: async (key: string) => {
          if (h3++ === 0) return env.R2_BUCKET.head(key);
          throw new Error('r2 head down');
        },
        resumeMultipartUpload: (key: string, id: string) => env.R2_BUCKET.resumeMultipartUpload(key, id),
      } as unknown as R2Bucket;
      const r3 = await handleComplete(completeReq(u3, p3), { ...legacyEnv, R2_BUCKET: failPostPutHead }, u3.id);
      expect(r3.status).toBe(503);
      expect(r3.headers.get('Retry-After')).toBe('2');
      const rec3 = await env.KV_METADATA.get<FileRecord>(u3.id, 'json');
      expect(rec3?.status).toBe('complete');
    });
  });

  it('handlePart and handleComplete succeed when RL_PART binding is absent', async () => {
    const ct = bytes(100);
    const u = await start(ct.length);
    const envWithoutRlPart = { ...env, RL_PART: undefined };
    const partReq = new Request(`${BASE}/api/v3/uploads/${u.id}/parts/1`, {
      method: 'PUT',
      headers: { Authorization: `Bearer ${u.uploadToken}`, 'Content-Length': String(ct.length) },
      body: ct,
    });
    const partRes = await handlePart(partReq, envWithoutRlPart, u.id, '1');
    expect(partRes.status).toBe(200);
    const uploaded = (await partRes.json()) as { n: number; etag: string };

    const json = JSON.stringify({ parts: [uploaded] });
    const completeReq = new Request(`${BASE}/api/v3/uploads/${u.id}/complete`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${u.uploadToken}`, 'Content-Length': String(json.length) },
      body: json,
    });
    const completeRes = await handleComplete(completeReq, envWithoutRlPart, u.id);
    expect(completeRes.status).toBe(200);
    expect((await get(`/api/v3/files/${u.id}`)).status).toBe(200);
  });

  it('HEAD error responses (404 and 500) have a null body and security headers', async () => {
    const notFound = await worker.fetch(new Request(`${BASE}/api/v3/nope`, { method: 'HEAD' }), env, createExecutionContext());
    expect(notFound.status).toBe(404);
    expect(notFound.body).toBeNull();
    expect(notFound.headers.get('X-Content-Type-Options')).toBe('nosniff');
    expect(notFound.headers.get('Referrer-Policy')).toBe('no-referrer');
    expect(notFound.headers.get('Content-Security-Policy')).toBe("default-src 'none'; frame-ancestors 'none'");

    const missingAssets = await worker.fetch(new Request(`${BASE}/d/ABCDEFGH`, { method: 'HEAD' }), {
      ...env,
      ASSETS: undefined as unknown as Fetcher,
    }, createExecutionContext());
    expect(missingAssets.status).toBe(500);
    expect(missingAssets.body).toBeNull();
    expect(missingAssets.headers.get('X-Content-Type-Options')).toBe('nosniff');
    expect(missingAssets.headers.get('Referrer-Policy')).toBe('no-referrer');
    expect(missingAssets.headers.get('Content-Security-Policy')).toBe("default-src 'none'; frame-ancestors 'none'");

    const thrown = await worker.fetch(new Request(`${BASE}/d/ABCDEFGH`, { method: 'HEAD' }), {
      ...env,
      ASSETS: { fetch: () => Promise.reject(new Error('assets down')) } as unknown as Fetcher,
    }, createExecutionContext());
    expect(thrown.status).toBe(500);
    expect(thrown.body).toBeNull();
    expect(thrown.headers.get('X-Content-Type-Options')).toBe('nosniff');
    expect(thrown.headers.get('Referrer-Policy')).toBe('no-referrer');
    expect(thrown.headers.get('Content-Security-Policy')).toBe("default-src 'none'; frame-ancestors 'none'");
  });

  it('answers GET and HEAD on uppercase /D/:id links', async () => {
    const getRes = await SELF.fetch(`${BASE}/D/ABCDEFGH`);
    expect(getRes.status).toBe(200);
    expect(getRes.headers.get('Content-Type')).toContain('text/html');
    expect(await getRes.text()).toContain('<h1>Receive files</h1>');

    const headRes = await SELF.fetch(`${BASE}/D/ABCDEFGH`, { method: 'HEAD' });
    expect(headRes.status).toBe(200);
    expect(headRes.headers.get('Content-Type')).toContain('text/html');
    expect(await headRes.text()).toBe('');
  });

  it('parseRange treats the unit case-insensitively', () => {
    expect(parseRange('Bytes=0-9', 100)).toEqual({ offset: 0, length: 10 });
    expect(parseRange('BYTES=-10', 100)).toEqual({ offset: 90, length: 10 });
  });

  it('complete returns 400 cleanly on malformed JSON', async () => {
    const u = await start(100);
    const bad = '{not valid json';
    const res = await SELF.fetch(`${BASE}/api/v3/uploads/${u.id}/complete`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${u.uploadToken}`, 'Content-Type': 'application/json', 'CF-Connecting-IP': freshIp() },
      body: bad,
    });
    expect(res.status).toBe(400);
  });
});

describe('POST /api/v3/uploads/single', () => {
  const encodeMeta = (meta: Record<string, unknown>) =>
    b64url(new TextEncoder().encode(JSON.stringify({ salt: SALT, manifest: MANIFEST, expiryDays: 1, ...meta })));

  function postSingle(
    meta: Record<string, unknown> | string,
    body: BodyInit | null,
    headers: Record<string, string> = {},
  ) {
    const metaHeader = typeof meta === 'string' ? meta : encodeMeta(meta);
    return SELF.fetch(`${BASE}/api/v3/uploads/single`, {
      method: 'POST',
      headers: {
        'X-Odin-Meta': metaHeader,
        'CF-Connecting-IP': freshIp(),
        ...headers,
      },
      body,
    });
  }

  it('uploads a file in 1 round trip, serves info + byte-identical payload, and supports DELETE', async () => {
    const ct = bytes(4321, 11);
    const res = await postSingle({ ctSize: ct.length }, ct);
    expect(res.status).toBe(200);
    const done = (await res.json()) as { id: string; ownerSecret: string; expiresAt: string };
    expect(done.id).toMatch(/^[0-9A-HJKMNP-TV-Z]{8}$/);
    expect(fromB64url(done.ownerSecret)).toHaveLength(32);
    expect(Math.abs(Date.parse(done.expiresAt) - Date.now() - 86400_000)).toBeLessThan(10_000);

    const rec = (await getShareRecord(env, done.id))!.record;
    expect(rec.status).toBe('complete');
    expect(rec.partCount).toBe(1);
    expect(rec.r2Key).toMatch(new RegExp(`^d1/${done.id}/[0-9a-f]{16}$`));
    expect(JSON.stringify(rec)).not.toContain(done.ownerSecret);

    const info = await get(`/api/v3/files/${done.id}`);
    expect(info.status).toBe(200);
    expect(await info.json()).toEqual({ v: 3, salt: SALT, manifest: MANIFEST, ctSize: ct.length, expiresAt: done.expiresAt });

    const payload = await get(`/api/v3/files/${done.id}/payload`);
    expect(payload.status).toBe(200);
    expect(await sha(await payload.arrayBuffer())).toBe(await sha(ct));

    // Owner can delete it immediately.
    expect((await del(done.id, 'wrong')).status).toBe(403);
    expect((await del(done.id, done.ownerSecret)).status).toBe(204);
    expect((await get(`/api/v3/files/${done.id}`)).status).toBe(404);
    expect(await env.R2_BUCKET.head(rec.r2Key)).toBeNull();
  });

  it('accepts minimum (16 B) and maximum (PART_SIZE) single uploads, and padded b64url X-Odin-Meta', async () => {
    const minCt = bytes(16, 2);
    const paddedMeta = btoa(JSON.stringify({ ctSize: 16, expiryDays: 1, salt: SALT, manifest: MANIFEST }))
      .replace(/\+/g, '-')
      .replace(/\//g, '_');
    const rMin = await postSingle(paddedMeta, minCt);
    expect(rMin.status).toBe(200);

    const maxCt = bytes(PART_SIZE, 3);
    const rMax = await postSingle({ ctSize: PART_SIZE }, maxCt);
    expect(rMax.status).toBe(200);
    const { id } = (await rMax.json()) as { id: string };
    const got = await get(`/api/v3/files/${id}/payload`);
    expect(got.status).toBe(200);
    expect(await sha(await got.arrayBuffer())).toBe(await sha(maxCt));
  });

  it('handles words-code ids: 409 on complete (even same salt/manifest), retry replaces uploading multipart', async () => {
    const id = 'X15TE2ZAVB6C688J';
    // Start a multipart upload that "lost its reply".
    const lost = await (await init({ ctSize: 200, id })).json<InitRes>();
    // Different salt/manifest is rejected with 409.
    expect((await postSingle({ ctSize: 200, id, salt: OTHER_SALT }, bytes(200))).status).toBe(409);
    expect((await postSingle({ ctSize: 200, id, manifest: b64url(new Uint8Array(64).fill(5)) }, bytes(200))).status).toBe(409);

    // Same client retrying via single-shot replaces the stale multipart upload and aborts it.
    const ct = bytes(200, 9);
    const ok = await postSingle({ ctSize: 200, id }, ct);
    expect(ok.status).toBe(200);
    expect(((await ok.json()) as { id: string }).id).toBe(id);
    // Old multipart token can no longer upload or complete.
    expect((await putPart(lost, 1, ct)).status).toBe(404);
    expect((await complete(lost, [{ n: 1, etag: 'x' }])).status).toBe(404);
    // File is complete and downloadable.
    const got = await get(`/api/v3/files/${id}/payload`);
    expect(got.status).toBe(200);
    expect(await sha(await got.arrayBuffer())).toBe(await sha(ct));

    // Once complete, identical salt + manifest without a matching ownerSecret MUST be rejected with 409 (they are public now!).
    expect((await postSingle({ ctSize: 200, id }, ct)).status).toBe(409);
    expect((await postSingle({ ctSize: 200, id, ownerSecret: 'wrong_owner_secret_0123456789abcdef01234567' }, ct)).status).toBe(409);
    expect((await init({ ctSize: 200, id })).status).toBe(409);
  });

  it('replays a completed single-shot upload idempotently when client ownerSecret matches', async () => {
    const id = 'X15TE2ZAVB6C688K';
    const clientOwner = b64url(new Uint8Array(32).fill(42));
    const ct = bytes(200, 11);

    const first = await postSingle({ ctSize: 200, id, ownerSecret: clientOwner }, ct);
    expect(first.status).toBe(200);
    const firstBody = (await first.json()) as { id: string; ownerSecret: string; expiresAt: string };
    expect(firstBody.id).toBe(id);
    expect(firstBody.ownerSecret).toBe(clientOwner);

    // Lost-reply retry with the same ownerSecret returns 200 idempotently with identical expiresAt.
    const replay = await postSingle({ ctSize: 200, id, ownerSecret: clientOwner }, ct);
    expect(replay.status).toBe(200);
    expect(await replay.json()).toEqual(firstBody);

    // Wrong or missing ownerSecret still gets 409.
    expect((await postSingle({ ctSize: 200, id }, ct)).status).toBe(409);
    expect((await postSingle({ ctSize: 200, id, ownerSecret: b64url(new Uint8Array(32).fill(99)) }, ct)).status).toBe(409);

    // Owner can delete with the client-supplied ownerSecret.
    const del = await SELF.fetch(`https://odin.test/api/v3/uploads/${id}`, {
      method: 'DELETE',
      headers: { Authorization: `Bearer ${clientOwner}` },
    });
    expect(del.status).toBe(204);
  });

  it('returns 413 when ctSize exceeds PART_SIZE', async () => {
    const res = await postSingle({ ctSize: PART_SIZE + 1 }, bytes(16));
    expect(res.status).toBe(413);
  });

  it('returns 411 when Content-Length is missing', async () => {
    const stream = new ReadableStream({
      start(c) {
        c.enqueue(bytes(100));
        c.close();
      },
    });
    const res = await postSingle({ ctSize: 100 }, stream);
    expect(res.status).toBe(411);
  });

  it('returns 400 on bad X-Odin-Meta, invalid fields, disallowed expiryDays, or Content-Length mismatch', async () => {
    // Missing header
    const noHeader = await SELF.fetch(`${BASE}/api/v3/uploads/single`, {
      method: 'POST',
      headers: { 'CF-Connecting-IP': freshIp() },
      body: bytes(100),
    });
    expect(noHeader.status).toBe(400);

    // Oversized header (> 12 KiB)
    expect((await postSingle('A'.repeat(12 * 1024 + 1), bytes(100))).status).toBe(400);
    // Bad base64url / bad JSON / non-object JSON
    expect((await postSingle('not!valid!b64', bytes(100))).status).toBe(400);
    expect((await postSingle(b64url(new TextEncoder().encode('{bad json')), bytes(100))).status).toBe(400);
    expect((await postSingle(b64url(new TextEncoder().encode('[]')), bytes(100))).status).toBe(400);
    // Bad fields
    expect((await postSingle({ ctSize: 15 }, bytes(15))).status).toBe(400);
    expect((await postSingle({ ctSize: 100, id: 'BAD' }, bytes(100))).status).toBe(400);
    expect((await postSingle({ ctSize: 100, salt: 'short' }, bytes(100))).status).toBe(400);
    expect((await postSingle({ ctSize: 100, manifest: 'bad!' }, bytes(100))).status).toBe(400);
    expect((await postSingle({ ctSize: 100, expiryDays: 7 }, bytes(100))).status).toBe(400);
    // Content-Length mismatch
    expect((await postSingle({ ctSize: 100 }, bytes(99))).status).toBe(400);
    expect((await postSingle({ ctSize: 100 }, bytes(101))).status).toBe(400);
  });

  it('returns 422 and deletes the R2 object when stored size does not match ctSize (truncated body)', async () => {
    const deleted: string[] = [];
    const storedKeys: string[] = [];
    const truncatedBucket = {
      put: async (key: string) => {
        storedKeys.push(key);
        return { key, size: 50 } as R2Object;
      },
      delete: async (key: string) => {
        deleted.push(key);
      },
    } as unknown as R2Bucket;
    const id = 'X15TE2ZAVB6C688K';
    const req = new Request(`${BASE}/api/v3/uploads/single`, {
      method: 'POST',
      headers: {
        'X-Odin-Meta': encodeMeta({ id, ctSize: 100 }),
        'Content-Length': '100',
        'CF-Connecting-IP': freshIp(),
      },
      body: bytes(100),
    });
    const res = await handleSingleUpload(req, { ...env, R2_BUCKET: truncatedBucket }, createExecutionContext());
    expect(res.status).toBe(422);
    expect(deleted).toEqual(storedKeys);
    expect(await env.KV_METADATA.get(id)).toBeNull();
  });

  it('enforces MIN_APP_VERSION (426) just like handleInit', async () => {
    const envWithMin = { ...env, MIN_APP_VERSION: '2.1.0' };
    const makeReq = (ver?: string) =>
      new Request(`${BASE}/api/v3/uploads/single`, {
        method: 'POST',
        headers: {
          'X-Odin-Meta': encodeMeta({ ctSize: 100 }),
          'Content-Length': '100',
          'CF-Connecting-IP': freshIp(),
          ...(ver ? { 'X-App-Version': ver } : {}),
        },
        body: bytes(100),
      });
    const oldRes = await handleSingleUpload(makeReq('2.0.9'), envWithMin, createExecutionContext());
    expect(oldRes.status).toBe(426);
    expect(await oldRes.json()).toEqual({ error: 'update_required', minAppVersion: '2.1.0' });

    const okRes = await handleSingleUpload(makeReq('2.1.0'), envWithMin, createExecutionContext());
    expect(okRes.status).toBe(200);
  });

  it('enforces RL_INIT rate limit (429 past 5 per minute per IP)', async () => {
    const ip = '203.0.113.55';
    for (let i = 0; i < 5; i++) {
      expect((await postSingle({ ctSize: 100 }, bytes(100), { 'CF-Connecting-IP': ip })).status).toBe(200);
    }
    const limited = await postSingle({ ctSize: 100 }, bytes(100), { 'CF-Connecting-IP': ip });
    expect(limited.status).toBe(429);
    expect(limited.headers.get('Retry-After')).toBe('60');
  });
});

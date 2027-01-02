import { describe, it, expect } from 'vitest';
import { createExecutionContext, env, runDurableObjectAlarm, runInDurableObject, SELF, waitOnExecutionContext } from 'cloudflare:test';
import worker from '../index';
import { b64url } from '../lib/code';
import { shareDO, type ShareDO, type ShareDOState } from '../lib/share_do';
import { getShareRecord } from '../lib/share_store';
import { handleComplete, handleDelete, handleInit, handlePart, handleSingleUpload } from '../handlers/uploads';
import type { Env, FileRecord } from '../types';

const BASE = 'https://odin.test';
const SALT = b64url(new Uint8Array(16).fill(3));
const MANIFEST = b64url(new Uint8Array(64).fill(5));
let ipSeq = 0;
const freshIp = () => `10.77.${Math.floor(++ipSeq / 250)}.${ipSeq % 250}`;
const bytes = (n: number, seed = 9) => Uint8Array.from({ length: n }, (_, i) => (i * 19 + seed) & 0xff);

/** The link's time is up: what the alarm waits for. */
async function endLink(stub: DurableObjectStub<ShareDO>): Promise<void> {
  await runInDurableObject(stub, async (_, state) => {
    const saved = (await state.storage.get<ShareDOState>('share'))!;
    saved.uploadExpiresAt = 0;
    if (saved.record.expiresAt) saved.record.expiresAt = new Date(0).toISOString();
    await state.storage.put('share', saved);
  });
}

describe('ShareDO unified actor', () => {
  it('writes zero KV entries across single-shot upload, info, payload, received, status, and delete', async () => {
    let kvWrites = 0;
    const kvSpy = {
      get: (k: string, t?: 'json') => env.KV_METADATA.get(k, t as 'json'),
      put: () => {
        kvWrites++;
        throw new Error('KV should not be written when SHARE_DO is bound');
      },
      delete: () => {
        kvWrites++;
        throw new Error('KV should not be deleted when SHARE_DO is bound');
      },
      list: (o?: KVNamespaceListOptions) => env.KV_METADATA.list(o),
    } as unknown as KVNamespace;
    const e: Env = { ...env, KV_METADATA: kvSpy };
    const ctx = createExecutionContext();
    const meta = { ctSize: 512, expiryDays: 1, salt: SALT, manifest: MANIFEST };

    const up = await handleSingleUpload(
      new Request(`${BASE}/api/v3/uploads/single`, {
        method: 'POST',
        headers: {
          'CF-Connecting-IP': freshIp(),
          'Content-Length': '512',
          'X-Odin-Meta': b64url(new TextEncoder().encode(JSON.stringify(meta))),
        },
        body: bytes(512),
      }),
      e,
      ctx,
    );
    expect(up.status).toBe(200);
    const { id, ownerSecret } = (await up.json()) as { id: string; ownerSecret: string };

    const infoRes = await worker.fetch(new Request(`${BASE}/api/v3/files/${id}`, { headers: { 'CF-Connecting-IP': freshIp() } }), e, ctx);
    expect(infoRes.status).toBe(200);
    const dlRes = await worker.fetch(new Request(`${BASE}/api/v3/files/${id}/payload`, { headers: { 'CF-Connecting-IP': freshIp() } }), e, ctx);
    expect(dlRes.status).toBe(200);
    expect(new Uint8Array(await dlRes.arrayBuffer())).toEqual(bytes(512));
    const recRes = await worker.fetch(
      new Request(`${BASE}/api/v3/files/${id}/received`, { method: 'POST', headers: { 'CF-Connecting-IP': freshIp() } }),
      e,
      ctx,
    );
    expect(recRes.status).toBe(204);
    const stRes = await worker.fetch(
      new Request(`${BASE}/api/v3/uploads/${id}`, {
        headers: { 'CF-Connecting-IP': freshIp(), Authorization: `Bearer ${ownerSecret}` },
      }),
      e,
      ctx,
    );
    expect(await stRes.json()).toEqual({ opened: true, downloaded: true });

    const delRes = await handleDelete(
      new Request(`${BASE}/api/v3/uploads/${id}`, {
        method: 'DELETE',
        headers: { 'CF-Connecting-IP': freshIp(), Authorization: `Bearer ${ownerSecret}` },
      }),
      e,
      id,
    );
    expect(delRes.status).toBe(204);
    await waitOnExecutionContext(ctx);
    expect(kvWrites).toBe(0);
    expect(await getShareRecord(env, id)).toBeNull();
  });

  it('linearizes DELETE racing during multipart complete without needing r2.head() guards', async () => {
    const payload = bytes(600);
    const initJson = JSON.stringify({ ctSize: payload.length, expiryDays: 1, salt: SALT, manifest: MANIFEST });
    const initRes = await handleInit(
      new Request(`${BASE}/api/v3/uploads`, {
        method: 'POST',
        headers: { 'CF-Connecting-IP': freshIp(), 'Content-Length': String(initJson.length) },
        body: initJson,
      }),
      env,
    );
    expect(initRes.status).toBe(200);
    const u = (await initRes.json()) as { id: string; ownerSecret: string; uploadToken: string };
    const partRes = await handlePart(
      new Request(`${BASE}/api/v3/uploads/${u.id}/parts/1`, {
        method: 'PUT',
        headers: { Authorization: `Bearer ${u.uploadToken}`, 'Content-Length': String(payload.length), 'CF-Connecting-IP': freshIp() },
        body: payload,
      }),
      env,
      u.id,
      '1',
    );
    const { etag } = (await partRes.json()) as { etag: string };
    const rec = (await getShareRecord(env, u.id))!.record;

    let headCalls = 0;
    const racingBucket = {
      head: async (k: string) => {
        headCalls++;
        return env.R2_BUCKET.head(k);
      },
      delete: (k: string) => env.R2_BUCKET.delete(k),
      resumeMultipartUpload: (key: string, uploadId: string) => {
        const mp = env.R2_BUCKET.resumeMultipartUpload(key, uploadId);
        return {
          abort: () => mp.abort(),
          complete: async (ps: R2UploadedPart[]) => {
            const obj = await mp.complete(ps);
            // Owner deletes right after R2 complete finishes, before ShareDO.markComplete runs.
            const del = await handleDelete(
              new Request(`${BASE}/api/v3/uploads/${u.id}`, {
                method: 'DELETE',
                headers: { Authorization: `Bearer ${u.ownerSecret}`, 'CF-Connecting-IP': freshIp() },
              }),
              env,
              u.id,
            );
            expect(del.status).toBe(204);
            return obj;
          },
        };
      },
    } as unknown as R2Bucket;

    const compBody = JSON.stringify({ parts: [{ n: 1, etag }] });
    const compRes = await handleComplete(
      new Request(`${BASE}/api/v3/uploads/${u.id}/complete`, {
        method: 'POST',
        headers: { Authorization: `Bearer ${u.uploadToken}`, 'Content-Length': String(compBody.length), 'CF-Connecting-IP': freshIp() },
        body: compBody,
      }),
      { ...env, R2_BUCKET: racingBucket },
      u.id,
    );
    expect(compRes.status).toBe(404);
    expect(headCalls).toBe(0);
    expect(await env.R2_BUCKET.head(rec.r2Key)).toBeNull();
    expect(await getShareRecord(env, u.id)).toBeNull();
  });

  it('alarm deletes expired complete objects AND aborts abandoned multipart uploads in R2', async () => {
    // 1. Complete upload cleaned up on alarm
    const meta = { ctSize: 256, expiryDays: 1, salt: SALT, manifest: MANIFEST };
    const up = await SELF.fetch(`${BASE}/api/v3/uploads/single`, {
      method: 'POST',
      headers: {
        'CF-Connecting-IP': freshIp(),
        'Content-Length': '256',
        'X-Odin-Meta': b64url(new TextEncoder().encode(JSON.stringify(meta))),
      },
      body: bytes(256),
    });
    const { id } = (await up.json()) as { id: string };
    const r2Key = (await getShareRecord(env, id))!.record.r2Key;
    expect(await env.R2_BUCKET.head(r2Key)).not.toBeNull();

    await endLink(shareDO(env, id)!);
    expect(await runDurableObjectAlarm(shareDO(env, id)!)).toBe(true);
    expect(await env.R2_BUCKET.head(r2Key)).toBeNull();
    expect(await getShareRecord(env, id)).toBeNull();

    // 2. Abandoned uploading multipart cleaned up on alarm
    const initRes = await SELF.fetch(`${BASE}/api/v3/uploads`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'CF-Connecting-IP': freshIp() },
      body: JSON.stringify({ ctSize: 256, expiryDays: 1, salt: SALT, manifest: MANIFEST }),
    });
    const { id: upId } = (await initRes.json()) as { id: string };
    expect(await getShareRecord(env, upId)).not.toBeNull();
    await endLink(shareDO(env, upId)!);
    expect(await runDurableObjectAlarm(shareDO(env, upId)!)).toBe(true);
    expect(await getShareRecord(env, upId)).toBeNull();
  });

  it('reads, downloads, reports, and deletes legacy KV records seamlessly while SHARE_DO is active', async () => {
    const legacyId = 'LEGACY01';
    const r2Key = `d1/${legacyId}/deadbeefcafebabe`;
    const payload = bytes(320, 42);
    await env.R2_BUCKET.put(r2Key, payload);
    const ownerSecret = 'legacy-owner-secret-value-for-test-only-123456';
    const ownerHash = b64url(new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(ownerSecret))));
    const rec: FileRecord = {
      status: 'complete',
      r2Key,
      uploadId: '',
      ctSize: payload.length,
      partCount: 1,
      salt: SALT,
      manifest: MANIFEST,
      ownerHash,
      tier: 'free',
      expiryDays: 1,
      createdAt: new Date().toISOString(),
      expiresAt: new Date(Date.now() + 86_400_000).toISOString(),
    };
    await env.KV_METADATA.put(legacyId, JSON.stringify(rec));

    const infoRes = await SELF.fetch(`${BASE}/api/v3/files/${legacyId}`, { headers: { 'CF-Connecting-IP': freshIp() } });
    expect(infoRes.status).toBe(200);
    const dlRes = await SELF.fetch(`${BASE}/api/v3/files/${legacyId}/payload`, { headers: { 'CF-Connecting-IP': freshIp() } });
    expect(dlRes.status).toBe(200);
    expect(new Uint8Array(await dlRes.arrayBuffer())).toEqual(payload);

    const delRes = await SELF.fetch(`${BASE}/api/v3/uploads/${legacyId}`, {
      method: 'DELETE',
      headers: { Authorization: `Bearer ${ownerSecret}`, 'CF-Connecting-IP': freshIp() },
    });
    expect(delRes.status).toBe(204);
    expect(await env.KV_METADATA.get(legacyId)).toBeNull();
    expect(await env.R2_BUCKET.head(r2Key)).toBeNull();
  });

  it('rejects unsatisfiable Range (416) BEFORE acquiring a one-download claim', async () => {
    const meta = { ctSize: 200, expiryDays: 1, salt: SALT, manifest: MANIFEST, once: true };
    const up = await SELF.fetch(`${BASE}/api/v3/uploads/single`, {
      method: 'POST',
      headers: {
        'CF-Connecting-IP': freshIp(),
        'Content-Length': '200',
        'X-Odin-Meta': b64url(new TextEncoder().encode(JSON.stringify(meta))),
      },
      body: bytes(200),
    });
    const { id } = (await up.json()) as { id: string };

    // Client A sends an invalid Range: must get 416 and NOT hold a claim.
    const badRange = await SELF.fetch(`${BASE}/api/v3/files/${id}/payload`, {
      headers: { 'CF-Connecting-IP': freshIp(), 'X-Odin-Download': 'aaaa-aaaa-aaaa-aaaa', Range: 'bytes=500-600' },
    });
    expect(badRange.status).toBe(416);

    // Client B can immediately download without getting 429 in_use.
    const ok = await SELF.fetch(`${BASE}/api/v3/files/${id}/payload`, {
      headers: { 'CF-Connecting-IP': freshIp(), 'X-Odin-Download': 'bbbb-bbbb-bbbb-bbbb' },
    });
    expect(ok.status).toBe(200);
    expect(new Uint8Array(await ok.arrayBuffer())).toEqual(bytes(200));
  });

  it('ignores stale generation served() and deleteRecord() calls against a replacement share', async () => {
    const id = 'X15TE2ZAVB6C688R';
    const meta1 = { id, ctSize: 80, expiryDays: 1, salt: SALT, manifest: MANIFEST, once: true };
    const up1 = await SELF.fetch(`${BASE}/api/v3/uploads/single`, {
      method: 'POST',
      headers: {
        'CF-Connecting-IP': freshIp(),
        'Content-Length': '80',
        'X-Odin-Meta': b64url(new TextEncoder().encode(JSON.stringify(meta1))),
      },
      body: bytes(80, 1),
    });
    expect(up1.status).toBe(200);
    const s1 = (await up1.json()) as { id: string; ownerSecret: string };
    const rec1 = (await getShareRecord(env, id))!.record;

    // Delete share 1 and create replacement share 2 on the same id with larger size.
    expect(
      (
        await SELF.fetch(`${BASE}/api/v3/uploads/${id}`, {
          method: 'DELETE',
          headers: { Authorization: `Bearer ${s1.ownerSecret}`, 'CF-Connecting-IP': freshIp() },
        })
      ).status,
    ).toBe(204);

    const meta2 = { id, ctSize: 180, expiryDays: 1, salt: b64url(new Uint8Array(16).fill(8)), manifest: MANIFEST, once: true };
    const up2 = await SELF.fetch(`${BASE}/api/v3/uploads/single`, {
      method: 'POST',
      headers: {
        'CF-Connecting-IP': freshIp(),
        'Content-Length': '180',
        'X-Odin-Meta': b64url(new TextEncoder().encode(JSON.stringify(meta2))),
      },
      body: bytes(180, 2),
    });
    expect(up2.status).toBe(200);
    const rec2 = (await getShareRecord(env, id))!.record;
    expect(rec2.r2Key).not.toBe(rec1.r2Key);

    const stub = shareDO(env, id)!;
    // Claim share 2, then send a stale served() referencing rec1.r2Key -> must return false & NOT mark share 2 downloaded.
    const claimed = await stub.claim('tok-same-device-1234', null, Date.now());
    expect(claimed.ok).toBe(true);
    expect(await stub.served('tok-same-device-1234', rec1.r2Key, [0, 80], Date.now())).toBe(false);
    expect((await stub.status())!.downloaded).toBe(false);

    // Stale deleteRecord(rec1.r2Key) must NOT delete share 2.
    expect(await stub.deleteRecord(rec1.r2Key)).toBeNull();
    expect((await getShareRecord(env, id))!.record.r2Key).toBe(rec2.r2Key);
  });

  it('fails closed on /received with X-Odin-Download when ShareDO is unreachable', async () => {
    const broken = {
      idFromName: () => ({}),
      get: () => ({
        received: async () => {
          throw new Error('DO down');
        },
      }),
    } as unknown as Env['SHARE_DO'];
    const ctx = createExecutionContext();
    const res = await worker.fetch(
      new Request(`${BASE}/api/v3/files/ABCDEFGH/received`, {
        method: 'POST',
        headers: { 'CF-Connecting-IP': freshIp(), 'X-Odin-Download': 'tok-once-retry-123456' },
      }),
      { ...env, SHARE_DO: broken },
      ctx,
    );
    expect(res.status).toBe(503);
    expect(res.headers.get('Retry-After')).toBe('2');
  });

  it('linearizes concurrent putUploading calls on the same id (only one wins)', async () => {
    const id = 'X15TE2ZAVB6C688C';
    const stub = shareDO(env, id)!;
    const baseRec = (saltByte: number): FileRecord => ({
      status: 'uploading',
      r2Key: `d1/${id}/000000000000000${saltByte}`,
      uploadId: `up-${saltByte}`,
      ctSize: 100,
      partCount: 1,
      salt: b64url(new Uint8Array(16).fill(saltByte)),
      manifest: MANIFEST,
      ownerHash: `hash-${saltByte}`,
      tier: 'free',
      expiryDays: 1,
      createdAt: new Date().toISOString(),
    });
    const [r1, r2] = await Promise.all([stub.putUploading(baseRec(1)), stub.putUploading(baseRec(2))]);
    expect([r1.ok, r2.ok].filter(Boolean)).toHaveLength(1);
  });

  it('holds back the final chunk when ShareDO progress reporting fails closed', async () => {
    const { reportServed } = await import('../handlers/files');
    const ctx = createExecutionContext();
    const src = new ReadableStream<Uint8Array>({
      start(c) {
        c.enqueue(bytes(60));
        c.enqueue(bytes(40));
        c.close();
      },
    });
    const out = reportServed(
      src,
      ctx,
      100,
      async () => {
        throw new Error('DO unreachable');
      },
      10,
    );
    const reader = out.getReader();
    const chunks: Uint8Array[] = [];
    let failed = false;
    try {
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        chunks.push(value);
      }
    } catch {
      failed = true;
    }
    await waitOnExecutionContext(ctx);
    const totalDelivered = chunks.reduce((n, c) => n + c.byteLength, 0);
    expect(failed).toBe(true);
    expect(totalDelivered).toBeLessThan(100);
  });

  it('preserves retry state when R2 delete fails transiently during DELETE, and supports admin takedown', async () => {
    const meta = { ctSize: 256, expiryDays: 1, salt: SALT, manifest: MANIFEST };
    const up = await SELF.fetch(`${BASE}/api/v3/uploads/single`, {
      method: 'POST',
      headers: {
        'CF-Connecting-IP': freshIp(),
        'Content-Length': '256',
        'X-Odin-Meta': b64url(new TextEncoder().encode(JSON.stringify(meta))),
      },
      body: bytes(256),
    });
    const { id, ownerSecret } = (await up.json()) as { id: string; ownerSecret: string };
    const r2Key = (await getShareRecord(env, id))!.record.r2Key;

    // 1. Failing R2 delete marks share deleting (immediately 404 to readers) and keeps alarm to clean up R2.
    const failingR2 = {
      delete: async () => {
        throw new Error('r2 transient');
      },
    } as unknown as R2Bucket;
    const delFail = await handleDelete(
      new Request(`${BASE}/api/v3/uploads/${id}`, {
        method: 'DELETE',
        headers: { Authorization: `Bearer ${ownerSecret}`, 'CF-Connecting-IP': freshIp() },
      }),
      { ...env, R2_BUCKET: failingR2 },
      id,
    );
    expect(delFail.status).toBe(503);
    expect((await SELF.fetch(`${BASE}/api/v3/files/${id}`, { headers: { 'CF-Connecting-IP': freshIp() } })).status).toBe(404);
    expect(await env.R2_BUCKET.head(r2Key)).not.toBeNull();
    // Alarm completes cleanup once R2 recovers.
    expect(await runDurableObjectAlarm(shareDO(env, id)!)).toBe(true);
    expect(await env.R2_BUCKET.head(r2Key)).toBeNull();

    // 2. Authenticated admin takedown works for ShareDO records (disabled without key).
    const up2 = await SELF.fetch(`${BASE}/api/v3/uploads/single`, {
      method: 'POST',
      headers: {
        'CF-Connecting-IP': freshIp(),
        'Content-Length': '256',
        'X-Odin-Meta': b64url(new TextEncoder().encode(JSON.stringify(meta))),
      },
      body: bytes(256),
    });
    const { id: id2 } = (await up2.json()) as { id: string };
    const r2Key2 = (await getShareRecord(env, id2))!.record.r2Key;
    const adminEnv = { ...env, ADMIN_TAKEDOWN_KEY: 'super-secret-admin-key' };
    expect(
      (await worker.fetch(new Request(`${BASE}/api/v3/admin/takedown/${id2}`), env, createExecutionContext())).status,
    ).toBe(404);
    expect(
      (
        await worker.fetch(
          new Request(`${BASE}/api/v3/admin/takedown/${id2}`, { headers: { Authorization: 'Bearer wrong' } }),
          adminEnv,
          createExecutionContext(),
        )
      ).status,
    ).toBe(403);
    const dry = await worker.fetch(
      new Request(`${BASE}/api/v3/admin/takedown/${id2}`, { headers: { Authorization: 'Bearer super-secret-admin-key' } }),
      adminEnv,
      createExecutionContext(),
    );
    expect(dry.status).toBe(200);
    expect(((await dry.json()) as { source: string }).source).toBe('do');
    const delAdmin = await worker.fetch(
      new Request(`${BASE}/api/v3/admin/takedown/${id2}`, {
        method: 'DELETE',
        headers: { Authorization: 'Bearer super-secret-admin-key' },
      }),
      adminEnv,
      createExecutionContext(),
    );
    expect(delAdmin.status).toBe(200);
    expect(await env.R2_BUCKET.head(r2Key2)).toBeNull();
    expect(await getShareRecord(env, id2)).toBeNull();
  });

  it('rejects served() while a share is marked deleting and linearizes legacy complete vs replacement', async () => {
    // 1. served() during deleting must return false without resetting the 5-minute retry alarm.
    const meta = { ctSize: 120, expiryDays: 1, salt: SALT, manifest: MANIFEST, once: true };
    const up = await SELF.fetch(`${BASE}/api/v3/uploads/single`, {
      method: 'POST',
      headers: {
        'CF-Connecting-IP': freshIp(),
        'Content-Length': '120',
        'X-Odin-Meta': b64url(new TextEncoder().encode(JSON.stringify(meta))),
      },
      body: bytes(120),
    });
    const { id } = (await up.json()) as { id: string };
    const rec = (await getShareRecord(env, id))!.record;
    const stub = shareDO(env, id)!;
    expect((await stub.claim('tok-del-race-12345', null, Date.now())).ok).toBe(true);
    expect(await stub.markDeleting(rec.r2Key)).not.toBeNull();
    expect(await stub.served('tok-del-race-12345', rec.r2Key, [0, 120], Date.now())).toBe(false);

    // 2. Pending periodic report must not release tail bytes before the RPC resolves.
    const { reportServed } = await import('../handlers/files');
    const ctx = createExecutionContext();
    let resolvePending!: () => void;
    let calls = 0;
    const src = new ReadableStream<Uint8Array>({
      async start(c) {
        c.enqueue(bytes(50));
        await new Promise((r) => setTimeout(r, 25));
        c.enqueue(bytes(50));
        c.close();
      },
    });
    const out = reportServed(
      src,
      ctx,
      100,
      async () => {
        calls++;
        if (calls === 1) {
          await new Promise<void>((r) => {
            resolvePending = r;
            setTimeout(r, 40);
          });
          throw new Error('pending rpc rejected');
        }
        throw new Error('retry rejected');
      },
      10,
    );
    const reader = out.getReader();
    let delivered = 0;
    let errored = false;
    try {
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        delivered += value.byteLength;
      }
    } catch {
      errored = true;
    }
    if (resolvePending) resolvePending();
    await waitOnExecutionContext(ctx);
    expect(errored).toBe(true);
    expect(delivered).toBeLessThan(100);

    // 3. Delayed legacy KV completion cannot resurrect after replacement 200 -> DELETE 204,
    //    and putLegacyComplete cannot overwrite a share marked deleting.
    const raceId = 'X15TE2ZAVB6C699R'; // Valid Crockford base32 (no I, L, O, U)
    const legacyKey = `d1/${raceId}/1111111111111111`;
    const mp = await env.R2_BUCKET.createMultipartUpload(legacyKey);
    const p1 = await mp.uploadPart(1, bytes(100, 3));
    const legacyRec: FileRecord = {
      status: 'uploading',
      r2Key: legacyKey,
      uploadId: mp.uploadId,
      ctSize: 100,
      partCount: 1,
      salt: SALT,
      manifest: MANIFEST,
      ownerHash: 'legacy-hash',
      tier: 'free',
      expiryDays: 1,
      createdAt: new Date().toISOString(),
    };
    await env.KV_METADATA.put(raceId, JSON.stringify(legacyRec));
    const { signUploadToken } = await import('../lib/upload_token');
    const legacyTok = await signUploadToken(
      { id: raceId, r2Key: legacyKey, uploadId: mp.uploadId, ctSize: 100, partCount: 1, exp: Math.floor(Date.now() / 1000) + 3600 },
      env.UPLOAD_TOKEN_KEY,
    );

    // Same-client replacement succeeds (200), then owner deletes it (204).
    const replaceMeta = { id: raceId, ctSize: 100, expiryDays: 1, salt: SALT, manifest: MANIFEST };
    const resReplace = await handleSingleUpload(
      new Request(`${BASE}/api/v3/uploads/single`, {
        method: 'POST',
        headers: {
          'CF-Connecting-IP': freshIp(),
          'Content-Length': '100',
          'X-Odin-Meta': b64url(new TextEncoder().encode(JSON.stringify(replaceMeta))),
        },
        body: bytes(100, 7),
      }),
      env,
    );
    expect(resReplace.status).toBe(200);
    const { ownerSecret: repSecret } = (await resReplace.json()) as { ownerSecret: string };
    const resDel = await handleDelete(
      new Request(`${BASE}/api/v3/uploads/${raceId}`, {
        method: 'DELETE',
        headers: { Authorization: `Bearer ${repSecret}`, 'CF-Connecting-IP': freshIp() },
      }),
      env,
      raceId,
    );
    expect(resDel.status).toBe(204);

    // Now delayed legacy complete arrives: must NOT resurrect!
    const compBody = JSON.stringify({ parts: [{ n: 1, etag: p1.etag }] });
    const resLegacy = await handleComplete(
      new Request(`${BASE}/api/v3/uploads/${raceId}/complete`, {
        method: 'POST',
        headers: { Authorization: `Bearer ${legacyTok}`, 'Content-Length': String(compBody.length), 'CF-Connecting-IP': freshIp() },
        body: compBody,
      }),
      env,
      raceId,
    );
    expect(resLegacy.status).toBe(404);
    expect(await getShareRecord(env, raceId)).toBeNull();
    expect(await env.R2_BUCKET.head(legacyKey)).toBeNull();

    // 4. putLegacyComplete must refuse when existing share is marked deleting (preserving 5-min retry alarm).
    const delDup = await stub.putLegacyComplete({ ...rec, status: 'complete', expiresAt: new Date(Date.now() + 86_400_000).toISOString() });
    expect(delDup).toEqual({ ok: false, reason: 'superseded' });
  });

  it('an alarm that runs early or twice leaves a live link and its bytes alone', async () => {
    const meta = { ctSize: 200, expiryDays: 1, salt: SALT, manifest: MANIFEST };
    const up = await SELF.fetch(`${BASE}/api/v3/uploads/single`, {
      method: 'POST',
      headers: {
        'CF-Connecting-IP': freshIp(),
        'Content-Length': '200',
        'X-Odin-Meta': b64url(new TextEncoder().encode(JSON.stringify(meta))),
      },
      body: bytes(200),
    });
    const { id } = (await up.json()) as { id: string };
    const rec = (await getShareRecord(env, id))!.record;
    const stub = shareDO(env, id)!;

    // Durable Object alarms run at least once: a second delivery, or one before its time, must be harmless.
    expect(await runDurableObjectAlarm(stub)).toBe(true);

    expect(await env.R2_BUCKET.head(rec.r2Key)).not.toBeNull();
    const dl = await SELF.fetch(`${BASE}/api/v3/files/${id}/payload`, { headers: { 'CF-Connecting-IP': freshIp() } });
    expect(dl.status).toBe(200);
    expect(new Uint8Array(await dl.arrayBuffer())).toEqual(bytes(200));
    // The real alarm is back in place, so the link still ends on time.
    await endLink(stub);
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    expect(await env.R2_BUCKET.head(rec.r2Key)).toBeNull();
    expect(await getShareRecord(env, id)).toBeNull();
  });
});

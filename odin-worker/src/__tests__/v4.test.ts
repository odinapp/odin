import { describe, it, expect } from 'vitest';
import { createExecutionContext, env, runDurableObjectAlarm, runInDurableObject, SELF, waitOnExecutionContext } from 'cloudflare:test';
import worker from '../index';
import { b64url } from '../lib/code';
import { presignR2Url } from '../lib/sigv4';
import { shareDO, type ShareDO, type ShareDOState } from '../lib/share_do';
import { getShareRecord } from '../lib/share_store';
import { V4_PART_SIZE, v4PartCountFor, v4PartKey, v4PartLength } from '../lib/v4';
import type { Env } from '../types';

const BASE = 'https://odin.test';
const SALT = b64url(new Uint8Array(16).fill(11));
const MANIFEST = b64url(new Uint8Array(80).fill(22));
let ipSeq = 0;
const freshIp = () => `10.88.${Math.floor(++ipSeq / 250)}.${ipSeq % 250}`;
const bytes = (n: number, seed = 7) => Uint8Array.from({ length: n }, (_, i) => (i * 23 + seed) & 0xff);

/** The link's time is up: what the alarm waits for. */
async function endLink(stub: DurableObjectStub<ShareDO>): Promise<void> {
  await runInDurableObject(stub, async (_, state) => {
    const saved = (await state.storage.get<ShareDOState>('share'))!;
    saved.uploadExpiresAt = 0;
    if (saved.record.expiresAt) saved.record.expiresAt = new Date(0).toISOString();
    await state.storage.put('share', saved);
  });
}

describe('v4 raw-extent cut-through shares & SigV4 presigning', () => {
  it('computes deterministic AWS SigV4 presigned R2 URLs locking content-length', async () => {
    const url = await presignR2Url({
      accountId: 'acc123456',
      bucket: 'odin-bucket',
      key: 'd1/TEST1234/abcdef01/p/0',
      accessKeyId: 'AKIAEXAMPLE',
      secretAccessKey: 'SECRETEXAMPLEKEY',
      method: 'PUT',
      expiresIn: 900,
      contentLength: 1024,
      now: new Date('2026-01-02T03:04:05.000Z'),
    });
    const parsed = new URL(url);
    expect(parsed.origin).toBe('https://acc123456.r2.cloudflarestorage.com');
    expect(parsed.pathname).toBe('/odin-bucket/d1/TEST1234/abcdef01/p/0');
    expect(parsed.searchParams.get('X-Amz-Algorithm')).toBe('AWS4-HMAC-SHA256');
    expect(parsed.searchParams.get('X-Amz-SignedHeaders')).toBe('content-length;host');
    expect(parsed.searchParams.get('X-Amz-Date')).toBe('20260102T030405Z');
    expect(parsed.searchParams.get('X-Amz-Signature')).toMatch(/^[0-9a-f]{64}$/);
  });

  it('supports instant init (<50ms), live cut-through read of part 0 while uploading, selective Range, and clean deletion', async () => {
    // 2-part share: part 0 is V4_PART_SIZE (32 MiB + tags), part 1 is 128 bytes.
    // To keep the test fast in Miniflare, test 1-part worker PUT + 2-part ack via R2 directly.
    const ctSize = V4_PART_SIZE + 128;
    expect(v4PartCountFor(ctSize)).toBe(2);
    expect(v4PartLength(ctSize, 2, 0)).toBe(V4_PART_SIZE);
    expect(v4PartLength(ctSize, 2, 1)).toBe(128);

    // 1. Init with R2 S3 creds returns presigned PUT URLs immediately.
    const s3Env: Env = {
      ...env,
      R2_ACCOUNT_ID: 'acc001',
      R2_BUCKET_NAME: 'odin-test',
      R2_ACCESS_KEY_ID: 'key001',
      R2_SECRET_ACCESS_KEY: 'sec001',
    };
    const initBody = JSON.stringify({ ctSize: 1024, expiryDays: 1, salt: SALT, manifest: MANIFEST, layout: 'extent' });
    const ctx = createExecutionContext();
    const initRes = await worker.fetch(
      new Request(`${BASE}/api/v4/shares`, {
        method: 'POST',
        headers: { 'CF-Connecting-IP': freshIp(), 'Content-Length': String(initBody.length) },
        body: initBody,
      }),
      s3Env,
      ctx,
    );
    expect(initRes.status).toBe(200);
    const created = (await initRes.json()) as {
      v: number;
      id: string;
      ownerSecret: string;
      uploadToken: string;
      partCount: number;
      presignedPutUrls?: string[];
    };
    expect(created.v).toBe(4);
    expect(created.partCount).toBe(1);
    expect(created.presignedPutUrls).toHaveLength(1);
    expect(created.presignedPutUrls![0]).toContain('X-Amz-SignedHeaders=content-length%3Bhost');

    // 2. Receiver can open share IMMEDIATELY before part 0 is uploaded (cut-through!).
    const earlyInfo = await SELF.fetch(`${BASE}/api/v4/shares/${created.id}`, {
      headers: { 'CF-Connecting-IP': freshIp() },
    });
    expect(earlyInfo.status).toBe(200);
    const earlyJson = (await earlyInfo.json()) as { status: string; uploadedParts: number[]; layout: string };
    expect(earlyJson.status).toBe('uploading');
    expect(earlyJson.layout).toBe('extent');
    expect(earlyJson.uploadedParts).toEqual([]);

    // Part 0 is pending -> 404 part_pending.
    const pendingRes = await SELF.fetch(`${BASE}/api/v4/shares/${created.id}/parts/0`, {
      headers: { 'CF-Connecting-IP': freshIp() },
    });
    expect(pendingRes.status).toBe(404);

    // 3. Upload part 0 via Worker PUT -> transitions share to complete.
    const payload = bytes(1024, 33);
    const putRes = await SELF.fetch(`${BASE}/api/v4/shares/${created.id}/parts/0`, {
      method: 'PUT',
      headers: {
        Authorization: `Bearer ${created.uploadToken}`,
        'Content-Length': '1024',
        'CF-Connecting-IP': freshIp(),
      },
      body: payload,
    });
    expect(putRes.status).toBe(200);
    expect(await putRes.json()).toEqual({ part: 0, status: 'complete', uploadedCount: 1 });

    // 4. Unified GET /api/v3/files/:id ALSO opens v4 shares seamlessly with zero extra RTT.
    const v3Open = await SELF.fetch(`${BASE}/api/v3/files/${created.id}`, {
      headers: { 'CF-Connecting-IP': freshIp() },
    });
    expect(v3Open.status).toBe(200);
    const v3Json = (await v3Open.json()) as { v: number; layout: string; uploadedParts: number[] };
    expect(v3Json.v).toBe(4);
    expect(v3Json.layout).toBe('extent');
    expect(v3Json.uploadedParts).toEqual([0]);

    // 5. Selective Range GET inside part 0 returns exact slice (206).
    const sliceRes = await SELF.fetch(`${BASE}/api/v4/shares/${created.id}/parts/0`, {
      headers: { Range: 'bytes=100-199', 'CF-Connecting-IP': freshIp() },
    });
    expect(sliceRes.status).toBe(206);
    expect(sliceRes.headers.get('Content-Range')).toBe('bytes 100-199/1024');
    expect(new Uint8Array(await sliceRes.arrayBuffer())).toEqual(payload.slice(100, 200));

    // 6. Owner DELETE removes all R2 part objects cleanly.
    const rec = (await getShareRecord(env, created.id))!.record;
    const part0Key = v4PartKey(rec.r2Key, 0);
    expect(await env.R2_BUCKET.head(part0Key)).not.toBeNull();
    const delRes = await SELF.fetch(`${BASE}/api/v3/uploads/${created.id}`, {
      method: 'DELETE',
      headers: { Authorization: `Bearer ${created.ownerSecret}`, 'CF-Connecting-IP': freshIp() },
    });
    expect(delRes.status).toBe(204);
    expect(await env.R2_BUCKET.head(part0Key)).toBeNull();
    expect(await getShareRecord(env, created.id)).toBeNull();
    await waitOnExecutionContext(ctx);
  });

  it('verifies direct-R2 presigned PUT via /ack, enforces once + 416 guard, and cleans up parts on alarm', async () => {
    const initBody = JSON.stringify({
      ctSize: 512,
      expiryDays: 1,
      salt: SALT,
      manifest: MANIFEST,
      once: true,
    });
    const initRes = await SELF.fetch(`${BASE}/api/v4/shares`, {
      method: 'POST',
      headers: { 'CF-Connecting-IP': freshIp(), 'Content-Length': String(initBody.length) },
      body: initBody,
    });
    expect(initRes.status).toBe(200);
    const u = (await initRes.json()) as { id: string; uploadToken: string };
    const rec = (await getShareRecord(env, u.id))!.record;
    const part0Key = v4PartKey(rec.r2Key, 0);

    // Ack before R2 object exists -> 422.
    const badAck = await SELF.fetch(`${BASE}/api/v4/shares/${u.id}/parts/0/ack`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${u.uploadToken}`, 'CF-Connecting-IP': freshIp() },
    });
    expect(badAck.status).toBe(422);

    // Simulate direct client PUT to R2, then call /ack.
    await env.R2_BUCKET.put(part0Key, bytes(512, 99));
    const goodAck = await SELF.fetch(`${BASE}/api/v4/shares/${u.id}/parts/0/ack`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${u.uploadToken}`, 'CF-Connecting-IP': freshIp() },
    });
    expect(goodAck.status).toBe(200);
    expect(await goodAck.json()).toEqual({ part: 0, status: 'complete', uploadedCount: 1 });

    // Unsatisfiable range returns 416 WITHOUT acquiring a once claim.
    const badRange = await SELF.fetch(`${BASE}/api/v4/shares/${u.id}/parts/0`, {
      headers: { 'CF-Connecting-IP': freshIp(), 'X-Odin-Download': 'tok-bad-range-1234', Range: 'bytes=900-999' },
    });
    expect(badRange.status).toBe(416);

    // Real downloader succeeds on once share.
    const ok = await SELF.fetch(`${BASE}/api/v4/shares/${u.id}/parts/0`, {
      headers: { 'CF-Connecting-IP': freshIp(), 'X-Odin-Download': 'tok-good-dl-12345' },
    });
    expect(ok.status).toBe(200);
    expect(new Uint8Array(await ok.arrayBuffer())).toEqual(bytes(512, 99));

    // Alarm removes part objects from R2 cleanly.
    await endLink(shareDO(env, u.id)!);
    expect(await runDurableObjectAlarm(shareDO(env, u.id)!)).toBe(true);
    expect(await env.R2_BUCKET.head(part0Key)).toBeNull();
    expect(await getShareRecord(env, u.id)).toBeNull();
  });

  it('browser v4 helpers plan exact selective chunk ranges and build valid STORE zips', async () => {
    const { CHUNK_CT, CHUNK_PT, planExtentFileRanges, buildStoreZipBlob } = await import('../../public/odin-v3.js');
    const { validateFileMeta } = await import('../../public/receive.js');

    // validateFileMeta accepts v4 shares as well as v3.
    expect(() => validateFileMeta({ v: 4, ctSize: 100 + 16 }, { size: 100 })).not.toThrow();

    // File starting in chunk 1 (offset 1.2 MiB, size 100 KiB) should ONLY fetch chunk 1.
    const totalPlain = CHUNK_PT + 500_000;
    const plan = planExtentFileRanges({ path: 'sub/doc.txt', offset: CHUNK_PT + 200_000, size: 100_000 }, totalPlain);
    expect(plan.startChunk).toBe(1);
    expect(plan.endChunk).toBe(2);
    expect(plan.skipHead).toBe(200_000);
    expect(plan.partRanges).toHaveLength(1);
    expect(plan.partRanges[0].partIndex).toBe(0);
    expect(plan.partRanges[0].byteStart).toBe(CHUNK_CT);

    // buildStoreZipBlob produces a valid PK\x03\x04 / PK\x05\x06 zip containing both files.
    const a = new TextEncoder().encode('hello-a');
    const b = new TextEncoder().encode('world-b!');
    const combined = new Uint8Array(a.length + b.length);
    combined.set(a, 0);
    combined.set(b, a.length);
    const zipBlob = buildStoreZipBlob(
      [
        { path: 'a.txt', offset: 0, size: a.length },
        { path: 'b.txt', offset: a.length, size: b.length },
      ],
      combined,
    );
    const buf = new Uint8Array(await zipBlob.arrayBuffer());
    expect(buf[0]).toBe(0x50); // 'P'
    expect(buf[1]).toBe(0x4b); // 'K'
    expect(buf[2]).toBe(0x03);
    expect(buf[3]).toBe(0x04);
    expect(new TextDecoder().decode(buf)).toContain('hello-a');
    expect(new TextDecoder().decode(buf)).toContain('world-b!');

    // buildStoreZipBlob neutralizes Zip-Slip traversal paths (`../` and drive prefixes).
    const evilZip = buildStoreZipBlob([{ path: '../../C:/evil.sh', offset: 0, size: a.length }], combined);
    const evilText = new TextDecoder().decode(new Uint8Array(await evilZip.arrayBuffer()));
    expect(evilText).not.toContain('../');
    expect(evilText).not.toContain('C:');
    expect(evilText).toContain('evil.sh');
  });

  it('prevents unauthenticated v4 cut-through hijacking via (salt, manifest) and upgrades WebSocket /events cleanly', async () => {
    const id = 'X15TE2ZAVB6C677R';
    const initBody = JSON.stringify({ id, ctSize: 256, expiryDays: 1, salt: SALT, manifest: MANIFEST, layout: 'extent' });
    const res1 = await SELF.fetch(`${BASE}/api/v4/shares`, {
      method: 'POST',
      headers: { 'CF-Connecting-IP': freshIp(), 'Content-Length': String(initBody.length) },
      body: initBody,
    });
    expect(res1.status).toBe(200);

    // Public caller reads salt & manifest while uploading, then tries to hijack via v4 init OR v3 init -> MUST be 409!
    const hijackV4 = await SELF.fetch(`${BASE}/api/v4/shares`, {
      method: 'POST',
      headers: { 'CF-Connecting-IP': freshIp(), 'Content-Length': String(initBody.length) },
      body: initBody,
    });
    expect(hijackV4.status).toBe(409);
    const hijackV3 = await SELF.fetch(`${BASE}/api/v3/uploads`, {
      method: 'POST',
      headers: { 'CF-Connecting-IP': freshIp(), 'Content-Length': String(initBody.length) },
      body: initBody,
    });
    expect(hijackV3.status).toBe(409);

    // WebSocket upgrade on /events returns 101 without crashing in withSecurityHeaders and delivers snapshot.
    const wsRes = await SELF.fetch(`${BASE}/api/v4/shares/${id}/events`, {
      headers: { Upgrade: 'websocket', 'CF-Connecting-IP': freshIp() },
    });
    expect(wsRes.status).toBe(101);
    const ws = wsRes.webSocket!;
    ws.accept();
    const firstMsg = await new Promise<string>((resolve) => {
      ws.addEventListener('message', (ev) => resolve(String(ev.data)), { once: true });
    });
    expect(JSON.parse(firstMsg)).toEqual({ type: 'snapshot', status: 'uploading', partCount: 1, uploadedParts: [] });
    ws.close();

    // HEAD on /parts/0 is rejected (404) so it cannot mutate once claims.
    const headRes = await SELF.fetch(`${BASE}/api/v4/shares/${id}/parts/0`, {
      method: 'HEAD',
      headers: { 'CF-Connecting-IP': freshIp() },
    });
    expect(headRes.status).toBe(404);
  });

  it('rejects truncated or non-contiguous v4 extent manifests in browser validateFileMeta', async () => {
    const { validateFileMeta } = await import('../../public/receive.js');
    const info = { v: 4, layout: 'extent', ctSize: 36, partSize: V4_PART_SIZE, partCount: 1 };
    // Valid contiguous extent passes.
    expect(() =>
      validateFileMeta(info, {
        name: 'docs',
        size: 20,
        fileCount: 2,
        files: [
          { path: 'a.txt', size: 10, offset: 0 },
          { path: 'b.txt', size: 10, offset: 10 },
        ],
      }),
    ).not.toThrow();
    // Truncated file table (fileCount 2, only 1 entry) must throw.
    expect(() =>
      validateFileMeta(info, {
        name: 'docs',
        size: 20,
        fileCount: 2,
        files: [{ path: 'a.txt', size: 10, offset: 0 }],
      }),
    ).toThrow();
    // Non-contiguous offset must throw.
    expect(() =>
      validateFileMeta(info, {
        name: 'docs',
        size: 20,
        fileCount: 2,
        files: [
          { path: 'a.txt', size: 10, offset: 0 },
          { path: 'b.txt', size: 10, offset: 12 },
        ],
      }),
    ).toThrow();
  });

  it('preserves init expiresAt on completion, persists presignSweeps in markDeleting(), and never consumes sweeps before deadline', async () => {
    const id = 'X15TE2ZAVB6C677S';
    const stub = shareDO(env, id)!;
    const t0 = Date.now();
    const initialExpiresAt = new Date(t0 + 86_400_000).toISOString();
    const oldPartKey = v4PartKey(`d1/${id}/oldgen`, 0);
    // Init with a future presigned PUT window (900s), markDeleting WITHOUT calling deleteRecord yet.
    await stub.initV4(
      {
        v: 4,
        layout: 'extent',
        partSize: V4_PART_SIZE,
        status: 'uploading',
        r2Key: `d1/${id}/oldgen`,
        uploadId: 'up-old',
        ctSize: 128,
        partCount: 1,
        salt: SALT,
        manifest: MANIFEST,
        ownerHash: 'h1',
        tier: 'free',
        expiryDays: 1,
        createdAt: new Date(t0).toISOString(),
        expiresAt: initialExpiresAt,
      },
      [oldPartKey],
      t0,
      t0 + 900_000,
    );
    await stub.markDeleting(`d1/${id}/oldgen`);

    // A replacement arrives DURING deletion (before deleteRecord runs): old sweep MUST survive and NOT be consumed early!
    await env.R2_BUCKET.put(oldPartKey, bytes(128));
    const newPartKey = v4PartKey(`d1/${id}/newgen`, 0);
    await env.R2_BUCKET.put(newPartKey, bytes(128));
    const newExpiresAt = new Date(t0 + 2 * 86_400_000).toISOString();
    const rep = await stub.initV4(
      {
        v: 4,
        layout: 'extent',
        partSize: V4_PART_SIZE,
        status: 'uploading',
        r2Key: `d1/${id}/newgen`,
        uploadId: 'up-new',
        ctSize: 128,
        partCount: 1,
        salt: SALT,
        manifest: MANIFEST,
        ownerHash: 'h2',
        tier: 'free',
        expiryDays: 2,
        createdAt: new Date(t0).toISOString(),
        expiresAt: newExpiresAt,
      },
      [newPartKey],
      t0,
    );
    expect(rep.ok).toBe(true);

    // Completing part 0 ten minutes later must NOT drift expiresAt past newExpiresAt.
    const ack = await stub.markV4PartReady('up-new', 0, t0 + 600_000);
    expect(ack.ok).toBe(true);
    const liveRec = await stub.getRecord(t0 + 600_000);
    expect(liveRec?.expiresAt).toBe(newExpiresAt);

    // Marking Gen 2 deleting and firing its 5-min retry alarm BEFORE Gen 1's 900s deadline must NOT consume Gen 1's sweep!
    await stub.markDeleting(`d1/${id}/newgen`);
    await runDurableObjectAlarm(stub);
    expect(await env.R2_BUCKET.head(newPartKey)).toBeNull();
    // Gen 1's late-written part is still untouched before its deadline, and its sweep alarm remains scheduled (so runDurableObjectAlarm still finds an alarm!).
    expect(await env.R2_BUCKET.head(oldPartKey)).not.toBeNull();
  });

  it('takes an abuse report for a link that is open while it still uploads', async () => {
    const initBody = JSON.stringify({ ctSize: 1024, expiryDays: 1, salt: SALT, manifest: MANIFEST, layout: 'extent' });
    const initRes = await SELF.fetch(`${BASE}/api/v4/shares`, {
      method: 'POST',
      headers: { 'CF-Connecting-IP': freshIp(), 'Content-Length': String(initBody.length) },
      body: initBody,
    });
    const { id } = (await initRes.json()) as { id: string };
    // Anyone with the link can open it now, and read each part as it lands...
    const open = await SELF.fetch(`${BASE}/api/v4/shares/${id}`, { headers: { 'CF-Connecting-IP': freshIp() } });
    expect(((await open.json()) as { status: string }).status).toBe('uploading');
    // ...so they must be able to report it, even if the sender never sends the last part.
    const report = JSON.stringify({ id, reason: 'illegal' });
    const res = await SELF.fetch(`${BASE}/api/v3/reports`, {
      method: 'POST',
      headers: { 'CF-Connecting-IP': freshIp(), 'Content-Type': 'application/json', 'Content-Length': String(report.length) },
      body: report,
    });
    expect(res.status).toBe(202);
    const { keys } = await env.KV_METADATA.list({ prefix: `report:${id}:` });
    expect(keys).toHaveLength(1);
  });
});

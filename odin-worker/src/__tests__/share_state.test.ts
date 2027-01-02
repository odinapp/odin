import { describe, it, expect } from 'vitest';
import { createExecutionContext, env, runDurableObjectAlarm, runInDurableObject, SELF, waitOnExecutionContext } from 'cloudflare:test';
import worker from '../index';
import { b64url } from '../lib/code';
import { addSpan, CLAIM_IDLE_MS, NO_TOKEN_GRACE_MS } from '../lib/share_state';
import { shareDO, type ShareDOState } from '../lib/share_do';
import { getShareRecord } from '../lib/share_store';
import { reportServed } from '../handlers/files';
import type { Env, FileRecord } from '../types';

const BASE = 'https://odin.test';
const ANA = 'ana-ana-ana-ana-ana';
const BEN = 'ben-ben-ben-ben-ben';
let ipSeq = 0;
const freshIp = () => `10.9.${Math.floor(++ipSeq / 250)}.${ipSeq % 250}`;
const body = (n: number) => Uint8Array.from({ length: n }, (_, i) => (i * 7) & 0xff);

type Share = { id: string; ownerSecret: string };

function init(extra: Record<string, unknown>, e?: Env) {
  const meta = { ctSize: 1000, expiryDays: 1, salt: b64url(new Uint8Array(16)), manifest: b64url(new Uint8Array(64)), ...extra };
  const req = new Request(`${BASE}/api/v3/uploads/single`, {
    method: 'POST',
    headers: {
      'CF-Connecting-IP': freshIp(),
      'Content-Length': '1000',
      'X-Odin-Meta': b64url(new TextEncoder().encode(JSON.stringify(meta))),
    },
    body: body(1000),
  });
  return e ? worker.fetch(req, e, createExecutionContext()) : SELF.fetch(req);
}

async function share(extra: Record<string, unknown> = {}): Promise<Share> {
  const res = await init(extra);
  expect(res.status).toBe(200);
  return res.json();
}

/** Runs a request and everything it left for after the response, like the claim updates of a stream. */
async function call(path: string, { token, range, method = 'GET', bearer, ip = freshIp() }: Record<string, string | undefined> = {}) {
  const ctx = createExecutionContext();
  const headers: Record<string, string> = { 'CF-Connecting-IP': ip };
  if (token) headers['X-Odin-Download'] = token;
  if (range) headers.Range = `bytes=${range}`;
  if (bearer) headers.Authorization = `Bearer ${bearer}`;
  const res = await worker.fetch(new Request(`${BASE}${path}`, { method, headers }), env, ctx);
  const bytes = new Uint8Array(await res.arrayBuffer());
  await waitOnExecutionContext(ctx);
  return { status: res.status, headers: res.headers, bytes, error: errorOf(res, bytes) };
}

function errorOf(res: Response, bytes: Uint8Array): string | undefined {
  if (res.ok) return undefined;
  return (JSON.parse(new TextDecoder().decode(bytes)) as { error: string }).error;
}

const info = (s: Share, o = {}) => call(`/api/v3/files/${s.id}`, o);
const payload = (s: Share, o = {}) => call(`/api/v3/files/${s.id}/payload`, o);
const received = (s: Share, o = {}) => call(`/api/v3/files/${s.id}/received`, { method: 'POST', ...o });
async function status(s: Share) {
  const res = await call(`/api/v3/uploads/${s.id}`, { bearer: s.ownerSecret });
  expect(res.status).toBe(200);
  return JSON.parse(new TextDecoder().decode(res.bytes));
}

async function record(s: Share): Promise<FileRecord> {
  return (await getShareRecord(env, s.id))!.record;
}

/** Makes the claim look [ms] older, as if that much time had passed. */
async function age(s: Share, ms: number): Promise<void> {
  await runInDurableObject(shareDO(env, s.id)!, async (_, state) => {
    const saved = (await state.storage.get<ShareDOState>('share'))!;
    if (saved.claim?.phase === 'held') saved.claim.lastSeen -= ms;
    else if (saved.claim?.phase === 'done') saved.claim.at = (saved.claim.at ?? Date.now()) - ms;
    await state.storage.put('share', saved);
  });
}

describe('addSpan', () => {
  it('merges ranges in any order and keeps gaps', () => {
    expect(addSpan([], [5, 9])).toEqual([[5, 9]]);
    expect(addSpan([[5, 9]], [0, 5])).toEqual([[0, 9]]);
    expect(addSpan([[0, 2], [6, 9]], [1, 7])).toEqual([[0, 9]]);
    expect(addSpan([[0, 2]], [3, 9])).toEqual([[0, 2], [3, 9]]);
    expect(addSpan([[0, 9]], [2, 3])).toEqual([[0, 9]]);
  });
});

describe('opened and downloaded', () => {
  it('goes from not opened to opened to downloaded, for the sender only', async () => {
    const s = await share();
    expect(await status(s)).toEqual({ opened: false, downloaded: false });
    expect((await info(s)).status).toBe(200);
    expect(await status(s)).toEqual({ opened: true, downloaded: false });
    expect((await payload(s)).bytes).toEqual(body(1000));
    expect(await status(s)).toEqual({ opened: true, downloaded: false });
    expect((await received(s)).status).toBe(204);
    expect(await status(s)).toEqual({ opened: true, downloaded: true });

    expect((await call(`/api/v3/uploads/${s.id}`, { bearer: 'someone-else' })).status).toBe(403);
    expect((await call(`/api/v3/uploads/${s.id}`)).status).toBe(403);
    expect((await call('/api/v3/uploads/ZZZZZZZZ', { bearer: s.ownerSecret })).status).toBe(404);
  });

  it('stores two booleans on a normal link and nothing about the receiver', async () => {
    const s = await share();
    await info(s, { token: ANA });
    await payload(s, { token: ANA });
    await received(s, { token: ANA });
    await runInDurableObject(shareDO(env, s.id)!, async (_, state) => {
      const saved = (await state.storage.get<ShareDOState>('share'))!;
      expect(saved.opened).toBe(true);
      expect(saved.downloaded).toBe(true);
      expect(saved.claim).toBeUndefined();
      expect(JSON.stringify(saved)).not.toContain(ANA);
    });
  });

  it('is gone after the link ends and after a delete', async () => {
    const ended = await share();
    const endedRec = await record(ended);
    await info(ended);
    const stub = shareDO(env, ended.id)!;
    await runInDurableObject(stub, async (_, state) => {
      const saved = (await state.storage.get<ShareDOState>('share'))!;
      saved.record.expiresAt = new Date(0).toISOString();
      await state.storage.put('share', saved);
    });
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    expect((await call(`/api/v3/uploads/${ended.id}`, { bearer: ended.ownerSecret })).status).toBe(404);
    expect(await env.R2_BUCKET.head(endedRec.r2Key)).toBeNull();

    const deleted = await share();
    await info(deleted);
    const gone = shareDO(env, deleted.id)!;
    expect((await call(`/api/v3/uploads/${deleted.id}`, { method: 'DELETE', bearer: deleted.ownerSecret })).status).toBe(204);
    await runInDurableObject(gone, async (_, state) => {
      expect((await state.storage.list()).size).toBe(0);
      expect(await state.storage.getAlarm()).toBeNull();
    });
  });

  it('does without the binding: links open, the status is empty, one-download links are refused', async () => {
    const legacyEnv = { ...env, SHARE_DO: undefined } as Env;
    const e = { ...env, SHARE_DO: undefined, SHARE_STATE: undefined } as Env;
    const ctx = createExecutionContext();
    const get = (path: string, headers = {}) =>
      worker.fetch(new Request(`${BASE}${path}`, { headers: { 'CF-Connecting-IP': freshIp(), ...headers } }), e, ctx);
    const sRes = await init({}, legacyEnv);
    expect(sRes.status).toBe(200);
    const s = (await sRes.json()) as Share;
    expect((await get(`/api/v3/files/${s.id}`)).status).toBe(200);
    expect(await (await get(`/api/v3/uploads/${s.id}`, { Authorization: `Bearer ${s.ownerSecret}` })).json()).toEqual({});
    expect(((await (await get('/api/v3/config')).json()) as any).oneDownload).toBe(false);
    expect((await init({ once: true }, e)).status).toBe(400);
    // A link made while the binding was there must not turn into a normal one.
    const onceRes = await init({ once: true }, legacyEnv);
    expect(onceRes.status).toBe(200);
    const once = (await onceRes.json()) as Share;
    expect((await get(`/api/v3/files/${once.id}`)).status).toBe(503);
    expect((await get(`/api/v3/files/${once.id}/payload`)).status).toBe(503);
  });
});

describe('one-download links', () => {
  it('says so in the config and the file info, and refuses a value that is not a boolean', async () => {
    expect(((await (await SELF.fetch(`${BASE}/api/v3/config`)).json()) as any).oneDownload).toBe(true);
    const once = JSON.parse(new TextDecoder().decode((await info(await share({ once: true }))).bytes));
    expect(once.once).toBe(true);
    const normal = JSON.parse(new TextDecoder().decode((await info(await share({ once: false }))).bytes));
    expect('once' in normal).toBe(false);
    expect((await init({ once: 'yes' })).status).toBe(400);
  });

  it('opening the link does not use it up', async () => {
    const s = await share({ once: true });
    await info(s);
    await info(s, { token: ANA });
    expect((await payload(s, { token: BEN })).status).toBe(200);
  });

  it('counts parallel ranges as one download, then closes for everyone else', async () => {
    const s = await share({ once: true });
    const ranges = ['0-249', '250-499', '500-749', '750-999'];
    const parts = await Promise.all(ranges.map((range) => payload(s, { token: ANA, range })));
    expect(parts.map((p) => p.status)).toEqual([206, 206, 206, 206]);
    expect(await status(s)).toEqual({ opened: false, downloaded: true });
    for (const res of [await payload(s, { token: BEN }), await info(s, { token: BEN }), await info(s)]) {
      expect(res.status).toBe(404);
      expect(res.error).toBe('used');
    }
  });

  it('lets only one of two people start, and refuses info while the claim is held', async () => {
    const s = await share({ once: true });
    const both = await Promise.all([ANA, BEN].map((token) => payload(s, { token, range: '0-99' })));
    expect(both.map((r) => r.status).sort()).toEqual([206, 429]);
    const refused = both.find((r) => r.status === 429)!;
    expect(refused.error).toBe('in_use');
    expect(Number(refused.headers.get('Retry-After'))).toBeGreaterThan(CLAIM_IDLE_MS / 1000 - 5);

    const holder = both[0].status === 206 ? ANA : BEN;
    const other = holder === ANA ? BEN : ANA;
    const otherInfo = await info(s, { token: other });
    expect(otherInfo.status).toBe(429);
    expect(otherInfo.error).toBe('in_use');
    expect(Number(otherInfo.headers.get('Retry-After'))).toBeGreaterThan(0);
    expect((await info(s)).status).toBe(429);
    expect((await info(s, { token: holder })).status).toBe(200);
  });

  it('a dropped connection does not use it up: the same person goes on, even much later', async () => {
    const s = await share({ once: true });
    await payload(s, { token: ANA, range: '0-399' });
    await age(s, 10 * CLAIM_IDLE_MS);
    expect((await payload(s, { token: ANA, range: '400-999' })).status).toBe(206);
    expect((await payload(s, { token: BEN })).error).toBe('used');
  });

  it('someone who gives up frees the link after 2 quiet minutes, and their part does not count', async () => {
    const s = await share({ once: true });
    await payload(s, { token: ANA, range: '0-899' });
    expect((await payload(s, { token: BEN })).error).toBe('in_use');
    await age(s, CLAIM_IDLE_MS);
    await payload(s, { token: BEN, range: '900-999' });
    expect(await status(s)).toMatchObject({ downloaded: false });
    expect((await payload(s, { token: ANA })).error).toBe('in_use');
    expect((await payload(s, { token: BEN })).bytes).toEqual(body(1000));
    expect((await payload(s, { token: ANA })).error).toBe('used');
  });

  it('a lost tail can be asked for again by the same person only, until they have it', async () => {
    const s = await share({ once: true });
    await payload(s, { token: ANA });
    await age(s, 10 * CLAIM_IDLE_MS);
    expect((await payload(s, { token: ANA, range: '900-999' })).status).toBe(206);
    expect((await received(s, { token: ANA })).status).toBe(204);
    expect((await payload(s, { token: ANA })).error).toBe('used');
    expect((await info(s, { token: ANA })).error).toBe('used');
    expect(await env.R2_BUCKET.head((await record(s)).r2Key)).toBeNull();
    expect((await payload(s, { token: BEN })).error).toBe('used');
    expect(await status(s)).toMatchObject({ downloaded: true });
  });

  it('only the person with the claim can say they have it', async () => {
    const s = await share({ once: true });
    await received(s, { token: BEN });
    await received(s);
    await payload(s, { token: ANA, range: '0-99' });
    await received(s, { token: BEN });
    await received(s);
    expect(await status(s)).toMatchObject({ downloaded: false });
    expect(await env.R2_BUCKET.head((await record(s)).r2Key)).not.toBeNull();
    expect((await payload(s, { token: ANA })).status).toBe(200);
  });

  it('apps that send no token can open it once, with a minute for a lost tail', async () => {
    const s = await share({ once: true });
    expect((await info(s)).status).toBe(200);
    await Promise.all([payload(s, { range: '0-499' }), payload(s, { range: '500-999' })]);
    expect((await payload(s, { token: ANA })).error).toBe('used');
    expect((await payload(s, { range: '900-999' })).status).toBe(206);
    await age(s, NO_TOKEN_GRACE_MS);
    expect((await payload(s)).error).toBe('used');
    expect((await info(s)).error).toBe('used');
  });

  it('a receiver that disconnects half way has not downloaded it', async () => {
    const big = 3_000_000;
    const up = await SELF.fetch(`${BASE}/api/v3/uploads/single`, {
      method: 'POST',
      headers: {
        'CF-Connecting-IP': freshIp(),
        'Content-Length': String(big),
        'X-Odin-Meta': b64url(
          new TextEncoder().encode(
            JSON.stringify({ ctSize: big, expiryDays: 1, salt: b64url(new Uint8Array(16)), manifest: 'AAAA', once: true }),
          ),
        ),
      },
      body: body(big),
    });
    const s = (await up.json()) as Share;
    const ctx = createExecutionContext();
    const res = await worker.fetch(
      new Request(`${BASE}/api/v3/files/${s.id}/payload`, { headers: { 'CF-Connecting-IP': freshIp(), 'X-Odin-Download': ANA } }),
      env,
      ctx,
    );
    const reader = res.body!.getReader();
    await reader.read();
    await reader.cancel();
    await waitOnExecutionContext(ctx);
    expect(await status(s)).toMatchObject({ downloaded: false });
    expect((await payload(s, { token: ANA })).bytes.length).toBe(big);
    expect(await status(s)).toMatchObject({ downloaded: true });
  });

  it('a multipart upload keeps the setting, and a replayed single upload needs the same one', async () => {
    const id = 'ABCDEFGH12345678';
    const meta = { ctSize: 1000, expiryDays: 1, salt: b64url(new Uint8Array(16)), manifest: b64url(new Uint8Array(64)), once: true };
    const res = await SELF.fetch(`${BASE}/api/v3/uploads`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'CF-Connecting-IP': freshIp() },
      body: JSON.stringify({ ...meta, id }),
    });
    const u = (await res.json()) as Share & { uploadToken: string };
    const auth = { Authorization: `Bearer ${u.uploadToken}`, 'CF-Connecting-IP': freshIp() };
    const part = await SELF.fetch(`${BASE}/api/v3/uploads/${id}/parts/1`, { method: 'PUT', headers: auth, body: body(1000) });
    const done = await SELF.fetch(`${BASE}/api/v3/uploads/${id}/complete`, {
      method: 'POST',
      headers: { ...auth, 'Content-Type': 'application/json' },
      body: JSON.stringify({ parts: [await part.json()] }),
    });
    expect(done.status).toBe(200);
    expect((await record(u)).once).toBe(true);

    const replay = { id: 'BBCDEFGH12345678', ownerSecret: 'o'.repeat(43), once: true };
    expect((await init(replay)).status).toBe(200);
    expect((await init(replay)).status).toBe(200);
    expect((await init({ ...replay, once: undefined })).status).toBe(409);
  });

  it('stores no download timestamp in done phase when a token was sent', async () => {
    const s = await share({ once: true });
    expect((await payload(s, { token: ANA })).status).toBe(200);
    await runInDurableObject(shareDO(env, s.id)!, async (_, state) => {
      const saved = (await state.storage.get<ShareDOState>('share'))!;
      expect(saved.claim).toEqual({ phase: 'done', token: ANA });
    });
  });

  it('handles Durable Object errors: fails closed on once, degrades on normal /received', async () => {
    const broken = {
      idFromName: () => ({}),
      get: () => ({
        open: async () => {
          throw new Error('DO down');
        },
        claim: async () => {
          throw new Error('DO down');
        },
        received: async () => {
          throw new Error('DO down');
        },
      }),
    } as unknown as Env['SHARE_DO'];
    const brokenEnv = { ...env, SHARE_DO: broken } as Env;
    const req = (path: string, method = 'GET') =>
      worker.fetch(
        new Request(`${BASE}${path}`, { method, headers: { 'CF-Connecting-IP': freshIp() } }),
        brokenEnv,
        createExecutionContext(),
      );

    const normal = await share();
    expect((await req(`/api/v3/files/${normal.id}/received`, 'POST')).status).toBe(204);

    const once = await share({ once: true });
    expect((await req(`/api/v3/files/${once.id}`)).status).toBe(503);
    expect((await req(`/api/v3/files/${once.id}/payload`)).status).toBe(503);
  });

  it('reportServed flushes final bytes arriving during an in-flight report, and aborts after losing a claim', async () => {
    // 1. Final bytes arrive while an earlier periodic report RPC is still in flight.
    let ctrl!: ReadableStreamDefaultController<Uint8Array>;
    const src = new ReadableStream<Uint8Array>({
      start(c) {
        ctrl = c;
      },
    });
    const reported: number[] = [];
    let releaseFirst!: () => void;
    const firstBlocked = new Promise<void>((r) => (releaseFirst = r));
    let firstSeen!: () => void;
    const waitFirst = new Promise<void>((r) => (firstSeen = r));
    const ctx1 = createExecutionContext();
    const out1 = reportServed(
      src,
      ctx1,
      100,
      async (n) => {
        reported.push(n);
        if (reported.length === 1) {
          firstSeen();
          await firstBlocked;
        }
        return true;
      },
      15,
    );
    const reader1 = out1.getReader();
    ctrl.enqueue(new Uint8Array(60));
    await reader1.read();
    await waitFirst;
    ctrl.enqueue(new Uint8Array(40));
    ctrl.close();
    while (!(await reader1.read()).done) {}
    releaseFirst();
    await waitOnExecutionContext(ctx1);
    expect(reported).toEqual([60, 100]);

    // 2. A stalled stream whose claim was taken over aborts before delivering the rest of the file.
    let ctrl2!: ReadableStreamDefaultController<Uint8Array>;
    const src2 = new ReadableStream<Uint8Array>({
      start(c) {
        ctrl2 = c;
      },
    });
    const ctx2 = createExecutionContext();
    let owned = true;
    const out2 = reportServed(src2, ctx2, 100, async () => owned, 15);
    const reader2 = out2.getReader();
    ctrl2.enqueue(new Uint8Array(20));
    expect((await reader2.read()).value?.byteLength).toBe(20);
    await new Promise((r) => setTimeout(r, 60)); // Well past the last report, also on a busy machine.
    owned = false;
    ctrl2.enqueue(new Uint8Array(80));
    await expect(reader2.read()).rejects.toThrow();
    await waitOnExecutionContext(ctx2);
  });

  it('says again that all bytes went out when the first report fails', async () => {
    const ctx = createExecutionContext();
    const reported: number[] = [];
    const out = reportServed(new Response(new Uint8Array(100)).body!, ctx, 100, async (n) => {
      reported.push(n);
      if (reported.length === 1) throw new Error('network');
      return true;
    });
    expect((await new Response(out).arrayBuffer()).byteLength).toBe(100);
    await waitOnExecutionContext(ctx);
    expect(reported).toEqual([100, 100]);
  });
});

describe('a group on one network', () => {
  it('60 people download the same large file in one minute', async () => {
    const s = await share();
    const opens = [];
    for (let i = 0; i < 60; i++) opens.push((await info(s, { ip: '198.51.100.7' })).status);
    expect(new Set(opens)).toEqual(new Set([200]));
    // Test config: RL_PART allows 30 a minute. RL_READ is used up above, so these don't count against it.
    const ranges = [];
    for (let i = 0; i < 31; i++) ranges.push((await payload(s, { ip: '198.51.100.7', range: '0-9' })).status);
    expect(new Set(ranges.slice(0, 30))).toEqual(new Set([206]));
    expect(ranges[30]).toBe(429);
  });
});

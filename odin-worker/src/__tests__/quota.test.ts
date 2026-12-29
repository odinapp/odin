import { afterEach, describe, expect, it, vi } from 'vitest';
import { createExecutionContext, env, runDurableObjectAlarm, runInDurableObject, SELF } from 'cloudflare:test';
import { handleInit, handleSingleUpload } from '../handlers/uploads';
import { handlePayload } from '../handlers/files';
import { bytesVar } from '../lib/quota';
import { sizeRange } from '../lib/metrics';
import { tiersFor } from '../lib/tier';
import { b64url } from '../lib/code';
import { ctLen } from '../lib/v3';
import worker from '../index';
import type { Env } from '../types';

const GiB = 1024 ** 3;
let seq = 0;
const ip = () => `10.77.${Math.floor(++seq / 250)}.${seq % 250}`;
const SALT = b64url(new Uint8Array(16).fill(7));
const MANIFEST = b64url(new Uint8Array(64).fill(9));

function init(address: string, ctSize: number, e: Env = env, extra: Record<string, unknown> = {}, headers = {}) {
  const body = JSON.stringify({ ctSize, expiryDays: 1, salt: SALT, manifest: MANIFEST, ...extra });
  const req = new Request('https://odin.test/api/v3/uploads', {
    method: 'POST',
    headers: { 'Content-Length': String(body.length), 'CF-Connecting-IP': address, ...headers },
    body,
  });
  // RL_INIT is not under test here.
  return handleInit(req, { ...e, RL_INIT: { limit: async () => ({ success: true }) } as RateLimit });
}

afterEach(() => vi.restoreAllMocks());

describe('daily free allowance', () => {
  it('lets 10 full-size shares through, then answers 429 daily_limit until midnight UTC', async () => {
    const a = ip();
    for (let i = 0; i < 10; i++) expect((await init(a, ctLen(GiB))).status, `share ${i}`).toBe(200);
    const res = await init(a, 100);
    expect(res.status).toBe(429);
    expect(await res.json()).toEqual({ error: 'daily_limit' });
    const wait = Number(res.headers.get('Retry-After'));
    expect(wait).toBeGreaterThan(0);
    expect(wait).toBeLessThanOrEqual(86400);
    expect((await init(ip(), ctLen(GiB))).status, 'another network').toBe(200);
  });

  it('counts exactly when uploads start together', async () => {
    const a = ip();
    const all = await Promise.all(Array.from({ length: 16 }, () => init(a, ctLen(GiB))));
    expect(all.filter((r) => r.status === 200)).toHaveLength(10);
    expect(all.filter((r) => r.status === 429)).toHaveLength(6);
  });

  it('counts one IPv6 /64 as one network', async () => {
    const e = { ...env, FREE_DAILY_BYTES: '1000' };
    expect((await init('2001:db8:1:2::1', 600, e)).status).toBe(200);
    expect((await init('2001:db8:1:2:ffff::9', 600, e)).status).toBe(429);
  });

  it('covers single-request uploads', async () => {
    const meta = btoa(JSON.stringify({ ctSize: 100, expiryDays: 1, salt: SALT, manifest: MANIFEST }));
    const res = await handleSingleUpload(
      new Request('https://odin.test/api/v3/uploads/single', {
        method: 'POST',
        headers: { 'CF-Connecting-IP': ip(), 'X-Odin-Meta': meta.replace(/\+/g, '-').replace(/\//g, '_'), 'Content-Length': '100' },
        body: new Uint8Array(100),
      }),
      { ...env, FREE_DAILY_BYTES: '50' },
    );
    expect(res.status).toBe(429);
  });

  it('a repeated init counts once, but asking for more bytes counts again', async () => {
    const a = ip();
    const e = { ...env, FREE_DAILY_BYTES: '1000' };
    const id = 'X15TE2ZAVB6C688G';
    for (let i = 0; i < 4; i++) expect((await init(a, 600, e, { id })).status, `try ${i}`).toBe(200);
    expect((await init(a, 900, e, { id })).status).toBe(429);
  });

  it('never counts a paying customer, and asks one we cannot look up to retry', async () => {
    const e: Env = {
      ...env,
      FREE_DAILY_BYTES: '0',
      REVENUECAT_SECRET_KEY: 'k',
      REVENUECAT_PROJECT_ID: 'p',
      REVENUECAT_ENTITLEMENT_MONTH: 'm',
    };
    const paid = { 'X-Odin-Customer': `quota-${Date.now()}` };
    const rc = vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response('', { status: 500 }));
    const down = await init(ip(), 100, e, {}, paid);
    expect(down.status).toBe(503);
    expect(await down.json()).toEqual({ error: 'billing_unavailable' });
    rc.mockResolvedValue(Response.json({ items: [{ entitlement_id: 'm', expires_at: null }] }));
    expect((await init(ip(), ctLen(5 * GiB), e, {}, paid)).status).toBe(200);
  });

  it('keeps no address, and forgets the counter when its alarm runs', async () => {
    const id = env.FREE_QUOTA!.idFromName('alarm-test');
    const stub = env.FREE_QUOTA!.get(id);
    expect(await stub.take(10, 100)).toBe(true);
    await runInDurableObject(stub, async (_, state) => {
      expect([...(await state.storage.list()).entries()]).toEqual([['used', 10]]);
    });
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    await runInDurableObject(stub, async (_, state) => expect((await state.storage.list()).size).toBe(0));
  });

  it('a missing or broken counter does not stop uploads', async () => {
    expect((await init(ip(), 100, { ...env, FREE_QUOTA: undefined })).status).toBe(200);
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const broken = { idFromName: () => { throw new Error('down'); } } as unknown as Env['FREE_QUOTA'];
    expect((await init(ip(), 100, { ...env, FREE_QUOTA: broken })).status).toBe(200);
  });
});

describe('FREE_MAX_BYTES', () => {
  it('moves the free limit in the config and at init, never above the paid limit', async () => {
    const e = { ...env, FREE_MAX_BYTES: '104857600' };
    expect(tiersFor(e).free).toEqual({ maxBytes: 104857600, expiryDays: [1] });
    expect(tiersFor(e).month.maxBytes).toBe(5 * GiB);
    expect((await init(ip(), ctLen(104857600) + 1, e)).status).toBe(413);
    expect(tiersFor({ ...env, FREE_MAX_BYTES: String(99 * GiB) }).free.maxBytes).toBe(5 * GiB);
    for (const bad of [undefined, '', '1e9', '-1', '1 GB', '9'.repeat(30)]) expect(bytesVar(bad, 7), String(bad)).toBe(7);
  });
});

describe('totals', () => {
  it('counts uploads, downloads and refusals without anything that identifies a person or a file', async () => {
    const points: AnalyticsEngineDataPoint[] = [];
    const e = { ...env, METRICS: { writeDataPoint: (p) => void points.push(p!) } as AnalyticsEngineDataset };
    const address = ip();
    const meta = btoa(JSON.stringify({ ctSize: 100, expiryDays: 1, salt: SALT, manifest: MANIFEST }));
    const up = await handleSingleUpload(
      new Request('https://odin.test/api/v3/uploads/single', {
        method: 'POST',
        headers: {
          'CF-Connecting-IP': address,
          'X-App-Version': '2.4.0',
          'X-Odin-Meta': meta.replace(/\+/g, '-').replace(/\//g, '_'),
          'Content-Length': '100',
        },
        body: new Uint8Array(100),
      }),
      e,
    );
    const { id } = (await up.json()) as { id: string };
    const get = (range?: string) =>
      handlePayload(
        new Request(`https://odin.test/api/v3/files/${id}/payload`, {
          headers: { 'CF-Connecting-IP': address, ...(range ? { Range: range } : {}) },
        }),
        e,
        createExecutionContext(),
        id,
      ).then((r) => r.arrayBuffer());
    await get('bytes=0-49');
    await get('bytes=50-99'); // The second half of the same download.
    await init(address, 2 * GiB, e, {}, { 'X-App-Version': 'odin-cli/2.4.0' });
    const front = await worker.fetch(new Request('https://odin.test/'), e, {} as ExecutionContext);
    await front.arrayBuffer();

    expect(points.map((p) => p.blobs)).toEqual([
      ['upload', 'app', 'free', '0-10MB', '1', ''],
      ['download', 'browser', 'free', '0-10MB', '1', ''],
      ['refused', 'cli', 'free', '1GB+', '', 'too_large'],
      ['home', 'browser', '', '', '', ''],
    ]);
    const all = JSON.stringify(points);
    expect(all).not.toContain(address);
    expect(all).not.toContain(id);
  });

  it('puts a full free share in the free size range', () => {
    expect(sizeRange(ctLen(GiB))).toBe('100MB-1GB');
    expect(sizeRange(ctLen(GiB) + 5 * 1024 ** 2)).toBe('1GB+');
  });

  it('works end to end without the totals binding', async () => {
    expect((await SELF.fetch('https://odin.test/')).status).toBe(200);
  });
});

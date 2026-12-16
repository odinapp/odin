import { afterEach, describe, expect, it, vi } from 'vitest';
import { createExecutionContext, env, SELF, waitOnExecutionContext } from 'cloudflare:test';
import worker from '../index';
import { isBelowMin, parseVersion } from '../lib/version';
import type { Env } from '../types';

const BASE = 'https://odin.test';
let ipSeq = 0;
const freshIp = () => `10.9.${Math.floor(++ipSeq / 250)}.${ipSeq % 250}`;
const WEBHOOK = 'https://hooks.example/odin';

async function seedFile(id: string, record: Record<string, unknown> = {}) {
  await env.KV_METADATA.put(
    id,
    JSON.stringify({ status: 'complete', expiresAt: new Date(Date.now() + 3600_000).toISOString(), ...record }),
    { expirationTtl: 3600 },
  );
}

function post(body: unknown, ip = freshIp()) {
  return SELF.fetch(`${BASE}/api/v3/reports`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', 'CF-Connecting-IP': ip },
    body: typeof body === 'string' ? body : JSON.stringify(body),
  });
}

async function reportsFor(id: string) {
  const { keys } = await env.KV_METADATA.list({ prefix: `report:${id}:` });
  return Promise.all(keys.map(async k => ({ key: k.name, expiration: k.expiration, value: JSON.parse((await env.KV_METADATA.get(k.name))!) })));
}

// The webhook only fires from a worker run with a custom env, so call the handler directly.
async function postWithEnv(extra: Partial<Env>, id: string) {
  const ctx = createExecutionContext();
  const body = JSON.stringify({ id, reason: 'malware', details: 'secret details', contact: 'me@example.com', link: `${BASE}/d/${id}#KEY` });
  const req = new Request(`${BASE}/api/v3/reports`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', 'CF-Connecting-IP': freshIp(), 'Content-Length': String(body.length) },
    body,
  });
  const res = await worker.fetch(req, { ...env, ...extra } as Env, ctx);
  await waitOnExecutionContext(ctx);
  return res;
}

afterEach(() => vi.restoreAllMocks());

describe('POST /api/v3/reports', () => {
  it('caps stored reports per file, separately with and without the key', async () => {
    await seedFile('RPTCAP01');
    for (let i = 0; i < 7; i++) {
      expect((await post({ id: 'RPTCAP01', reason: 'other' })).status).toBe(202);
    }
    // Keyless reports are full, but a keyed report still gets in.
    expect((await post({ id: 'RPTCAP01', reason: 'csam', link: `${BASE}/d/RPTCAP01#K` })).status).toBe(202);
    const all = await reportsFor('RPTCAP01');
    expect(all.filter(r => r.key.startsWith('report:RPTCAP01:n:'))).toHaveLength(5);
    expect(all.filter(r => r.key.startsWith('report:RPTCAP01:k:'))).toHaveLength(1);
  });

  it('sends no webhook for a report dropped by the cap', async () => {
    await seedFile('RPTCAP02');
    const hook = vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response('ok'));
    for (let i = 0; i < 6; i++) expect((await postWithEnv({ REPORT_WEBHOOK_URL: WEBHOOK }, 'RPTCAP02')).status).toBe(202);
    expect(hook.mock.calls.filter(c => String(c[0]) === WEBHOOK)).toHaveLength(5);
  });

  it('stores the report under report:<id>:… with a 90-day expiry and no IP', async () => {
    await seedFile('RPT00001');
    const ip = '203.0.113.77';
    const res = await post({ id: 'RPT00001', reason: 'csam', details: 'bad', contact: 'a@b.c', link: 'https://x/d/RPT00001#K' }, ip);
    expect(res.status).toBe(202);
    expect(await res.json()).toEqual({ ok: true });
    const [r] = await reportsFor('RPT00001');
    expect(r.key).toMatch(/^report:RPT00001:[kn]:\d+-[0-9a-f]{8}$/);
    expect(r.value).toMatchObject({ id: 'RPT00001', reason: 'csam', details: 'bad', contact: 'a@b.c', link: 'https://x/d/RPT00001#K' });
    expect(Date.parse(r.value.at)).toBeGreaterThan(0);
    expect(JSON.stringify(r)).not.toContain(ip);
    const days = (r.expiration! - Date.now() / 1000) / 86400;
    expect(days).toBeGreaterThan(89.9);
    expect(days).toBeLessThanOrEqual(90);
  });

  it('accepts only id and reason', async () => {
    await seedFile('RPT00002');
    expect((await post({ id: 'RPT00002', reason: 'other' })).status).toBe(202);
    expect((await reportsFor('RPT00002'))[0].value.details).toBeNull();
  });

  it('400 on bad input', async () => {
    await seedFile('RPT00003');
    const ok = { id: 'RPT00003', reason: 'other' };
    for (const bad of [
      { ...ok, id: 'short' },
      { ...ok, id: 'rpt00003' },
      { ...ok, reason: 'spam' },
      { id: 'RPT00003' },
      { ...ok, details: 'x'.repeat(1001) },
      { ...ok, contact: 'x'.repeat(201) },
      { ...ok, link: 'x'.repeat(301) },
      { ...ok, details: 5 },
      '{not json',
      'null',
    ]) {
      const res = await post(bad);
      expect(res.status, JSON.stringify(bad)).toBe(400);
      expect(await res.json()).toHaveProperty('error');
    }
    const arr = await post('[]');
    expect(arr.status).toBe(400);
    expect(await arr.json()).toEqual({ error: 'invalid JSON' });
    expect(await reportsFor('RPT00003')).toEqual([]);
  });

  it('accepts the maximum field lengths', async () => {
    await seedFile('RPT00004');
    const res = await post({ id: 'RPT00004', reason: 'other', details: 'd'.repeat(1000), contact: 'c'.repeat(200), link: 'l'.repeat(300) });
    expect(res.status).toBe(202);
  });

  it('413 over 8 KB and 411 without Content-Length', async () => {
    const big = await post({ id: 'RPT00004', reason: 'other', details: 'x'.repeat(9000) });
    expect(big.status).toBe(413);
    const noLen = await worker.fetch(
      new Request(`${BASE}/api/v3/reports`, {
        method: 'POST',
        headers: { 'CF-Connecting-IP': freshIp() },
        body: new ReadableStream({ start: c => (c.enqueue(new TextEncoder().encode('{}')), c.close()) }),
        // @ts-expect-error duplex is needed for stream bodies
        duplex: 'half',
      }),
      env,
      createExecutionContext(),
    );
    expect(noLen.status).toBe(411);
  });

  it('413 when a streamed body exceeds 8 KB despite a small Content-Length', async () => {
    await seedFile('RPT00009');
    const payload = new TextEncoder().encode(JSON.stringify({ id: 'RPT00009', reason: 'other', extra: 'x'.repeat(9000) }));
    const res = await worker.fetch(
      new Request(`${BASE}/api/v3/reports`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'Content-Length': '10', 'CF-Connecting-IP': freshIp() },
        body: new ReadableStream({
          start(c) {
            c.enqueue(payload.subarray(0, 4096));
            c.enqueue(payload.subarray(4096));
            c.close();
          },
        }),
        // @ts-expect-error duplex is needed for stream bodies
        duplex: 'half',
      }),
      env,
      createExecutionContext(),
    );
    expect(res.status).toBe(413);
    expect(await reportsFor('RPT00009')).toEqual([]);
  });

  it('404 when the file is unknown, uploading, or expired', async () => {
    const res = await post({ id: 'NOPE0000', reason: 'illegal' });
    expect(res.status).toBe(404);
    expect(await reportsFor('NOPE0000')).toEqual([]);

    await seedFile('RPTUPL01', { status: 'uploading' });
    expect((await post({ id: 'RPTUPL01', reason: 'illegal' })).status).toBe(404);
    expect(await reportsFor('RPTUPL01')).toEqual([]);

    await seedFile('RPTEXP01', { expiresAt: new Date(Date.now() - 1000).toISOString() });
    expect((await post({ id: 'RPTEXP01', reason: 'illegal' })).status).toBe(404);
    expect(await reportsFor('RPTEXP01')).toEqual([]);
  });

  it('429 past 5 per minute per IP', async () => {
    await seedFile('RPT00005');
    const ip = freshIp();
    for (let i = 0; i < 5; i++) expect((await post({ id: 'RPT00005', reason: 'other' }, ip)).status).toBe(202);
    const res = await post({ id: 'RPT00005', reason: 'other' }, ip);
    expect(res.status).toBe(429);
    expect(res.headers.get('Retry-After')).toBe('60');
  });

  it('posts id, reason and country to the webhook, never link, contact or details', async () => {
    await seedFile('RPT00006');
    const spy = vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response('ok'));
    const res = await postWithEnv({ REPORT_WEBHOOK_URL: WEBHOOK }, 'RPT00006');
    expect(res.status).toBe(202);
    expect(spy).toHaveBeenCalledTimes(1);
    const [url, init] = spy.mock.calls[0] as [string, RequestInit];
    expect(url).toBe(WEBHOOK);
    const sent = JSON.parse(init.body as string);
    expect(sent.content).toBe(sent.text);
    expect(sent.content).toContain('RPT00006');
    expect(sent.content).toContain('malware');
    for (const secret of ['secret details', 'me@example.com', 'KEY', '/d/']) expect(init.body).not.toContain(secret);
  });

  it('does not call a webhook when REPORT_WEBHOOK_URL is unset or whitespace', async () => {
    await seedFile('RPT00007');
    const spy = vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response('ok'));
    expect((await postWithEnv({}, 'RPT00007')).status).toBe(202);
    expect((await postWithEnv({ REPORT_WEBHOOK_URL: '   \t\n ' }, 'RPT00007')).status).toBe(202);
    expect(spy).not.toHaveBeenCalled();
  });

  it('ignores webhook fetch and body.cancel failures', async () => {
    await seedFile('RPT00008');
    vi.spyOn(globalThis, 'fetch').mockRejectedValueOnce(new Error('down'));
    expect((await postWithEnv({ REPORT_WEBHOOK_URL: WEBHOOK }, 'RPT00008')).status).toBe(202);
    expect(await reportsFor('RPT00008')).toHaveLength(1);

    const cancel = vi.fn(() => Promise.reject(new Error('cancel failed')));
    const spy = vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce({ body: { cancel } } as unknown as Response);
    expect((await postWithEnv({ REPORT_WEBHOOK_URL: ` ${WEBHOOK} ` }, 'RPT00008')).status).toBe(202);
    expect(spy).toHaveBeenCalledWith(WEBHOOK, expect.any(Object));
    expect(cancel).toHaveBeenCalledTimes(1);
    expect(await reportsFor('RPT00008')).toHaveLength(2);
  });
});

describe('version gate', () => {
  it('parseVersion reads app versions and rejects the rest', () => {
    expect(parseVersion('2.0.1')).toEqual([2, 0, 1]);
    expect(parseVersion('2.0.1+9')).toEqual([2, 0, 1]);
    expect(parseVersion(' 2.0.0 ')).toEqual([2, 0, 0]);
    expect(parseVersion('2.0.1+build.42')).toEqual([2, 0, 1]);
    expect(parseVersion('2.0.1-rc.1')).toEqual([2, 0, 1]);
    expect(parseVersion('2.0.1-rc.1+9')).toEqual([2, 0, 1]);
    expect(parseVersion('0.0.0')).toBeNull();
    expect(parseVersion('0.0.0+1')).toBeNull();
    expect(parseVersion('999999999999999999999999.0.0')).toBeNull();
    expect(parseVersion('odin-cli/0.1.0')).toBeNull();
    expect(parseVersion('odin-cli-dev')).toBeNull();
    expect(parseVersion('')).toBeNull();
    expect(parseVersion(null)).toBeNull();
  });

  it('isBelowMin', () => {
    expect(isBelowMin('2.0.0', '2.0.1')).toBe(true);
    expect(isBelowMin(' 2.0.0 ', '2.0.1')).toBe(true);
    expect(isBelowMin('2.0.9', '2.0.10')).toBe(true);
    expect(isBelowMin('2.0.10', '2.0.9')).toBe(false);
    expect(isBelowMin('1.9.9+99', '2.0.0')).toBe(true);
    expect(isBelowMin('2.0.1', '2.0.1')).toBe(false);
    expect(isBelowMin('2.0.1+9', '2.0.1')).toBe(false);
    expect(isBelowMin('2.0.1+build.1', '2.0.1')).toBe(false);
    expect(isBelowMin('2.10.0', '2.9.0')).toBe(false);
    expect(isBelowMin('3.0.0', '2.9.9')).toBe(false);
    expect(isBelowMin('2.0.0-rc.1', '2.0.1')).toBe(true);
    expect(isBelowMin('2.0.1-rc.1', '2.0.1')).toBe(true);
    expect(isBelowMin('2.0.1', '2.0.1-rc.1')).toBe(false);
    expect(isBelowMin('2.0.1-alpha.2', '2.0.1-alpha.10')).toBe(true);
    expect(isBelowMin('2.0.1-alpha.10', '2.0.1-alpha.2')).toBe(false);
    expect(isBelowMin('2.0.1-1', '2.0.1-alpha')).toBe(true);
    expect(isBelowMin('2.0.1-alpha', '2.0.1-1')).toBe(false);
    expect(isBelowMin('2.0.1-alpha', '2.0.1-alpha.1')).toBe(true);
    expect(isBelowMin('2.0.1-alpha.1', '2.0.1-alpha')).toBe(false);
    expect(isBelowMin('2.0.2-beta.1', '2.0.1')).toBe(false);
    expect(isBelowMin('2.0.1-rc.1+9', '2.0.1')).toBe(true);
    expect(isBelowMin('0.0.0', '2.0.1')).toBe(false);
    expect(isBelowMin('999999999999999999999999.0.0', '2.0.1')).toBe(false);
    expect(isBelowMin('2.0.0', '999999999999999999999999.0.0')).toBe(false);
    expect(isBelowMin('odin-cli/0.1.0', '2.0.1')).toBe(false);
    expect(isBelowMin(null, '2.0.1')).toBe(false);
    expect(isBelowMin('1.0.0', undefined)).toBe(false);
    expect(isBelowMin('1.0.0', 'garbage')).toBe(false);
  });

  const initBody = JSON.stringify({ ctSize: 1000, expiryDays: 1, salt: 'A'.repeat(22), manifest: 'B'.repeat(8) });
  const init = (extra: Partial<Env>, version?: string) =>
    worker.fetch(
      new Request(`${BASE}/api/v3/uploads`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'Content-Length': String(initBody.length), 'CF-Connecting-IP': freshIp(), ...(version ? { 'X-App-Version': version } : {}) },
        body: initBody,
      }),
      { ...env, ...extra } as Env,
      createExecutionContext(),
    );

  it('POST /uploads is 426 below MIN_APP_VERSION, and 0.0.0, the CLI and a missing header pass', async () => {
    const res = await init({ MIN_APP_VERSION: '2.0.1' }, '2.0.0+8');
    expect(res.status).toBe(426);
    expect(await res.json()).toEqual({ error: 'update_required', minAppVersion: '2.0.1' });
    expect((await init({ MIN_APP_VERSION: '2.0.1' }, '2.0.1+9')).status).toBe(200);
    expect((await init({ MIN_APP_VERSION: '2.0.1' }, '0.0.0')).status).toBe(200);
    expect((await init({ MIN_APP_VERSION: '2.0.1' }, 'odin-cli/0.1.0')).status).toBe(200);
    expect((await init({ MIN_APP_VERSION: '2.0.1' })).status).toBe(200);
    expect((await init({}, '0.0.1')).status).toBe(200);
  });

  it('GET /config shows minAppVersion or null', async () => {
    const cfg = async (e: Partial<Env>) =>
      (await (await worker.fetch(new Request(`${BASE}/api/v3/config`), { ...env, ...e } as Env, createExecutionContext())).json()) as any;
    expect((await cfg({ MIN_APP_VERSION: '2.0.1' })).minAppVersion).toBe('2.0.1');
    expect((await cfg({ MIN_APP_VERSION: '2.0.1-rc.1' })).minAppVersion).toBe('2.0.1-rc.1');
    expect((await cfg({ MIN_APP_VERSION: '0.0.0' })).minAppVersion).toBeNull();
    expect((await cfg({})).minAppVersion).toBeNull();
    expect((await cfg({ MIN_APP_VERSION: 'nonsense' })).minAppVersion).toBeNull();
  });
});

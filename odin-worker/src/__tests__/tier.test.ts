import { afterEach, describe, expect, it, vi } from 'vitest';
import { env } from 'cloudflare:test';
import { resolveTier } from '../lib/tier';
import { handleInit } from '../handlers/uploads';
import { getShareRecord } from '../lib/share_store';
import { b64url, hex } from '../lib/code';
import { ctLen } from '../lib/v3';
import type { Env } from '../types';

const MONTH = 'entlMonth';
const WEEK = 'entlWeek';
const RC_ENV: Env = {
  ...env,
  REVENUECAT_SECRET_KEY: 'sk_test_key',
  REVENUECAT_PROJECT_ID: 'proj1',
  REVENUECAT_ENTITLEMENT_MONTH: MONTH,
  REVENUECAT_ENTITLEMENT_WEEK: WEEK,
};

let seq = 0;
const customer = () => `$RCAnonymousID:tier-test-${++seq}-${Date.now()}`;

function req(customerId: string | null, body: Record<string, unknown> = {}): Request {
  const json = JSON.stringify({
    ctSize: 100,
    expiryDays: 1,
    salt: b64url(new Uint8Array(16).fill(7)),
    manifest: b64url(new Uint8Array(64).fill(9)),
    ...body,
  });
  const headers: Record<string, string> = {
    'Content-Type': 'application/json',
    'Content-Length': String(json.length),
    'CF-Connecting-IP': `10.9.${Math.floor(seq / 250)}.${seq++ % 250}`,
  };
  if (customerId !== null) headers['X-Odin-Customer'] = customerId;
  return new Request('https://odin.test/api/v3/uploads', { method: 'POST', headers, body: json });
}

type Ent = { entitlement_id: string; expires_at: number | null };

function mockRc(respond: (url: string, init?: RequestInit) => Response | Promise<Response>) {
  return vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => respond(String(input), init));
}

function entitlements(...items: Ent[]) {
  return mockRc(() =>
    Response.json({
      object: 'list',
      items: items.map((i) => ({ object: 'customer.active_entitlement', ...i })),
      next_page: null,
      url: '/v2/projects/proj1/customers/x/active_entitlements',
    }),
  );
}

const inDays = (d: number) => Date.now() + d * 86_400_000;

/** A KV wrapper that records puts, so the TTL can be checked. */
function recordingEnv() {
  const puts: { key: string; value: string; ttl?: number }[] = [];
  const kv = {
    get: (k: string) => env.KV_METADATA.get(k),
    put: (k: string, v: string, o?: KVNamespacePutOptions) => {
      puts.push({ key: k, value: v, ttl: o?.expirationTtl });
      return env.KV_METADATA.put(k, v, o);
    },
  } as unknown as KVNamespace;
  return { e: { ...RC_ENV, KV_METADATA: kv }, puts };
}

async function sha256Hex(s: string) {
  return hex(new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(s))));
}

afterEach(() => vi.restoreAllMocks());

describe('resolveTier', () => {
  it('maps an active monthly entitlement to month and calls the v2 endpoint', async () => {
    const id = customer();
    const spy = entitlements({ entitlement_id: MONTH, expires_at: inDays(20) });
    expect(await resolveTier(req(id), RC_ENV)).toEqual({ tier: 'month', unavailable: false });
    const [url, init] = spy.mock.calls[0];
    expect(String(url)).toBe(
      `https://api.revenuecat.com/v2/projects/proj1/customers/${encodeURIComponent(id)}/active_entitlements?limit=100`,
    );
    expect(new Headers(init?.headers).get('Authorization')).toBe('Bearer sk_test_key');
  });

  it('maps an active weekly entitlement to week', async () => {
    entitlements({ entitlement_id: WEEK, expires_at: inDays(3) });
    expect(await resolveTier(req(customer()), RC_ENV)).toEqual({ tier: 'week', unavailable: false });
  });

  it('monthly wins when both are active, in either order', async () => {
    entitlements({ entitlement_id: WEEK, expires_at: inDays(3) }, { entitlement_id: MONTH, expires_at: inDays(20) });
    expect((await resolveTier(req(customer()), RC_ENV)).tier).toBe('month');
    vi.restoreAllMocks();
    entitlements({ entitlement_id: MONTH, expires_at: inDays(20) }, { entitlement_id: WEEK, expires_at: inDays(3) });
    expect((await resolveTier(req(customer()), RC_ENV)).tier).toBe('month');
  });

  it('ignores expired and unknown entitlements', async () => {
    entitlements(
      { entitlement_id: MONTH, expires_at: Date.now() - 1000 },
      { entitlement_id: 'entlOther', expires_at: null },
    );
    expect(await resolveTier(req(customer()), RC_ENV)).toEqual({ tier: 'free', unavailable: false });
    vi.restoreAllMocks();
    entitlements({ entitlement_id: MONTH, expires_at: Date.now() - 1000 }, { entitlement_id: WEEK, expires_at: inDays(1) });
    expect((await resolveTier(req(customer()), RC_ENV)).tier).toBe('week');
  });

  it('an unknown customer (404) is plainly free', async () => {
    mockRc(() => Response.json({ object: 'error', type: 'resource_missing' }, { status: 404 }));
    expect(await resolveTier(req(customer()), RC_ENV)).toEqual({ tier: 'free', unavailable: false });
  });

  it('a missing or malformed header is free without calling RevenueCat', async () => {
    const spy = entitlements({ entitlement_id: MONTH, expires_at: null });
    for (const bad of [null, '', 'has space', 'a/b', 'x'.repeat(101), 'tab\there', '.', '..']) {
      expect(await resolveTier(req(bad), RC_ENV)).toEqual({ tier: 'free', unavailable: false });
    }
    expect(spy).not.toHaveBeenCalled();
    expect((await resolveTier(req('x'.repeat(100)), RC_ENV)).tier).toBe('month');
  });

  it('no secret key configured is free without calling RevenueCat', async () => {
    const spy = entitlements({ entitlement_id: MONTH, expires_at: null });
    const { REVENUECAT_SECRET_KEY: _, ...noKey } = RC_ENV;
    expect(await resolveTier(req(customer()), noKey as Env)).toEqual({ tier: 'free', unavailable: false });
    expect(spy).not.toHaveBeenCalled();
  });

  it('a 500, a 429 or a network error is free and unavailable', async () => {
    for (const status of [500, 503, 429, 401]) {
      mockRc(() => new Response('nope', { status }));
      const logged = vi.spyOn(console, 'error').mockImplementation(() => {});
      const id = customer();
      expect(await resolveTier(req(id), RC_ENV)).toEqual({ tier: 'free', unavailable: true });
      // A bad key must show up in the logs, without the customer id.
      expect(logged).toHaveBeenCalledWith('revenuecat status', status);
      expect(JSON.stringify(logged.mock.calls)).not.toContain(id);
      vi.restoreAllMocks();
    }
    mockRc(() => Promise.reject(new TypeError('network down')));
    expect(await resolveTier(req(customer()), RC_ENV)).toEqual({ tier: 'free', unavailable: true });
  });

  it('gives up after 3 seconds', async () => {
    mockRc(
      (_url, init) =>
        new Promise((_, reject) => init?.signal?.addEventListener('abort', () => reject(init.signal!.reason))),
    );
    const started = Date.now();
    expect(await resolveTier(req(customer()), RC_ENV)).toEqual({ tier: 'free', unavailable: true });
    expect(Date.now() - started).toBeGreaterThanOrEqual(2900);
  }, 10_000);

  it('caches a paid result under the hashed id, then answers from KV', async () => {
    const id = customer();
    const { e, puts } = recordingEnv();
    const spy = entitlements({ entitlement_id: WEEK, expires_at: inDays(5) });
    expect((await resolveTier(req(id), e)).tier).toBe('week');
    expect(puts).toEqual([{ key: `rc:${await sha256Hex(id)}`, value: 'week', ttl: 300 }]);
    expect(puts[0].key).not.toContain(id);
    expect((await resolveTier(req(id), e)).tier).toBe('week');
    expect(spy).toHaveBeenCalledTimes(1);
  });

  it('never caches free, so a fresh purchase counts at once', async () => {
    const id = customer();
    const { e, puts } = recordingEnv();
    entitlements();
    expect((await resolveTier(req(id), e)).tier).toBe('free');
    vi.restoreAllMocks();
    entitlements({ entitlement_id: MONTH, expires_at: inDays(30) });
    expect((await resolveTier(req(id), e)).tier).toBe('month');
    expect(puts.map((p) => p.value)).toEqual(['month']);
  });

  it('clamps the cache TTL to the entitlement expiry and skips it under 60 s', async () => {
    const cases: [number | null, number | undefined][] = [
      [Date.now() + 120_500, 120],
      [null, 300],
      [Date.now() + 30_000, undefined],
    ];
    for (const [expiresAt, ttl] of cases) {
      const { e, puts } = recordingEnv();
      entitlements({ entitlement_id: MONTH, expires_at: expiresAt });
      expect((await resolveTier(req(customer()), e)).tier).toBe('month');
      expect(puts[0]?.ttl).toBe(ttl);
      vi.restoreAllMocks();
    }
  });

  it('schedules the KV cache write via ctx.waitUntil without blocking the return', async () => {
    const id = customer();
    let releasePut!: () => void;
    const putBlocker = new Promise<void>((resolve) => (releasePut = resolve));
    const puts: { key: string; value: string; ttl?: number }[] = [];
    const kv = {
      get: (k: string) => env.KV_METADATA.get(k),
      put: async (k: string, v: string, o?: KVNamespacePutOptions) => {
        await putBlocker;
        puts.push({ key: k, value: v, ttl: o?.expirationTtl });
        return env.KV_METADATA.put(k, v, o);
      },
    } as unknown as KVNamespace;
    const waited: Promise<unknown>[] = [];
    const ctx = { waitUntil: (p: Promise<unknown>) => void waited.push(p) };
    entitlements({ entitlement_id: MONTH, expires_at: inDays(20) });

    // Resolves immediately even though KV_METADATA.put is still blocked on putBlocker!
    const res = await resolveTier(req(id), { ...RC_ENV, KV_METADATA: kv }, () => true, ctx);
    expect(res).toEqual({ tier: 'month', unavailable: false });
    expect(waited).toHaveLength(1);
    expect(puts).toHaveLength(0);

    releasePut();
    await Promise.all(waited);
    expect(puts).toEqual([{ key: `rc:${await sha256Hex(id)}`, value: 'month', ttl: 300 }]);
  });
});

describe('handleInit with RevenueCat', () => {
  const FREE_MAX_CT = ctLen(1024 ** 3);

  it('a monthly customer may upload 5 GB for 30 days; the record keeps the tier, never the id', async () => {
    const id = customer();
    entitlements({ entitlement_id: MONTH, expires_at: inDays(20) });
    const res = await handleInit(req(id, { ctSize: ctLen(5 * 1024 ** 3), expiryDays: 30 }), RC_ENV);
    expect(res.status).toBe(200);
    const { id: fileId } = (await res.json()) as { id: string };
    const found = (await getShareRecord(env, fileId))!;
    expect(found.record.tier).toBe('month');
    expect(JSON.stringify(found.record)).not.toContain(id);
  });

  it('a weekly customer may not pick 30 days', async () => {
    entitlements({ entitlement_id: WEEK, expires_at: inDays(5) });
    expect((await handleInit(req(customer(), { expiryDays: 30 }), RC_ENV)).status).toBe(400);
  });

  it('an upgrade from weekly to monthly counts at once, past the cached week', async () => {
    const id = customer();
    entitlements({ entitlement_id: WEEK, expires_at: inDays(5) });
    expect((await handleInit(req(id, { expiryDays: 7 }), RC_ENV)).status).toBe(200);
    vi.restoreAllMocks();

    const spy = entitlements(
      { entitlement_id: WEEK, expires_at: inDays(5) },
      { entitlement_id: MONTH, expires_at: inDays(30) },
    );
    // A request the cached week covers still answers from KV.
    expect((await handleInit(req(id, { expiryDays: 7 }), RC_ENV)).status).toBe(200);
    expect(spy).not.toHaveBeenCalled();
    const res = await handleInit(req(id, { expiryDays: 30 }), RC_ENV);
    expect(res.status).toBe(200);
    expect(spy).toHaveBeenCalledTimes(1);
    const { id: fileId } = (await res.json()) as { id: string };
    expect((await getShareRecord(env, fileId))!.record.tier).toBe('month');
    // The cache now holds month.
    expect((await handleInit(req(id, { expiryDays: 30 }), RC_ENV)).status).toBe(200);
    expect(spy).toHaveBeenCalledTimes(1);
  });

  for (const [name, fail] of [
    ['a RevenueCat 500', () => mockRc(() => new Response('', { status: 500 }))],
    ['a network error', () => mockRc(() => Promise.reject(new TypeError('down')))],
  ] as const) {
    it(`${name}: 503 billing_unavailable only when the request needs a paid tier`, async () => {
      fail();
      const tooBig = await handleInit(req(customer(), { ctSize: FREE_MAX_CT + 1 }), RC_ENV);
      expect(tooBig.status).toBe(503);
      expect(tooBig.headers.get('Retry-After')).toBe('30');
      expect(await tooBig.json()).toEqual({ error: 'billing_unavailable' });
      expect((await handleInit(req(customer(), { expiryDays: 7 }), RC_ENV)).status).toBe(503);

      const ok = await handleInit(req(customer(), { ctSize: FREE_MAX_CT }), RC_ENV);
      expect(ok.status).toBe(200);
      const { id } = (await ok.json()) as { id: string };
      expect((await getShareRecord(env, id))!.record.tier).toBe('free');
    });
  }

  it('a free customer over the free limit still gets 413, not 503', async () => {
    entitlements();
    expect((await handleInit(req(customer(), { ctSize: FREE_MAX_CT + 1 }), RC_ENV)).status).toBe(413);
  });
});

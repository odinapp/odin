import type { Env } from '../types';
import { hex } from './code';
import { bytesVar } from './quota';

const GiB = 1024 ** 3;

export const TIERS = {
  free: { maxBytes: GiB, expiryDays: [1] },
  week: { maxBytes: 5 * GiB, expiryDays: [1, 7] },
  month: { maxBytes: 5 * GiB, expiryDays: [1, 7, 30] },
} as const;

export type TierName = keyof typeof TIERS;
export type Tier = { readonly maxBytes: number; readonly expiryDays: readonly number[] };

/** The tiers in force. `FREE_MAX_BYTES` moves the free limit, never above what paying customers get. */
export function tiersFor(env: Env): Record<TierName, Tier> {
  const maxBytes = Math.min(bytesVar(env.FREE_MAX_BYTES, TIERS.free.maxBytes), TIERS.week.maxBytes);
  return { ...TIERS, free: { ...TIERS.free, maxBytes } };
}

/** `unavailable`: RevenueCat could not be asked, so a paying customer may be shown as free. */
export type TierResolution = { tier: TierName; unavailable: boolean };

const FREE: TierResolution = { tier: 'free', unavailable: false };
const UNAVAILABLE: TierResolution = { tier: 'free', unavailable: true };

/**
 * RevenueCat app user id: 1 to 100 printable ASCII characters, no whitespace and no `/`. Not `.` or
 * `..`: encodeURIComponent keeps dots, and those two would change the request path.
 */
const CUSTOMER_ID = /^(?!\.{1,2}$)[\x21-\x2e\x30-\x7e]{1,100}$/;
const TIMEOUT_MS = 3000;
const MAX_CACHE_S = 300;
const MIN_KV_TTL_S = 60;

async function cacheKey(customerId: string): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(customerId));
  return `rc:${hex(new Uint8Array(digest))}`;
}

/**
 * The tier of the RevenueCat customer in `X-Odin-Customer`. No header, a bad header or no
 * REVENUECAT_SECRET_KEY: free. Only paid results are cached, so a fresh purchase counts at once.
 * A cached tier that is not `enough` for the request is asked again, so an upgrade from weekly to
 * monthly counts at once too.
 * The raw customer id is never logged or stored; the cache key is its SHA-256.
 */
export async function resolveTier(
  req: Request,
  env: Env,
  enough: (tier: TierName) => boolean = () => true,
  ctx?: Pick<ExecutionContext, 'waitUntil'>,
): Promise<TierResolution> {
  const customerId = req.headers.get('X-Odin-Customer');
  const key = env.REVENUECAT_SECRET_KEY;
  const project = env.REVENUECAT_PROJECT_ID;
  if (!customerId || !CUSTOMER_ID.test(customerId) || !key || !project) return FREE;

  const kvKey = await cacheKey(customerId);
  const cached = await env.KV_METADATA.get(kvKey).catch(() => null);
  if ((cached === 'week' || cached === 'month') && enough(cached)) return { tier: cached, unavailable: false };

  // REST API v2, "Get a list of the customer's active entitlements" (permission
  // customer_information:customers:read). Items are {object, entitlement_id, expires_at}, with
  // expires_at in ms since epoch or null; 404 is an unknown customer.
  // https://www.revenuecat.com/docs/api-v2/customer/resources
  // ponytail: one page of 100; the project has two entitlements, so next_page never matters.
  const url =
    `https://api.revenuecat.com/v2/projects/${encodeURIComponent(project)}` +
    `/customers/${encodeURIComponent(customerId)}/active_entitlements?limit=100`;
  let items: unknown;
  try {
    const res = await fetch(url, {
      headers: { Authorization: `Bearer ${key}`, Accept: 'application/json' },
      signal: AbortSignal.timeout(TIMEOUT_MS),
    });
    if (res.status === 404) return FREE;
    // 5xx and 429, and also 401/403 (a bad key): never silently downgrade a paying customer.
    if (!res.ok) {
      console.error('revenuecat status', res.status);
      return UNAVAILABLE;
    }
    items = ((await res.json()) as { items?: unknown }).items;
  } catch {
    return UNAVAILABLE;
  }
  if (!Array.isArray(items)) return UNAVAILABLE;

  const now = Date.now();
  let best: { tier: TierName; expiresAt: number | null } | null = null;
  for (const item of items as { entitlement_id?: unknown; expires_at?: unknown }[]) {
    const expiresAt = typeof item?.expires_at === 'number' ? item.expires_at : null;
    if (expiresAt !== null && expiresAt <= now) continue;
    const tier =
      item?.entitlement_id === env.REVENUECAT_ENTITLEMENT_MONTH
        ? 'month'
        : item?.entitlement_id === env.REVENUECAT_ENTITLEMENT_WEEK
          ? 'week'
          : null;
    if (tier && (!best || (best.tier === 'week' && tier === 'month'))) best = { tier, expiresAt };
  }
  if (!best) return FREE;

  const ttl = best.expiresAt === null ? MAX_CACHE_S : Math.min(MAX_CACHE_S, Math.floor((best.expiresAt - now) / 1000));
  if (ttl >= MIN_KV_TTL_S) {
    const write = env.KV_METADATA.put(kvKey, best.tier, { expirationTtl: ttl }).catch(() => {});
    if (ctx) ctx.waitUntil(write);
    else await write;
  }
  return { tier: best.tier, unavailable: false };
}

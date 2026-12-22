import { DurableObject } from 'cloudflare:workers';
import type { Env } from '../types';
import { hex } from './code';
import { clientKey } from './ratelimit';
import { jsonError } from './response';
import { ctLen } from './v3';

const GiB = 1024 ** 3;
const DAY_MS = 86_400_000;

/** Free bytes one network may start uploading per UTC day. `FREE_DAILY_BYTES` overrides it. */
const DEFAULT_FREE_DAILY_BYTES = 10 * GiB;

/** A whole, non-negative number from a wrangler var. Unset or malformed: [fallback]. */
export function bytesVar(raw: string | undefined, fallback: number): number {
  const s = raw?.trim() ?? '';
  const n = Number(s);
  return /^\d+$/.test(s) && Number.isSafeInteger(n) ? n : fallback;
}

/**
 * One counter per network per UTC day. A Durable Object, not KV: KV is eventually consistent and takes one
 * write a second per key, so uploads started together would all read the same old total.
 */
export class FreeQuota extends DurableObject<Env> {
  /** Adds [bytes] when the total stays within [limit]. False, and nothing added, when it would not. */
  async take(bytes: number, limit: number): Promise<boolean> {
    const used = (await this.ctx.storage.get<number>('used')) ?? 0;
    if (used + bytes > limit) return false;
    // Outlives its day by an hour at most a day later, then nothing is left.
    if (used === 0) await this.ctx.storage.setAlarm(Date.now() + DAY_MS + 3_600_000);
    await this.ctx.storage.put('used', used + bytes);
    return true;
  }

  async alarm(): Promise<void> {
    await this.ctx.storage.deleteAll();
  }
}

/** The counter's name: an HMAC of the network and the day, so it can't be turned back into an address. */
async function quotaName(req: Request, env: Env, day: string): Promise<string> {
  const enc = new TextEncoder();
  const key = await crypto.subtle.importKey(
    'raw',
    enc.encode(env.UPLOAD_TOKEN_KEY),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const mac = await crypto.subtle.sign('HMAC', key, enc.encode(`free-quota|${day}|${clientKey(req)}`));
  return hex(new Uint8Array(mac));
}

/**
 * Counts a free upload of [ctSize] against the network's daily allowance. Null: go ahead. Otherwise 429
 * `daily_limit`, with Retry-After at the next UTC midnight.
 */
export async function takeFreeQuota(req: Request, env: Env, ctSize: number, now = Date.now()): Promise<Response | null> {
  if (!env.FREE_QUOTA) return null;
  const day = new Date(now).toISOString().slice(0, 10);
  const limit = ctLen(bytesVar(env.FREE_DAILY_BYTES, DEFAULT_FREE_DAILY_BYTES));
  try {
    const name = await quotaName(req, env, day);
    if (await env.FREE_QUOTA.get(env.FREE_QUOTA.idFromName(name)).take(ctSize, limit)) return null;
  } catch (e) {
    // A broken counter must not stop everyone from sending; RL_INIT still applies.
    console.error('free quota', e);
    return null;
  }
  const res = jsonError(429, 'daily_limit');
  res.headers.set('Retry-After', String(Math.max(1, Math.ceil((DAY_MS - (now % DAY_MS)) / 1000))));
  return res;
}

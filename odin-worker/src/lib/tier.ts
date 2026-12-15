import type { Env } from '../types';

const MiB = 1024 * 1024;
const GiB = 1024 * MiB;

export const TIERS = {
  free: { maxBytes: 100 * MiB, expiryDays: [1] },
  week: { maxBytes: 5 * GiB, expiryDays: [1, 7] },
  month: { maxBytes: 5 * GiB, expiryDays: [1, 7, 30] },
} as const;

export type TierName = keyof typeof TIERS;

export async function resolveTier(_req: Request, _env: Env): Promise<TierName> {
  return 'free';
}

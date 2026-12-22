import type { Env } from '../types';

export type MetricEvent = 'upload' | 'download' | 'refused' | 'error' | 'home';

const MiB = 1024 ** 2;

export function sizeRange(bytes: number): string {
  if (bytes <= 10 * MiB) return '0-10MB';
  if (bytes <= 101 * MiB) return '10-100MB';
  if (bytes <= 1025 * MiB) return '100MB-1GB';
  return '1GB+';
}

/** 'app', 'cli' or 'browser', from X-App-Version. */
function clientOf(req: Request): string {
  const v = req.headers.get('X-App-Version');
  return !v ? 'browser' : v.startsWith('odin-cli') ? 'cli' : 'app';
}

/**
 * Adds one to a total (Workers Analytics Engine). Totals only: never an address, file id, customer id,
 * country or exact size, because the privacy policy promises that.
 */
export function count(
  req: Request,
  env: Env,
  event: MetricEvent,
  { size, tier = '', expiryDays, detail = '' }: { size?: number; tier?: string; expiryDays?: number; detail?: string } = {},
): void {
  try {
    env.METRICS?.writeDataPoint({
      indexes: [event],
      blobs: [event, clientOf(req), tier, size === undefined ? '' : sizeRange(size), String(expiryDays ?? ''), detail],
      doubles: [1],
    });
  } catch (e) {
    console.error('metrics', e);
  }
}

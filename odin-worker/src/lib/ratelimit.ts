import type { Env } from '../types';
import { jsonError } from './response';

export function clientKey(req: Request): string {
  const ip = req.headers.get('CF-Connecting-IP') ?? '';
  if (ip.includes('.')) return ip.slice(ip.lastIndexOf(':') + 1);
  if (!ip.includes(':')) return ip;
  const [head, tail] = ip.split('::');
  const h = head ? head.split(':') : [];
  const t = tail ? tail.split(':') : [];
  const groups = tail === undefined ? h : [...h, ...Array(Math.max(0, 8 - h.length - t.length)).fill('0'), ...t];
  return `${groups.slice(0, 4).map(g => parseInt(g || '0', 16).toString(16)).join(':')}::/64`;
}

export async function rateLimited(limiter: RateLimit, req: Request, scope = ''): Promise<Response | null> {
  const { success } = await limiter.limit({ key: scope + clientKey(req) });
  if (success) return null;
  const res = jsonError(429, 'too many requests');
  res.headers.set('Retry-After', '60');
  return res;
}

/**
 * For the requests that follow opening a link. One download is up to 8 range requests, so counting them against
 * RL_READ stopped a group on one network after about 12 people. The scope keeps downloads and uploads apart.
 */
export function downloadLimited(env: Env, req: Request): Promise<Response | null> {
  return env.RL_PART ? rateLimited(env.RL_PART, req, 'download|') : rateLimited(env.RL_READ, req);
}

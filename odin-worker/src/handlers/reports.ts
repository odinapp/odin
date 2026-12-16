import type { Env } from '../types';
import { rateLimited } from '../lib/ratelimit';
import { jsonError } from '../lib/response';

export const REPORT_REASONS = ['illegal', 'csam', 'malware', 'copyright', 'harassment', 'other'] as const;
const MAX_BODY = 8 * 1024;
const TTL_S = 90 * 86400;
const ID = /^[0-9A-Z]{8}$/;

function optString(v: unknown, max: number): string | null | undefined {
  if (v === undefined || v === null || v === '') return null;
  if (typeof v !== 'string' || v.length > max) return undefined;
  return v;
}

export async function handleReport(req: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
  const limited = await rateLimited(env.RL_INIT, req);
  if (limited) return limited;

  const cl = req.headers.get('Content-Length');
  if (cl === null) return jsonError(411, 'Content-Length required');
  if (!/^\d+$/.test(cl) || Number(cl) > MAX_BODY) return jsonError(413, 'request body too large');

  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return jsonError(400, 'invalid JSON');
  }
  if (!body || typeof body !== 'object') return jsonError(400, 'invalid JSON');

  const { id, reason } = body;
  if (typeof id !== 'string' || !ID.test(id)) return jsonError(400, 'invalid id');
  if (typeof reason !== 'string' || !(REPORT_REASONS as readonly string[]).includes(reason)) {
    return jsonError(400, 'invalid reason');
  }
  const details = optString(body.details, 1000);
  if (details === undefined) return jsonError(400, 'invalid details');
  const contact = optString(body.contact, 200);
  if (contact === undefined) return jsonError(400, 'invalid contact');
  const link = optString(body.link, 300);
  if (link === undefined) return jsonError(400, 'invalid link');

  if (!(await env.KV_METADATA.get(id))) return jsonError(404, 'not found');

  const at = new Date().toISOString();
  const country = (req as Request & { cf?: { country?: string } }).cf?.country;
  const rand = crypto.randomUUID().slice(0, 8);
  // Never the IP: only what the reporter typed plus the country.
  await env.KV_METADATA.put(
    `report:${id}:${Date.now()}-${rand}`,
    JSON.stringify({ id, reason, details, contact, link, at, country }),
    { expirationTtl: TTL_S },
  );

  if (env.REPORT_WEBHOOK_URL) {
    const text = `Odin abuse report: file ${id}, reason ${reason}, country ${country ?? 'unknown'}`;
    ctx.waitUntil(
      fetch(env.REPORT_WEBHOOK_URL, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ content: text, text }),
      }).then(
        r => r.body?.cancel(),
        () => {},
      ),
    );
  }
  return Response.json({ ok: true }, { status: 202, headers: { 'Cache-Control': 'no-store' } });
}

import type { Env, FileRecord } from '../types';
import { rateLimited } from '../lib/ratelimit';
import { jsonError } from '../lib/response';

export const REPORT_REASONS = ['illegal', 'csam', 'malware', 'copyright', 'harassment', 'other'] as const;
const MAX_BODY = 8 * 1024;
const TTL_S = 90 * 86400;
/** Stored reports per file, counted separately for keyed and keyless reports. */
export const REPORTS_PER_KIND = 5;
const ID = /^[0-9A-Z]{8}([0-9A-Z]{8})?$/;

function optString(v: unknown, max: number): string | null | undefined {
  if (v === undefined || v === null || v === '') return null;
  if (typeof v !== 'string' || v.length > max) return undefined;
  return v;
}

async function readBoundedText(req: Request, max: number): Promise<string | null> {
  if (!req.body) return '';
  const reader = req.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > max) {
        await reader.cancel().catch(() => {});
        return null;
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  const out = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    out.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return new TextDecoder().decode(out);
}

export async function handleReport(req: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
  const limited = await rateLimited(env.RL_INIT, req);
  if (limited) return limited;

  const cl = req.headers.get('Content-Length');
  if (cl === null) return jsonError(411, 'Content-Length required');
  if (!/^\d+$/.test(cl) || Number(cl) > MAX_BODY) return jsonError(413, 'request body too large');

  let raw: string | null;
  try {
    raw = await readBoundedText(req, MAX_BODY);
  } catch {
    return jsonError(400, 'invalid JSON');
  }
  if (raw === null) return jsonError(413, 'request body too large');

  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return jsonError(400, 'invalid JSON');
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return jsonError(400, 'invalid JSON');
  const body = parsed as Record<string, unknown>;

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

  const rec = await env.KV_METADATA.get<FileRecord>(id, 'json');
  if (!rec || rec.status !== 'complete' || !(Date.parse(rec.expiresAt ?? '') > Date.now())) {
    return jsonError(404, 'not found');
  }

  // Per-file cap, separate for reports with and without the key, so an uploader who floods their own
  // file with keyless reports can't crowd out a keyed one. Past the cap: 202, nothing stored, no webhook.
  const kind = link ? 'k' : 'n';
  const prefix = `report:${id}:${kind}:`;
  const { keys } = await env.KV_METADATA.list({ prefix, limit: REPORTS_PER_KIND });
  if (keys.length >= REPORTS_PER_KIND) {
    return Response.json({ ok: true }, { status: 202, headers: { 'Cache-Control': 'no-store' } });
  }

  const at = new Date().toISOString();
  const country = (req as Request & { cf?: { country?: string } }).cf?.country;
  const rand = crypto.randomUUID().slice(0, 8);
  // Never the IP: only what the reporter typed plus the country.
  await env.KV_METADATA.put(
    `${prefix}${Date.now()}-${rand}`,
    JSON.stringify({ id, reason, details, contact, link, at, country }),
    { expirationTtl: TTL_S },
  );

  const webhook = env.REPORT_WEBHOOK_URL?.trim();
  if (webhook) {
    const text = `Odin abuse report: file ${id}, reason ${reason}, country ${country ?? 'unknown'}`;
    ctx.waitUntil(
      fetch(webhook, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ content: text, text }),
      })
        .then(r => r.body?.cancel())
        .catch(() => {}),
    );
  }
  return Response.json({ ok: true }, { status: 202, headers: { 'Cache-Control': 'no-store' } });
}

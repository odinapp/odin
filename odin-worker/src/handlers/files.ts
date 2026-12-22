import type { Env, FileRecord } from '../types';
import { rateLimited } from '../lib/ratelimit';
import { count } from '../lib/metrics';
import { jsonError } from '../lib/response';

async function completeRecord(env: Env, id: string): Promise<FileRecord | null> {
  const rec = await env.KV_METADATA.get<FileRecord>(id, 'json');
  if (!rec || rec.status !== 'complete' || !(Date.parse(rec.expiresAt ?? '') > Date.now())) return null;
  return rec;
}

export async function handleInfo(req: Request, env: Env, id: string): Promise<Response> {
  const limited = await rateLimited(env.RL_READ, req);
  if (limited) return limited;
  const rec = await completeRecord(env, id);
  if (!rec) return jsonError(404, 'not found');
  return Response.json(
    { v: 3, salt: rec.salt, manifest: rec.manifest, ctSize: rec.ctSize, expiresAt: rec.expiresAt },
    { headers: { 'Cache-Control': 'no-store' } },
  );
}

type Range = { offset: number; length: number } | 'unsatisfiable' | null;

export function parseRange(header: string | null, size: number): Range {
  const m = header && /^bytes=(\d*)-(\d*)$/i.exec(header.trim());
  if (!m || (m[1] === '' && m[2] === '')) return null;
  if (m[1] === '') {
    const n = Number(m[2]);
    if (n === 0) return 'unsatisfiable';
    const offset = Math.max(0, size - n);
    return { offset, length: size - offset };
  }
  const start = Number(m[1]);
  const end = m[2] === '' ? size - 1 : Math.min(Number(m[2]), size - 1);
  if (m[2] !== '' && Number(m[2]) < start) return null;
  if (start >= size) return 'unsatisfiable';
  return { offset: start, length: end - start + 1 };
}

export async function handlePayload(req: Request, env: Env, id: string): Promise<Response> {
  const limited = await rateLimited(env.RL_READ, req);
  if (limited) return limited;
  const rec = await completeRecord(env, id);
  if (!rec) return jsonError(404, 'not found');

  const headers = new Headers({
    'Content-Type': 'application/octet-stream',
    'Accept-Ranges': 'bytes',
    'Cache-Control': 'no-store',
    // The uploader picks these bytes. Without nosniff a classic <script src> would run them on this origin.
    'X-Content-Type-Options': 'nosniff',
  });
  const range = parseRange(req.headers.get('Range'), rec.ctSize);
  if (range === 'unsatisfiable') {
    headers.set('Content-Range', `bytes */${rec.ctSize}`);
    return new Response(null, { status: 416, headers });
  }

  const obj = await env.R2_BUCKET.get(rec.r2Key, range ? { range } : {});
  if (!obj) return jsonError(404, 'not found');
  // Parallel downloads ask for many ranges; only the one with the first byte counts.
  if (req.method === 'GET' && (!range || range.offset === 0)) {
    count(req, env, 'download', { size: rec.ctSize, tier: rec.tier, expiryDays: rec.expiryDays });
  }
  if (!range) {
    headers.set('Content-Length', String(rec.ctSize));
    return new Response(obj.body, { status: 200, headers });
  }
  headers.set('Content-Length', String(range.length));
  headers.set('Content-Range', `bytes ${range.offset}-${range.offset + range.length - 1}/${rec.ctSize}`);
  return new Response(obj.body, { status: 206, headers });
}

import type { Env } from '../types';
import { jsonError } from '../lib/response';
import { shareDO } from '../lib/share_do';
import { shareState } from '../lib/share_state';
import { getShareRecord } from '../lib/share_store';

function bearer(req: Request): string {
  const h = req.headers.get('Authorization') ?? '';
  return h.startsWith('Bearer ') ? h.slice(7).trim() : '';
}

function authorized(req: Request, env: Env): boolean {
  const expected = env.ADMIN_TAKEDOWN_KEY?.trim();
  if (!expected) return false;
  const given = bearer(req);
  const a = new TextEncoder().encode(given);
  const b = new TextEncoder().encode(expected);
  return a.byteLength === b.byteLength && crypto.subtle.timingSafeEqual(a, b);
}

function r2ErrorCode(err: unknown): number | null {
  if (typeof err === 'object' && err !== null) {
    const code = (err as { code?: unknown }).code;
    if (typeof code === 'number' && Number.isInteger(code)) return code;
  }
  const msg = err instanceof Error ? err.message : typeof err === 'string' ? err : '';
  const m = /\((\d+)\)\s*$/.exec(msg);
  return m ? Number(m[1]) : null;
}

/**
 * Authenticated abuse takedown for ShareDO and legacy KV records.
 * Disabled (404) unless `ADMIN_TAKEDOWN_KEY` secret is configured.
 */
export async function handleAdminTakedown(req: Request, env: Env, id: string): Promise<Response> {
  if (!env.ADMIN_TAKEDOWN_KEY?.trim()) return jsonError(404, 'not found');
  if (!authorized(req, env)) return jsonError(403, 'forbidden');

  const found = await getShareRecord(env, id);
  if (!found) return jsonError(404, 'not found');
  const { record: rec, source } = found;

  if (req.method === 'GET') {
    return Response.json(
      { id, source, status: rec.status, r2Key: rec.r2Key, uploadId: rec.uploadId },
      { headers: { 'Cache-Control': 'no-store' } },
    );
  }

  if (source === 'do') {
    const removing = await shareDO(env, id)!.markDeleting(rec.r2Key);
    if (!removing) return jsonError(404, 'not found');
    try {
      if (removing.v !== 4 && removing.status === 'uploading' && removing.uploadId) {
        try {
          await env.R2_BUCKET.resumeMultipartUpload(removing.r2Key, removing.uploadId).abort();
        } catch (err) {
          if (r2ErrorCode(err) !== 10024) throw err;
        }
      }
      await env.R2_BUCKET.delete(removing.r2Key);
      if (removing.r2PartKeys && removing.r2PartKeys.length > 0) {
        for (let i = 0; i < removing.r2PartKeys.length; i += 1000) {
          await env.R2_BUCKET.delete(removing.r2PartKeys.slice(i, i + 1000));
        }
      }
    } catch (err) {
      console.error('admin takedown r2 delete failed, alarm will retry', err);
      const res = jsonError(503, 'takedown cleanup failed, try again');
      res.headers.set('Retry-After', '2');
      return res;
    }
    await shareDO(env, id)!.deleteRecord(removing.r2Key);
  } else {
    if (rec.status === 'uploading' && rec.uploadId) {
      await env.R2_BUCKET.resumeMultipartUpload(rec.r2Key, rec.uploadId).abort().catch(() => {});
    }
    await env.R2_BUCKET.delete(rec.r2Key);
    await Promise.all([
      env.KV_METADATA.delete(id),
      shareState(env, rec)?.forget().catch(() => {}),
    ]);
  }
  return Response.json({ ok: true, id, source, r2Key: rec.r2Key }, { headers: { 'Cache-Control': 'no-store' } });
}

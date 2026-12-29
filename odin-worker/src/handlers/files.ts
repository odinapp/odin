import type { Env, FileRecord } from '../types';
import { downloadLimited, rateLimited } from '../lib/ratelimit';
import { shareState, type ShareState } from '../lib/share_state';
import { count } from '../lib/metrics';
import { jsonError } from '../lib/response';

async function completeRecord(env: Env, id: string): Promise<FileRecord | null> {
  const rec = await env.KV_METADATA.get<FileRecord>(id, 'json');
  if (!rec || rec.status !== 'complete' || !(Date.parse(rec.expiresAt ?? '') > Date.now())) return null;
  return rec;
}

const TOKEN = /^[A-Za-z0-9_-]{16,64}$/;
/** Longer than a stream needs to report often, shorter than CLAIM_IDLE_MS. */
const REPORT_MS = 30_000;

/** The downloader of a one-download link: a random value the client made. '' for clients that don't send one. */
function downloadToken(req: Request): string {
  const token = req.headers.get('X-Odin-Download') ?? '';
  return TOKEN.test(token) ? token : '';
}

export async function handleInfo(req: Request, env: Env, ctx: ExecutionContext, id: string): Promise<Response> {
  const limited = await rateLimited(env.RL_READ, req);
  if (limited) return limited;
  const rec = await completeRecord(env, id);
  if (!rec) return jsonError(404, 'not found');
  const opened = shareState(env, rec)?.open(downloadToken(req), Date.parse(rec.expiresAt!), Date.now());
  if (rec.once) {
    if (!opened) return jsonError(503, 'one-download links are not available');
    if (!(await opened)) return jsonError(404, 'used');
  } else if (opened) {
    ctx.waitUntil(opened.catch((e) => console.error('share state', e)));
  }
  return Response.json(
    {
      v: 3,
      salt: rec.salt,
      manifest: rec.manifest,
      ctSize: rec.ctSize,
      expiresAt: rec.expiresAt,
      ...(rec.once && { once: true }),
    },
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

/** The client saved every byte. It says so itself: the server can't tell a finished download from a lost tail. */
export async function handleReceived(req: Request, env: Env, ctx: ExecutionContext, id: string): Promise<Response> {
  const limited = await downloadLimited(env, req);
  if (limited) return limited;
  const rec = await completeRecord(env, id);
  if (!rec) return jsonError(404, 'not found');
  const state = shareState(env, rec);
  const expiresAt = Date.parse(rec.expiresAt!);
  if (!rec.once) {
    await state?.received(expiresAt);
  } else if (await state?.receivedOnce(downloadToken(req), expiresAt)) {
    // Nobody can ask for these bytes again. The bucket's lifecycle rule catches a failed delete.
    ctx.waitUntil(env.R2_BUCKET.delete(rec.r2Key).catch((e) => console.error('one-download delete', e)));
  }
  return new Response(null, { status: 204 });
}

/** Passes [body] on and tells [state] which bytes went out, while they go and when the stream ends or breaks. */
function reportServed(
  body: ReadableStream,
  ctx: ExecutionContext,
  length: number,
  report: (sent: number) => Promise<void>,
): ReadableStream {
  let sent = 0;
  const counter = new TransformStream<Uint8Array, Uint8Array>({
    transform(chunk, controller) {
      sent += chunk.byteLength;
      controller.enqueue(chunk);
    },
  });
  const out = new FixedLengthStream(length);
  let open = true;
  const ended = body
    .pipeThrough(counter)
    .pipeTo(out.writable)
    .catch(() => {})
    .then(() => void (open = false));
  ctx.waitUntil(
    (async () => {
      let reported = 0;
      while (open) {
        await Promise.race([ended, scheduler.wait(REPORT_MS)]);
        // A stalled stream reports nothing, so its claim goes quiet and someone else can take over.
        if (sent === reported) continue;
        reported = sent;
        await report(sent).catch((e) => console.error('share state', e));
      }
    })(),
  );
  return out.readable;
}

export async function handlePayload(req: Request, env: Env, ctx: ExecutionContext, id: string): Promise<Response> {
  const limited = await downloadLimited(env, req);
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

  const token = downloadToken(req);
  const expiresAt = Date.parse(rec.expiresAt!);
  let state: DurableObjectStub<ShareState> | null = null;
  if (rec.once) {
    state = shareState(env, rec);
    if (!state) return jsonError(503, 'one-download links are not available');
    const claim = await state.claim(token, expiresAt, Date.now());
    if (!claim.ok) {
      if (claim.reason === 'used') return jsonError(404, 'used');
      const res = jsonError(429, 'in_use');
      res.headers.set('Retry-After', String(Math.ceil(claim.waitMs / 1000)));
      return res;
    }
  }

  const obj = await env.R2_BUCKET.get(rec.r2Key, range ? { range } : {});
  if (!obj) return jsonError(404, 'not found');
  const from = range?.offset ?? 0;
  const length = range?.length ?? rec.ctSize;
  const body = state
    ? reportServed(obj.body, ctx, length, (sent) =>
        state.served(token, [from, from + sent], rec.ctSize, expiresAt, Date.now()),
      )
    : obj.body;
  // Parallel downloads ask for many ranges; only the one with the first byte counts.
  if (req.method === 'GET' && (!range || range.offset === 0)) {
    count(req, env, 'download', { size: rec.ctSize, tier: rec.tier, expiryDays: rec.expiryDays });
  }
  if (!range) {
    headers.set('Content-Length', String(rec.ctSize));
    return new Response(body, { status: 200, headers });
  }
  headers.set('Content-Length', String(range.length));
  headers.set('Content-Range', `bytes ${range.offset}-${range.offset + range.length - 1}/${rec.ctSize}`);
  return new Response(body, { status: 206, headers });
}

import type { Env, FileRecord } from '../types';
import { downloadLimited, rateLimited } from '../lib/ratelimit';
import { shareDO, type ShareDO } from '../lib/share_do';
import { shareState, type ClaimResult, type ShareState } from '../lib/share_state';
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

function claimFailure(claim: Extract<ClaimResult, { ok: false }>): Response {
  if (claim.reason === 'used') return jsonError(404, 'used');
  const res = jsonError(429, 'in_use');
  res.headers.set('Retry-After', String(Math.ceil(claim.waitMs / 1000)));
  return res;
}

function onceUnavailable(): Response {
  const res = jsonError(503, 'one-download links are not available');
  res.headers.set('Retry-After', '2');
  return res;
}

export async function handleInfo(req: Request, env: Env, ctx: ExecutionContext, id: string): Promise<Response> {
  const limited = await rateLimited(env.RL_READ, req);
  if (limited) return limited;

  const token = downloadToken(req);
  const doStub = shareDO(env, id);
  if (doStub) {
    let opened;
    try {
      opened = await doStub.open(token, Date.now());
    } catch (e) {
      console.error('share do', e);
      return onceUnavailable();
    }
    if (opened.ok) {
      const rec = opened.record;
      if (rec.v === 4) {
        return Response.json(
          {
            v: 4,
            status: rec.status,
            layout: rec.layout ?? 'extent',
            salt: rec.salt,
            manifest: rec.manifest,
            ctSize: rec.ctSize,
            partSize: rec.partSize,
            partCount: rec.partCount,
            uploadedParts: opened.uploadedParts ?? [],
            expiresAt: rec.expiresAt,
            ...(rec.once && { once: true }),
            ...(rec.oprf && { oprf: true }),
          },
          { headers: { 'Cache-Control': 'no-store' } },
        );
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
    if (opened.reason !== 'not_found') return claimFailure(opened);
  }

  // Fallback for pre-ShareDO KV records or deployments without SHARE_DO.
  const rec = await completeRecord(env, id);
  if (!rec) return jsonError(404, 'not found');
  const state = shareState(env, rec);
  if (rec.once) {
    if (!state) return onceUnavailable();
    let opened: ClaimResult;
    try {
      opened = await state.open(token, Date.parse(rec.expiresAt!), Date.now());
    } catch (e) {
      console.error('share state', e);
      return onceUnavailable();
    }
    if (!opened.ok) return claimFailure(opened);
  } else if (state) {
    ctx.waitUntil(
      state.open(token, Date.parse(rec.expiresAt!), Date.now()).catch((e) => console.error('share state', e)),
    );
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

  const token = downloadToken(req);
  const doStub = shareDO(env, id);
  if (doStub) {
    try {
      const done = await doStub.received(token, Date.now());
      if (done.ok) {
        if (done.deleteR2Key || (done.deletePartKeys && done.deletePartKeys.length > 0)) {
          ctx.waitUntil(
            (async () => {
              if (done.deleteR2Key) {
                await env.R2_BUCKET.delete(done.deleteR2Key);
              }
              if (done.deletePartKeys && done.deletePartKeys.length > 0) {
                for (let i = 0; i < done.deletePartKeys.length; i += 1000) {
                  await env.R2_BUCKET.delete(done.deletePartKeys.slice(i, i + 1000));
                }
              }
            })().catch((e) => console.error('one-download delete', e)),
          );
        }
        return new Response(null, { status: 204 });
      }
    } catch (e) {
      console.error('share do', e);
      // Fail closed on one-download confirmations (which carry X-Odin-Download) so the client retries
      // closing the claim; degrade gracefully on normal links.
      if (token !== '') return onceUnavailable();
      return new Response(null, { status: 204 });
    }
  }

  const rec = await completeRecord(env, id);
  if (!rec) return jsonError(404, 'not found');
  const state = shareState(env, rec);
  const expiresAt = Date.parse(rec.expiresAt!);
  if (!rec.once) {
    await state?.received(expiresAt).catch((e) => console.error('share state', e));
  } else {
    try {
      if (await state?.receivedOnce(token, expiresAt)) {
        // Nobody can ask for these bytes again. The bucket's lifecycle rule catches a failed delete.
        ctx.waitUntil(env.R2_BUCKET.delete(rec.r2Key).catch((e) => console.error('one-download delete', e)));
      }
    } catch (e) {
      console.error('share state', e);
    }
  }
  return new Response(null, { status: 204 });
}

/** Passes [body] on and tells [state] which bytes went out, while they go and when the stream ends or breaks. */
export function reportServed(
  body: ReadableStream,
  ctx: ExecutionContext,
  length: number,
  report: (sent: number) => Promise<boolean>,
  reportMs = REPORT_MS,
): ReadableStream {
  let sent = 0;
  let confirmed = 0;
  let inFlight: { bytes: number; promise: Promise<boolean> } | null = null;
  let lost = false;
  let consecutiveErrors = 0;
  let lastCheckAt = Date.now();
  const stop = new AbortController();

  async function runReport(bytes: number, abortOnLoss: boolean): Promise<boolean> {
    lastCheckAt = Date.now();
    try {
      const ok = await report(bytes);
      consecutiveErrors = 0;
      if (ok) {
        confirmed = Math.max(confirmed, bytes);
      } else {
        lost = true;
        if (abortOnLoss) stop.abort();
      }
      return ok;
    } catch (e) {
      console.error('share state', e);
      // Tolerate one transient RPC glitch mid-stream, then fail closed so a DO outage
      // cannot stream an entire one-download payload without advancing the claim.
      if (++consecutiveErrors >= 2) {
        lost = true;
        if (abortOnLoss) stop.abort();
      }
      return false;
    }
  }

  function sendReport(bytes: number, abortOnLoss: boolean, force = false): Promise<boolean> {
    if (lost) return Promise.resolve(false);
    if (!force && bytes <= confirmed) return Promise.resolve(true);
    const entry = { bytes, promise: null as unknown as Promise<boolean> };
    entry.promise = runReport(bytes, abortOnLoss).finally(() => {
      if (inFlight === entry) inFlight = null;
    });
    inFlight = entry;
    return entry.promise;
  }

  function hasCoveringInFlight(targetBytes: number): boolean {
    return inFlight !== null && inFlight.bytes >= targetBytes;
  }

  async function awaitMatchingInFlight(targetBytes: number): Promise<void> {
    const current = inFlight;
    if (current && current.bytes >= targetBytes) {
      await current.promise.catch(() => {});
    }
  }

  let pendingTail: Uint8Array | null = null;
  const counter = new TransformStream<Uint8Array, Uint8Array>({
    async transform(chunk, controller) {
      if (lost) throw new Error('claim lost');
      // If the stream stalled long enough for someone else to take over, confirm we still own the claim first.
      if (Date.now() - lastCheckAt >= reportMs) {
        await sendReport(sent, false, true);
        if (lost) throw new Error('claim lost');
      }
      const nextSent = Math.min(length, sent + chunk.byteLength);
      sent = nextSent;
      if (nextSent >= length) {
        // Hold back the final chunk (which carries the final GCM auth tag) until flush() confirms
        // ShareDO durably recorded `sent`, while streaming all earlier chunks immediately.
        pendingTail = pendingTail
          ? (() => {
              const merged = new Uint8Array(pendingTail.byteLength + chunk.byteLength);
              merged.set(pendingTail, 0);
              merged.set(chunk, pendingTail.byteLength);
              return merged;
            })()
          : chunk;
      } else {
        controller.enqueue(chunk);
      }
    },
    async flush(controller) {
      // Wait for any in-flight report covering `sent` and require confirmed >= sent before releasing
      // the final chunk, so an in-flight or failing RPC can never deliver the full payload.
      await awaitMatchingInFlight(sent);
      if (lost) throw new Error('claim lost');
      for (let tries = 0; tries < 2 && !lost && confirmed < sent; tries++) {
        await sendReport(sent, false);
      }
      if (lost || confirmed < sent) throw new Error('claim lost');
      if (pendingTail !== null) {
        controller.enqueue(pendingTail);
        pendingTail = null;
      }
    },
  });
  const out = new FixedLengthStream(length);
  let open = true;
  const ended = Promise.all([
    body.pipeTo(counter.writable, { signal: stop.signal }).catch(() => {}),
    counter.readable.pipeTo(out.writable, { signal: stop.signal }).catch(() => {}),
  ]).then(() => void (open = false));
  ctx.waitUntil(
    (async () => {
      while (open) {
        let timer: ReturnType<typeof setTimeout> | null = null;
        await Promise.race([
          ended,
          new Promise<void>((resolve) => {
            timer = setTimeout(resolve, reportMs);
          }),
        ]);
        if (timer !== null) clearTimeout(timer);
        // A stalled stream reports nothing, so its claim goes quiet and someone else can take over.
        if (lost || sent <= confirmed || hasCoveringInFlight(sent)) continue;
        await sendReport(sent, true);
      }
      // Final bytes may arrive while a periodic report is in flight (e.g. aborted partial transfer).
      await awaitMatchingInFlight(sent);
      for (let tries = 0; tries < 3 && !lost && confirmed < sent; tries++) await sendReport(sent, false);
    })(),
  );
  return out.readable;
}

export async function handlePayload(req: Request, env: Env, ctx: ExecutionContext, id: string): Promise<Response> {
  const limited = await downloadLimited(env, req);
  if (limited) return limited;

  const token = downloadToken(req);
  let rec: FileRecord | null = null;
  let activeDO: DurableObjectStub<ShareDO> | null = null;
  let legacyState: DurableObjectStub<ShareState> | null = null;

  const rangeHeader = req.headers.get('Range');
  const doStub = shareDO(env, id);
  if (doStub) {
    let claimed;
    try {
      claimed = await doStub.claim(token, rangeHeader, Date.now());
    } catch (e) {
      console.error('share do', e);
      return onceUnavailable();
    }
    if (claimed.ok) {
      rec = claimed.record;
      if (rec.once) activeDO = doStub;
    } else if (claimed.reason === 'unsatisfiable') {
      return new Response(null, {
        status: 416,
        headers: {
          'Content-Type': 'application/octet-stream',
          'Accept-Ranges': 'bytes',
          'Cache-Control': 'no-store',
          'X-Content-Type-Options': 'nosniff',
          'Content-Range': `bytes */${claimed.ctSize}`,
        },
      });
    } else if (claimed.reason !== 'not_found') {
      return claimFailure(claimed);
    }
  }

  if (!rec) {
    rec = await completeRecord(env, id);
    if (!rec) return jsonError(404, 'not found');
  }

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

  const expiresAt = Date.parse(rec.expiresAt!);
  if (rec.once && !activeDO) {
    legacyState = shareState(env, rec);
    if (!legacyState) return onceUnavailable();
    let claim: ClaimResult;
    try {
      claim = await legacyState.claim(token, expiresAt, Date.now());
    } catch (e) {
      console.error('share state', e);
      return onceUnavailable();
    }
    if (!claim.ok) return claimFailure(claim);
  }

  const obj = await env.R2_BUCKET.get(rec.r2Key, range ? { range } : {});
  if (!obj) return jsonError(404, 'not found');
  const from = range?.offset ?? 0;
  const length = range?.length ?? rec.ctSize;
  const body = activeDO
    ? reportServed(obj.body, ctx, length, (sent) =>
        activeDO.served(token, rec!.r2Key, [from, from + sent], Date.now()),
      )
    : legacyState
      ? reportServed(obj.body, ctx, length, (sent) =>
          legacyState.served(token, [from, from + sent], rec.ctSize, expiresAt, Date.now()),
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

import { DurableObject } from 'cloudflare:workers';
import type { Env, FileRecord } from '../types';
import { b64url, fromB64url } from './code';
import { hexToScalar, MAX_OPRF_ATTEMPTS, oprfEvaluate, randomScalar, scalarToHex } from './oprf';
import { addSpan, CLAIM_IDLE_MS, NO_TOKEN_GRACE_MS, type ClaimResult } from './share_state';
import { UPLOAD_TTL_S } from './v3';
import { V4_PART_SIZE, v4PartLength } from './v4';

const HOUR_MS = 3_600_000;
const RETRY_CLEANUP_MS = 5 * 60_000;

type Span = [from: number, to: number];

type Claim =
  | { phase: 'held'; token: string; lastSeen: number; served: Span[] }
  | { phase: 'done'; token: string; at?: number }
  | { phase: 'closed' };

export interface R2CleanupTarget {
  r2Key: string;
  uploadId?: string;
  r2PartKeys?: string[];
}

export interface ShareDOState {
  record: FileRecord;
  /** Epoch ms after which an `uploading` record is considered expired. */
  uploadExpiresAt: number;
  opened: boolean;
  downloaded: boolean;
  claim?: Claim;
  /** Extra R2 keys (e.g. v4 independent part objects) to delete on expiry or manual delete. */
  r2PartKeys?: string[];
  /** Sorted 0-based part indices already uploaded and verified for v4 cut-through shares. */
  uploadedParts?: number[];
  /** Epoch ms until which direct presigned R2 PUT URLs issued at init remain valid. */
  presignedPutUntil?: number;
  /** Ephemeral per-share P-256 OPRF scalar (64-char hex), shredded on expiry, delete, or attempt exhaustion. */
  oprfKey?: string;
  /** Number of OPRF evaluations performed for this share (capped at MAX_OPRF_ATTEMPTS). */
  oprfAttempts?: number;
  /** Marked true while R2 cleanup is in progress; hides record immediately and lets alarm retry on R2 outage. */
  deleting?: boolean;
}

interface PresignSweep {
  keys: string[];
  until: number;
}

export type InitV4Result =
  | { ok: true; cleanupTargets: R2CleanupTarget[]; alreadyCountedFree: boolean; oprfEvaluated?: string }
  | { ok: false; reason: 'taken' | 'invalid_point' };

export type ReserveResult =
  | { ok: true; cleanupTargets: R2CleanupTarget[]; alreadyCountedFree: boolean }
  | { ok: false; reason: 'taken' };

export type SingleCheckResult =
  | { ok: true; action: 'proceed'; existingToAbort?: { r2Key: string; uploadId: string }; alreadyCountedFree: boolean }
  | { ok: true; action: 'replay'; expiresAt: string }
  | { ok: false; reason: 'taken' };

export type OpenDOResult =
  | { ok: true; record: FileRecord; uploadedParts?: number[] }
  | { ok: false; reason: 'not_found' }
  | { ok: false; reason: 'used' }
  | { ok: false; reason: 'in_use'; waitMs: number };

export type ClaimV4PartResult =
  | { ok: true; record: FileRecord }
  | { ok: false; reason: 'not_found' }
  | { ok: false; reason: 'part_pending' }
  | { ok: false; reason: 'used' }
  | { ok: false; reason: 'in_use'; waitMs: number }
  | { ok: false; reason: 'unsatisfiable'; partLen: number };

export type MarkV4PartResult =
  | { ok: true; status: 'uploading' | 'complete'; uploadedCount: number; completedNow: boolean; tier: FileRecord['tier']; expiryDays: number }
  | { ok: false; reason: 'not_found' };

export type OprfEvalResult =
  | { ok: true; evaluated: string; remaining: number }
  | { ok: false; reason: 'not_found' | 'locked' | 'invalid_point' };

export type ClaimDOResult =
  | { ok: true; record: FileRecord }
  | { ok: false; reason: 'not_found' }
  | { ok: false; reason: 'used' }
  | { ok: false; reason: 'in_use'; waitMs: number }
  | { ok: false; reason: 'unsatisfiable'; ctSize: number };

function usedUp(claim: Claim | undefined, token: string, now: number): boolean {
  if (claim?.phase === 'closed') return true;
  if (claim?.phase !== 'done') return false;
  return claim.token !== token || (token === '' && now - (claim.at ?? 0) >= NO_TOKEN_GRACE_MS);
}

function hashEquals(a: string, b: string): boolean {
  const ab = new TextEncoder().encode(a);
  const bb = new TextEncoder().encode(b);
  return ab.byteLength === bb.byteLength && crypto.subtle.timingSafeEqual(ab, bb);
}

function isExpired(s: ShareDOState, now: number): boolean {
  if (s.deleting) return true;
  if (s.record.status === 'complete') {
    return !(Date.parse(s.record.expiresAt ?? '') > now);
  }
  return now >= s.uploadExpiresAt;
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

function cleanupTargetOf(state: ShareDOState): R2CleanupTarget {
  return {
    r2Key: state.record.r2Key,
    ...(state.record.v !== 4 && state.record.status === 'uploading' && state.record.uploadId
      ? { uploadId: state.record.uploadId }
      : {}),
    ...(state.r2PartKeys && state.r2PartKeys.length > 0 ? { r2PartKeys: state.r2PartKeys } : {}),
  };
}

function isRangeUnsatisfiable(header: string | null, size: number): boolean {
  const m = header && /^bytes=(\d*)-(\d*)$/i.exec(header.trim());
  if (!m || (m[1] === '' && m[2] === '')) return false;
  if (m[1] === '') return Number(m[2]) === 0;
  const start = Number(m[1]);
  if (m[2] !== '' && Number(m[2]) < start) return false;
  return start >= size;
}

/**
 * Strongly consistent single-actor Durable Object per share id.
 *
 * Concurrency invariant: NEVER await external I/O (such as R2) between `load()`
 * and `save()`. Storage-only methods keep the Durable Object input gate closed
 * across the entire read-modify-write so concurrent callers strictly linearize.
 * Every destructive operation (`deleteRecord`, `alarm`, `served`, `markComplete`)
 * checks the record generation (`r2Key` / `uploadId`) before mutating state.
 *
 * Privacy invariant: never stores an IP address, reader timestamp, count, or
 * customer id. On normal links, `claim` stays undefined so no downloader token
 * is ever persisted.
 */
export class ShareDO extends DurableObject<Env> {
  /** Single-actor promise mutex ensuring strict serializability across multi-op storage transactions. */
  private lock: Promise<void> = Promise.resolve();

  private serialize<T>(fn: () => Promise<T>): Promise<T> {
    const next = this.lock.then(fn, fn);
    this.lock = next.then(
      () => {},
      () => {},
    );
    return next;
  }

  private async load(): Promise<ShareDOState | null> {
    return (await this.ctx.storage.get<ShareDOState>('share')) ?? null;
  }

  private async recordPresignSweep(deletedState: ShareDOState | undefined, now: number): Promise<void> {
    if (
      !deletedState?.presignedPutUntil ||
      now >= deletedState.presignedPutUntil ||
      !deletedState.r2PartKeys ||
      deletedState.r2PartKeys.length === 0
    ) {
      return;
    }
    const prev = (await this.ctx.storage.get<PresignSweep[]>('presignSweeps')) ?? [];
    const until = deletedState.presignedPutUntil + 5_000;
    const existing = prev.find((s) => s.until === until);
    if (existing) {
      existing.keys = Array.from(new Set([...existing.keys, ...deletedState.r2PartKeys]));
    } else {
      prev.push({ keys: [...deletedState.r2PartKeys], until });
    }
    await this.ctx.storage.put('presignSweeps', prev);
  }

  private async earliestPresignSweepUntil(): Promise<number | null> {
    const sweeps = await this.ctx.storage.get<PresignSweep[]>('presignSweeps');
    if (!sweeps || sweeps.length === 0) return null;
    let earliest = Infinity;
    for (const s of sweeps) {
      if (s.keys.length > 0 && s.until < earliest) earliest = s.until;
    }
    return Number.isFinite(earliest) ? earliest : null;
  }

  private async save(state: ShareDOState, alarmAtMs: number): Promise<void> {
    const sweepUntil = await this.earliestPresignSweepUntil();
    const effectiveAlarm = sweepUntil !== null ? Math.min(alarmAtMs, sweepUntil) : alarmAtMs;
    await this.ctx.storage.put('share', state);
    await this.ctx.storage.setAlarm(effectiveAlarm);
  }

  private async deleteR2TargetStrict(target: R2CleanupTarget): Promise<void> {
    if (target.uploadId) {
      try {
        await this.env.R2_BUCKET.resumeMultipartUpload(target.r2Key, target.uploadId).abort();
      } catch (err) {
        // 10024 (NoSuchUpload) means the multipart upload is already aborted/completed;
        // rethrow transient R2 errors so the alarm retries instead of leaking parts.
        if (r2ErrorCode(err) !== 10024) throw err;
      }
    }
    if (target.r2Key) {
      await this.env.R2_BUCKET.delete(target.r2Key);
    }
    if (target.r2PartKeys && target.r2PartKeys.length > 0) {
      for (let i = 0; i < target.r2PartKeys.length; i += 1000) {
        await this.env.R2_BUCKET.delete(target.r2PartKeys.slice(i, i + 1000));
      }
    }
  }

  private async closeLegacyWindow(now: number): Promise<void> {
    const until = now + UPLOAD_TTL_S * 1000;
    const prev = await this.ctx.storage.get<number>('legacyClosedUntil');
    if (!prev || until > prev) {
      await this.ctx.storage.put('legacyClosedUntil', until);
    }
  }

  private async clearSharePreserveTombstone(now = Date.now(), deletedState?: ShareDOState): Promise<void> {
    await this.recordPresignSweep(deletedState, now);
    const [closedUntil, sweepUntil] = await Promise.all([
      this.ctx.storage.get<number>('legacyClosedUntil'),
      this.earliestPresignSweepUntil(),
    ]);
    const nextDeadlines: number[] = [];
    if (closedUntil && now < closedUntil) nextDeadlines.push(closedUntil);
    if (sweepUntil !== null) nextDeadlines.push(Math.max(now + 1_000, sweepUntil));
    if (nextDeadlines.length > 0) {
      await this.ctx.storage.delete('share');
      await this.ctx.storage.setAlarm(Math.min(...nextDeadlines));
    } else {
      await this.ctx.storage.deleteAlarm();
      await this.ctx.storage.deleteAll();
    }
  }

  /**
   * Automatically cleans up R2 ciphertext and DO state when an upload times out
   * or a link expires, and sweeps any deleted v4 presigned PUT keys strictly
   * after their URLs expire (`now >= sweep.until`). Always re-checks current DO
   * state after async R2 I/O so an alarm can never erase a replacement upload.
   */
  async alarm(): Promise<void> {
    const now = Date.now();
    // 1. Run ONLY presignSweeps whose deadline has actually passed (now >= s.until).
    //    Never consume future sweeps during an earlier replacement's 5-minute retry.
    const dueKeys = await this.serialize(async () => {
      const sweeps = (await this.ctx.storage.get<PresignSweep[]>('presignSweeps')) ?? [];
      const dueSweeps = sweeps.filter((s) => s.keys.length > 0 && now >= s.until);
      return Array.from(new Set(dueSweeps.flatMap((s) => s.keys)));
    });
    if (dueKeys.length > 0) {
      const sweptSet = new Set(dueKeys);
      try {
        for (let i = 0; i < dueKeys.length; i += 1000) {
          await this.env.R2_BUCKET.delete(dueKeys.slice(i, i + 1000));
        }
      } catch (e) {
        console.error('share do presign sweep failed, rescheduling', e);
        await this.serialize(async () => {
          const retryNow = Date.now();
          const retryAt = retryNow + RETRY_CLEANUP_MS;
          const [existingAlarm, current, closedUntil, sweeps] = await Promise.all([
            this.ctx.storage.getAlarm(),
            this.load(),
            this.ctx.storage.get<number>('legacyClosedUntil'),
            this.ctx.storage.get<PresignSweep[]>('presignSweeps'),
          ]);
          const deadlines: number[] = [retryAt];
          if (existingAlarm !== null && existingAlarm > retryNow) deadlines.push(existingAlarm);
          if (current) {
            const stateAlarm = current.deleting
              ? retryAt
              : current.record.status === 'complete'
                ? Date.parse(current.record.expiresAt!) + HOUR_MS
                : current.uploadExpiresAt;
            if (stateAlarm > retryNow) deadlines.push(stateAlarm);
          }
          if (closedUntil && closedUntil > retryNow) deadlines.push(closedUntil);
          for (const s of sweeps ?? []) {
            if (s.keys.length > 0 && s.until > retryNow) deadlines.push(s.until);
          }
          await this.ctx.storage.setAlarm(Math.min(...deadlines));
        });
        return;
      }
      await this.serialize(async () => {
        const latestSweeps = (await this.ctx.storage.get<PresignSweep[]>('presignSweeps')) ?? [];
        const remaining: PresignSweep[] = [];
        for (const s of latestSweeps) {
          const keep = now >= s.until ? s.keys.filter((k) => !sweptSet.has(k)) : s.keys;
          if (keep.length > 0) remaining.push({ keys: keep, until: s.until });
        }
        if (remaining.length === 0) {
          await this.ctx.storage.delete('presignSweeps');
        } else {
          await this.ctx.storage.put('presignSweeps', remaining);
        }
      });
    }

    // 2. Re-read live share state AFTER any async presign sweep so a replacement
    //    share that arrived during R2 deletion is never erased.
    const nextAction = await this.serialize(
      async (): Promise<{ kind: 'done' } | { kind: 'delete'; expectedR2Key: string; target: R2CleanupTarget }> => {
        const state = await this.load();
        if (!state) {
          const [closedUntil, sweepUntil] = await Promise.all([
            this.ctx.storage.get<number>('legacyClosedUntil'),
            this.earliestPresignSweepUntil(),
          ]);
          const nextDeadlines: number[] = [];
          if (closedUntil && Date.now() < closedUntil) nextDeadlines.push(closedUntil);
          if (sweepUntil !== null) nextDeadlines.push(sweepUntil);
          if (nextDeadlines.length === 0) {
            await this.ctx.storage.deleteAll();
          } else {
            await this.ctx.storage.setAlarm(Math.min(...nextDeadlines));
          }
          return { kind: 'done' };
        }

        // Only a link that has ended is cleaned up. An alarm also arrives for a due presignSweep while a
        // replacement link is live, and Durable Object alarms run at least once, so one can arrive again
        // after a replacement took this id: keep the live link and put its own alarm back.
        if (!isExpired(state, Date.now())) {
          const stateAlarm =
            state.record.status === 'complete' ? Date.parse(state.record.expiresAt!) + HOUR_MS : state.uploadExpiresAt;
          const sweepUntil = await this.earliestPresignSweepUntil();
          const nextAlarm = sweepUntil !== null ? Math.min(stateAlarm, sweepUntil) : stateAlarm;
          await this.ctx.storage.setAlarm(nextAlarm);
          return { kind: 'done' };
        }
        // Cryptographically shred ephemeral OPRF key before external R2 cleanup so
        // an R2 outage during retry cannot keep the scalar alive in SQLite.
        if (state.oprfKey !== undefined) {
          const { oprfKey: _shred, ...rest } = state;
          await this.ctx.storage.put('share', rest);
        }
        return { kind: 'delete', expectedR2Key: state.record.r2Key, target: cleanupTargetOf(state) };
      },
    );
    if (nextAction.kind === 'done') return;

    const { expectedR2Key, target } = nextAction;
    try {
      await this.deleteR2TargetStrict(target);
    } catch (e) {
      console.error('share do alarm cleanup failed, rescheduling', e);
      await this.serialize(async () => {
        const current = await this.load();
        if (current && current.record.r2Key === expectedR2Key) {
          const sweepUntil = await this.earliestPresignSweepUntil();
          const retryAt = Date.now() + RETRY_CLEANUP_MS;
          await this.ctx.storage.setAlarm(sweepUntil !== null ? Math.min(retryAt, sweepUntil) : retryAt);
        }
      });
      return;
    }
    // Re-check generation before wiping DO state: a replacement upload may have
    // arrived while R2 deletion was in flight.
    await this.serialize(async () => {
      const latest = await this.load();
      if (latest && latest.record.r2Key === expectedR2Key) {
        await this.clearSharePreserveTombstone(Date.now(), latest);
      }
    });
  }

  /** Returns the active record (uploading or complete), or null if absent/expired. */
  async getRecord(now = Date.now()): Promise<FileRecord | null> {
    const state = await this.load();
    if (!state || isExpired(state, now)) return null;
    return state.record;
  }

  /**
   * Atomically checks whether a caller with `wantedId` can proceed, replay an
   * already-committed single-shot upload, or must be rejected with 409.
   */
  async checkWantedId(
    meta: { salt: string; manifest: string; ctSize: number; expiryDays: number; once: boolean; ownerHash?: string },
    allowIdempotentComplete: boolean,
    now = Date.now(),
  ): Promise<SingleCheckResult> {
    const state = await this.load();
    if (!state || isExpired(state, now)) {
      return { ok: true, action: 'proceed', alreadyCountedFree: false };
    }
    const taken = state.record;
    if (
      allowIdempotentComplete &&
      taken.status === 'complete' &&
      taken.salt === meta.salt &&
      taken.manifest === meta.manifest &&
      taken.ctSize === meta.ctSize &&
      taken.expiryDays === meta.expiryDays &&
      (taken.once === true) === meta.once &&
      taken.expiresAt &&
      Date.parse(taken.expiresAt) > now &&
      typeof meta.ownerHash === 'string' &&
      hashEquals(meta.ownerHash, taken.ownerHash)
    ) {
      return { ok: true, action: 'replay', expiresAt: taken.expiresAt };
    }
    const sameClient =
      taken.v !== 4 &&
      taken.status === 'uploading' &&
      taken.salt === meta.salt &&
      taken.manifest === meta.manifest;
    if (!sameClient) {
      return { ok: false, reason: 'taken' };
    }
    const alreadyCountedFree = taken.tier === 'free' && meta.ctSize <= taken.ctSize;
    return {
      ok: true,
      action: 'proceed',
      existingToAbort: taken.uploadId ? { r2Key: taken.r2Key, uploadId: taken.uploadId } : undefined,
      alreadyCountedFree,
    };
  }

  /**
   * Atomically stores a new uploading record (storage-only between load and save
   * so concurrent reservations strictly linearize). Returns any stale R2 targets
   * for the caller to clean up after commit.
   */
  async putUploading(record: FileRecord, now = Date.now(), closeLegacy = false): Promise<ReserveResult> {
    return this.serialize(async () => {
      const existing = await this.load();
      const cleanupTargets: R2CleanupTarget[] = [];
      let alreadyCountedFree = false;
      if (existing && !isExpired(existing, now)) {
        const sameClient =
          existing.record.v !== 4 &&
          existing.record.status === 'uploading' &&
          existing.record.salt === record.salt &&
          existing.record.manifest === record.manifest;
        if (!sameClient) {
          return { ok: false, reason: 'taken' };
        }
        alreadyCountedFree = existing.record.tier === 'free' && record.ctSize <= existing.record.ctSize;
        cleanupTargets.push(cleanupTargetOf(existing));
      } else if (existing) {
        await this.recordPresignSweep(existing, now);
        cleanupTargets.push(cleanupTargetOf(existing));
      }

      const uploadExpiresAt = now + UPLOAD_TTL_S * 1000;
      if (closeLegacy) await this.closeLegacyWindow(now);
      await this.save(
        {
          record,
          uploadExpiresAt,
          opened: false,
          downloaded: false,
        },
        uploadExpiresAt,
      );
      return { ok: true, cleanupTargets, alreadyCountedFree };
    });
  }

  /**
   * Atomically stores a completed single-shot upload record (storage-only between
   * load and save). Returns any replaced/expired R2 targets to clean up outside.
   */
  async putComplete(
    record: FileRecord,
    now = Date.now(),
    closeLegacy = false,
  ): Promise<{ ok: true; cleanupTargets: R2CleanupTarget[] } | { ok: false; reason: 'taken' }> {
    return this.serialize(async () => {
      const existing = await this.load();
      const cleanupTargets: R2CleanupTarget[] = [];
      if (existing && !isExpired(existing, now)) {
        const sameClient =
          existing.record.v !== 4 &&
          existing.record.status === 'uploading' &&
          existing.record.salt === record.salt &&
          existing.record.manifest === record.manifest;
        if (!sameClient) {
          return { ok: false, reason: 'taken' };
        }
        cleanupTargets.push(cleanupTargetOf(existing));
      } else if (existing) {
        await this.recordPresignSweep(existing, now);
        cleanupTargets.push(cleanupTargetOf(existing));
      }

      const expiresAtMs = Date.parse(record.expiresAt ?? '');
      if (closeLegacy) await this.closeLegacyWindow(now);
      await this.save(
        {
          record,
          uploadExpiresAt: expiresAtMs,
          opened: false,
          downloaded: false,
        },
        expiresAtMs + HOUR_MS,
      );
      return { ok: true, cleanupTargets };
    });
  }

  /**
   * Atomically promotes a completing legacy KV multipart upload into ShareDO so
   * racing same-client replacements and legacy completions strictly linearize
   * on a single actor and never leave dual KV+DO records.
   */
  async putLegacyComplete(
    done: FileRecord,
    now = Date.now(),
  ): Promise<{ ok: true; record: FileRecord; transitioned: boolean } | { ok: false; reason: 'superseded' }> {
    return this.serialize(async () => {
      const existing = await this.load();
      // Never overwrite a share currently undergoing R2 cleanup (would lose the 5-min retry alarm).
      if (existing?.deleting) {
        return { ok: false, reason: 'superseded' };
      }
      if (existing && !isExpired(existing, now)) {
        if (existing.record.uploadId === done.uploadId && existing.record.status === 'complete') {
          return { ok: true, record: existing.record, transitioned: false };
        }
        return { ok: false, reason: 'superseded' };
      }
      // Reject delayed legacy completions if a ShareDO upload or delete already closed
      // legacy promotion within the 24h legacy upload-token lifetime.
      const closedUntil = await this.ctx.storage.get<number>('legacyClosedUntil');
      if (closedUntil && now < closedUntil) {
        return { ok: false, reason: 'superseded' };
      }
      const expiresAtMs = Date.parse(done.expiresAt ?? '');
      await this.closeLegacyWindow(now);
      await this.save(
        {
          record: done,
          uploadExpiresAt: expiresAtMs,
          opened: false,
          downloaded: false,
        },
        expiresAtMs + HOUR_MS,
      );
      return { ok: true, record: done, transitioned: true };
    });
  }

  /**
   * Atomically transitions an uploading record to `complete`.
   * Returns `not_found` if DELETE removed or replaced the share while R2 was finalizing.
   */
  async markComplete(
    uploadId: string,
    expiresAt: string,
    now = Date.now(),
  ): Promise<
    | { ok: true; record: FileRecord; transitioned: boolean }
    | { ok: false; reason: 'not_found' }
  > {
    return this.serialize(async () => {
      const state = await this.load();
      if (!state || isExpired(state, now) || state.record.uploadId !== uploadId) {
        return { ok: false, reason: 'not_found' };
      }
      if (state.record.status === 'complete') {
        return { ok: true, record: state.record, transitioned: false };
      }
      const done: FileRecord = { ...state.record, status: 'complete', expiresAt };
      const expiresAtMs = Date.parse(expiresAt);
      await this.save({ ...state, record: done }, expiresAtMs + HOUR_MS);
      return { ok: true, record: done, transitioned: true };
    });
  }

  private broadcastV4(msg: Record<string, unknown>): void {
    const sockets = this.ctx.getWebSockets();
    if (sockets.length === 0) return;
    const payload = JSON.stringify(msg);
    for (const ws of sockets) {
      try {
        ws.send(payload);
      } catch {
        // Ignore dead sockets; runtime cleans up on webSocketClose/webSocketError.
      }
    }
  }

  private closeAllSockets(code = 1000, reason = 'closed'): void {
    for (const ws of this.ctx.getWebSockets()) {
      try {
        ws.close(code, reason);
      } catch {
        // Ignore already-closed sockets.
      }
    }
  }

  /** Hibernating WebSocket endpoint (`GET /api/v4/shares/:id/events`) for live cut-through part readiness. */
  async fetch(req: Request): Promise<Response> {
    if (req.headers.get('Upgrade')?.toLowerCase() !== 'websocket') {
      return new Response('Upgrade Required', { status: 426 });
    }
    const now = Date.now();
    const state = await this.load();
    if (!state || state.record.v !== 4 || !state.record.manifest || isExpired(state, now)) {
      return new Response('Not Found', { status: 404 });
    }
    if (state.record.once) {
      const rawTok = req.headers.get('X-Odin-Download') ?? '';
      const token = /^[A-Za-z0-9_-]{16,64}$/.test(rawTok) ? rawTok : '';
      const { claim } = state;
      if (usedUp(claim, token, now)) {
        return Response.json({ error: 'used' }, { status: 404 });
      }
      if (claim?.phase === 'held' && claim.token !== token) {
        const waitMs = claim.lastSeen + CLAIM_IDLE_MS - now;
        if (waitMs > 0) {
          return Response.json(
            { error: 'in_use' },
            { status: 429, headers: { 'Retry-After': String(Math.ceil(waitMs / 1000)) } },
          );
        }
      }
    }
    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);
    this.ctx.acceptWebSocket(server);
    try {
      server.send(
        JSON.stringify({
          type: 'snapshot',
          status: state.record.status,
          partCount: state.record.partCount,
          uploadedParts: state.uploadedParts ?? [],
        }),
      );
    } catch {
      // Ignore immediate close.
    }
    return new Response(null, { status: 101, webSocket: client });
  }

  webSocketMessage(): void {
    // Server-push only; ignore client messages without echoing or storing anything.
  }

  webSocketClose(ws: WebSocket): void {
    try {
      ws.close();
    } catch {}
  }

  webSocketError(ws: WebSocket): void {
    try {
      ws.close();
    } catch {}
  }

  /**
   * Atomically initializes a v4 cut-through share (storage-only between load and save).
   * Rejects if ANY active non-expired record already occupies this id (v4 serves
   * salt/manifest while uploading, so salt+manifest cannot be used as retry proof).
   * When `enableOprf` is true, creates a per-share ephemeral P-256 OPRF scalar
   * stored only inside this DO.
   */
  async initV4(
    record: FileRecord,
    r2PartKeys: string[],
    now = Date.now(),
    presignedPutUntil?: number,
    enableOprf = false,
    senderBlindedB64?: string,
  ): Promise<InitV4Result> {
    return this.serialize(async () => {
      const existing = await this.load();
      const cleanupTargets: R2CleanupTarget[] = [];
      if (existing && !isExpired(existing, now)) {
        return { ok: false, reason: 'taken' };
      }
      if (existing) {
        await this.recordPresignSweep(existing, now);
        cleanupTargets.push(cleanupTargetOf(existing));
      }

      let oprfKey: string | undefined;
      let oprfEvaluated: string | undefined;
      if (enableOprf) {
        const scalar = randomScalar();
        if (senderBlindedB64 !== undefined) {
          try {
            oprfEvaluated = b64url(oprfEvaluate(fromB64url(senderBlindedB64), scalar));
          } catch {
            return { ok: false, reason: 'invalid_point' };
          }
        }
        oprfKey = scalarToHex(scalar);
      }

      const uploadExpiresAt = now + UPLOAD_TTL_S * 1000;
      await this.save(
        {
          record,
          uploadExpiresAt,
          opened: false,
          downloaded: false,
          r2PartKeys,
          uploadedParts: [],
          ...(presignedPutUntil !== undefined ? { presignedPutUntil } : {}),
          ...(oprfKey !== undefined ? { oprfKey, oprfAttempts: 0 } : {}),
        },
        uploadExpiresAt,
      );
      return {
        ok: true,
        cleanupTargets,
        alreadyCountedFree: false,
        ...(oprfEvaluated !== undefined ? { oprfEvaluated } : {}),
      };
    });
  }

  /**
   * Commits the sealed manifest once for a v4 OPRF share initialized with `blinded`.
   * Rejects once a non-empty manifest is already stored so manifests remain immutable.
   */
  async setV4Manifest(
    uploadId: string,
    manifest: string,
    now = Date.now(),
  ): Promise<{ ok: true } | { ok: false; reason: 'not_found' | 'already_set' }> {
    return this.serialize(async () => {
      const state = await this.load();
      if (!state || state.record.v !== 4 || isExpired(state, now) || state.record.uploadId !== uploadId) {
        return { ok: false, reason: 'not_found' };
      }
      if (state.record.manifest !== '') {
        return { ok: false, reason: 'already_set' };
      }
      const alarmAt =
        state.record.status === 'complete' ? Date.parse(state.record.expiresAt!) + HOUR_MS : state.uploadExpiresAt;
      await this.save({ ...state, record: { ...state.record, manifest } }, alarmAt);
      return { ok: true };
    });
  }

  /**
   * Evaluates one blinded P-256 OPRF request for a spoken-code share.
   * Atomically enforces MAX_OPRF_ATTEMPTS (10) and shreds `oprfKey` once exhausted.
   */
  async evaluateOprf(blindedB64: string, now = Date.now()): Promise<OprfEvalResult> {
    return this.serialize(async () => {
      const state = await this.load();
      if (
        !state ||
        state.record.v !== 4 ||
        !state.record.manifest ||
        isExpired(state, now) ||
        state.claim?.phase === 'closed'
      ) {
        return { ok: false, reason: 'not_found' };
      }
      if (!state.oprfKey) {
        return { ok: false, reason: state.oprfAttempts !== undefined ? 'locked' : 'not_found' };
      }
      const attempts = state.oprfAttempts ?? 0;
      if (attempts >= MAX_OPRF_ATTEMPTS) {
        const alarmAt =
          state.record.status === 'complete' ? Date.parse(state.record.expiresAt!) + HOUR_MS : state.uploadExpiresAt;
        const { oprfKey: _shred, ...rest } = state;
        await this.save(rest, alarmAt);
        return { ok: false, reason: 'locked' };
      }
      let evaluated: Uint8Array;
      try {
        const blinded = fromB64url(blindedB64);
        evaluated = oprfEvaluate(blinded, hexToScalar(state.oprfKey));
      } catch {
        return { ok: false, reason: 'invalid_point' };
      }
      const nextAttempts = attempts + 1;
      const alarmAt =
        state.record.status === 'complete' ? Date.parse(state.record.expiresAt!) + HOUR_MS : state.uploadExpiresAt;
      if (nextAttempts >= MAX_OPRF_ATTEMPTS) {
        const { oprfKey: _shred, ...rest } = state;
        await this.save({ ...rest, oprfAttempts: nextAttempts }, alarmAt);
      } else {
        await this.save({ ...state, oprfAttempts: nextAttempts }, alarmAt);
      }
      return { ok: true, evaluated: b64url(evaluated), remaining: MAX_OPRF_ATTEMPTS - nextAttempts };
    });
  }

  /**
   * Atomically marks a verified v4 part object ready, transitions the share to
   * `complete` when all parts arrive, and broadcasts readiness to Hibernating WebSockets.
   */
  async markV4PartReady(uploadId: string, partIndex: number, now = Date.now()): Promise<MarkV4PartResult> {
    return this.serialize(async () => {
      const state = await this.load();
      if (
        !state ||
        state.record.v !== 4 ||
        isExpired(state, now) ||
        state.record.uploadId !== uploadId ||
        state.claim?.phase === 'closed'
      ) {
        return { ok: false, reason: 'not_found' };
      }
      if (partIndex < 0 || partIndex >= state.record.partCount) {
        return { ok: false, reason: 'not_found' };
      }
      const existingParts = state.uploadedParts ?? [];
      if (existingParts.includes(partIndex)) {
        return {
          ok: true,
          status: state.record.status,
          uploadedCount: existingParts.length,
          completedNow: false,
          tier: state.record.tier,
          expiryDays: state.record.expiryDays,
        };
      }
      if (state.record.status === 'complete') {
        return { ok: false, reason: 'not_found' };
      }
      const set = new Set<number>(existingParts);
      set.add(partIndex);
      const uploadedParts = [...set].sort((a, b) => a - b);
      const allUploaded = uploadedParts.length >= state.record.partCount;
      const completedNow = allUploaded;
      const nextRecord: FileRecord = completedNow
        ? {
            ...state.record,
            status: 'complete',
            expiresAt: state.record.expiresAt ?? new Date(now + state.record.expiryDays * 86_400_000).toISOString(),
          }
        : state.record;
      const alarmAt =
        nextRecord.status === 'complete' ? Date.parse(nextRecord.expiresAt!) + HOUR_MS : state.uploadExpiresAt;
      await this.save({ ...state, record: nextRecord, uploadedParts }, alarmAt);
      this.broadcastV4({
        type: 'part_ready',
        part: partIndex,
        status: nextRecord.status,
        uploadedCount: uploadedParts.length,
        partCount: nextRecord.partCount,
      });
      return {
        ok: true,
        status: nextRecord.status,
        uploadedCount: uploadedParts.length,
        completedNow,
        tier: nextRecord.tier,
        expiryDays: nextRecord.expiryDays,
      };
    });
  }

  /** Opens a v4 share even while `status === 'uploading'` (cut-through). */
  async openV4(token: string, now = Date.now()): Promise<OpenDOResult> {
    return this.serialize(async () => {
      const state = await this.load();
      if (!state || state.record.v !== 4 || !state.record.manifest || isExpired(state, now)) {
        return { ok: false, reason: 'not_found' };
      }
      const { claim } = state;
      if (state.record.once) {
        if (usedUp(claim, token, now)) return { ok: false, reason: 'used' };
        if (claim?.phase === 'held' && claim.token !== token) {
          const waitMs = claim.lastSeen + CLAIM_IDLE_MS - now;
          if (waitMs > 0) return { ok: false, reason: 'in_use', waitMs };
        }
      }
      if (!state.opened) {
        const alarmAt =
          state.record.status === 'complete' ? Date.parse(state.record.expiresAt!) + HOUR_MS : state.uploadExpiresAt;
        await this.save({ ...state, opened: true }, alarmAt);
      }
      return { ok: true, record: state.record, uploadedParts: state.uploadedParts ?? [] };
    });
  }

  /**
   * Claims one verified v4 part for streaming (validating part readiness and
   * `Range` BEFORE mutating any one-download claim).
   */
  async claimV4Part(
    token: string,
    partIndex: number,
    rangeHeader: string | null = null,
    now = Date.now(),
  ): Promise<ClaimV4PartResult> {
    return this.serialize(async () => {
      const state = await this.load();
      if (!state || state.record.v !== 4 || !state.record.manifest || isExpired(state, now)) {
        return { ok: false, reason: 'not_found' };
      }
      if (partIndex < 0 || partIndex >= state.record.partCount) {
        return { ok: false, reason: 'not_found' };
      }
      const uploaded = state.uploadedParts ?? [];
      if (!uploaded.includes(partIndex)) {
        return { ok: false, reason: 'part_pending' };
      }
      const partSize = state.record.partSize ?? V4_PART_SIZE;
      const partLen = v4PartLength(state.record.ctSize, state.record.partCount, partIndex, partSize);
      if (isRangeUnsatisfiable(rangeHeader, partLen)) {
        return { ok: false, reason: 'unsatisfiable', partLen };
      }
      if (!state.record.once) {
        return { ok: true, record: state.record };
      }
      const { claim } = state;
      if (claim?.phase === 'closed' || usedUp(claim, token, now)) return { ok: false, reason: 'used' };
      if (claim?.phase === 'done') return { ok: true, record: state.record };
      const mine = claim?.token === token;
      if (claim && !mine) {
        const waitMs = claim.lastSeen + CLAIM_IDLE_MS - now;
        if (waitMs > 0) return { ok: false, reason: 'in_use', waitMs };
      }
      const served = claim && mine ? claim.served : [];
      const alarmAt =
        state.record.status === 'complete' ? Date.parse(state.record.expiresAt!) + HOUR_MS : state.uploadExpiresAt;
      await this.save({ ...state, claim: { phase: 'held', token, lastSeen: now, served } }, alarmAt);
      return { ok: true, record: state.record };
    });
  }

  /**
   * Atomically transitions the share to `deleting` (if generation matches
   * `expectedR2Key`) so readers immediately see 404 while keeping a retry alarm
   * in case R2 deletion fails transiently. Caller invokes `deleteRecord()`
   * after R2 cleanup succeeds.
   */
  async markDeleting(expectedR2Key?: string): Promise<(FileRecord & { r2PartKeys?: string[] }) | null> {
    return this.serialize(async () => {
      const state = await this.load();
      if (!state || state.deleting) return null;
      if (expectedR2Key !== undefined && state.record.r2Key !== expectedR2Key) {
        return null;
      }
      const now = Date.now();
      await this.recordPresignSweep(state, now);
      const { oprfKey: _shred, ...rest } = state;
      await this.save({ ...rest, deleting: true }, now + RETRY_CLEANUP_MS);
      this.closeAllSockets(1001, 'deleted');
      return state.r2PartKeys ? { ...state.record, r2PartKeys: state.r2PartKeys } : state.record;
    });
  }

  /**
   * Atomically removes the share record ONLY if its generation (`r2Key`) matches
   * `expectedR2Key` (preventing a stale DELETE from wiping a replacement upload).
   */
  async deleteRecord(expectedR2Key?: string): Promise<FileRecord | null> {
    return this.serialize(async () => {
      const state = await this.load();
      if (!state) return null;
      if (expectedR2Key !== undefined && state.record.r2Key !== expectedR2Key) {
        return null;
      }
      await this.clearSharePreserveTombstone(Date.now(), state);
      return state.record;
    });
  }

  /** Sender status check: returns only two booleans (`opened`, `downloaded`) after ownerHash verification. */
  async status(now = Date.now()): Promise<{ record: FileRecord; opened: boolean; downloaded: boolean } | null> {
    const state = await this.load();
    if (!state || isExpired(state, now)) return null;
    return { record: state.record, opened: state.opened, downloaded: state.downloaded };
  }

  /** Someone opened `GET /api/v3/files/:id`. Checks expiry, one-download claim, and marks `opened`. */
  async open(token: string, now = Date.now()): Promise<OpenDOResult> {
    return this.serialize(async () => {
      const state = await this.load();
      if (!state || isExpired(state, now)) {
        return { ok: false, reason: 'not_found' };
      }
      // v4 supports live cut-through opening while status === 'uploading' once manifest is committed; v3 requires status === 'complete'.
      if (state.record.v === 4) {
        if (!state.record.manifest) return { ok: false, reason: 'not_found' };
      } else if (state.record.status !== 'complete') {
        return { ok: false, reason: 'not_found' };
      }
      const { claim } = state;
      if (state.record.once) {
        if (usedUp(claim, token, now)) return { ok: false, reason: 'used' };
        if (claim?.phase === 'held' && claim.token !== token) {
          const waitMs = claim.lastSeen + CLAIM_IDLE_MS - now;
          if (waitMs > 0) return { ok: false, reason: 'in_use', waitMs };
        }
      }
      if (!state.opened) {
        const alarmAt =
          state.record.status === 'complete' ? Date.parse(state.record.expiresAt!) + HOUR_MS : state.uploadExpiresAt;
        await this.save({ ...state, opened: true }, alarmAt);
      }
      return state.record.v === 4
        ? { ok: true, record: state.record, uploadedParts: state.uploadedParts ?? [] }
        : { ok: true, record: state.record };
    });
  }

  /**
   * Claims the payload for `GET /api/v3/files/:id/payload`.
   * Validates `rangeHeader` BEFORE mutating any one-download claim so invalid
   * 416 ranges never acquire a 2-minute lock.
   */
  async claim(token: string, rangeHeader: string | null = null, now = Date.now()): Promise<ClaimDOResult> {
    return this.serialize(async () => {
      const state = await this.load();
      if (!state || state.record.status !== 'complete' || isExpired(state, now)) {
        return { ok: false, reason: 'not_found' };
      }
      if (isRangeUnsatisfiable(rangeHeader, state.record.ctSize)) {
        return { ok: false, reason: 'unsatisfiable', ctSize: state.record.ctSize };
      }
      if (!state.record.once) {
        return { ok: true, record: state.record };
      }
      const { claim } = state;
      if (claim?.phase === 'closed' || usedUp(claim, token, now)) return { ok: false, reason: 'used' };
      if (claim?.phase === 'done') return { ok: true, record: state.record };
      const mine = claim?.token === token;
      if (claim && !mine) {
        const waitMs = claim.lastSeen + CLAIM_IDLE_MS - now;
        if (waitMs > 0) return { ok: false, reason: 'in_use', waitMs };
      }
      const served = claim && mine ? claim.served : [];
      const expiresAtMs = Date.parse(state.record.expiresAt!);
      await this.save(
        { ...state, claim: { phase: 'held', token, lastSeen: now, served } },
        expiresAtMs + HOUR_MS,
      );
      return { ok: true, record: state.record };
    });
  }

  /**
   * Records bytes `[from, to)` served on a one-download link.
   * Checks `expectedR2Key` and uses the authoritative stored `ctSize` so a
   * delayed report from a deleted upload can never affect a replacement share.
   */
  async served(token: string, expectedR2Key: string, [from, to]: Span, now = Date.now()): Promise<boolean> {
    return this.serialize(async () => {
      const state = await this.load();
      if (!state || state.deleting || state.record.r2Key !== expectedR2Key || isExpired(state, now)) {
        return false;
      }
      if (state.record.v === 4) {
        if (!state.record.manifest) return false;
      } else if (state.record.status !== 'complete') {
        return false;
      }
      const { claim } = state;
      if (!claim || claim.phase === 'closed' || claim.token !== token) return false;
      if (claim.phase === 'done') return true;
      const served = to > from ? addSpan(claim.served, [from, to]) : claim.served;
      const all = served.length === 1 && served[0][0] === 0 && served[0][1] >= state.record.ctSize;
      const alarmAt =
        state.record.status === 'complete' ? Date.parse(state.record.expiresAt!) + HOUR_MS : state.uploadExpiresAt;
      await this.save(
        all
          ? {
              ...state,
              downloaded: true,
              claim: token === '' ? { phase: 'done', token, at: now } : { phase: 'done', token },
            }
          : { ...state, claim: { ...claim, lastSeen: now, served } },
        alarmAt,
      );
      return true;
    });
  }

  /** Marks a share as received. On `once` links, closes the claim and returns `deleteR2Key` / `deletePartKeys` for immediate deletion. */
  async received(token: string, now = Date.now()): Promise<{ ok: boolean; deleteR2Key?: string; deletePartKeys?: string[] }> {
    return this.serialize(async () => {
      const state = await this.load();
      if (!state || isExpired(state, now)) {
        return { ok: false };
      }
      if (state.record.v === 4) {
        if (!state.record.manifest) return { ok: false };
      } else if (state.record.status !== 'complete') {
        return { ok: false };
      }
      const alarmAt =
        state.record.status === 'complete' ? Date.parse(state.record.expiresAt!) + HOUR_MS : state.uploadExpiresAt;
      if (!state.record.once) {
        if (!state.downloaded) {
          await this.save({ ...state, downloaded: true }, alarmAt);
        }
        return { ok: true };
      }
      const { claim } = state;
      if (token === '' || !claim || claim.phase === 'closed' || claim.token !== token) {
        return { ok: true };
      }
      const { oprfKey: _shred, ...rest } = state;
      await this.save(
        { ...rest, downloaded: true, claim: { phase: 'closed' } },
        alarmAt,
      );
      this.closeAllSockets(1000, 'closed');
      return {
        ok: true,
        deleteR2Key: state.record.r2Key,
        ...(state.r2PartKeys && state.r2PartKeys.length > 0 ? { deletePartKeys: state.r2PartKeys } : {}),
      };
    });
  }
}

export function shareDO(env: Env, id: string): DurableObjectStub<ShareDO> | null {
  return env.SHARE_DO ? env.SHARE_DO.get(env.SHARE_DO.idFromName(id)) : null;
}

export function toClaimResult(res: { ok: false; reason: 'used' } | { ok: false; reason: 'in_use'; waitMs: number }): ClaimResult {
  return res;
}

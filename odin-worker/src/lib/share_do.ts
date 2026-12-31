import { DurableObject } from 'cloudflare:workers';
import type { Env, FileRecord } from '../types';
import { addSpan, CLAIM_IDLE_MS, NO_TOKEN_GRACE_MS, type ClaimResult } from './share_state';
import { UPLOAD_TTL_S } from './v3';

const HOUR_MS = 3_600_000;

type Span = [from: number, to: number];

type Claim =
  | { phase: 'held'; token: string; lastSeen: number; served: Span[] }
  | { phase: 'done'; token: string; at?: number }
  | { phase: 'closed' };

export interface ShareDOState {
  record: FileRecord;
  /** Epoch ms after which an `uploading` record is considered expired. */
  uploadExpiresAt: number;
  opened: boolean;
  downloaded: boolean;
  claim?: Claim;
  /** Extra R2 keys (e.g. v4 independent part objects) to delete on expiry or manual delete. */
  r2PartKeys?: string[];
  r2Deleted?: boolean;
}

export type ReserveResult =
  | { ok: true; existingToAbort?: { r2Key: string; uploadId: string }; alreadyCountedFree: boolean }
  | { ok: false; reason: 'taken' };

export type SingleCheckResult =
  | { ok: true; action: 'proceed'; existingToAbort?: { r2Key: string; uploadId: string }; alreadyCountedFree: boolean }
  | { ok: true; action: 'replay'; expiresAt: string }
  | { ok: false; reason: 'taken' };

export type OpenDOResult =
  | { ok: true; record: FileRecord }
  | { ok: false; reason: 'not_found' }
  | { ok: false; reason: 'used' }
  | { ok: false; reason: 'in_use'; waitMs: number };

export type ClaimDOResult =
  | { ok: true; record: FileRecord }
  | { ok: false; reason: 'not_found' }
  | { ok: false; reason: 'used' }
  | { ok: false; reason: 'in_use'; waitMs: number };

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
  if (s.record.status === 'complete') {
    return !(Date.parse(s.record.expiresAt ?? '') > now);
  }
  return now >= s.uploadExpiresAt;
}

/**
 * Strongly consistent single-actor Durable Object per share id.
 *
 * Replaces the split between eventually-consistent KV (`FileRecord`) and
 * `ShareState` DO, eliminating 60s KV propagation gaps, wantedId TOCTOU races,
 * complete-vs-delete KV races, and out-of-band lifecycle leaks (via exact
 * alarm-driven R2 cleanup).
 *
 * Privacy invariant: never stores an IP address, reader timestamp, count, or
 * customer id. On normal links, `claim` stays undefined so no downloader token
 * is ever persisted.
 */
export class ShareDO extends DurableObject<Env> {
  private async load(): Promise<ShareDOState | null> {
    return (await this.ctx.storage.get<ShareDOState>('share')) ?? null;
  }

  private async save(state: ShareDOState, alarmAtMs: number): Promise<void> {
    await this.ctx.storage.put('share', state);
    await this.ctx.storage.setAlarm(alarmAtMs);
  }

  private async deleteR2Objects(state: ShareDOState): Promise<void> {
    if (state.r2Deleted) return;
    const { record } = state;
    const tasks: Promise<unknown>[] = [];
    if (record.status === 'uploading' && record.uploadId) {
      tasks.push(this.env.R2_BUCKET.resumeMultipartUpload(record.r2Key, record.uploadId).abort().catch(() => {}));
    }
    if (record.r2Key) {
      tasks.push(this.env.R2_BUCKET.delete(record.r2Key).catch(() => {}));
    }
    if (state.r2PartKeys && state.r2PartKeys.length > 0) {
      // R2 delete accepts up to 1,000 keys per batch.
      for (let i = 0; i < state.r2PartKeys.length; i += 1000) {
        tasks.push(this.env.R2_BUCKET.delete(state.r2PartKeys.slice(i, i + 1000)).catch(() => {}));
      }
    }
    await Promise.all(tasks);
  }

  /** Automatically cleans up R2 ciphertext and DO state when an upload times out or a link expires. */
  async alarm(): Promise<void> {
    const state = await this.load();
    if (state) {
      await this.deleteR2Objects(state);
    }
    await this.ctx.storage.deleteAll();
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
    const sameClient = taken.status === 'uploading' && taken.salt === meta.salt && taken.manifest === meta.manifest;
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
   * Atomically stores a new uploading record. Rejects with `taken` if another
   * client claimed this id in the meantime.
   */
  async putUploading(record: FileRecord, now = Date.now()): Promise<ReserveResult> {
    const existing = await this.load();
    let existingToAbort: { r2Key: string; uploadId: string } | undefined;
    let alreadyCountedFree = false;
    if (existing && !isExpired(existing, now)) {
      const sameClient =
        existing.record.status === 'uploading' &&
        existing.record.salt === record.salt &&
        existing.record.manifest === record.manifest;
      if (!sameClient) {
        return { ok: false, reason: 'taken' };
      }
      alreadyCountedFree = existing.record.tier === 'free' && record.ctSize <= existing.record.ctSize;
      if (existing.record.uploadId) {
        existingToAbort = { r2Key: existing.record.r2Key, uploadId: existing.record.uploadId };
      }
    } else if (existing) {
      // Stale expired record: clean up old R2 bytes before reusing the slot.
      await this.deleteR2Objects(existing);
    }

    const uploadExpiresAt = now + UPLOAD_TTL_S * 1000;
    await this.save(
      {
        record,
        uploadExpiresAt,
        opened: false,
        downloaded: false,
      },
      uploadExpiresAt,
    );
    return { ok: true, existingToAbort, alreadyCountedFree };
  }

  /** Atomically stores a completed single-shot upload record. */
  async putComplete(record: FileRecord, now = Date.now()): Promise<{ ok: true } | { ok: false; reason: 'taken' }> {
    const existing = await this.load();
    if (existing && !isExpired(existing, now)) {
      const sameClient =
        existing.record.status === 'uploading' &&
        existing.record.salt === record.salt &&
        existing.record.manifest === record.manifest;
      if (!sameClient) {
        return { ok: false, reason: 'taken' };
      }
      if (existing.record.uploadId) {
        await this.env.R2_BUCKET.resumeMultipartUpload(existing.record.r2Key, existing.record.uploadId)
          .abort()
          .catch(() => {});
      }
    } else if (existing) {
      await this.deleteR2Objects(existing);
    }

    const expiresAtMs = Date.parse(record.expiresAt ?? '');
    await this.save(
      {
        record,
        uploadExpiresAt: expiresAtMs,
        opened: false,
        downloaded: false,
      },
      expiresAtMs + HOUR_MS,
    );
    return { ok: true };
  }

  /**
   * Atomically transitions an uploading record to `complete`.
   * Returns `deleted` if a DELETE removed the share while R2 was finalizing,
   * or `already_complete` on idempotent retry.
   */
  async markComplete(
    uploadId: string,
    expiresAt: string,
    now = Date.now(),
  ): Promise<
    | { ok: true; record: FileRecord; transitioned: boolean }
    | { ok: false; reason: 'not_found' }
  > {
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
  }

  /** Atomically removes the share record and returns the removed record for R2 cleanup. */
  async deleteRecord(): Promise<FileRecord | null> {
    const state = await this.load();
    await this.ctx.storage.deleteAlarm();
    await this.ctx.storage.deleteAll();
    return state?.record ?? null;
  }

  /** Sender status check: returns only two booleans (`opened`, `downloaded`) after ownerHash verification. */
  async status(now = Date.now()): Promise<{ record: FileRecord; opened: boolean; downloaded: boolean } | null> {
    const state = await this.load();
    if (!state || isExpired(state, now)) return null;
    return { record: state.record, opened: state.opened, downloaded: state.downloaded };
  }

  /** Someone opened `GET /api/v3/files/:id`. Checks expiry, one-download claim, and marks `opened`. */
  async open(token: string, now = Date.now()): Promise<OpenDOResult> {
    const state = await this.load();
    if (!state || state.record.status !== 'complete' || isExpired(state, now)) {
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
      const expiresAtMs = Date.parse(state.record.expiresAt!);
      await this.save({ ...state, opened: true }, expiresAtMs + HOUR_MS);
    }
    return { ok: true, record: state.record };
  }

  /** Claims the payload for `GET /api/v3/files/:id/payload`. For normal links returns record without storing token. */
  async claim(token: string, now = Date.now()): Promise<ClaimDOResult> {
    const state = await this.load();
    if (!state || state.record.status !== 'complete' || isExpired(state, now)) {
      return { ok: false, reason: 'not_found' };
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
  }

  /** Records bytes `[from, to)` served on a one-download link. Returns false once `token` lost ownership. */
  async served(token: string, [from, to]: Span, size: number, now = Date.now()): Promise<boolean> {
    const state = await this.load();
    if (!state || state.record.status !== 'complete') return false;
    const { claim } = state;
    if (!claim || claim.phase === 'closed' || claim.token !== token) return false;
    if (claim.phase === 'done') return true;
    const served = to > from ? addSpan(claim.served, [from, to]) : claim.served;
    const all = served.length === 1 && served[0][0] === 0 && served[0][1] >= size;
    const expiresAtMs = Date.parse(state.record.expiresAt!);
    await this.save(
      all
        ? {
            ...state,
            downloaded: true,
            claim: token === '' ? { phase: 'done', token, at: now } : { phase: 'done', token },
          }
        : { ...state, claim: { ...claim, lastSeen: now, served } },
      expiresAtMs + HOUR_MS,
    );
    return true;
  }

  /** Marks a share as received. On `once` links, closes the claim and returns `{ closed: true, r2Key }` for immediate deletion. */
  async received(token: string, now = Date.now()): Promise<{ ok: boolean; deleteR2Key?: string }> {
    const state = await this.load();
    if (!state || state.record.status !== 'complete' || isExpired(state, now)) {
      return { ok: false };
    }
    const expiresAtMs = Date.parse(state.record.expiresAt!);
    if (!state.record.once) {
      if (!state.downloaded) {
        await this.save({ ...state, downloaded: true }, expiresAtMs + HOUR_MS);
      }
      return { ok: true };
    }
    const { claim } = state;
    if (token === '' || !claim || claim.phase === 'closed' || claim.token !== token) {
      return { ok: true };
    }
    await this.save(
      { ...state, downloaded: true, r2Deleted: true, claim: { phase: 'closed' } },
      expiresAtMs + HOUR_MS,
    );
    return { ok: true, deleteR2Key: state.record.r2Key };
  }
}

export function shareDO(env: Env, id: string): DurableObjectStub<ShareDO> | null {
  return env.SHARE_DO ? env.SHARE_DO.get(env.SHARE_DO.idFromName(id)) : null;
}

export function toClaimResult(res: { ok: false; reason: 'used' } | { ok: false; reason: 'in_use'; waitMs: number }): ClaimResult {
  return res;
}

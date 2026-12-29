import { DurableObject } from 'cloudflare:workers';
import type { Env, FileRecord } from '../types';

/** A quiet claim is free for someone else after this long, so a person who gives up doesn't use up the link. */
export const CLAIM_IDLE_MS = 120_000;
/** How long clients without a token may ask again for bytes that were sent but never arrived. */
export const NO_TOKEN_GRACE_MS = 60_000;
const HOUR_MS = 3_600_000;

type Span = [from: number, to: number];

/** Who has the only download. Every request without a token counts as the same downloader, token ''. */
type Claim =
  | { phase: 'held'; token: string; lastSeen: number; served: Span[] }
  /** Every byte was handed out. The tail may still be lost on the way, so the same downloader may ask again. */
  | { phase: 'done'; token: string; at?: number }
  /** The client has the file. */
  | { phase: 'closed' };

interface Saved {
  opened: boolean;
  downloaded: boolean;
  claim?: Claim;
}

export type ClaimResult = { ok: true } | { ok: false; reason: 'used' } | { ok: false; reason: 'in_use'; waitMs: number };

export function addSpan(spans: Span[], [from, to]: Span): Span[] {
  if (to <= from) return spans;
  const out: Span[] = [];
  for (const s of [...spans, [from, to] as Span].sort((a, b) => a[0] - b[0])) {
    const last = out[out.length - 1];
    if (last && s[0] <= last[1]) last[1] = Math.max(last[1], s[1]);
    else out.push([s[0], s[1]]);
  }
  return out;
}

function usedUp(claim: Claim | undefined, token: string, now: number): boolean {
  if (claim?.phase === 'closed') return true;
  if (claim?.phase !== 'done') return false;
  return claim.token !== token || (token === '' && now - (claim.at ?? 0) >= NO_TOKEN_GRACE_MS);
}

/**
 * What the sender may know about one upload (opened, downloaded: yes or no), and the claim on a one-download
 * link. A Durable Object, not KV: two people must not both take the only download. Never store an address or
 * anything about a person here: the privacy policy promises that.
 *
 * Methods may read and then write without a lock: no other call runs while one waits for storage. Keep it that
 * way: never await anything but storage between the two.
 */
export class ShareState extends DurableObject<Env> {
  private async load(): Promise<Saved> {
    return (await this.ctx.storage.get<Saved>('state')) ?? { opened: false, downloaded: false };
  }

  private async save(state: Saved, expiresAt: number): Promise<void> {
    if ((await this.ctx.storage.getAlarm()) === null) await this.ctx.storage.setAlarm(expiresAt + HOUR_MS);
    await this.ctx.storage.put('state', state);
  }

  async alarm(): Promise<void> {
    await this.forget();
  }

  /** The link ended or was deleted. */
  async forget(): Promise<void> {
    await this.ctx.storage.deleteAlarm();
    await this.ctx.storage.deleteAll();
  }

  async status(): Promise<{ opened: boolean; downloaded: boolean }> {
    const { opened, downloaded } = await this.load();
    return { opened, downloaded };
  }

  /** Someone opened the link. Refuses with `in_use` while another token holds it, or `used` once it is gone. */
  async open(token: string, expiresAt: number, now: number): Promise<ClaimResult> {
    const state = await this.load();
    const { claim } = state;
    if (usedUp(claim, token, now)) return { ok: false, reason: 'used' };
    if (claim?.phase === 'held' && claim.token !== token) {
      const waitMs = claim.lastSeen + CLAIM_IDLE_MS - now;
      if (waitMs > 0) return { ok: false, reason: 'in_use', waitMs };
    }
    if (!state.opened) await this.save({ ...state, opened: true }, expiresAt);
    return { ok: true };
  }

  /** Takes the only download for [token], or goes on with it. */
  async claim(token: string, expiresAt: number, now: number): Promise<ClaimResult> {
    const state = await this.load();
    const { claim } = state;
    if (claim?.phase === 'closed' || usedUp(claim, token, now)) return { ok: false, reason: 'used' };
    if (claim?.phase === 'done') return { ok: true };
    const mine = claim?.token === token;
    if (claim && !mine) {
      const waitMs = claim.lastSeen + CLAIM_IDLE_MS - now;
      if (waitMs > 0) return { ok: false, reason: 'in_use', waitMs };
    }
    const served = claim && mine ? claim.served : [];
    await this.save({ ...state, claim: { phase: 'held', token, lastSeen: now, served } }, expiresAt);
    return { ok: true };
  }

  /**
   * Bytes [from, to) went out to [token]. Once all [size] bytes have, the link is closed to everyone else.
   * Returns false once [token] no longer owns the claim (someone else took over, or the link closed).
   */
  async served(token: string, [from, to]: Span, size: number, expiresAt: number, now: number): Promise<boolean> {
    const state = await this.load();
    const { claim } = state;
    if (!claim || claim.phase === 'closed' || claim.token !== token) return false;
    if (claim.phase === 'done') return true;
    const served = to > from ? addSpan(claim.served, [from, to]) : claim.served;
    const all = served.length === 1 && served[0][0] === 0 && served[0][1] >= size;
    await this.save(
      all
        ? {
            ...state,
            downloaded: true,
            claim: token === '' ? { phase: 'done', token, at: now } : { phase: 'done', token },
          }
        : { ...state, claim: { ...claim, lastSeen: now, served } },
      expiresAt,
    );
    return true;
  }

  /** A client saved the whole file. */
  async received(expiresAt: number): Promise<void> {
    const state = await this.load();
    if (!state.downloaded) await this.save({ ...state, downloaded: true }, expiresAt);
  }

  /** The same on a one-download link. False when [token] doesn't hold the claim, so it can't close the link. */
  async receivedOnce(token: string, expiresAt: number): Promise<boolean> {
    const state = await this.load();
    const { claim } = state;
    if (token === '' || !claim || claim.phase === 'closed' || claim.token !== token) return false;
    await this.save({ ...state, downloaded: true, claim: { phase: 'closed' } }, expiresAt);
    return true;
  }
}

/** Null without the binding. Named by the R2 key, so an id that is used again starts clean. */
export function shareState(env: Env, rec: FileRecord): DurableObjectStub<ShareState> | null {
  return env.SHARE_STATE ? env.SHARE_STATE.get(env.SHARE_STATE.idFromName(rec.r2Key)) : null;
}

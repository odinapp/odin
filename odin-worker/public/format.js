// Sizes, speeds and safe text, shared by the front page (send.js) and the receive page.

const UNSAFE_TEXT =
  /[\u0000-\u001f\u007f-\u009f\u00ad\u034f\u061c\u115f\u1160\u17b4\u17b5\u180e\u200b-\u200f\u2028\u2029\u202a-\u202e\u2060-\u206f\u3164\ufeff\uffa0\u{e0000}-\u{e007f}]/gu;

/** Same units as the app's formatBytes: base 1024, labelled KB/MB/GB. */
export function formatBytes(n) {
  if (!Number.isFinite(n) || !(n > 0)) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  const i = Math.max(0, Math.min(units.length - 1, Math.floor(Math.log(n) / Math.log(1024))));
  return i === 0 ? `${n} B` : `${(n / 1024 ** i).toFixed(1)} ${units[i]}`;
}

export function sanitizeDisplayText(value) {
  return String(value ?? '').replace(UNSAFE_TEXT, '');
}

/** "about 40 s left", "about 3 min left", "about 1 h 20 min left". Same as formatTimeLeft in transfer_rate.dart. */
export function formatTimeLeft(ms) {
  const s = Math.floor(ms / 1000);
  if (s < 5) return 'almost done';
  if (s < 60) return `about ${Math.ceil(s / 5) * 5} s left`;
  if (s < 3600) return `about ${Math.ceil(s / 60)} min left`;
  const h = Math.floor(s / 3600);
  const m = Math.ceil((s % 3600) / 60);
  return m === 0 || m === 60 ? `about ${m === 60 ? h + 1 : h} h left` : `about ${h} h ${m} min left`;
}

/**
 * Speed and time left, ported from TransferRate in packages/odin_core/lib/src/utils/transfer_rate.dart:
 * an exponential moving average over about `windowMs`, so one slow or fast chunk doesn't swing it.
 */
export class TransferRate {
  constructor(windowMs = 5000, clock = Date.now) {
    this.windowMs = windowMs;
    this.clock = clock;
    this.lastAt = null;
    this.lastBytes = 0;
    this.bytesPerSecond = null;
  }

  /** Records that `done` bytes are finished in total. */
  add(done) {
    const now = this.clock();
    const lastAt = this.lastAt;
    if (lastAt === null || done < this.lastBytes) {
      // First sample, or a restart from zero: start over.
      this.lastAt = now;
      this.lastBytes = done;
      if (lastAt !== null) this.bytesPerSecond = null;
      return;
    }
    const ms = now - lastAt;
    if (ms < 250) return; // Too close together to measure.
    const sample = ((done - this.lastBytes) * 1000) / ms;
    const weight = Math.min(1, Math.max(0, ms / this.windowMs));
    const previous = this.bytesPerSecond;
    this.bytesPerSecond = previous === null ? sample : previous + (sample - previous) * weight;
    this.lastAt = now;
    this.lastBytes = done;
  }

  /** Milliseconds left at the current speed, or null when unknown. */
  timeLeft(total) {
    const speed = this.bytesPerSecond;
    if (speed === null || speed <= 0 || total <= 0) return null;
    const left = Math.min(total, Math.max(0, total - this.lastBytes));
    return Math.round((left * 1000) / speed);
  }

  /** "12.3 MB/s · about 2 min left", or null until the speed is known. */
  describe(total) {
    if (this.lastAt !== null && this.lastBytes < total && this.clock() - this.lastAt > 10000) {
      return 'Waiting for the network…';
    }
    if (this.bytesPerSecond === null) return null;
    const left = this.timeLeft(total);
    const rate = `${formatBytes(Math.round(this.bytesPerSecond))}/s`;
    return left === null ? rate : `${rate} · ${formatTimeLeft(left)}`;
  }
}

/** "180.0 MB of 480.0 MB · 12.0 MB/s · about 2 min left". */
export function progressText(done, total, rate) {
  const stats = rate?.describe(total);
  return `${formatBytes(done)} of ${formatBytes(total)}${stats ? ` · ${stats}` : ''}`;
}

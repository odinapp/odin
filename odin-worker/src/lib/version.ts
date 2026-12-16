const VERSION = /^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$/;
const DIGITS = /^\d+$/;

interface ParsedVersion {
  core: [number, number, number];
  pre: string[] | null;
}

function parseSemver(raw: string | null | undefined): ParsedVersion | null {
  const m = VERSION.exec((raw ?? '').trim());
  if (!m) return null;
  const major = Number(m[1]);
  const minor = Number(m[2]);
  const patch = Number(m[3]);
  if (!Number.isSafeInteger(major) || !Number.isSafeInteger(minor) || !Number.isSafeInteger(patch)) return null;
  if (major === 0 && minor === 0 && patch === 0) return null;
  return { core: [major, minor, patch], pre: m[4] ? m[4].split('.') : null };
}

function comparePreId(a: string, b: string): number {
  const aNum = DIGITS.test(a);
  const bNum = DIGITS.test(b);
  if (aNum && bNum) {
    const an = a.replace(/^0+/, '') || '0';
    const bn = b.replace(/^0+/, '') || '0';
    if (an.length !== bn.length) return an.length < bn.length ? -1 : 1;
    return an < bn ? -1 : an > bn ? 1 : 0;
  }
  if (aNum !== bNum) return aNum ? -1 : 1;
  return a < b ? -1 : a > b ? 1 : 0;
}

function comparePre(a: string[] | null, b: string[] | null): number {
  if (a === null && b === null) return 0;
  if (a === null) return 1;
  if (b === null) return -1;
  const len = Math.min(a.length, b.length);
  for (let i = 0; i < len; i++) {
    const cmp = comparePreId(a[i], b[i]);
    if (cmp !== 0) return cmp;
  }
  return a.length < b.length ? -1 : a.length > b.length ? 1 : 0;
}

/** "2.0.1", "2.0.1-rc.1" or "2.0.1+9" to [2, 0, 1]. Build metadata is ignored; 0.0.0 and non-semver strings are null. */
export function parseVersion(raw: string | null | undefined): [number, number, number] | null {
  return parseSemver(raw)?.core ?? null;
}

/** True only when both parse and `version` is lower than `min`. Unparseable input is never blocked. */
export function isBelowMin(version: string | null | undefined, min: string | null | undefined): boolean {
  const v = parseSemver(version);
  const lo = parseSemver(min);
  if (!v || !lo) return false;
  for (let i = 0; i < 3; i++) if (v.core[i] !== lo.core[i]) return v.core[i] < lo.core[i];
  return comparePre(v.pre, lo.pre) < 0;
}

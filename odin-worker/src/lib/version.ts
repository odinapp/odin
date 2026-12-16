const VERSION = /^(\d+)\.(\d+)\.(\d+)(?:\+\d+)?$/;

/** "2.0.1" or "2.0.1+9" to [2, 0, 1]. The build number is ignored. Anything else (the CLI's "odin-cli/0.1.0") is null. */
export function parseVersion(raw: string | null | undefined): [number, number, number] | null {
  const m = VERSION.exec((raw ?? '').trim());
  return m ? [Number(m[1]), Number(m[2]), Number(m[3])] : null;
}

/** True only when both parse and `version` is lower than `min`. Unparseable input is never blocked. */
export function isBelowMin(version: string | null | undefined, min: string | null | undefined): boolean {
  const v = parseVersion(version);
  const lo = parseVersion(min);
  if (!v || !lo) return false;
  for (let i = 0; i < 3; i++) if (v[i] !== lo[i]) return v[i] < lo[i];
  return false;
}

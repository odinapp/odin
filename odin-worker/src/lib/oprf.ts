/**
 * Zero-dependency P-256 (secp256r1) Oblivious Pseudorandom Function (OPRF)
 * for rate-limited spoken 5-word share codes.
 *
 * Security properties:
 * - Server evaluates E = k * B using a per-share ephemeral scalar k stored ONLY
 *   in ShareDO SQLite and shredded on expiry, deletion, or after MAX_OPRF_ATTEMPTS.
 * - Server never learns the 5 words (blinded by random r); client never learns k.
 * - Decompression strictly verifies x < p and y^2 === x^3 - 3x + b (mod p),
 *   preventing invalid-curve attacks.
 * - Fixed-iteration 256-bit Montgomery ladder over JS BigInt (note: JS BigInt
 *   and point-at-infinity short-circuits are not hardware constant-time; this is
 *   paired with per-share ephemeral scalars capped at MAX_OPRF_ATTEMPTS over HTTP
 *   and should not be reused for long-lived keys).
 */

export const MAX_OPRF_ATTEMPTS = 10;

const P = 0xffffffff00000001000000000000000000000000ffffffffffffffffffffffffn;
const A = P - 3n;
const B = 0x5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604bn;
export const P256_N = 0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551n;
const SQRT_EXP = (P + 1n) >> 2n; // P === 3 (mod 4)

export interface P256Point {
  x: bigint;
  y: bigint;
  inf?: boolean;
}

const INF: P256Point = { x: 0n, y: 0n, inf: true };
const TE = new TextEncoder();

function mod(a: bigint, m = P): bigint {
  const r = a % m;
  return r >= 0n ? r : r + m;
}

function modPow(base: bigint, exp: bigint, m = P): bigint {
  let result = 1n;
  let b = mod(base, m);
  let e = exp;
  while (e > 0n) {
    if ((e & 1n) === 1n) result = (result * b) % m;
    b = (b * b) % m;
    e >>= 1n;
  }
  return result;
}

export function modInv(a: bigint, m = P): bigint {
  const v = mod(a, m);
  if (v === 0n) throw new RangeError('zero has no modular inverse');
  return modPow(v, m - 2n, m);
}

export function bytesToBigInt(bytes: Uint8Array): bigint {
  let n = 0n;
  for (const b of bytes) n = (n << 8n) | BigInt(b);
  return n;
}

export function bigIntToBytes32(n: bigint): Uint8Array {
  const out = new Uint8Array(32);
  let v = n;
  for (let i = 31; i >= 0; i--) {
    out[i] = Number(v & 0xffn);
    v >>= 8n;
  }
  return out;
}

function pointAdd(p1: P256Point, p2: P256Point): P256Point {
  if (p1.inf) return p2;
  if (p2.inf) return p1;
  if (p1.x === p2.x) {
    if (mod(p1.y + p2.y) === 0n) return INF;
    return pointDouble(p1);
  }
  const lam = mod(mod(p2.y - p1.y) * modInv(p2.x - p1.x));
  const x3 = mod(lam * lam - p1.x - p2.x);
  const y3 = mod(lam * (p1.x - x3) - p1.y);
  return { x: x3, y: y3 };
}

function pointDouble(p1: P256Point): P256Point {
  if (p1.inf || p1.y === 0n) return INF;
  const lam = mod(mod(3n * p1.x * p1.x + A) * modInv(2n * p1.y));
  const x3 = mod(lam * lam - 2n * p1.x);
  const y3 = mod(lam * (p1.x - x3) - p1.y);
  return { x: x3, y: y3 };
}

/** 256-bit Montgomery ladder scalar multiplication on P-256 (fixed 256 iterations; not hardware constant-time in JS BigInt). */
export function scalarMul(point: P256Point, scalar: bigint): P256Point {
  const k = mod(scalar, P256_N);
  if (k === 0n || point.inf) return INF;
  let r0: P256Point = INF;
  let r1: P256Point = point;
  for (let bit = 255; bit >= 0; bit--) {
    if (((k >> BigInt(bit)) & 1n) === 0n) {
      r1 = pointAdd(r0, r1);
      r0 = pointDouble(r0);
    } else {
      r0 = pointAdd(r0, r1);
      r1 = pointDouble(r1);
    }
  }
  return r0;
}

export function compressPoint(pt: P256Point): Uint8Array {
  if (pt.inf) throw new Error('cannot compress point at infinity');
  const out = new Uint8Array(33);
  out[0] = (pt.y & 1n) === 0n ? 0x02 : 0x03;
  out.set(bigIntToBytes32(pt.x), 1);
  return out;
}

/** Strictly decompresses a 33-byte SEC1 compressed P-256 point, rejecting invalid curve points. */
export function decompressPoint(bytes: Uint8Array): P256Point {
  if (bytes.byteLength !== 33) throw new Error('invalid compressed point length');
  const prefix = bytes[0];
  if (prefix !== 0x02 && prefix !== 0x03) throw new Error('invalid compressed point prefix');
  const x = bytesToBigInt(bytes.subarray(1));
  if (x >= P) throw new Error('point x out of field range');
  const rhs = mod(mod(x * x) * x + A * x + B);
  let y = modPow(rhs, SQRT_EXP);
  if (mod(y * y) !== rhs) throw new Error('point not on P-256 curve');
  const wantOdd = prefix === 0x03;
  if (((y & 1n) === 1n) !== wantOdd) y = P - y;
  return { x, y };
}

/** Generates a uniform non-zero scalar in [1, P256_N - 1]. */
export function randomScalar(): bigint {
  const buf = new Uint8Array(32);
  for (;;) {
    crypto.getRandomValues(buf);
    const k = bytesToBigInt(buf);
    if (k >= 1n && k < P256_N) return k;
  }
}

export function scalarToHex(k: bigint): string {
  return k.toString(16).padStart(64, '0');
}

export function hexToScalar(hexStr: string): bigint {
  if (!/^[0-9a-f]{64}$/i.test(hexStr)) throw new Error('invalid scalar hex');
  const k = BigInt(`0x${hexStr}`);
  if (k < 1n || k >= P256_N) throw new Error('scalar out of range');
  return k;
}

async function sha256(data: Uint8Array): Promise<Uint8Array> {
  return new Uint8Array(await crypto.subtle.digest('SHA-256', data));
}

/** Deterministic try-and-increment hash-to-curve on P-256 with domain separation. */
export async function hashToPoint(input: string): Promise<P256Point> {
  const domain = TE.encode(`odin/v4/oprf/h2c\0${input}`);
  const buf = new Uint8Array(domain.byteLength + 1);
  buf.set(domain, 0);
  for (let ctr = 0; ctr < 256; ctr++) {
    buf[domain.byteLength] = ctr;
    const h = await sha256(buf);
    const x = bytesToBigInt(h);
    if (x >= P) continue;
    const rhs = mod(mod(x * x) * x + A * x + B);
    let y = modPow(rhs, SQRT_EXP);
    if (mod(y * y) !== rhs) continue;
    if ((y & 1n) === 1n) y = P - y; // canonical even y
    return { x, y };
  }
  throw new Error('hashToPoint failed');
}

function assertValidScalar(s: bigint): void {
  if (typeof s !== 'bigint' || s < 1n || s >= P256_N) {
    throw new RangeError('OPRF scalar must satisfy 1 <= scalar < P256_N');
  }
}

/** Client step 1: blind input into 33-byte compressed SEC1 point B = r * H(input). */
export async function oprfBlind(
  input: string,
  scalar?: bigint,
): Promise<{ blindScalar: bigint; blinded: Uint8Array }> {
  const r = scalar !== undefined ? (assertValidScalar(scalar), scalar) : randomScalar();
  const pt = await hashToPoint(input);
  const blinded = compressPoint(scalarMul(pt, r));
  return { blindScalar: r, blinded };
}

/** Server step 2: validate B on P-256 and compute E = k * B. */
export function oprfEvaluate(blindedBytes: Uint8Array, serverScalar: bigint): Uint8Array {
  assertValidScalar(serverScalar);
  const Bpt = decompressPoint(blindedBytes);
  const E = scalarMul(Bpt, serverScalar);
  if (E.inf) throw new Error('degenerate OPRF evaluation');
  return compressPoint(E);
}

/** Client step 3: unblind E with r^-1 and finalize 32-byte OPRF output via SHA-256. */
export async function oprfFinalize(
  input: string,
  blindScalar: bigint,
  evaluatedBytes: Uint8Array,
): Promise<Uint8Array> {
  assertValidScalar(blindScalar);
  const E = decompressPoint(evaluatedBytes);
  const rInv = modInv(blindScalar, P256_N);
  const U = scalarMul(E, rInv);
  if (U.inf) throw new Error('degenerate OPRF unblind');
  const uBytes = compressPoint(U);
  const prefix = TE.encode(`odin/v4/oprf/finalize\0${input}`);
  const buf = new Uint8Array(prefix.byteLength + uBytes.byteLength);
  buf.set(prefix, 0);
  buf.set(uBytes, prefix.byteLength);
  return sha256(buf);
}

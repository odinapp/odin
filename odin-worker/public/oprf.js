// Zero-dependency browser P-256 OPRF client (mirrors odin-worker/src/lib/oprf.ts & packages/odin_core/lib/src/oprf.dart).
const P = 0xffffffff00000001000000000000000000000000ffffffffffffffffffffffffn;
const A = P - 3n;
const B = 0x5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604bn;
export const P256_N = 0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551n;
const SQRT_EXP = (P + 1n) >> 2n;
const INF = { x: 0n, y: 0n, inf: true };
const TE = new TextEncoder();

const mod = (a, m = P) => {
  const r = a % m;
  return r >= 0n ? r : r + m;
};

function modPow(base, exp, m = P) {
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

const modInv = (a, m = P) => {
  const v = mod(a, m);
  if (v === 0n) throw new RangeError('zero has no modular inverse');
  return modPow(v, m - 2n, m);
};

function bytesToBigInt(bytes) {
  let n = 0n;
  for (const b of bytes) n = (n << 8n) | BigInt(b);
  return n;
}

function bigIntToBytes32(n) {
  const out = new Uint8Array(32);
  let v = n;
  for (let i = 31; i >= 0; i--) {
    out[i] = Number(v & 0xffn);
    v >>= 8n;
  }
  return out;
}

function pointDouble(p1) {
  if (p1.inf || p1.y === 0n) return INF;
  const lam = mod(mod(3n * p1.x * p1.x + A) * modInv(2n * p1.y));
  const x3 = mod(lam * lam - 2n * p1.x);
  const y3 = mod(lam * (p1.x - x3) - p1.y);
  return { x: x3, y: y3 };
}

function pointAdd(p1, p2) {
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

function scalarMul(point, scalar) {
  const k = mod(scalar, P256_N);
  if (k === 0n || point.inf) return INF;
  let r0 = INF;
  let r1 = point;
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

function compressPoint(pt) {
  if (pt.inf) throw new Error('cannot compress point at infinity');
  const out = new Uint8Array(33);
  out[0] = (pt.y & 1n) === 0n ? 0x02 : 0x03;
  out.set(bigIntToBytes32(pt.x), 1);
  return out;
}

function decompressPoint(bytes) {
  if (bytes.byteLength !== 33) throw new Error('invalid compressed point length');
  const prefix = bytes[0];
  if (prefix !== 0x02 && prefix !== 0x03) throw new Error('invalid compressed point prefix');
  const x = bytesToBigInt(bytes.subarray(1));
  if (x >= P) throw new Error('point x out of field range');
  const rhs = mod(mod(x * x) * x + A * x + B);
  let y = modPow(rhs, SQRT_EXP);
  if (mod(y * y) !== rhs) throw new Error('point not on P-256 curve');
  if (((y & 1n) === 1n) !== (prefix === 0x03)) y = P - y;
  return { x, y };
}

function randomScalar() {
  const buf = new Uint8Array(32);
  for (;;) {
    crypto.getRandomValues(buf);
    const k = bytesToBigInt(buf);
    if (k >= 1n && k < P256_N) return k;
  }
}

async function sha256(data) {
  return new Uint8Array(await crypto.subtle.digest('SHA-256', data));
}

export async function hashToPoint(input) {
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
    if ((y & 1n) === 1n) y = P - y;
    return { x, y };
  }
  throw new Error('hashToPoint failed');
}

function assertValidScalar(s) {
  if (typeof s !== 'bigint' || s < 1n || s >= P256_N) {
    throw new RangeError('OPRF scalar must satisfy 1 <= scalar < P256_N');
  }
}

export async function oprfBlind(input, scalar) {
  const r = scalar !== undefined ? (assertValidScalar(scalar), scalar) : randomScalar();
  const pt = await hashToPoint(input);
  return { blindScalar: r, blinded: compressPoint(scalarMul(pt, r)) };
}

export async function oprfFinalize(input, blindScalar, evaluatedBytes) {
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

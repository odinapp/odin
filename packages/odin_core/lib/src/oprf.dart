import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto_hash;

/// Zero-dependency P-256 (secp256r1) Oblivious Pseudorandom Function (OPRF)
/// matching `odin-worker/src/lib/oprf.ts` and `odin-worker/public/oprf.js`
/// bit-for-bit.
final BigInt _p = BigInt.parse(
  'ffffffff00000001000000000000000000000000ffffffffffffffffffffffff',
  radix: 16,
);
final BigInt _a = _p - BigInt.from(3);
final BigInt _b = BigInt.parse(
  '5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b',
  radix: 16,
);
final BigInt p256Order = BigInt.parse(
  'ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551',
  radix: 16,
);
final BigInt _sqrtExp = (_p + BigInt.one) >> 2;

final class P256Point {
  const P256Point(this.x, this.y, {this.inf = false});
  const P256Point.infinity() : x = null, y = null, inf = true;

  final BigInt? x;
  final BigInt? y;
  final bool inf;
}

const _inf = P256Point.infinity();

BigInt _mod(BigInt v, [BigInt? m]) {
  final modulus = m ?? _p;
  final r = v % modulus;
  return r.isNegative ? r + modulus : r;
}

BigInt _modInv(BigInt a, [BigInt? m]) {
  final modulus = m ?? _p;
  final v = _mod(a, modulus);
  if (v == BigInt.zero) {
    throw RangeError('zero has no modular inverse');
  }
  return v.modInverse(modulus);
}

BigInt _bytesToBigInt(Uint8List bytes) {
  var n = BigInt.zero;
  for (final b in bytes) {
    n = (n << 8) | BigInt.from(b);
  }
  return n;
}

Uint8List _bigIntToBytes32(BigInt n) {
  final out = Uint8List(32);
  var v = n;
  for (var i = 31; i >= 0; i--) {
    out[i] = (v & BigInt.from(0xff)).toInt();
    v >>= 8;
  }
  return out;
}

P256Point _pointDouble(P256Point p1) {
  if (p1.inf || p1.y == BigInt.zero) return _inf;
  final x1 = p1.x!;
  final y1 = p1.y!;
  final lam = _mod(
    _mod(BigInt.from(3) * x1 * x1 + _a) * _modInv(BigInt.two * y1),
  );
  final x3 = _mod(lam * lam - BigInt.two * x1);
  final y3 = _mod(lam * (x1 - x3) - y1);
  return P256Point(x3, y3);
}

P256Point _pointAdd(P256Point p1, P256Point p2) {
  if (p1.inf) return p2;
  if (p2.inf) return p1;
  final x1 = p1.x!;
  final y1 = p1.y!;
  final x2 = p2.x!;
  final y2 = p2.y!;
  if (x1 == x2) {
    if (_mod(y1 + y2) == BigInt.zero) return _inf;
    return _pointDouble(p1);
  }
  final lam = _mod(_mod(y2 - y1) * _modInv(x2 - x1));
  final x3 = _mod(lam * lam - x1 - x2);
  final y3 = _mod(lam * (x1 - x3) - y1);
  return P256Point(x3, y3);
}

P256Point _scalarMul(P256Point pt, BigInt scalar) {
  final k = _mod(scalar, p256Order);
  if (k == BigInt.zero || pt.inf) return _inf;
  var r0 = _inf;
  var r1 = pt;
  for (var bit = 255; bit >= 0; bit--) {
    if (((k >> bit) & BigInt.one) == BigInt.zero) {
      r1 = _pointAdd(r0, r1);
      r0 = _pointDouble(r0);
    } else {
      r0 = _pointAdd(r0, r1);
      r1 = _pointDouble(r1);
    }
  }
  return r0;
}

Uint8List compressP256Point(P256Point pt) {
  if (pt.inf) throw StateError('cannot compress point at infinity');
  final out = Uint8List(33);
  out[0] = pt.y!.isEven ? 0x02 : 0x03;
  out.setRange(1, 33, _bigIntToBytes32(pt.x!));
  return out;
}

P256Point decompressP256Point(Uint8List bytes) {
  if (bytes.length != 33) {
    throw const FormatException('invalid compressed point length');
  }
  final prefix = bytes[0];
  if (prefix != 0x02 && prefix != 0x03) {
    throw const FormatException('invalid compressed point prefix');
  }
  final x = _bytesToBigInt(Uint8List.sublistView(bytes, 1));
  if (x >= _p) {
    throw const FormatException('point x out of field range');
  }
  final rhs = _mod(_mod(x * x) * x + _a * x + _b);
  var y = rhs.modPow(_sqrtExp, _p);
  if (_mod(y * y) != rhs) {
    throw const FormatException('point not on P-256 curve');
  }
  final wantOdd = prefix == 0x03;
  if (y.isOdd != wantOdd) y = _p - y;
  return P256Point(x, y);
}

BigInt randomP256Scalar([Random? rng]) {
  final r = rng ?? Random.secure();
  final buf = Uint8List(32);
  while (true) {
    for (var i = 0; i < 32; i++) {
      buf[i] = r.nextInt(256);
    }
    final k = _bytesToBigInt(buf);
    if (k >= BigInt.one && k < p256Order) return k;
  }
}

Uint8List _sha256(List<int> data) =>
    Uint8List.fromList(crypto_hash.sha256.convert(data).bytes);

/// Deterministic try-and-increment hash-to-curve matching `hashToPoint` in JS/TS.
P256Point oprfHashToPoint(String input) {
  final domain = utf8.encode('odin/v4/oprf/h2c\x00$input');
  final buf = Uint8List(domain.length + 1);
  buf.setAll(0, domain);
  for (var ctr = 0; ctr < 256; ctr++) {
    buf[domain.length] = ctr;
    final h = _sha256(buf);
    final x = _bytesToBigInt(h);
    if (x >= _p) continue;
    final rhs = _mod(_mod(x * x) * x + _a * x + _b);
    var y = rhs.modPow(_sqrtExp, _p);
    if (_mod(y * y) != rhs) continue;
    if (y.isOdd) y = _p - y;
    return P256Point(x, y);
  }
  throw StateError('oprfHashToPoint failed');
}

void _assertValidScalar(BigInt s) {
  if (s < BigInt.one || s >= p256Order) {
    throw RangeError('OPRF scalar must satisfy 1 <= scalar < p256Order');
  }
}

/// Client step 1: blind [input] into 33-byte SEC1 compressed point `r * H(input)`.
({BigInt blindScalar, Uint8List blinded}) oprfBlind(
  String input, {
  BigInt? scalar,
}) {
  final r = scalar ?? randomP256Scalar();
  _assertValidScalar(r);
  final pt = oprfHashToPoint(input);
  return (blindScalar: r, blinded: compressP256Point(_scalarMul(pt, r)));
}

/// Server step 2 (also used in tests): validate [blindedBytes] and return `k * B`.
Uint8List oprfEvaluate(Uint8List blindedBytes, BigInt serverScalar) {
  _assertValidScalar(serverScalar);
  final bPt = decompressP256Point(blindedBytes);
  final ePt = _scalarMul(bPt, serverScalar);
  if (ePt.inf) throw StateError('degenerate OPRF evaluation');
  return compressP256Point(ePt);
}

/// Client step 3: unblind [evaluatedBytes] with `r^-1` and finalize 32-byte IKM.
Uint8List oprfFinalize(
  String input,
  BigInt blindScalar,
  Uint8List evaluatedBytes,
) {
  _assertValidScalar(blindScalar);
  final ePt = decompressP256Point(evaluatedBytes);
  final rInv = _modInv(blindScalar, p256Order);
  final uPt = _scalarMul(ePt, rInv);
  if (uPt.inf) throw StateError('degenerate OPRF unblind');
  final uBytes = compressP256Point(uPt);
  final prefix = utf8.encode('odin/v4/oprf/finalize\x00$input');
  final buf = Uint8List(prefix.length + uBytes.length);
  buf.setAll(0, prefix);
  buf.setAll(prefix.length, uBytes);
  return _sha256(buf);
}

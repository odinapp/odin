import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'crypto_pool.dart';
import 'native_crypto.dart';
import 'share_code.dart';

const int chunkPt = 1 << 20;
const int chunkCt = chunkPt + _tagLen;
const int partChunks = 8;
const int partSize = chunkCt * partChunks;
const int manifestCtMax = 65536;

const int _tagLen = 16;

int _chunkCount(int plainLen) => max(1, (plainLen + chunkPt - 1) ~/ chunkPt);

int ctLen(int plainLen) {
  RangeError.checkNotNegative(plainLen, 'plainLen');
  return plainLen + _tagLen * _chunkCount(plainLen);
}

int partCountFor(int ctSize) => max(1, (ctSize + partSize - 1) ~/ partSize);

final class V3AuthException implements Exception {
  const V3AuthException(this.message);

  final String message;

  @override
  String toString() => 'V3AuthException: $message';
}

final class V3Keys {
  const V3Keys._(this.manifest, this.payload);

  final SecretKeyData manifest;
  final SecretKeyData payload;

  static Future<V3Keys> derive(String secret, List<int> salt) async {
    if (salt.length != 16) {
      throw ArgumentError.value(salt.length, 'salt', 'must be 16 bytes');
    }
    final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
    final isSplit = ShareCode.isSplitLinkSecret(secret);
    // v4 split links carry 128 raw random bits directly (0 ms KDF).
    // Legacy words codes go through Argon2id; legacy v3 secrets are 100 bits.
    final ikm = SecretKey(
      isSplit
          ? base64Url.decode(base64Url.normalize(secret))
          : ShareCode.isWordsSecret(secret)
          ? await wordsRoot(secret)
          : ascii.encode(secret),
    );
    final prefix = isSplit ? 'odin/v4' : 'odin/v3';
    Future<SecretKeyData> key(String info) =>
        hkdf.deriveKey(secretKey: ikm, nonce: salt, info: ascii.encode(info));
    return V3Keys._(
      await key('$prefix/manifest'),
      await key('$prefix/payload'),
    );
  }

  /// Derives AES-256-GCM keys from a 32-byte P-256 OPRF output (0 MiB RAM).
  static Future<V3Keys> deriveFromOprf(
    List<int> oprfOutput,
    List<int> salt,
  ) async {
    if (salt.length != 16) {
      throw ArgumentError.value(salt.length, 'salt', 'must be 16 bytes');
    }
    if (oprfOutput.length != 32) {
      throw ArgumentError.value(
        oprfOutput.length,
        'oprfOutput',
        'must be 32 bytes',
      );
    }
    final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
    final ikm = SecretKey(oprfOutput);
    Future<SecretKeyData> key(String info) =>
        hkdf.deriveKey(secretKey: ikm, nonce: salt, info: ascii.encode(info));
    return V3Keys._(
      await key('odin/v4/oprf/manifest'),
      await key('odin/v4/oprf/payload'),
    );
  }
}

final _aes = AesGcm.with256bits();

Uint8List _asUint8List(List<int> bytes) =>
    bytes is Uint8List ? bytes : Uint8List.fromList(bytes);

// STREAM nonce: 11-byte big-endian chunk counter, then a flag byte that is 1
// only on the final chunk. The flag is what makes truncation detectable.
Uint8List _nonce(int counter, bool last) {
  final n = Uint8List(12);
  for (var i = 10, c = counter; i >= 0 && c > 0; i--, c >>= 8) {
    n[i] = c & 0xff;
  }
  n[11] = last ? 1 : 0;
  return n;
}

Future<Uint8List> _sealKey(
  SecretKeyData key,
  List<int> plain,
  int i,
  bool last, {
  CryptoPool? pool,
}) async {
  final plainBytes = _asUint8List(plain);
  if (pool != null) {
    return pool.sealChunk(_asUint8List(key.bytes), plainBytes, i, last);
  }
  if (isNativeCryptoAvailable) {
    return nativeSealChunk(
      _asUint8List(key.bytes),
      _nonce(i, last),
      plainBytes,
    );
  }
  final box = await _aes.encrypt(
    plainBytes,
    secretKey: key,
    nonce: _nonce(i, last),
  );
  return Uint8List(plainBytes.length + _tagLen)
    ..setAll(0, box.cipherText)
    ..setAll(plainBytes.length, box.mac.bytes);
}

Future<Uint8List> _openKey(
  SecretKeyData key,
  List<int> ct,
  int i,
  bool last, {
  CryptoPool? pool,
}) async {
  final ctBytes = _asUint8List(ct);
  if (pool != null) {
    return pool.openChunk(_asUint8List(key.bytes), ctBytes, i, last);
  }
  if (isNativeCryptoAvailable) {
    return nativeOpenChunk(
      _asUint8List(key.bytes),
      _nonce(i, last),
      ctBytes,
      chunkIndex: i,
    );
  }
  if (ctBytes.length < _tagLen) {
    throw V3AuthException('chunk $i failed authentication');
  }
  final split = ctBytes.length - _tagLen;
  try {
    final plain = await _aes.decrypt(
      SecretBox(
        ctBytes.sublist(0, split),
        nonce: _nonce(i, last),
        mac: Mac(ctBytes.sublist(split)),
      ),
      secretKey: key,
    );
    return _asUint8List(plain);
  } on SecretBoxAuthenticationError {
    throw V3AuthException('chunk $i failed authentication');
  }
}

/// Seals a single payload chunk [i] using [k.payload].
Future<Uint8List> sealChunk(
  V3Keys k,
  Uint8List plain,
  int i,
  bool last, {
  CryptoPool? pool,
}) => _sealKey(k.payload, plain, i, last, pool: pool);

/// Opens a single payload chunk [i] (`ciphertext || tag(16)`) using [k.payload].
Future<Uint8List> openChunk(
  V3Keys k,
  Uint8List ct,
  int i,
  bool last, {
  CryptoPool? pool,
}) => _openKey(k.payload, ct, i, last, pool: pool);

/// Encrypts the 1-based [part] of a [plainLen]-byte source. Every call yields
/// the same bytes, so a failed part upload can be retried safely. Each call
/// opens its own handle: a shared file position would let parallel parts read
/// each other's offsets and seal the wrong bytes under a valid tag.
Stream<List<int>> encryptPart(
  V3Keys k,
  File source,
  int plainLen,
  int part, {
  CryptoPool? pool,
}) async* {
  final chunks = _chunkCount(plainLen);
  RangeError.checkValueInInterval(
    part,
    1,
    partCountFor(ctLen(plainLen)),
    'part',
  );
  final start = (part - 1) * partChunks;
  final end = min(part * partChunks, chunks);
  final keyBytes = _asUint8List(k.payload.bytes);

  if (pool != null) {
    final pending =
        Queue<Future<({Uint8List? ok, Object? err, StackTrace? st})>>();
    Future<({Uint8List? ok, Object? err, StackTrace? st})> capture(
      Future<Uint8List> future,
    ) => future.then(
      (v) => (ok: v, err: null, st: null),
      onError: (Object e, StackTrace st) => (ok: null, err: e, st: st),
    );
    final maxInFlight = pool.workerCount;
    var nextChunk = start;
    try {
      while (nextChunk < end && pending.length < maxInFlight) {
        final offset = nextChunk * chunkPt;
        final len = min(chunkPt, plainLen - offset);
        pending.add(
          capture(
            pool.encryptFileChunk(
              keyBytes,
              source.path,
              offset: offset,
              length: len,
              expectedFileLen: plainLen,
              chunkIndex: nextChunk,
              isLast: nextChunk == chunks - 1,
            ),
          ),
        );
        nextChunk++;
      }
      while (pending.isNotEmpty) {
        final res = await pending.removeFirst();
        if (res.err != null) {
          Error.throwWithStackTrace(res.err!, res.st!);
        }
        if (nextChunk < end) {
          final offset = nextChunk * chunkPt;
          final len = min(chunkPt, plainLen - offset);
          pending.add(
            capture(
              pool.encryptFileChunk(
                keyBytes,
                source.path,
                offset: offset,
                length: len,
                expectedFileLen: plainLen,
                chunkIndex: nextChunk,
                isLast: nextChunk == chunks - 1,
              ),
            ),
          );
          nextChunk++;
        }
        yield res.ok!;
      }
    } finally {
      pending.clear();
    }
    return;
  }

  final src = await source.open();
  try {
    if (await src.length() != plainLen) {
      throw StateError('Source file is no longer $plainLen bytes.');
    }
    for (var i = start; i < end; i++) {
      final offset = i * chunkPt;
      final len = min(chunkPt, plainLen - offset);
      if (isNativeCryptoAvailable) {
        final buf = Uint8List(len + _tagLen);
        if (len > 0) {
          await src.setPosition(offset);
          var got = 0;
          while (got < len) {
            final n = await src.readInto(buf, got, len);
            if (n <= 0) {
              throw StateError('Source file is no longer $plainLen bytes.');
            }
            got += n;
          }
        }
        nativeSealChunkInto(keyBytes, _nonce(i, i == chunks - 1), buf, len);
        yield buf;
      } else {
        await src.setPosition(offset);
        final plain = await src.read(len);
        if (plain.length != len) {
          throw StateError('Source file is no longer $plainLen bytes.');
        }
        yield await _sealKey(k.payload, plain, i, i == chunks - 1);
      }
    }
  } finally {
    await src.close();
  }
}

/// Decrypts a payload body that starts at chunk [startChunk] (for a ranged
/// resume). Plaintext is yielded only after its chunk's tag verifies. A
/// [V3AuthException] mid-stream means everything already written must be
/// discarded. Errors from [body] itself pass through unchanged.
Stream<List<int>> decryptPayload(
  V3Keys k,
  Stream<List<int>> body, {
  required int ctSize,
  required int plainSize,
  int startChunk = 0,
  CryptoPool? pool,
}) async* {
  if (plainSize < 0 || ctSize != ctLen(plainSize)) {
    throw const V3AuthException('ciphertext size does not match the manifest');
  }
  final chunks = _chunkCount(plainSize);
  RangeError.checkValueInInterval(startChunk, 0, chunks - 1, 'startChunk');
  final lastLen = ctSize - (chunks - 1) * chunkCt;
  final keyBytes = _asUint8List(k.payload.bytes);

  if (pool != null) {
    final maxInFlight = pool.workerCount;
    final pending =
        Queue<Future<({Uint8List? ok, Object? err, StackTrace? st})>>();
    Future<({Uint8List? ok, Object? err, StackTrace? st})> capture(
      Future<Uint8List> future,
    ) => future.then(
      (v) => (ok: v, err: null, st: null),
      onError: (Object e, StackTrace st) => (ok: null, err: e, st: st),
    );
    var i = startChunk;
    var chunkSize = i == chunks - 1 ? lastLen : chunkCt;
    var buf = Uint8List(chunkSize);
    var fill = 0;
    try {
      await for (final piece in body) {
        var at = 0;
        while (at < piece.length) {
          if (i == chunks) {
            throw const V3AuthException('trailing bytes after the final chunk');
          }
          final want = chunkSize - fill;
          final take = min(want, piece.length - at);
          buf.setRange(fill, fill + take, piece, at);
          fill += take;
          at += take;
          if (take == want) {
            final chunkIndex = i;
            final isLast = i == chunks - 1;
            final completedBuf = buf;
            pending.add(
              capture(
                pool.openChunk(keyBytes, completedBuf, chunkIndex, isLast),
              ),
            );
            i++;
            fill = 0;
            if (i < chunks) {
              chunkSize = i == chunks - 1 ? lastLen : chunkCt;
              buf = Uint8List(chunkSize);
            }
            if (pending.length >= maxInFlight) {
              final res = await pending.removeFirst();
              if (res.err != null) {
                Error.throwWithStackTrace(res.err!, res.st!);
              }
              yield res.ok!;
            }
          }
        }
      }
      if (i != chunks) {
        throw const V3AuthException('payload is truncated');
      }
      while (pending.isNotEmpty) {
        final res = await pending.removeFirst();
        if (res.err != null) {
          Error.throwWithStackTrace(res.err!, res.st!);
        }
        yield res.ok!;
      }
    } finally {
      pending.clear();
    }
    return;
  }

  final buf = Uint8List(chunkCt);
  var fill = 0;
  var i = startChunk;
  await for (final piece in body) {
    var at = 0;
    while (at < piece.length) {
      if (i == chunks) {
        throw const V3AuthException('trailing bytes after the final chunk');
      }
      final want = (i == chunks - 1 ? lastLen : chunkCt) - fill;
      final take = min(want, piece.length - at);
      buf.setRange(fill, fill + take, piece, at);
      fill += take;
      at += take;
      if (take == want) {
        if (isNativeCryptoAvailable) {
          yield nativeOpenChunkRange(
            keyBytes,
            _nonce(i, i == chunks - 1),
            buf,
            fill,
            chunkIndex: i,
          );
        } else {
          yield await _openKey(
            k.payload,
            Uint8List.sublistView(buf, 0, fill),
            i,
            i == chunks - 1,
          );
        }
        fill = 0;
        i++;
      }
    }
  }
  if (i != chunks) {
    throw const V3AuthException('payload is truncated');
  }
}

/// Seals [manifest] as one final chunk. If it would exceed [manifestCtMax],
/// entries are dropped from the end of `files`; `fileCount` is left as given.
Future<List<int>> sealManifest(V3Keys k, Map<String, Object?> manifest) async {
  var bytes = utf8.encode(jsonEncode(manifest));
  final files = manifest['files'];
  if (bytes.length + _tagLen > manifestCtMax && files is List) {
    var budget =
        manifestCtMax -
        _tagLen -
        utf8.encode(jsonEncode({...manifest, 'files': []})).length;
    var keep = 0;
    for (final f in files) {
      final cost = utf8.encode(jsonEncode(f)).length + (keep > 0 ? 1 : 0);
      if (cost > budget) break;
      budget -= cost;
      keep++;
    }
    bytes = utf8.encode(
      jsonEncode({...manifest, 'files': files.take(keep).toList()}),
    );
  }
  if (bytes.length + _tagLen > manifestCtMax) {
    throw ArgumentError('Manifest does not fit in $manifestCtMax bytes.');
  }
  return _sealKey(k.manifest, bytes, 0, true);
}

Future<Map<String, dynamic>> openManifest(V3Keys k, List<int> sealed) async {
  if (sealed.length < _tagLen || sealed.length > manifestCtMax) {
    throw const V3AuthException('manifest has an invalid size');
  }
  final plain = await _openKey(k.manifest, sealed, 0, true);
  try {
    return jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
  } on Object {
    throw const V3AuthException('manifest is not valid JSON');
  }
}

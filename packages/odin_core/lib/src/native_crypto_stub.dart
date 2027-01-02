import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;

/// Whether the native C hardware-accelerated crypto library is available on
/// this platform (`false` on Web / non-FFI platforms).
bool get isNativeCryptoAvailable => false;

/// CPU hardware feature bitmask (0 on non-FFI platforms).
int get nativeCryptoCpuFeatures => 0;

/// Whether AES-256-GCM is backed by Apple's FIPS-validated CryptoKit framework.
bool get nativeCryptoUsesAppleCryptoKit => false;

Uint8List nativeSealChunk(
  Uint8List key32,
  Uint8List nonce12,
  Uint8List plain,
) => throw UnsupportedError('Native crypto is not available on this platform.');

void nativeSealChunkInto(
  Uint8List key32,
  Uint8List nonce12,
  Uint8List bufWithTagSpace,
  int plainLen,
) => throw UnsupportedError('Native crypto is not available on this platform.');

Uint8List nativeOpenChunk(
  Uint8List key32,
  Uint8List nonce12,
  Uint8List ctWithTag, {
  int chunkIndex = 0,
}) =>
    throw UnsupportedError('Native crypto is not available on this platform.');

Uint8List nativeOpenChunkRange(
  Uint8List key32,
  Uint8List nonce12,
  Uint8List buf,
  int ctLen, {
  int chunkIndex = 0,
}) =>
    throw UnsupportedError('Native crypto is not available on this platform.');

void nativeOpenChunkInto(
  Uint8List key32,
  Uint8List nonce12,
  Uint8List bufWithTag,
  int ctLen, {
  int chunkIndex = 0,
}) =>
    throw UnsupportedError('Native crypto is not available on this platform.');

Uint8List nativeArgon2id(
  Uint8List password,
  Uint8List salt, {
  int memoryKiB = 65536,
  int iterations = 3,
  int parallelism = 1,
  int hashLength = 32,
}) =>
    throw UnsupportedError('Native crypto is not available on this platform.');

int nativeCrc32(Uint8List bytes, [int initial = 0]) => getCrc32(bytes, initial);

int nativeCrc32Range(Uint8List bytes, int length, [int initial = 0]) {
  RangeError.checkValueInInterval(length, 0, bytes.length, 'length');
  if (length == bytes.length) return getCrc32(bytes, initial);
  return getCrc32(Uint8List.sublistView(bytes, 0, length), initial);
}

Uint8List nativeSealChunkPortable(
  Uint8List key32,
  Uint8List nonce12,
  Uint8List plain,
) => throw UnsupportedError('Native crypto is not available on this platform.');

Uint8List nativeOpenChunkPortable(
  Uint8List key32,
  Uint8List nonce12,
  Uint8List ctWithTag, {
  int chunkIndex = 0,
}) =>
    throw UnsupportedError('Native crypto is not available on this platform.');

int nativeCrc32Portable(Uint8List bytes, [int initial = 0]) =>
    getCrc32(bytes, initial);

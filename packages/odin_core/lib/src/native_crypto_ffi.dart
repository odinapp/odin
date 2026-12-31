import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'odin_v3.dart';

@Native<
  Int32 Function(
    Pointer<Uint8>,
    Pointer<Uint8>,
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
  )
>(symbol: 'odin_aes256_gcm_seal', isLeaf: true)
external int _odinAes256GcmSeal(
  Pointer<Uint8> key,
  Pointer<Uint8> nonce,
  Pointer<Uint8> plain,
  int len,
  Pointer<Uint8> out,
);

@Native<
  Int32 Function(
    Pointer<Uint8>,
    Pointer<Uint8>,
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
  )
>(symbol: 'odin_aes256_gcm_open', isLeaf: true)
external int _odinAes256GcmOpen(
  Pointer<Uint8> key,
  Pointer<Uint8> nonce,
  Pointer<Uint8> ctAndTag,
  int ctLen,
  Pointer<Uint8> plainOut,
);

@Native<
  Int32 Function(
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Uint32,
    Uint32,
    Uint32,
    Pointer<Uint8>,
    Size,
  )
>(symbol: 'odin_argon2id', isLeaf: false)
external int _odinArgon2id(
  Pointer<Uint8> pwd,
  int pwdLen,
  Pointer<Uint8> salt,
  int saltLen,
  int tCost,
  int mCostKiB,
  int parallelism,
  Pointer<Uint8> out,
  int outLen,
);

@Native<Uint32 Function(Uint32, Pointer<Uint8>, Size)>(
  symbol: 'odin_crc32',
  isLeaf: true,
)
external int _odinCrc32(int crc, Pointer<Uint8> buf, int len);

@Native<
  Int32 Function(
    Pointer<Uint8>,
    Pointer<Uint8>,
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
  )
>(symbol: 'odin_aes256_gcm_seal_portable', isLeaf: true)
external int _odinAes256GcmSealPortable(
  Pointer<Uint8> key,
  Pointer<Uint8> nonce,
  Pointer<Uint8> plain,
  int len,
  Pointer<Uint8> out,
);

@Native<
  Int32 Function(
    Pointer<Uint8>,
    Pointer<Uint8>,
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
  )
>(symbol: 'odin_aes256_gcm_open_portable', isLeaf: true)
external int _odinAes256GcmOpenPortable(
  Pointer<Uint8> key,
  Pointer<Uint8> nonce,
  Pointer<Uint8> ctAndTag,
  int ctLen,
  Pointer<Uint8> plainOut,
);

@Native<Uint32 Function(Uint32, Pointer<Uint8>, Size)>(
  symbol: 'odin_crc32_portable',
  isLeaf: true,
)
external int _odinCrc32Portable(int crc, Pointer<Uint8> buf, int len);

@Native<Uint32 Function()>(symbol: 'odin_crypto_cpu_features', isLeaf: true)
external int _odinCryptoCpuFeatures();

const int _tagLen = 16;

bool? _nativeAvailable;
int _cachedCpuFeatures = 0;

/// Whether the native C hardware-accelerated crypto library loaded and is
/// available on this platform. Probes once and caches the result so missing
/// native assets cleanly fall back to `package:cryptography`.
bool get isNativeCryptoAvailable {
  final cached = _nativeAvailable;
  if (cached != null) return cached;
  try {
    _cachedCpuFeatures = _odinCryptoCpuFeatures();
    _nativeAvailable = true;
    return true;
  } on Object {
    _nativeAvailable = false;
    return false;
  }
}

/// Bitmask of hardware crypto features active on this CPU:
/// bit 0 = HW AES-GCM (ARMv8 Crypto / x86 AES-NI+PCLMUL),
/// bit 1 = HW CRC-32 (ARMv8 CRC32),
/// bit 2 = Apple CryptoKit FIPS AES-256-GCM.
int get nativeCryptoCpuFeatures =>
    isNativeCryptoAvailable ? _cachedCpuFeatures : 0;

/// Whether AES-256-GCM is backed by Apple's FIPS-validated CryptoKit framework.
bool get nativeCryptoUsesAppleCryptoKit => (nativeCryptoCpuFeatures & 0x4) != 0;

void _checkKeyAndNonce(Uint8List key32, Uint8List nonce12) {
  if (key32.length != 32) {
    throw ArgumentError.value(key32.length, 'key32', 'must be 32 bytes');
  }
  if (nonce12.length != 12) {
    throw ArgumentError.value(nonce12.length, 'nonce12', 'must be 12 bytes');
  }
}

/// Seals [plain] with AES-256-GCM using zero-copy leaf FFI, returning
/// `ciphertext || tag(16)`.
Uint8List nativeSealChunk(Uint8List key32, Uint8List nonce12, Uint8List plain) {
  _checkKeyAndNonce(key32, nonce12);
  final out = Uint8List(plain.length + _tagLen);
  final rc = _odinAes256GcmSeal(
    key32.address,
    nonce12.address,
    plain.address,
    plain.length,
    out.address,
  );
  if (rc != 0) {
    throw StateError('odin_aes256_gcm_seal failed with code $rc');
  }
  return out;
}

/// Seals the first [plainLen] bytes of [bufWithTagSpace] in place, writing the
/// 16-byte GCM tag immediately after at `[plainLen .. plainLen + 16)`.
void nativeSealChunkInto(
  Uint8List key32,
  Uint8List nonce12,
  Uint8List bufWithTagSpace,
  int plainLen,
) {
  _checkKeyAndNonce(key32, nonce12);
  RangeError.checkNotNegative(plainLen, 'plainLen');
  if (bufWithTagSpace.length < plainLen + _tagLen) {
    throw ArgumentError.value(
      bufWithTagSpace.length,
      'bufWithTagSpace',
      'must have at least ${plainLen + _tagLen} bytes',
    );
  }
  final rc = _odinAes256GcmSeal(
    key32.address,
    nonce12.address,
    bufWithTagSpace.address,
    plainLen,
    bufWithTagSpace.address,
  );
  if (rc != 0) {
    throw StateError('odin_aes256_gcm_seal failed with code $rc');
  }
}

/// Opens `ciphertext || tag(16)` with AES-256-GCM using zero-copy leaf FFI.
/// Throws [V3AuthException] on tag mismatch or invalid ciphertext length.
Uint8List nativeOpenChunk(
  Uint8List key32,
  Uint8List nonce12,
  Uint8List ctWithTag, {
  int chunkIndex = 0,
}) => nativeOpenChunkRange(
  key32,
  nonce12,
  ctWithTag,
  ctWithTag.length,
  chunkIndex: chunkIndex,
);

/// Opens the first [ctLen] bytes (`ciphertext || tag(16)`) of [buf] without
/// allocating a sublist view.
Uint8List nativeOpenChunkRange(
  Uint8List key32,
  Uint8List nonce12,
  Uint8List buf,
  int ctLen, {
  int chunkIndex = 0,
}) {
  _checkKeyAndNonce(key32, nonce12);
  if (ctLen < _tagLen || ctLen > buf.length) {
    throw V3AuthException('chunk $chunkIndex failed authentication');
  }
  final plain = Uint8List(ctLen - _tagLen);
  final rc = _odinAes256GcmOpen(
    key32.address,
    nonce12.address,
    buf.address,
    ctLen,
    plain.address,
  );
  if (rc != 0) {
    throw V3AuthException('chunk $chunkIndex failed authentication');
  }
  return plain;
}

/// Opens the first [ctLen] bytes (`ciphertext || tag(16)`) of [bufWithTag] in
/// place, leaving `ctLen - 16` plaintext bytes at `[0 .. ctLen - 16)`.
/// Wipes `[0 .. ctLen - 16)` and throws [V3AuthException] on tag mismatch.
void nativeOpenChunkInto(
  Uint8List key32,
  Uint8List nonce12,
  Uint8List bufWithTag,
  int ctLen, {
  int chunkIndex = 0,
}) {
  _checkKeyAndNonce(key32, nonce12);
  if (ctLen < _tagLen || ctLen > bufWithTag.length) {
    throw V3AuthException('chunk $chunkIndex failed authentication');
  }
  final rc = _odinAes256GcmOpen(
    key32.address,
    nonce12.address,
    bufWithTag.address,
    ctLen,
    bufWithTag.address,
  );
  if (rc != 0) {
    throw V3AuthException('chunk $chunkIndex failed authentication');
  }
}

/// Computes RFC 9106 Argon2id using native C (non-leaf FFI so Dart GC
/// safepoints are never blocked).
Uint8List nativeArgon2id(
  Uint8List password,
  Uint8List salt, {
  int memoryKiB = 65536,
  int iterations = 3,
  int parallelism = 1,
  int hashLength = 32,
}) {
  if (hashLength < 4) {
    throw ArgumentError.value(hashLength, 'hashLength', 'must be >= 4');
  }
  final pwdPtr = password.isEmpty ? nullptr : calloc<Uint8>(password.length);
  final saltPtr = salt.isEmpty ? nullptr : calloc<Uint8>(salt.length);
  final outPtr = calloc<Uint8>(hashLength);
  try {
    if (password.isNotEmpty) {
      pwdPtr.asTypedList(password.length).setAll(0, password);
    }
    if (salt.isNotEmpty) {
      saltPtr.asTypedList(salt.length).setAll(0, salt);
    }
    final rc = _odinArgon2id(
      pwdPtr,
      password.length,
      saltPtr,
      salt.length,
      iterations,
      memoryKiB,
      parallelism,
      outPtr,
      hashLength,
    );
    if (rc != 0) {
      throw StateError('odin_argon2id failed with code $rc');
    }
    return Uint8List.fromList(outPtr.asTypedList(hashLength));
  } finally {
    if (password.isNotEmpty) {
      pwdPtr.asTypedList(password.length).fillRange(0, password.length, 0);
      calloc.free(pwdPtr);
    }
    if (salt.isNotEmpty) {
      saltPtr.asTypedList(salt.length).fillRange(0, salt.length, 0);
      calloc.free(saltPtr);
    }
    outPtr.asTypedList(hashLength).fillRange(0, hashLength, 0);
    calloc.free(outPtr);
  }
}

/// Computes IEEE 802.3 CRC-32 matching `package:archive`'s `getCrc32`.
int nativeCrc32(Uint8List bytes, [int initial = 0]) =>
    nativeCrc32Range(bytes, bytes.length, initial);

/// Computes IEEE 802.3 CRC-32 over the first [length] bytes of [bytes].
int nativeCrc32Range(Uint8List bytes, int length, [int initial = 0]) {
  RangeError.checkValueInInterval(length, 0, bytes.length, 'length');
  if (length == 0) return initial & 0xffffffff;
  return _odinCrc32(initial & 0xffffffff, bytes.address, length);
}

/// Portable constant-time AES-256-GCM seal (for parity testing against HW).
Uint8List nativeSealChunkPortable(
  Uint8List key32,
  Uint8List nonce12,
  Uint8List plain,
) {
  _checkKeyAndNonce(key32, nonce12);
  final out = Uint8List(plain.length + _tagLen);
  final rc = _odinAes256GcmSealPortable(
    key32.address,
    nonce12.address,
    plain.address,
    plain.length,
    out.address,
  );
  if (rc != 0) {
    throw StateError('odin_aes256_gcm_seal_portable failed with code $rc');
  }
  return out;
}

/// Portable constant-time AES-256-GCM open (for parity testing against HW).
Uint8List nativeOpenChunkPortable(
  Uint8List key32,
  Uint8List nonce12,
  Uint8List ctWithTag, {
  int chunkIndex = 0,
}) {
  _checkKeyAndNonce(key32, nonce12);
  if (ctWithTag.length < _tagLen) {
    throw V3AuthException('chunk $chunkIndex failed authentication');
  }
  final plain = Uint8List(ctWithTag.length - _tagLen);
  final rc = _odinAes256GcmOpenPortable(
    key32.address,
    nonce12.address,
    ctWithTag.address,
    ctWithTag.length,
    plain.address,
  );
  if (rc != 0) {
    throw V3AuthException('chunk $chunkIndex failed authentication');
  }
  return plain;
}

/// Portable slice-by-8 CRC-32 (for parity testing against HW).
int nativeCrc32Portable(Uint8List bytes, [int initial = 0]) {
  if (bytes.isEmpty) return initial & 0xffffffff;
  return _odinCrc32Portable(initial & 0xffffffff, bytes.address, bytes.length);
}

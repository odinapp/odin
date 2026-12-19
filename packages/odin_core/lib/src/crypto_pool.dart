import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:cryptography/cryptography.dart';

import 'native_crypto.dart';
import 'odin_v3.dart';

const int _opSealChunk = 1;
const int _opOpenChunk = 2;
const int _opEncryptFileChunk = 3;
const int _opCrc32File = 4;
const int _opArgon2id = 5;

const int _errAuth = 1;
const int _errState = 2;
const int _errOther = 3;

const int _tagLen = 16;
const int _inlineThresholdBytes = 64 * 1024;
const int _crcReadBufBytes = 1 << 20;

Uint8List _buildNonce(int counter, bool last) {
  final n = Uint8List(12);
  for (var i = 10, c = counter; i >= 0 && c > 0; i--, c >>= 8) {
    n[i] = c & 0xff;
  }
  n[11] = last ? 1 : 0;
  return n;
}

final class _WorkerSlot {
  _WorkerSlot(this.sendPort, {required this.exitPort, required this.errorPort});

  final SendPort sendPort;
  final ReceivePort exitPort;
  final ReceivePort errorPort;
  int inFlight = 0;
  bool stopping = false;

  void shutdown() {
    if (stopping) return;
    stopping = true;
    exitPort.close();
    errorPort.close();
    sendPort.send(null);
  }
}

final class _PendingOp {
  _PendingOp(this.completer, this.slot);

  final Completer<Object?> completer;
  final _WorkerSlot slot;
}

/// Persistent lazy pool of worker isolates for off-main-thread native crypto
/// (AES-256-GCM chunk seal/open, parallel file part encryption, Argon2id, and
/// streaming file CRC-32).
///
/// Workers are spawned lazily on demand up to [workerCount]. Always call
/// [close] when the owning repository or transfer session finishes so no
/// `ReceivePort` keeps the Dart event loop alive on exit.
final class CryptoPool {
  CryptoPool({int? workers, this.idleTimeout = const Duration(seconds: 45)})
    : workerCount = _clampWorkers(workers ?? _defaultWorkers());

  static int _defaultWorkers() {
    try {
      return min(6, max(2, Platform.numberOfProcessors ~/ 2));
    } on Object {
      return 2;
    }
  }

  static int _clampWorkers(int n) => max(1, min(16, n));

  /// Maximum number of persistent worker isolates in this pool.
  final int workerCount;

  /// How long idle worker isolates stay alive before spinning down to reclaim
  /// RAM (re-spawning lazily on the next request). `null` disables auto-spindown.
  final Duration? idleTimeout;

  ReceivePort? _receivePort;
  final List<_WorkerSlot> _workers = <_WorkerSlot>[];
  final List<Future<_WorkerSlot?>> _spawning = <Future<_WorkerSlot?>>[];
  final Map<int, _PendingOp> _pending = <int, _PendingOp>{};
  Timer? _idleTimer;
  int _activeOps = 0;
  int _nextId = 1;
  bool _closed = false;

  bool get isClosed => _closed;

  /// Current number of live worker isolates in the pool.
  int get activeWorkerCount => _workers.length;

  void _cancelIdleTimer() {
    _idleTimer?.cancel();
    _idleTimer = null;
  }

  void _maybeScheduleIdleSpindown() {
    if (_closed ||
        _activeOps > 0 ||
        _pending.isNotEmpty ||
        _spawning.isNotEmpty ||
        _workers.isEmpty) {
      return;
    }
    final timeout = idleTimeout;
    if (timeout == null) return;
    _idleTimer?.cancel();
    _idleTimer = Timer(timeout, _spinDownIdleWorkers);
  }

  void _spinDownIdleWorkers() {
    _idleTimer = null;
    if (_closed ||
        _activeOps > 0 ||
        _pending.isNotEmpty ||
        _spawning.isNotEmpty ||
        _workers.isEmpty) {
      return;
    }
    for (final w in _workers) {
      w.shutdown();
    }
    _workers.clear();
    _receivePort?.close();
    _receivePort = null;
  }

  void _onWorkerDied(_WorkerSlot slot, Object reason) {
    if (slot.stopping) return;
    slot.stopping = true;
    slot.exitPort.close();
    slot.errorPort.close();
    _workers.remove(slot);
    if (_pending.isEmpty) return;
    final failedIds = <int>[];
    for (final entry in _pending.entries) {
      if (identical(entry.value.slot, slot)) {
        failedIds.add(entry.key);
      }
    }
    for (final id in failedIds) {
      final op = _pending.remove(id);
      if (op != null && !op.completer.isCompleted) {
        op.completer.completeError(
          StateError('CryptoPool worker terminated unexpectedly: $reason'),
        );
      }
    }
  }

  void _ensureOpen() {
    if (_closed) {
      throw StateError('CryptoPool has been closed.');
    }
  }

  ReceivePort _ensureReceivePort() {
    var port = _receivePort;
    if (port != null) return port;
    port = ReceivePort();
    port.listen(_onWorkerMessage);
    _receivePort = port;
    return port;
  }

  void _onWorkerMessage(Object? message) {
    if (message is! List<Object?> || message.length < 3) return;
    final id = message[0]! as int;
    final op = _pending.remove(id);
    if (op == null) return;
    op.slot.inFlight = max(0, op.slot.inFlight - 1);

    final ok = message[1]! as bool;
    if (ok) {
      op.completer.complete(message[2]);
      return;
    }

    final errKind = message[2]! as int;
    final errMsg = message.length > 3 ? (message[3] as String? ?? '') : '';
    switch (errKind) {
      case _errAuth:
        op.completer.completeError(V3AuthException(errMsg));
      case _errState:
        op.completer.completeError(StateError(errMsg));
      default:
        op.completer.completeError(StateError(errMsg));
    }
  }

  Future<_WorkerSlot> _acquireWorker() async {
    _ensureOpen();

    // Reuse an idle worker if one already exists.
    _WorkerSlot? best;
    for (final w in _workers) {
      if (best == null || w.inFlight < best.inFlight) {
        best = w;
      }
    }
    if (best != null && best.inFlight == 0) {
      return best;
    }

    // Spawn another worker lazily if we haven't reached workerCount yet.
    if (_workers.length + _spawning.length < workerCount) {
      final future = _spawnWorker();
      _spawning.add(future);
      try {
        final slot = await future;
        if (slot != null) {
          return slot;
        }
      } finally {
        _spawning.remove(future);
      }
      _ensureOpen();
    } else if (_workers.isEmpty && _spawning.isNotEmpty) {
      // Wait for the first worker currently being spawned.
      final slot = await _spawning.first;
      if (slot != null) {
        return slot;
      }
      _ensureOpen();
    }

    // Pick the least-loaded worker.
    best = _workers.first;
    for (final w in _workers) {
      if (w.inFlight < best!.inFlight) {
        best = w;
      }
    }
    return best!;
  }

  Future<_WorkerSlot?> _spawnWorker() async {
    final handshake = ReceivePort();
    final exitPort = ReceivePort();
    final errorPort = ReceivePort();
    final replyPort = _ensureReceivePort().sendPort;
    var handedOff = false;
    try {
      await Isolate.spawn(
        _workerMain,
        <Object>[handshake.sendPort, replyPort],
        onExit: exitPort.sendPort,
        onError: errorPort.sendPort,
        errorsAreFatal: true,
        debugName: 'odin_crypto_worker',
      );
      final workerSendPort = (await handshake.first) as SendPort;
      if (_closed) {
        workerSendPort.send(null);
        return null;
      }
      final slot = _WorkerSlot(
        workerSendPort,
        exitPort: exitPort,
        errorPort: errorPort,
      );
      handedOff = true;
      exitPort.listen((_) => _onWorkerDied(slot, 'isolate exited'));
      errorPort.listen((Object? err) => _onWorkerDied(slot, err ?? 'error'));
      _workers.add(slot);
      return slot;
    } finally {
      handshake.close();
      if (!handedOff) {
        exitPort.close();
        errorPort.close();
      }
    }
  }

  Future<Object?> _dispatch(List<Object?> Function(int id) buildRequest) async {
    _ensureOpen();
    _cancelIdleTimer();
    _activeOps++;
    try {
      final slot = await _acquireWorker();
      _ensureOpen();
      final id = _nextId++;
      final completer = Completer<Object?>();
      slot.inFlight++;
      _pending[id] = _PendingOp(completer, slot);
      slot.sendPort.send(buildRequest(id));
      return await completer.future;
    } finally {
      _activeOps--;
      _maybeScheduleIdleSpindown();
    }
  }

  /// Seals a single Odin v3 chunk (`chunkIndex`, `isLast`), returning
  /// `ciphertext || tag(16)`. Small chunks (`<= 64 KiB`) run inline via
  /// zero-copy leaf FFI (<5 us) when native crypto is available.
  Future<Uint8List> sealChunk(
    Uint8List keyBytes,
    Uint8List plain,
    int chunkIndex,
    bool isLast,
  ) async {
    _ensureOpen();
    if (isNativeCryptoAvailable && plain.length <= _inlineThresholdBytes) {
      return nativeSealChunk(keyBytes, _buildNonce(chunkIndex, isLast), plain);
    }
    final ttd = TransferableTypedData.fromList(<Uint8List>[plain]);
    final result =
        (await _dispatch(
              (id) => <Object?>[
                id,
                _opSealChunk,
                keyBytes,
                ttd,
                chunkIndex,
                isLast,
              ],
            ))!
            as TransferableTypedData;
    return result.materialize().asUint8List();
  }

  /// Opens a single Odin v3 chunk (`ctWithTag = ciphertext || tag(16)`).
  /// Throws [V3AuthException] on authentication failure.
  Future<Uint8List> openChunk(
    Uint8List keyBytes,
    Uint8List ctWithTag,
    int chunkIndex,
    bool isLast,
  ) async {
    _ensureOpen();
    if (isNativeCryptoAvailable && ctWithTag.length <= _inlineThresholdBytes) {
      return nativeOpenChunk(
        keyBytes,
        _buildNonce(chunkIndex, isLast),
        ctWithTag,
        chunkIndex: chunkIndex,
      );
    }
    final ttd = TransferableTypedData.fromList(<Uint8List>[ctWithTag]);
    final result =
        (await _dispatch(
              (id) => <Object?>[
                id,
                _opOpenChunk,
                keyBytes,
                ttd,
                chunkIndex,
                isLast,
              ],
            ))!
            as TransferableTypedData;
    return result.materialize().asUint8List();
  }

  /// Reads and encrypts a single chunk directly from [sourcePath] on a worker
  /// isolate, verifying file length equals [expectedFileLen].
  Future<Uint8List> encryptFileChunk(
    Uint8List keyBytes,
    String sourcePath, {
    required int offset,
    required int length,
    required int expectedFileLen,
    required int chunkIndex,
    required bool isLast,
  }) async {
    _ensureOpen();
    final result =
        (await _dispatch(
              (id) => <Object?>[
                id,
                _opEncryptFileChunk,
                keyBytes,
                sourcePath,
                offset,
                length,
                expectedFileLen,
                chunkIndex,
                isLast,
              ],
            ))!
            as TransferableTypedData;
    return result.materialize().asUint8List();
  }

  /// Reads and encrypts all chunks of 1-based [part] of [sourcePath] in
  /// parallel across the worker isolates, returning the concatenated part
  /// ciphertext ready for upload.
  Future<Uint8List> encryptFilePart(
    Uint8List keyBytes,
    String sourcePath,
    int plainLen,
    int part,
  ) async {
    _ensureOpen();
    final chunks = max(1, (plainLen + chunkPt - 1) ~/ chunkPt);
    RangeError.checkValueInInterval(
      part,
      1,
      partCountFor(ctLen(plainLen)),
      'part',
    );
    final start = (part - 1) * partChunks;
    final end = min(part * partChunks, chunks);

    final futures = <Future<Uint8List>>[];
    for (var i = start; i < end; i++) {
      final offset = i * chunkPt;
      final len = min(chunkPt, plainLen - offset);
      futures.add(
        encryptFileChunk(
          keyBytes,
          sourcePath,
          offset: offset,
          length: len,
          expectedFileLen: plainLen,
          chunkIndex: i,
          isLast: i == chunks - 1,
        ),
      );
    }

    final encrypted = await Future.wait(futures);
    if (encrypted.length == 1) {
      return encrypted.first;
    }
    var totalLen = 0;
    for (final c in encrypted) {
      totalLen += c.length;
    }
    final out = Uint8List(totalLen);
    var pos = 0;
    for (final c in encrypted) {
      out.setAll(pos, c);
      pos += c.length;
    }
    return out;
  }

  /// Computes IEEE 802.3 CRC-32 of the file at [path] in a worker isolate
  /// using a reusable 1 MiB read buffer and hardware-accelerated `odin_crc32`.
  Future<int> crc32File(String path) async {
    _ensureOpen();
    final result =
        (await _dispatch((id) => <Object?>[id, _opCrc32File, path]))! as int;
    return result;
  }

  /// Computes RFC 9106 Argon2id in a worker isolate.
  Future<Uint8List> argon2id(
    Uint8List password,
    Uint8List salt, {
    int memoryKiB = 65536,
    int iterations = 3,
    int parallelism = 1,
    int hashLength = 32,
  }) async {
    _ensureOpen();
    final result =
        (await _dispatch(
              (id) => <Object?>[
                id,
                _opArgon2id,
                password,
                salt,
                memoryKiB,
                iterations,
                parallelism,
                hashLength,
              ],
            ))!
            as TransferableTypedData;
    return result.materialize().asUint8List();
  }

  /// Shuts down all worker isolates and closes the pool's `ReceivePort` so the
  /// Dart process can exit cleanly.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _cancelIdleTimer();

    for (final w in _workers) {
      w.shutdown();
    }
    _workers.clear();

    if (_spawning.isNotEmpty) {
      final pendingSpawns = List<Future<_WorkerSlot?>>.of(_spawning);
      await Future.wait(pendingSpawns.map((f) => f.catchError((_) => null)));
    }

    _receivePort?.close();
    _receivePort = null;

    if (_pending.isNotEmpty) {
      final ops = _pending.values.toList();
      _pending.clear();
      for (final op in ops) {
        if (!op.completer.isCompleted) {
          op.completer.completeError(StateError('CryptoPool closed.'));
        }
      }
    }
  }
}

void _workerMain(List<Object> init) {
  final handshake = init[0] as SendPort;
  final replyPort = init[1] as SendPort;
  final inbox = ReceivePort();
  handshake.send(inbox.sendPort);

  Uint8List? crcBuf;
  final fallbackAes = AesGcm.with256bits();

  inbox.listen((Object? message) async {
    if (message == null) {
      inbox.close();
      return;
    }
    if (message is! List<Object?> || message.length < 2) return;
    final id = message[0]! as int;
    final op = message[1]! as int;

    try {
      switch (op) {
        case _opSealChunk:
          final key = message[2]! as Uint8List;
          final plain = (message[3]! as TransferableTypedData)
              .materialize()
              .asUint8List();
          final chunkIndex = message[4]! as int;
          final isLast = message[5]! as bool;
          final nonce = _buildNonce(chunkIndex, isLast);
          final Uint8List ct;
          if (isNativeCryptoAvailable) {
            ct = nativeSealChunk(key, nonce, plain);
          } else {
            final box = await fallbackAes.encrypt(
              plain,
              secretKey: SecretKeyData(key),
              nonce: nonce,
            );
            ct = Uint8List(plain.length + _tagLen)
              ..setAll(0, box.cipherText)
              ..setAll(plain.length, box.mac.bytes);
          }
          replyPort.send(<Object?>[
            id,
            true,
            TransferableTypedData.fromList(<Uint8List>[ct]),
          ]);

        case _opOpenChunk:
          final key = message[2]! as Uint8List;
          final ct = (message[3]! as TransferableTypedData)
              .materialize()
              .asUint8List();
          final chunkIndex = message[4]! as int;
          final isLast = message[5]! as bool;
          final nonce = _buildNonce(chunkIndex, isLast);
          final Uint8List plain;
          if (isNativeCryptoAvailable) {
            nativeOpenChunkInto(
              key,
              nonce,
              ct,
              ct.length,
              chunkIndex: chunkIndex,
            );
            plain = Uint8List.sublistView(ct, 0, ct.length - _tagLen);
          } else {
            if (ct.length < _tagLen) {
              throw V3AuthException('chunk $chunkIndex failed authentication');
            }
            final split = ct.length - _tagLen;
            try {
              final out = await fallbackAes.decrypt(
                SecretBox(
                  ct.sublist(0, split),
                  nonce: nonce,
                  mac: Mac(ct.sublist(split)),
                ),
                secretKey: SecretKeyData(key),
              );
              plain = Uint8List.fromList(out);
            } on SecretBoxAuthenticationError {
              throw V3AuthException('chunk $chunkIndex failed authentication');
            }
          }
          replyPort.send(<Object?>[
            id,
            true,
            TransferableTypedData.fromList(<Uint8List>[plain]),
          ]);

        case _opEncryptFileChunk:
          final key = message[2]! as Uint8List;
          final path = message[3]! as String;
          final offset = message[4]! as int;
          final len = message[5]! as int;
          final expectedFileLen = message[6]! as int;
          final chunkIndex = message[7]! as int;
          final isLast = message[8]! as bool;

          final raf = File(path).openSync();
          late final Uint8List buf;
          try {
            if (raf.lengthSync() != expectedFileLen) {
              throw StateError(
                'Source file is no longer $expectedFileLen bytes.',
              );
            }
            buf = Uint8List(len + _tagLen);
            if (len > 0) {
              raf.setPositionSync(offset);
              var got = 0;
              while (got < len) {
                final n = raf.readIntoSync(buf, got, len);
                if (n <= 0) {
                  throw StateError(
                    'Source file is no longer $expectedFileLen bytes.',
                  );
                }
                got += n;
              }
            }
          } finally {
            raf.closeSync();
          }

          final nonce = _buildNonce(chunkIndex, isLast);
          if (isNativeCryptoAvailable) {
            nativeSealChunkInto(key, nonce, buf, len);
          } else {
            final box = await fallbackAes.encrypt(
              Uint8List.sublistView(buf, 0, len),
              secretKey: SecretKeyData(key),
              nonce: nonce,
            );
            buf.setAll(0, box.cipherText);
            buf.setAll(len, box.mac.bytes);
          }
          replyPort.send(<Object?>[
            id,
            true,
            TransferableTypedData.fromList(<Uint8List>[buf]),
          ]);

        case _opCrc32File:
          final path = message[2]! as String;
          final buf = crcBuf ??= Uint8List(_crcReadBufBytes);
          final raf = File(path).openSync();
          var crc = 0;
          try {
            while (true) {
              final n = raf.readIntoSync(buf);
              if (n <= 0) break;
              crc = isNativeCryptoAvailable
                  ? nativeCrc32Range(buf, n, crc)
                  : getCrc32(Uint8List.sublistView(buf, 0, n), crc);
            }
          } finally {
            raf.closeSync();
          }
          replyPort.send(<Object?>[id, true, crc]);

        case _opArgon2id:
          final pwd = message[2]! as Uint8List;
          final salt = message[3]! as Uint8List;
          final memoryKiB = message[4]! as int;
          final iterations = message[5]! as int;
          final parallelism = message[6]! as int;
          final hashLength = message[7]! as int;
          final Uint8List out;
          if (isNativeCryptoAvailable) {
            out = nativeArgon2id(
              pwd,
              salt,
              memoryKiB: memoryKiB,
              iterations: iterations,
              parallelism: parallelism,
              hashLength: hashLength,
            );
          } else {
            final key = await Argon2id(
              memory: memoryKiB,
              iterations: iterations,
              parallelism: parallelism,
              hashLength: hashLength,
            ).deriveKey(secretKey: SecretKey(pwd), nonce: salt);
            out = Uint8List.fromList(await key.extractBytes());
          }
          replyPort.send(<Object?>[
            id,
            true,
            TransferableTypedData.fromList(<Uint8List>[out]),
          ]);
      }
    } on V3AuthException catch (e) {
      replyPort.send(<Object?>[id, false, _errAuth, e.message]);
    } on StateError catch (e) {
      replyPort.send(<Object?>[id, false, _errState, e.message]);
    } on Object catch (e) {
      replyPort.send(<Object?>[id, false, _errOther, e.toString()]);
    }
  });
}

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';
import 'package:odin_core/odin_core.dart';
import 'package:test/test.dart';

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

Uint8List _fromHex(String h) {
  final out = Uint8List(h.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(h.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

Uint8List _pattern(int n, [int seed = 0]) =>
    Uint8List.fromList([for (var i = 0; i < n; i++) (i + seed) % 251]);

Future<Uint8List> _collect(Stream<List<int>> s) async {
  final b = BytesBuilder();
  await for (final chunk in s) {
    b.add(chunk);
  }
  return b.takeBytes();
}

Stream<List<int>> _pieces(List<int> bytes, [int size = 65537]) async* {
  for (var i = 0; i < bytes.length; i += size) {
    yield bytes.sublist(i, i + size > bytes.length ? bytes.length : i + size);
  }
}

void main() {
  test('native crypto is available on Dart VM', () {
    expect(isNativeCryptoAvailable, isTrue);
    expect(nativeCryptoCpuFeatures, greaterThanOrEqualTo(0));
    if (Platform.isMacOS || Platform.isIOS) {
      expect(
        nativeCryptoUsesAppleCryptoKit,
        isTrue,
        reason:
            'Apple targets must use audited Apple CryptoKit for AES-256-GCM',
      );
    }
  });

  group('AES-256-GCM hardware vs portable parity', () {
    final key = _fromHex(
      '8319f149531d172980f88115da00f842a0657681ad7820b4ea598cb52a019641',
    );
    final nonce = Uint8List.fromList([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]);

    const edgeSizes = [
      0,
      1,
      2,
      15,
      16,
      17,
      31,
      32,
      47,
      48,
      63,
      64,
      65,
      127,
      128,
      129,
      4096,
      65536,
      65537,
      1048576,
    ];

    for (final len in edgeSizes) {
      test('hw, portable, and in-place match at $len bytes', () async {
        final plain = _pattern(len, len & 0xff);
        final hwCt = nativeSealChunk(key, nonce, plain);
        final portableCt = nativeSealChunkPortable(key, nonce, plain);
        expect(portableCt, equals(hwCt));

        // Cross-verify against pure-Dart cryptography on smaller sizes.
        if (len <= 4096) {
          final box = await DartAesGcm.with256bits().encrypt(
            plain,
            secretKey: SecretKeyData(key),
            nonce: nonce,
          );
          final dartCt = Uint8List(len + 16)
            ..setAll(0, box.cipherText)
            ..setAll(len, box.mac.bytes);
          expect(hwCt, equals(dartCt));
        }

        // Open with both paths.
        expect(nativeOpenChunk(key, nonce, hwCt), equals(plain));
        expect(nativeOpenChunkPortable(key, nonce, hwCt), equals(plain));

        // In-place seal and in-place open.
        final inPlace = Uint8List(len + 16)..setRange(0, len, plain);
        nativeSealChunkInto(key, nonce, inPlace, len);
        expect(inPlace, equals(hwCt));

        nativeOpenChunkInto(key, nonce, inPlace, len + 16);
        expect(Uint8List.sublistView(inPlace, 0, len), equals(plain));
      });
    }

    test('matches v3.json manifest vector on both hw and portable paths', () {
      final manifestKey = _fromHex(
        '91a34ef133fa63ca4128859c5b54b9ce94070c117be712f1301400956ef2d7d3',
      );
      final manifestBytes = Uint8List.fromList(
        utf8.encode(
          '{"name":"hello.txt","size":5,"zipped":false,"fileCount":1,'
          '"files":[{"path":"hello.txt","size":5}]}',
        ),
      );
      final expectedSealed =
          '1d711f6797b4599124f9f5c82d903b8c8ad7284e2386cb612046863cd9f96b6f'
          '5d9580e89207dd1499868a06540ce39116fa1ee9688a9e13fa4d21a8acfa05f2'
          '66d49adec89e175e5ca32346c716a092a502e53a2a95e3609e5d0a7547045aef'
          '3d932101e295de28844455cf1762ddd7080f';
      expect(
        _hex(nativeSealChunk(manifestKey, nonce, manifestBytes)),
        expectedSealed,
      );
      expect(
        _hex(nativeSealChunkPortable(manifestKey, nonce, manifestBytes)),
        expectedSealed,
      );
    });

    test('tag mismatch rejects and wipes plaintext buffer in place', () {
      final plain = _pattern(200, 7);
      final ct = nativeSealChunk(key, nonce, plain);
      final tampered = Uint8List.fromList(ct)..last ^= 0x01;

      expect(
        () => nativeOpenChunk(key, nonce, tampered, chunkIndex: 3),
        throwsA(
          isA<V3AuthException>().having((e) => e.message, 'msg', contains('3')),
        ),
      );
      expect(
        () => nativeOpenChunkPortable(key, nonce, tampered, chunkIndex: 3),
        throwsA(isA<V3AuthException>()),
      );

      // In-place open must wipe plaintext region on tag mismatch.
      final inPlace = Uint8List.fromList(tampered);
      expect(
        () => nativeOpenChunkInto(key, nonce, inPlace, inPlace.length),
        throwsA(isA<V3AuthException>()),
      );
      expect(
        Uint8List.sublistView(inPlace, 0, plain.length),
        everyElement(equals(0)),
      );
    });

    test('rejects ciphertext shorter than 16-byte tag', () {
      expect(
        () => nativeOpenChunk(key, nonce, Uint8List(15)),
        throwsA(isA<V3AuthException>()),
      );
      expect(
        () => nativeOpenChunkPortable(key, nonce, Uint8List(0)),
        throwsA(isA<V3AuthException>()),
      );
    });
  });

  group('Argon2id (RFC 9106)', () {
    test('matches v3.json words root vector (64 MiB, t=3, p=1)', () {
      final out = nativeArgon2id(
        Uint8List.fromList(utf8.encode('acid-acorn-acre-acts-afar')),
        Uint8List.fromList(utf8.encode('odin-share-words')),
        memoryKiB: 65536,
        iterations: 3,
        parallelism: 1,
        hashLength: 32,
      );
      expect(
        _hex(out),
        '37d43711bc0e4f6bc44a33dfbb99088cbc4c694437f74723854f8eb241835e6d',
      );
    });

    test(
      'matches DartArgon2id across parallelism and output lengths',
      () async {
        final pwd = Uint8List.fromList(utf8.encode('correct-horse-battery'));
        final salt = Uint8List.fromList(utf8.encode('0123456789abcdef'));

        for (final params in [
          (m: 32, t: 3, p: 4, len: 32),
          (m: 64, t: 2, p: 2, len: 100),
          (m: 16, t: 1, p: 1, len: 16),
        ]) {
          final nativeOut = nativeArgon2id(
            pwd,
            salt,
            memoryKiB: params.m,
            iterations: params.t,
            parallelism: params.p,
            hashLength: params.len,
          );
          final dartKey = await DartArgon2id(
            memory: params.m,
            iterations: params.t,
            parallelism: params.p,
            hashLength: params.len,
          ).deriveKey(secretKey: SecretKey(pwd), nonce: salt);
          expect(nativeOut, equals(await dartKey.extractBytes()));
        }
      },
    );

    test('ShareCode.prewarmWords warms memoized wordsRoot cleanly', () async {
      const words = 'acorn-agent-agile-alarm-alias';
      ShareCode.prewarmWords(words);
      expect(await ShareCode.wordsIdFor(words), '44DQJ785HHTXHX74');
    });
  });

  group('CRC-32 (IEEE 802.3)', () {
    test('hw and portable match archive getCrc32 across edge sizes', () {
      const sizes = [
        0,
        1,
        2,
        3,
        4,
        7,
        8,
        9,
        15,
        16,
        31,
        32,
        33,
        63,
        64,
        65,
        1000,
        131072,
      ];
      for (final n in sizes) {
        final data = _pattern(n, n);
        final expected = getCrc32(data);
        expect(nativeCrc32(data), expected, reason: 'hw size=$n');
        expect(nativeCrc32Portable(data), expected, reason: 'portable size=$n');
      }
    });

    test('incremental streaming CRC-32 matches one-shot', () {
      final data = _pattern(100003, 19);
      final expected = getCrc32(data);
      var hw = 0;
      var port = 0;
      const step = 4099;
      for (var off = 0; off < data.length; off += step) {
        final end = off + step > data.length ? data.length : off + step;
        final slice = Uint8List.sublistView(data, off, end);
        hw = nativeCrc32(slice, hw);
        port = nativeCrc32Portable(slice, port);
      }
      expect(hw, expected);
      expect(port, expected);
    });
  });

  group('CryptoPool', () {
    late Directory tmp;
    late V3Keys keys;

    setUpAll(() async {
      tmp = await Directory.systemTemp.createTemp('odin_crypto_pool_test');
      keys = await V3Keys.derive(
        '7XK2QF9MPR4TW8ZDH3NV',
        List<int>.generate(16, (i) => i),
      );
    });

    tearDownAll(() => tmp.delete(recursive: true));

    test('sealChunk/openChunk round trip inline and via workers', () async {
      final pool = CryptoPool(workers: 2);
      try {
        for (final size in [0, 17, 65536, 65537, chunkPt]) {
          final plain = _pattern(size, size);
          final ct = await sealChunk(keys, plain, 5, size == 0, pool: pool);
          expect(ct, equals(await sealChunk(keys, plain, 5, size == 0)));
          final opened = await openChunk(keys, ct, 5, size == 0, pool: pool);
          expect(opened, equals(plain));
        }
      } finally {
        await pool.close();
      }
    });

    test('encryptPart + encryptFilePart + decryptPayload with pool', () async {
      final pool = CryptoPool(workers: 4);
      try {
        for (final size in [0, 1, chunkPt + 1, 8 * chunkPt + 5]) {
          final data = _pattern(size);
          final file = File('${tmp.path}/f_$size.bin')..writeAsBytesSync(data);
          final parts = partCountFor(ctLen(size));
          final ctBuilder = BytesBuilder();

          for (var p = 1; p <= parts; p++) {
            final serial = await _collect(encryptPart(keys, file, size, p));
            final streamed = await _collect(
              encryptPart(keys, file, size, p, pool: pool),
            );
            final direct = await pool.encryptFilePart(
              Uint8List.fromList(keys.payload.bytes),
              file.path,
              size,
              p,
            );
            expect(streamed, equals(serial), reason: 'size=$size part=$p');
            expect(direct, equals(serial), reason: 'size=$size part=$p');
            ctBuilder.add(direct);
          }

          final ct = ctBuilder.takeBytes();
          final decrypted = await _collect(
            decryptPayload(
              keys,
              _pieces(ct),
              ctSize: ct.length,
              plainSize: size,
              pool: pool,
            ),
          );
          expect(decrypted, equals(data));

          // Verify crc32File in worker isolate matches archive getCrc32.
          expect(await pool.crc32File(file.path), equals(getCrc32(data)));
        }
      } finally {
        await pool.close();
      }
    });

    test(
      'pooled decryptPayload preserves swapped-chunk auth invariant',
      () async {
        final pool = CryptoPool(workers: 4);
        try {
          const n = 2 * chunkPt + 5;
          final file = File('${tmp.path}/swap.bin')
            ..writeAsBytesSync(_pattern(n));
          final ct = await _collect(encryptPart(keys, file, n, 1, pool: pool));
          final swapped = Uint8List.fromList([
            ...ct.sublist(chunkCt, 2 * chunkCt),
            ...ct.sublist(0, chunkCt),
            ...ct.sublist(2 * chunkCt),
          ]);
          final out = <List<int>>[];
          await expectLater(
            decryptPayload(
              keys,
              _pieces(swapped),
              ctSize: ctLen(n),
              plainSize: n,
              pool: pool,
            ).forEach(out.add),
            throwsA(isA<V3AuthException>()),
          );
          expect(out, isEmpty);
        } finally {
          await pool.close();
        }
      },
    );

    test(
      'pooled argon2id matches v3.json vector and close rejects ops',
      () async {
        final pool = CryptoPool(workers: 2);
        final root = await pool.argon2id(
          Uint8List.fromList(utf8.encode('acid-acorn-acre-acts-afar')),
          Uint8List.fromList(utf8.encode('odin-share-words')),
        );
        expect(
          _hex(root),
          '37d43711bc0e4f6bc44a33dfbb99088cbc4c694437f74723854f8eb241835e6d',
        );
        await pool.close();
        expect(pool.isClosed, isTrue);
        expect(
          () => pool.crc32File('${tmp.path}/nope'),
          throwsA(isA<StateError>()),
        );
      },
    );

    test(
      'idle worker isolates spin down after idleTimeout and lazily respawn',
      () async {
        final pool = CryptoPool(
          workers: 2,
          idleTimeout: const Duration(milliseconds: 250),
        );
        try {
          expect(pool.activeWorkerCount, 0);

          final keyBytes = Uint8List.fromList(keys.payload.bytes);
          final plain = _pattern(128 * 1024, 7);
          final ct1 = await pool.sealChunk(keyBytes, plain, 0, true);
          expect(pool.activeWorkerCount, greaterThan(0));

          // Wait past idleTimeout (polling so heavy CI load cannot flake).
          final deadline = DateTime.now().add(const Duration(seconds: 2));
          while (pool.activeWorkerCount > 0 &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
          expect(pool.activeWorkerCount, 0);
          expect(pool.isClosed, isFalse);

          // Next operation lazily respawns a worker and decrypts in-place cleanly.
          final opened = await pool.openChunk(keyBytes, ct1, 0, true);
          expect(opened, equals(plain));
          expect(pool.activeWorkerCount, greaterThan(0));
        } finally {
          await pool.close();
        }
        expect(pool.activeWorkerCount, 0);
      },
    );
  });
}

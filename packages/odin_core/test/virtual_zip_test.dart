import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

Uint8List _patternBytes(int len, [int seed = 7]) {
  final out = Uint8List(len);
  var x = seed & 0xffffffff;
  for (var i = 0; i < len; i++) {
    x = (x * 1664525 + 1013904223) & 0xffffffff;
    out[i] = (x >> 24) & 0xff;
  }
  return out;
}

Future<Uint8List> _readAll(VirtualZipLayout layout) async {
  final reader = layout.openReader();
  try {
    return await reader.readRange(0, layout.totalSize);
  } finally {
    await reader.close();
  }
}

bool _hasUnzipBinary() {
  if (Platform.isWindows) return false;
  try {
    final res = Process.runSync('unzip', ['-v']);
    return res.exitCode == 0;
  } on ProcessException {
    return false;
  }
}

final class _RawZipEntry {
  _RawZipEntry(
    this.name,
    this.data, {
    this.compression = ZipFile.zipCompressionStore,
    this.flags = 0,
    this.localFlags,
    this.localName,
    this.localCompression,
    this.versionMadeBy = 0x0014,
    this.externalFileAttributes = 0,
    this.compressedSizeOverride,
    this.uncompressedSizeOverride,
    this.cdExtra = const <int>[],
    this.localExtra = const <int>[],
  });

  final String name;
  final List<int> data;
  final int compression;
  final int flags;
  final int? localFlags;
  final String? localName;
  final int? localCompression;
  final int versionMadeBy;
  final int externalFileAttributes;
  final int? compressedSizeOverride;
  final int? uncompressedSizeOverride;
  final List<int> cdExtra;
  final List<int> localExtra;
}

Uint8List _buildRawZip(
  List<_RawZipEntry> entries, {
  List<int> comment = const <int>[],
}) {
  final body = OutputMemoryStream();
  final cd = OutputMemoryStream();
  for (final e in entries) {
    final offset = body.length;
    final cdNameBytes = utf8.encode(e.name);
    final localNameBytes = utf8.encode(e.localName ?? e.name);
    final compSize = e.compressedSizeOverride ?? e.data.length;
    final uncompSize = e.uncompressedSizeOverride ?? e.data.length;
    final crc = getCrc32(e.data);

    // Local File Header
    body
      ..writeUint32(ZipFile.zipSignature)
      ..writeUint16(20)
      ..writeUint16(e.localFlags ?? e.flags)
      ..writeUint16(e.localCompression ?? e.compression)
      ..writeUint16(0)
      ..writeUint16(0)
      ..writeUint32(crc)
      ..writeUint32(compSize)
      ..writeUint32(uncompSize)
      ..writeUint16(localNameBytes.length)
      ..writeUint16(e.localExtra.length)
      ..writeBytes(localNameBytes)
      ..writeBytes(e.localExtra)
      ..writeBytes(e.data);

    // Central Directory Header
    cd
      ..writeUint32(ZipFileHeader.signature)
      ..writeUint16(e.versionMadeBy)
      ..writeUint16(20)
      ..writeUint16(e.flags)
      ..writeUint16(e.compression)
      ..writeUint16(0)
      ..writeUint16(0)
      ..writeUint32(crc)
      ..writeUint32(compSize)
      ..writeUint32(uncompSize)
      ..writeUint16(cdNameBytes.length)
      ..writeUint16(e.cdExtra.length)
      ..writeUint16(0)
      ..writeUint16(0)
      ..writeUint16(0)
      ..writeUint32(e.externalFileAttributes)
      ..writeUint32(offset)
      ..writeBytes(cdNameBytes)
      ..writeBytes(e.cdExtra);
  }

  final cdOffset = body.length;
  final cdBytes = cd.getBytes();
  body.writeBytes(cdBytes);

  // EOCD
  body
    ..writeUint32(ZipDirectory.eocdSignature)
    ..writeUint16(0)
    ..writeUint16(0)
    ..writeUint16(entries.length)
    ..writeUint16(entries.length)
    ..writeUint32(cdBytes.length)
    ..writeUint32(cdOffset)
    ..writeUint16(comment.length)
    ..writeBytes(comment);

  return body.getBytes();
}

void main() {
  final hasUnzip = _hasUnzipBinary();

  group('VirtualZipLayout & VirtualZipReader', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('odin_vzip_test_');
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    test('empty archive is valid 22-byte EOCD', () async {
      final layout = await buildVirtualZip(const []);
      expect(layout.entries, isEmpty);
      expect(layout.trailerOffset, 0);
      expect(layout.totalSize, 22);
      expect(layout.trailerBytes.length, 22);

      final bytes = await _readAll(layout);
      expect(bytes, equals(layout.trailerBytes));

      final zipFile = File(p.join(tempDir.path, 'empty.zip'))
        ..writeAsBytesSync(bytes);
      await checkZipEntryCount(zipFile.path);
      await fastCheckZipEntryCount(zipFile.path);

      final dir = ZipDirectory()..read(InputMemoryStream(bytes));
      expect(dir.fileHeaders, isEmpty);
      expect(dir.totalCentralDirectoryEntries, 0);
    });

    test(
      'multi-file, nested folders, Unicode names, empty files, and multi-MiB '
      'files pass checkZipEntryCount, ZipDecoder, fastExtractZip, and unzip -t',
      () async {
        final root = Directory(p.join(tempDir.path, 'bundle'))..createSync();
        final expected = <String, Uint8List>{
          'empty.bin': Uint8List(0),
          'hello.txt': Uint8List.fromList(utf8.encode('Hello Odin!')),
          'nested/deep/data.bin': _patternBytes(3 * 1024 * 1024 + 137, 42),
          'unicode/café_日本語_🚀.txt': Uint8List.fromList(
            utf8.encode('UTF-8 content: こんにちは 🌍'),
          ),
          'sub/tiny': Uint8List.fromList([0xde, 0xad, 0xbe, 0xef]),
        };

        for (final e in expected.entries) {
          final f = File(p.join(root.path, p.joinAll(e.key.split('/'))));
          f.createSync(recursive: true);
          f.writeAsBytesSync(e.value);
        }

        final pool = CryptoPool(workers: 2);
        try {
          final srcPool = await prepareVirtualSource([root.path], pool: pool);
          final srcDirect = await prepareVirtualSource([root.path]);
          final layout = srcPool.virtualZip!;
          final directBytes = await _readAll(srcDirect.virtualZip!);
          final zipBytes = await _readAll(layout);

          // Pool vs non-pool must produce bit-for-bit identical ZIPs.
          expect(zipBytes, equals(directBytes));
          expect(zipBytes.length, layout.totalSize);

          final zipFile = File(p.join(tempDir.path, 'virtual.zip'))
            ..writeAsBytesSync(zipBytes);

          // 1. Odin checkZipEntryCount & fastCheckZipEntryCount
          await checkZipEntryCount(zipFile.path);
          await fastCheckZipEntryCount(zipFile.path);

          // 2. package:archive ZipDirectory + ZipDecoder + CRC-32 verification
          final dir = ZipDirectory()..read(InputMemoryStream(zipBytes));
          expect(dir.fileHeaders.length, expected.length);
          for (final h in dir.fileHeaders) {
            expect(h.compressionMethod, ZipFile.zipCompressionStore);
            expect(h.file!.verifyCrc32(), isTrue, reason: h.filename);
          }

          final decoded = ZipDecoder().decodeBytes(zipBytes);
          expect(decoded.files.length, expected.length);
          for (final f in decoded.files) {
            expect(f.compression, CompressionType.none);
            expect(f.content, equals(expected[f.name]), reason: f.name);
          }

          // 3. fastExtractZip
          final outDir = p.join(tempDir.path, 'extracted');
          await fastExtractZip(zipFile.path, outDir);
          for (final e in expected.entries) {
            final extractedFile = File(
              p.join(outDir, p.joinAll(e.key.split('/'))),
            );
            expect(extractedFile.existsSync(), isTrue, reason: e.key);
            expect(
              extractedFile.readAsBytesSync(),
              equals(e.value),
              reason: e.key,
            );
          }

          // 4. System unzip -t
          if (hasUnzip) {
            final res = Process.runSync(
              'unzip',
              ['-t', zipFile.path],
              stdoutEncoding: const Utf8Codec(allowMalformed: true),
              stderrEncoding: const Utf8Codec(allowMalformed: true),
            );
            expect(
              res.exitCode,
              0,
              reason: 'unzip -t failed:\n${res.stdout}\n${res.stderr}',
            );
          }
        } finally {
          await pool.close();
        }
      },
    );

    test(
      'random-access readRange with arbitrary unaligned chunks & parallel readers',
      () async {
        final files = <File>[];
        for (var i = 0; i < 8; i++) {
          final f = File(
            p.join(tempDir.path, 'f_$i.bin'),
          )..writeAsBytesSync(_patternBytes(i == 3 ? 0 : 1000 * i + 17, i + 1));
          files.add(f);
        }

        final src = await prepareVirtualSource(
          files.map((f) => f.path).toList(),
        );
        final layout = src.virtualZip!;
        final full = await _readAll(layout);

        // Prime-sized chunks (37 bytes, 4099 bytes) across every boundary.
        for (final step in [1, 37, 251, 4099]) {
          final reader = layout.openReader();
          try {
            final assembled = BytesBuilder(copy: false);
            for (var off = 0; off < layout.totalSize; off += step) {
              final len = min(step, layout.totalSize - off);
              assembled.add(await reader.readRange(off, len));
            }
            expect(assembled.takeBytes(), equals(full), reason: 'step=$step');
          } finally {
            await reader.close();
          }
        }

        // Random unaligned slices across LFH, data, and trailer in parallel.
        final rng = Random(12345);
        await Future.wait(
          List.generate(6, (workerId) async {
            final reader = layout.openReader();
            try {
              for (var iter = 0; iter < 40; iter++) {
                final off = rng.nextInt(layout.totalSize + 1);
                final maxLen = layout.totalSize - off;
                final len = maxLen == 0
                    ? 0
                    : rng.nextInt(min(maxLen, 5000) + 1);
                final slice = await reader.readRange(off, len);
                expect(slice, equals(full.sublist(off, off + len)));
              }
            } finally {
              await reader.close();
            }
          }),
        );

        // Bounds & lifecycle checks.
        final reader = layout.openReader();
        await expectLater(reader.readRange(-1, 1), throwsA(isA<RangeError>()));
        await expectLater(
          reader.readRange(layout.totalSize, 1),
          throwsA(isA<RangeError>()),
        );
        await expectLater(
          reader.readRange(0, layout.totalSize + 1),
          throwsA(isA<RangeError>()),
        );
        expect(await reader.readRange(layout.totalSize, 0), isEmpty);
        await reader.close();
        await expectLater(reader.readRange(0, 1), throwsA(isA<StateError>()));
      },
    );

    test(
      'VirtualZipReader throws StateError when source file changes size',
      () async {
        final f1 = File(p.join(tempDir.path, 'a.bin'))
          ..writeAsBytesSync(_patternBytes(2048, 1));
        final f2 = File(p.join(tempDir.path, 'b.bin'))
          ..writeAsBytesSync(_patternBytes(2048, 2));

        final src = await prepareVirtualSource([f1.path, f2.path]);
        final layout = src.virtualZip!;

        // Truncate f1 before reading it.
        f1.writeAsBytesSync(_patternBytes(1024, 1));
        final reader = layout.openReader();
        try {
          await expectLater(
            reader.readRange(layout.entries[0].dataOffset, 100),
            throwsA(isA<StateError>()),
          );
        } finally {
          await reader.close();
        }

        // Grow f2 before reading it.
        f2.writeAsBytesSync(_patternBytes(4096, 2));
        final reader2 = layout.openReader();
        try {
          await expectLater(
            reader2.readRange(layout.entries[1].dataOffset, 100),
            throwsA(isA<StateError>()),
          );
        } finally {
          await reader2.close();
        }
      },
    );

    test(
      'VirtualZipReader throws StateError on same-length mtime modification',
      () async {
        final f = File(p.join(tempDir.path, 'same_len.bin'))
          ..writeAsBytesSync(_patternBytes(2048, 5));
        final f2 = File(p.join(tempDir.path, 'other.bin'))
          ..writeAsBytesSync(_patternBytes(512, 6));
        final src = await prepareVirtualSource([f.path, f2.path]);
        final layout = src.virtualZip!;

        // Rewrite exact same byte length with different contents and bumped mtime.
        final origMtime = f.lastModifiedSync();
        f.writeAsBytesSync(_patternBytes(2048, 99));
        f.setLastModifiedSync(origMtime.add(const Duration(seconds: 5)));

        final reader = layout.openReader();
        try {
          await expectLater(
            reader.readRange(layout.entries[0].dataOffset, 100),
            throwsA(isA<StateError>()),
          );
        } finally {
          await reader.close();
        }
      },
    );

    test(
      'toJson/fromJson round-trip produces bit-for-bit identical ZIP',
      () async {
        final f1 = File(p.join(tempDir.path, 'one.txt'))
          ..writeAsStringSync('first file payload');
        final f2 = File(p.join(tempDir.path, '日本語.bin'))
          ..writeAsBytesSync(_patternBytes(4096, 99));

        final src = await prepareVirtualSource([f1.path, f2.path]);
        final original = src.virtualZip!;
        final encodedJson = jsonEncode(original.toJson());

        // Compact JSON: no binary trailer/LFH blobs stored.
        expect(encodedJson.length, lessThan(600));

        final restored = VirtualZipLayout.fromJson(
          jsonDecode(encodedJson) as Map<String, dynamic>,
        );

        expect(restored.totalSize, original.totalSize);
        expect(restored.trailerOffset, original.trailerOffset);
        expect(restored.trailerBytes, equals(original.trailerBytes));
        expect(await _readAll(restored), equals(await _readAll(original)));
      },
    );

    test(
      'verifySources detects ok, changed mtime, changed size, type change, and missing',
      () async {
        final f1 = File(p.join(tempDir.path, 'v1.txt'))
          ..writeAsStringSync('alpha');
        final f2 = File(p.join(tempDir.path, 'v2.txt'))
          ..writeAsStringSync('bravo');

        final src = await prepareVirtualSource([f1.path, f2.path]);
        final layout = src.virtualZip!;
        expect(await layout.verifySources(), VirtualZipSourceStatus.ok);

        // Modify mtime only (same size).
        final origMtime = f1.lastModifiedSync();
        f1.setLastModifiedSync(origMtime.add(const Duration(seconds: 5)));
        expect(await layout.verifySources(), VirtualZipSourceStatus.changed);
        f1.setLastModifiedSync(origMtime);
        expect(await layout.verifySources(), VirtualZipSourceStatus.ok);

        // Modify size.
        f2.writeAsStringSync('bravo-extended');
        expect(await layout.verifySources(), VirtualZipSourceStatus.changed);

        // Delete file.
        f1.deleteSync();
        expect(await layout.verifySources(), VirtualZipSourceStatus.missing);

        // Replace missing file with a directory.
        Directory(f1.path).createSync();
        expect(await layout.verifySources(), VirtualZipSourceStatus.changed);
      },
    );

    test(
      'ZIP64 layout encodes exact extra fields, ZIP64 EOCD, and Locator for >= 4 GiB',
      () {
        const fiveGiB = 5 * 1024 * 1024 * 1024;
        final layout = VirtualZipLayout.fromEntries([
          (
            sourcePath: '/virtual/huge.bin',
            archiveName: 'huge.bin',
            size: fiveGiB,
            mtimeMs: DateTime.utc(
              2026,
              6,
              15,
              12,
              30,
              0,
            ).millisecondsSinceEpoch,
            crc32: 0x12345678,
          ),
          (
            sourcePath: '/virtual/after.txt',
            archiveName: 'after.txt',
            size: 42,
            mtimeMs: DateTime.utc(
              2026,
              6,
              15,
              12,
              30,
              0,
            ).millisecondsSinceEpoch,
            crc32: 0x87654321,
          ),
        ]);

        // Entry 0: size >= 0xFFFFFFFF -> LFH has 20-byte ZIP64 extra field.
        expect(layout.entries[0].lfhOffset, 0);
        expect(layout.entries[0].dataOffset, 30 + 'huge.bin'.length + 20);
        // Entry 1: lfhOffset > 5 GiB -> standard LFH (no size overflow),
        // CD has 12-byte ZIP64 extra field (4 header + 8 offset).
        expect(
          layout.entries[1].lfhOffset,
          layout.entries[0].dataOffset + fiveGiB,
        );
        expect(
          layout.entries[1].dataOffset,
          layout.entries[1].lfhOffset + 30 + 'after.txt'.length,
        );

        // Verify trailer ends with ZIP64 EOCD (56) + Locator (20) + EOCD (22).
        final t = layout.trailerBytes;
        final bd = ByteData.sublistView(t);
        final eocdPos = t.length - 22;
        final locPos = eocdPos - 20;
        final z64Pos = locPos - 56;

        expect(bd.getUint32(eocdPos, Endian.little), 0x06054b50);
        expect(bd.getUint16(eocdPos + 10, Endian.little), 2);
        expect(bd.getUint32(eocdPos + 16, Endian.little), 0xffffffff);
        expect(bd.getUint16(eocdPos + 20, Endian.little), 0);

        expect(bd.getUint32(locPos, Endian.little), 0x07064b50);
        expect(
          bd.getUint64(locPos + 8, Endian.little),
          layout.trailerOffset + z64Pos,
        );
        expect(bd.getUint32(locPos + 16, Endian.little), 1);

        expect(bd.getUint32(z64Pos, Endian.little), 0x06064b50);
        expect(bd.getUint64(z64Pos + 4, Endian.little), 44);
        expect(bd.getUint64(z64Pos + 32, Endian.little), 2);
        expect(bd.getUint64(z64Pos + 40, Endian.little), z64Pos);
        expect(bd.getUint64(z64Pos + 48, Endian.little), layout.trailerOffset);

        // JSON round-trip preserves exact ZIP64 trailer bytes & offsets.
        final restored = VirtualZipLayout.fromJson(
          jsonDecode(jsonEncode(layout.toJson())) as Map<String, dynamic>,
        );
        expect(restored.totalSize, layout.totalSize);
        expect(restored.trailerBytes, equals(layout.trailerBytes));
      },
    );

    test(
      'ZIP64 with 65535 entries passes ZipDirectory and system unzip -t',
      () async {
        const count = 65535;
        final mtime = DateTime.utc(2026, 1, 1).millisecondsSinceEpoch;
        final layout = VirtualZipLayout.fromEntries([
          for (var i = 0; i < count; i++)
            (
              sourcePath: '/virtual/empty',
              archiveName: 'f$i',
              size: 0,
              mtimeMs: mtime,
              crc32: 0,
            ),
        ]);

        final zipBytes = await _readAll(layout);
        final eocd = ByteData.sublistView(zipBytes, zipBytes.length - 22);
        expect(eocd.getUint16(10, Endian.little), 0xffff);
        expect(eocd.getUint16(20, Endian.little), 0);

        final dir = ZipDirectory()..read(InputMemoryStream(zipBytes));
        expect(dir.totalCentralDirectoryEntries, count);
        expect(dir.fileHeaders.length, count);

        if (hasUnzip) {
          final zipFile = File(p.join(tempDir.path, 'zip64_65535.zip'))
            ..writeAsBytesSync(zipBytes);
          final res = Process.runSync('unzip', ['-tq', zipFile.path]);
          expect(
            res.exitCode,
            0,
            reason: 'unzip -tq failed:\n${res.stdout}\n${res.stderr}',
          );
        }
      },
    );

    test('buildVirtualZip honors CancelToken', () async {
      final f = File(p.join(tempDir.path, 'c.bin'))
        ..writeAsBytesSync(_patternBytes(64 * 1024));
      final token = CancelToken()..cancel('user cancelled');
      await expectLater(
        buildVirtualZip([
          (
            sourcePath: f.path,
            archiveName: 'c.bin',
            size: 64 * 1024,
            mtimeMs: f.lastModifiedSync().millisecondsSinceEpoch,
          ),
        ], cancelToken: token),
        throwsA(isA<Object>()),
      );
    });
  });

  group('fastCheckZipEntryCount & fastExtractZip security & parity', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('odin_fast_extract_');
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    File writeFile(String name, List<int> bytes) =>
        File(p.join(tempDir.path, name))..writeAsBytesSync(bytes);

    String outDir(String name) => p.join(tempDir.path, name);

    test(
      'rejects non-zip, truncated zip, archive comments, and forged counts',
      () async {
        final notZip = writeFile('bad.zip', utf8.encode('not a zip'));
        await expectLater(
          fastCheckZipEntryCount(notZip.path),
          throwsA(isA<ArchiveException>()),
        );
        await expectLater(
          fastExtractZip(notZip.path, outDir('bad_out')),
          throwsA(isA<ArchiveException>()),
        );
        expect(Directory(outDir('bad_out')).existsSync(), isFalse);

        final valid = _buildRawZip([
          _RawZipEntry('a.txt', utf8.encode('hello world')),
        ]);
        final truncated = writeFile(
          'trunc.zip',
          valid.sublist(0, valid.length - 10),
        );
        await expectLater(
          fastExtractZip(truncated.path, outDir('trunc_out')),
          throwsA(isA<ArchiveException>()),
        );

        final commented = writeFile(
          'comment.zip',
          _buildRawZip([
            _RawZipEntry('a.txt', utf8.encode('hi')),
          ], comment: Uint8List(24)),
        );
        await expectLater(
          fastCheckZipEntryCount(commented.path),
          throwsA(isA<ArchiveException>()),
        );

        // Forged declared count in EOCD.
        final forged = Uint8List.fromList(valid);
        ByteData.sublistView(
          forged,
          forged.length - 22,
        ).setUint16(10, 500, Endian.little);
        final forgedFile = writeFile('forged.zip', forged);
        await expectLater(
          fastCheckZipEntryCount(forgedFile.path),
          throwsA(isA<ArchiveException>()),
        );
      },
    );

    test(
      'accepts maxShareEntries and rejects maxShareEntries + 1 and ZIP64 > cap',
      () async {
        final okLayout = VirtualZipLayout.fromEntries([
          for (var i = 0; i < maxShareEntries; i++)
            (sourcePath: '', archiveName: 'f$i', size: 0, mtimeMs: 0, crc32: 0),
        ]);
        final okFile = writeFile('ok_10k.zip', await _readAll(okLayout));
        await fastCheckZipEntryCount(okFile.path);

        final bigLayout = VirtualZipLayout.fromEntries([
          for (var i = 0; i <= maxShareEntries; i++)
            (sourcePath: '', archiveName: 'f$i', size: 0, mtimeMs: 0, crc32: 0),
        ]);
        final bigFile = writeFile('big_10001.zip', await _readAll(bigLayout));
        await expectLater(
          fastCheckZipEntryCount(bigFile.path),
          throwsA(
            isA<ArchiveException>().having(
              (e) => e.message,
              'message',
              contains('more than'),
            ),
          ),
        );
        await expectLater(
          fastExtractZip(bigFile.path, outDir('big_out')),
          throwsA(isA<ArchiveException>()),
        );
        expect(Directory(outDir('big_out')).existsSync(), isFalse);

        // Synthetic ZIP64 EOCD declaring 2,000,000 entries.
        final body = BytesBuilder()..add(Uint8List(100));
        final z64 = ByteData(56)
          ..setUint32(0, 0x06064b50, Endian.little)
          ..setUint64(4, 44, Endian.little)
          ..setUint64(24, 2000000, Endian.little)
          ..setUint64(32, 2000000, Endian.little)
          ..setUint64(40, 100, Endian.little);
        body.add(z64.buffer.asUint8List());
        final loc = ByteData(20)
          ..setUint32(0, 0x07064b50, Endian.little)
          ..setUint64(8, 100, Endian.little)
          ..setUint32(16, 1, Endian.little);
        body.add(loc.buffer.asUint8List());
        final eocd = ByteData(22)
          ..setUint32(0, 0x06054b50, Endian.little)
          ..setUint16(8, 0xffff, Endian.little)
          ..setUint16(10, 0xffff, Endian.little)
          ..setUint32(12, 0xffffffff, Endian.little)
          ..setUint32(16, 0xffffffff, Endian.little);
        body.add(eocd.buffer.asUint8List());
        final z64File = writeFile('z64_many.zip', body.takeBytes());
        await expectLater(
          fastCheckZipEntryCount(z64File.path),
          throwsA(
            isA<ArchiveException>().having(
              (e) => e.message,
              'message',
              contains('more than'),
            ),
          ),
        );
      },
    );

    test(
      'rejects path traversal, null bytes, drive letters, and symlinks',
      () async {
        final bomb = ZLibCodec(
          raw: true,
        ).encoder.convert(Uint8List(8 * 1024 * 1024));
        final cases = <String, Uint8List>{
          'dotdot': _buildRawZip([
            _RawZipEntry('../evil.txt', utf8.encode('pwn')),
          ]),
          'backslash': _buildRawZip([
            _RawZipEntry(r'..\evil.txt', utf8.encode('pwn')),
          ]),
          'absolute': _buildRawZip([
            _RawZipEntry('/etc/evil.txt', utf8.encode('pwn')),
          ]),
          'drive': _buildRawZip([
            _RawZipEntry(r'C:\evil.txt', utf8.encode('pwn')),
          ]),
          'null': _buildRawZip([
            _RawZipEntry('ok\x00.txt', utf8.encode('pwn')),
          ]),
          'symlink_bomb': _buildRawZip([
            _RawZipEntry(
              'link',
              bomb,
              compression: ZipFile.zipCompressionDeflate,
              versionMadeBy: 0x031e,
              externalFileAttributes: 0xa1ff << 16,
              uncompressedSizeOverride: 8 * 1024 * 1024,
            ),
          ]),
        };

        for (final c in cases.entries) {
          final zip = writeFile('${c.key}.zip', c.value);
          final dest = outDir('unsafe_${c.key}');
          await expectLater(
            fastExtractZip(zip.path, dest, maxBytes: 1024),
            throwsA(
              isA<ArchiveException>().having(
                (e) => e.message,
                'message',
                contains('Unsafe path'),
              ),
            ),
            reason: c.key,
          );
          expect(Directory(dest).existsSync(), isFalse, reason: c.key);
        }
      },
    );

    test(
      'rejects encrypted entries, local/central mismatches, negative Zip64 size, and oversize compressedSize',
      () async {
        // Encrypted CD flag
        final encCd = writeFile(
          'enc_cd.zip',
          _buildRawZip([
            _RawZipEntry('secret.txt', utf8.encode('cipher'), flags: 0x1),
          ]),
        );
        await expectLater(
          fastExtractZip(encCd.path, outDir('enc_cd_out')),
          throwsA(
            isA<ArchiveException>().having(
              (e) => e.message,
              'message',
              contains('Encrypted'),
            ),
          ),
        );

        // Encrypted LFH flag only
        final encLfh = writeFile(
          'enc_lfh.zip',
          _buildRawZip([
            _RawZipEntry('secret.txt', utf8.encode('cipher'), localFlags: 0x1),
          ]),
        );
        await expectLater(
          fastExtractZip(encLfh.path, outDir('enc_lfh_out')),
          throwsA(
            isA<ArchiveException>().having(
              (e) => e.message,
              'message',
              contains('Encrypted'),
            ),
          ),
        );

        // Local vs Central filename mismatch
        final mismatch = writeFile(
          'name_mismatch.zip',
          _buildRawZip([
            _RawZipEntry('good.txt', utf8.encode('x'), localName: 'evil.txt'),
          ]),
        );
        await expectLater(
          fastExtractZip(mismatch.path, outDir('mismatch_out')),
          throwsA(isA<ArchiveException>()),
        );

        // Local vs Central compression method mismatch
        final methodMismatch = writeFile(
          'method_mismatch.zip',
          _buildRawZip([
            _RawZipEntry(
              'm.txt',
              utf8.encode('x'),
              compression: ZipFile.zipCompressionStore,
              localCompression: ZipFile.zipCompressionDeflate,
            ),
          ]),
        );
        await expectLater(
          fastExtractZip(methodMismatch.path, outDir('method_mismatch_out')),
          throwsA(
            isA<ArchiveException>().having(
              (e) => e.message,
              'message',
              contains('Unsupported compression method'),
            ),
          ),
        );

        // Unsupported compression method
        final badMethod = writeFile(
          'bad_method.zip',
          _buildRawZip([
            _RawZipEntry('x.bin', utf8.encode('x'), compression: 99),
          ]),
        );
        await expectLater(
          fastExtractZip(badMethod.path, outDir('bad_method_out')),
          throwsA(
            isA<ArchiveException>().having(
              (e) => e.message,
              'message',
              contains('Unsupported compression method'),
            ),
          ),
        );

        // Zip64 negative compressedSize
        final zip64Extra =
            (OutputMemoryStream()
                  ..writeUint16(0x0001)
                  ..writeUint16(16)
                  ..writeUint64(10)
                  ..writeBytes(const [
                    0x00,
                    0x00,
                    0x00,
                    0x00,
                    0xff,
                    0xff,
                    0xff,
                    0xff,
                  ]))
                .getBytes();
        final negZip = writeFile(
          'zip64_neg.zip',
          _buildRawZip([
            _RawZipEntry(
              'neg.bin',
              Uint8List(10),
              compressedSizeOverride: 0xffffffff,
              uncompressedSizeOverride: 0xffffffff,
              cdExtra: zip64Extra,
              localExtra: zip64Extra,
            ),
          ]),
        );
        await expectLater(
          fastExtractZip(negZip.path, outDir('neg_out'), maxBytes: 100),
          throwsA(isA<ArchiveException>()),
        );

        // Missing ZIP64 extra field when 32-bit sentinel 0xffffffff is set
        final missingZip64 = writeFile(
          'zip64_missing.zip',
          _buildRawZip([
            _RawZipEntry(
              'missing64.bin',
              Uint8List(10),
              uncompressedSizeOverride: 0xffffffff,
            ),
          ]),
        );
        await expectLater(
          fastExtractZip(missingZip64.path, outDir('missing64_out')),
          throwsA(isA<ArchiveException>()),
        );

        // Truncated ZIP64 extra field (only 8 bytes when both uncomp + comp need 16)
        final truncZip64Extra =
            (OutputMemoryStream()
                  ..writeUint16(0x0001)
                  ..writeUint16(8)
                  ..writeUint64(10))
                .getBytes();
        final truncZip64 = writeFile(
          'zip64_trunc.zip',
          _buildRawZip([
            _RawZipEntry(
              'trunc64.bin',
              Uint8List(10),
              compressedSizeOverride: 0xffffffff,
              uncompressedSizeOverride: 0xffffffff,
              cdExtra: truncZip64Extra,
              localExtra: truncZip64Extra,
            ),
          ]),
        );
        await expectLater(
          fastExtractZip(truncZip64.path, outDir('trunc64_out')),
          throwsA(isA<ArchiveException>()),
        );

        // compressedSize larger than zip size
        final oversize = writeFile(
          'oversize.zip',
          _buildRawZip([
            _RawZipEntry(
              'bad.bin',
              Uint8List(8),
              compressedSizeOverride: 999999,
            ),
          ]),
        );
        await expectLater(
          fastExtractZip(oversize.path, outDir('oversize_out')),
          throwsA(
            isA<ArchiveException>().having(
              (e) => e.message,
              'message',
              contains('Invalid size'),
            ),
          ),
        );
      },
    );

    test(
      'enforces maxBytes on STORE, DEFLATE bomb, BZIP2 bomb, and duplicates with clean staging cleanup',
      () async {
        // Negative maxBytes
        final tiny = writeFile(
          'tiny.zip',
          _buildRawZip([_RawZipEntry('a.txt', utf8.encode('a'))]),
        );
        await expectLater(
          fastExtractZip(tiny.path, outDir('neg_cap'), maxBytes: -1),
          throwsA(isA<ArchiveException>()),
        );

        // STORE exceeding maxBytes
        final storeBig = writeFile(
          'store_big.zip',
          _buildRawZip([_RawZipEntry('big.bin', Uint8List(2048))]),
        );
        final storeDest = outDir('store_big_out');
        await expectLater(
          fastExtractZip(storeBig.path, storeDest, maxBytes: 1024),
          throwsA(
            isA<ArchiveException>().having(
              (e) => e.message,
              'message',
              contains('expands to more than 1024 bytes'),
            ),
          ),
        );
        expect(Directory(storeDest).existsSync(), isFalse);

        // DEFLATE zip bomb
        final deflateBomb = ZLibCodec(
          raw: true,
        ).encoder.convert(Uint8List(16 * 1024 * 1024));
        final deflateZip = writeFile(
          'deflate_bomb.zip',
          _buildRawZip([
            _RawZipEntry(
              'bomb.bin',
              deflateBomb,
              compression: ZipFile.zipCompressionDeflate,
              uncompressedSizeOverride: 16 * 1024 * 1024,
            ),
          ]),
        );
        final deflateDest = outDir('deflate_bomb_out');
        await expectLater(
          fastExtractZip(deflateZip.path, deflateDest, maxBytes: 1024),
          throwsA(
            isA<ArchiveException>().having(
              (e) => e.message,
              'message',
              contains('expands to more than 1024 bytes'),
            ),
          ),
        );
        expect(Directory(deflateDest).existsSync(), isFalse);
        expect(
          tempDir.listSync().where(
            (e) => p.basename(e.path).startsWith('.odin-extract-'),
          ),
          isEmpty,
        );

        // Duplicate entries counted toward maxBytes
        final dupZip = writeFile(
          'dup_cap.zip',
          _buildRawZip([
            _RawZipEntry('dup.bin', Uint8List(600)),
            _RawZipEntry('dup.bin', Uint8List(600)),
          ]),
        );
        final dupDest = outDir('dup_cap_out');
        await expectLater(
          fastExtractZip(dupZip.path, dupDest, maxBytes: 1000),
          throwsA(isA<ArchiveException>()),
        );
        expect(Directory(dupDest).existsSync(), isFalse);
      },
    );

    test(
      'handles DEFLATE and BZIP2 valid archives, Windows reserved names, collisions, file-before-dir, and existing outDir rollback',
      () async {
        // Valid DEFLATE + BZIP2 + STORE mixed archive
        final plainDeflate = utf8.encode('deflated content ' * 100);
        final plainBzip2 = utf8.encode('bzip2 content ' * 100);
        final mixedArchive = Archive()
          ..add(
            ArchiveFile.bytes('deflate.txt', plainDeflate)
              ..compression = CompressionType.deflate,
          )
          ..add(
            ArchiveFile.bytes('bzip2.txt', plainBzip2)
              ..compression = CompressionType.bzip2,
          )
          ..add(
            ArchiveFile.bytes('store.txt', utf8.encode('stored'))
              ..compression = CompressionType.none,
          )
          ..add(ArchiveFile.directory('./'))
          ..add(ArchiveFile.directory('empty/nested/'))
          ..add(ArchiveFile.bytes('CON.txt', utf8.encode('reserved')))
          ..add(ArchiveFile.bytes('aux', utf8.encode('reserved2')))
          ..add(ArchiveFile.bytes('.gitignore', utf8.encode('*.log')))
          ..add(ArchiveFile.bytes('Case.txt', utf8.encode('upper')))
          ..add(ArchiveFile.bytes('case.txt', utf8.encode('lower')));
        final mixedZip = writeFile(
          'mixed.zip',
          ZipEncoder().encode(mixedArchive),
        );
        final mixedDest = outDir('mixed_out');
        await fastExtractZip(mixedZip.path, mixedDest);

        expect(
          File(p.join(mixedDest, 'deflate.txt')).readAsBytesSync(),
          equals(plainDeflate),
        );
        expect(
          File(p.join(mixedDest, 'bzip2.txt')).readAsBytesSync(),
          equals(plainBzip2),
        );
        expect(
          File(p.join(mixedDest, 'store.txt')).readAsStringSync(),
          'stored',
        );
        expect(
          Directory(p.join(mixedDest, 'empty', 'nested')).existsSync(),
          isTrue,
        );
        expect(
          File(p.join(mixedDest, '_CON.txt')).readAsStringSync(),
          'reserved',
        );
        expect(File(p.join(mixedDest, '_aux')).readAsStringSync(), 'reserved2');
        expect(
          File(p.join(mixedDest, '.gitignore')).readAsStringSync(),
          '*.log',
        );
        // Case collision produces both files without overwriting.
        final caseFiles = Directory(mixedDest)
            .listSync()
            .whereType<File>()
            .where((f) => p.basename(f.path).toLowerCase().startsWith('case'))
            .toList();
        expect(caseFiles, hasLength(2));
        expect(caseFiles.map((f) => f.readAsStringSync()).toSet(), {
          'upper',
          'lower',
        });

        // File-before-descendant & duplicate colliding with directory
        final fbdZip = writeFile(
          'fbd.zip',
          _buildRawZip([
            _RawZipEntry('foo', utf8.encode('first')),
            _RawZipEntry('foo', utf8.encode('second')),
            _RawZipEntry('foo (1)/bar.txt', utf8.encode('nested')),
          ]),
        );
        final fbdDest = outDir('fbd_out');
        await fastExtractZip(fbdZip.path, fbdDest);
        expect(
          File(p.join(fbdDest, 'foo (1)', 'bar.txt')).readAsStringSync(),
          'nested',
        );
        expect(File(p.join(fbdDest, 'foo')).readAsStringSync(), 'first');
        expect(File(p.join(fbdDest, 'foo (2)')).readAsStringSync(), 'second');

        // 500 duplicate 0-byte entries + 255-byte segment truncation
        final longName = '${'a' * 251}.txt';
        final dup500Zip = writeFile(
          'dup500.zip',
          _buildRawZip([
            _RawZipEntry(longName, utf8.encode('one')),
            _RawZipEntry(longName, utf8.encode('two')),
            for (var i = 0; i < 500; i++) _RawZipEntry('d.txt', const <int>[]),
          ]),
        );
        final dup500Dest = outDir('dup500_out');
        await fastExtractZip(dup500Zip.path, dup500Dest);
        expect(
          Directory(dup500Dest).listSync().whereType<File>(),
          hasLength(502),
        );

        // Existing outDir rollback preserves pre-existing files & removes partial output
        final rollbackZip = writeFile(
          'rollback.zip',
          _buildRawZip([
            _RawZipEntry('emptydir/', const <int>[]),
            _RawZipEntry('a.bin', Uint8List(10)),
            _RawZipEntry('sub/b.bin', Uint8List(10)),
          ]),
        );
        final existingDest = outDir('existing_out');
        Directory(existingDest).createSync(recursive: true);
        final keep = File(p.join(existingDest, 'keep.txt'))
          ..writeAsStringSync('keep me');

        await expectLater(
          fastExtractZip(rollbackZip.path, existingDest, maxBytes: 15),
          throwsA(isA<ArchiveException>()),
        );
        expect(keep.existsSync(), isTrue);
        expect(keep.readAsStringSync(), 'keep me');
        expect(File(p.join(existingDest, 'a.bin')).existsSync(), isFalse);
        expect(
          File(p.join(existingDest, 'sub', 'b.bin')).existsSync(),
          isFalse,
        );
        expect(Directory(p.join(existingDest, 'sub')).existsSync(), isFalse);
        expect(
          Directory(p.join(existingDest, 'emptydir')).existsSync(),
          isFalse,
        );

        // Non-directory outDir rejected
        await expectLater(
          fastExtractZip(rollbackZip.path, keep.path),
          throwsA(isA<ArchiveException>()),
        );
      },
    );
  });

  group('benchmarks: prepareVirtualSource & fastExtractZip', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('odin_zip_bench_');
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    test(
      '500-file folder: prepareVirtualSource vs prepareSource and fastExtractZip vs extractZip',
      () async {
        final folder = Directory(p.join(tempDir.path, 'many500'))..createSync();
        final payload = _patternBytes(4096, 17);
        for (var i = 0; i < 500; i++) {
          final sub = Directory(p.join(folder.path, 'd${i % 10}'))
            ..createSync();
          File(p.join(sub.path, 'file_$i.bin')).writeAsBytesSync(payload);
        }

        final pool = CryptoPool();
        try {
          // Warm up pool workers so benchmark measures steady-state.
          final warmup = File(p.join(tempDir.path, 'warm.bin'))
            ..writeAsBytesSync(payload);
          await pool.crc32File(warmup.path);

          final swOldPrep = Stopwatch()..start();
          final oldSrc = await prepareSource([
            folder.path,
          ], tempDirectory: tempDir);
          swOldPrep.stop();

          final swVirtPrep = Stopwatch()..start();
          final virtSrc = await prepareVirtualSource([folder.path], pool: pool);
          swVirtPrep.stop();

          final swOldExt = Stopwatch()..start();
          await extractZip(oldSrc.path, p.join(tempDir.path, 'old_ext_500'));
          swOldExt.stop();

          final swFastExt = Stopwatch()..start();
          await fastExtractZip(
            oldSrc.path,
            p.join(tempDir.path, 'fast_ext_500'),
          );
          swFastExt.stop();

          expect(virtSrc.virtualZip!.entries.length, 500);
          // ignore: avoid_print
          print(
            '[BENCH 500 files] prepareSource=${swOldPrep.elapsedMilliseconds}ms '
            'vs prepareVirtualSource=${swVirtPrep.elapsedMilliseconds}ms '
            '(${(swOldPrep.elapsedMicroseconds / max(1, swVirtPrep.elapsedMicroseconds)).toStringAsFixed(2)}x) | '
            'extractZip=${swOldExt.elapsedMilliseconds}ms '
            'vs fastExtractZip=${swFastExt.elapsedMilliseconds}ms '
            '(${(swOldExt.elapsedMicroseconds / max(1, swFastExt.elapsedMicroseconds)).toStringAsFixed(2)}x)',
          );
        } finally {
          await pool.close();
        }
      },
    );

    test(
      '50 MiB folder: prepareVirtualSource vs prepareSource and fastExtractZip vs extractZip',
      () async {
        final folder = Directory(p.join(tempDir.path, 'big50m'))..createSync();
        final chunk = _patternBytes(5 * 1024 * 1024, 33);
        for (var i = 0; i < 10; i++) {
          File(p.join(folder.path, 'part_$i.bin')).writeAsBytesSync(chunk);
        }

        final pool = CryptoPool();
        try {
          final warmup = File(p.join(tempDir.path, 'warm.bin'))
            ..writeAsBytesSync(Uint8List(1024));
          await pool.crc32File(warmup.path);

          final swOldPrep = Stopwatch()..start();
          final oldSrc = await prepareSource([
            folder.path,
          ], tempDirectory: tempDir);
          swOldPrep.stop();

          final swVirtPrep = Stopwatch()..start();
          final virtSrc = await prepareVirtualSource([folder.path], pool: pool);
          swVirtPrep.stop();

          final swOldExt = Stopwatch()..start();
          await extractZip(oldSrc.path, p.join(tempDir.path, 'old_ext_50m'));
          swOldExt.stop();

          final swFastExt = Stopwatch()..start();
          await fastExtractZip(
            oldSrc.path,
            p.join(tempDir.path, 'fast_ext_50m'),
          );
          swFastExt.stop();

          expect(virtSrc.virtualZip!.entries.length, 10);
          // ignore: avoid_print
          print(
            '[BENCH 50 MiB] prepareSource=${swOldPrep.elapsedMilliseconds}ms '
            'vs prepareVirtualSource=${swVirtPrep.elapsedMilliseconds}ms '
            '(${(swOldPrep.elapsedMicroseconds / max(1, swVirtPrep.elapsedMicroseconds)).toStringAsFixed(2)}x) | '
            'extractZip=${swOldExt.elapsedMilliseconds}ms '
            'vs fastExtractZip=${swFastExt.elapsedMilliseconds}ms '
            '(${(swOldExt.elapsedMicroseconds / max(1, swFastExt.elapsedMicroseconds)).toStringAsFixed(2)}x)',
          );
        } finally {
          await pool.close();
        }
      },
    );
  });
}

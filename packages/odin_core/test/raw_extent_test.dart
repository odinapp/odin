import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('odin_raw_extent_test_');
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test(
    'RawExtentLayout prepares, encrypts, and decrypts multi-file folder directly (1x disk, byte-for-byte)',
    () async {
      final srcDir = Directory(p.join(tmp.path, 'trip_photos'));
      await Directory(p.join(srcDir.path, 'sub')).create(recursive: true);

      final f1Data = Uint8List.fromList(
        List.generate(600 * 1024, (i) => (i * 17 + 1) & 0xff),
      );
      final f2Data = Uint8List(0); // empty file
      final f3Data = Uint8List.fromList(
        List.generate(700 * 1024, (i) => (i * 31 + 7) & 0xff),
      ); // crosses 1 MiB chunk boundary
      final f4Data = Uint8List.fromList(
        utf8.encode('hello from nested subfolder!\n'),
      );

      await File(p.join(srcDir.path, '01_photo.jpg')).writeAsBytes(f1Data);
      await File(p.join(srcDir.path, '02_empty.txt')).writeAsBytes(f2Data);
      await File(p.join(srcDir.path, '03_clip.bin')).writeAsBytes(f3Data);
      await File(p.join(srcDir.path, 'sub', 'notes.txt')).writeAsBytes(f4Data);

      final layout = await RawExtentLayout.prepare([srcDir.path]);
      expect(layout.displayName, 'trip_photos');
      expect(layout.entries, hasLength(4));
      expect(
        layout.totalPlainSize,
        f1Data.length + f2Data.length + f3Data.length + f4Data.length,
      );
      expect(layout.ctSize, ctLen(layout.totalPlainSize));
      expect(layout.partCount, 1);

      final salt = Uint8List.fromList(List.generate(16, (i) => i + 5));
      final keys = await V3Keys.derive('alpha-bravo-charlie-delta-echo', salt);

      final ctPart = await encryptExtentPart(keys, layout, 0);
      expect(ctPart.length, layout.ctSize);

      // Decrypt directly to disk without any temp .zip.
      final files = [
        for (final e in layout.entries)
          FileEntry(path: e.relativePath, size: e.size, offset: e.offset),
      ];
      final totalChunks = layout.totalChunks;
      Stream<Uint8List> plainChunks() async* {
        var pos = 0;
        for (var c = 0; c < totalChunks; c++) {
          final isLast = c == totalChunks - 1;
          final len = isLast ? (ctPart.length - pos) : chunkCt;
          final plain = await openChunk(
            keys,
            Uint8List.sublistView(ctPart, pos, pos + len),
            c,
            isLast,
          );
          pos += len;
          yield plain;
        }
      }

      final outDir = p.join(tmp.path, 'out_direct');
      await decryptExtentDirectToDir(plainChunks(), files, outDir);

      expect(await File(p.join(outDir, '01_photo.jpg')).readAsBytes(), f1Data);
      expect(await File(p.join(outDir, '02_empty.txt')).readAsBytes(), f2Data);
      expect(await File(p.join(outDir, '03_clip.bin')).readAsBytes(), f3Data);
      expect(
        await File(p.join(outDir, 'sub', 'notes.txt')).readAsBytes(),
        f4Data,
      );

      // Selective single-file fetch for nested notes.txt (lives ONLY in chunk 1!).
      final notesEntry = files.last;
      final plan = planSingleFileRanges(notesEntry, layout.totalPlainSize);
      expect(plan.startChunk, 1);
      expect(plan.endChunk, 2);
      expect(plan.partRanges, hasLength(1));
      final r = plan.partRanges.single;
      // Verify we ONLY touch chunk 1 ciphertext, NOT chunk 0 (~1 MiB saved!).
      expect(r.byteStart, chunkCt);
      expect(r.byteEnd, ctPart.length - 1);

      final ctSlice = Uint8List.sublistView(ctPart, r.byteStart, r.byteEnd + 1);
      final singleOut = File(p.join(tmp.path, 'notes_only.txt'));
      await decryptSingleExtentFile(
        Stream.fromFuture(openChunk(keys, ctSlice, 1, true)),
        plan.skipHead,
        notesEntry.size,
        singleOut,
      );
      expect(await singleOut.readAsBytes(), f4Data);
    },
  );

  test(
    'safeExtentChildPath rejects traversal, absolute paths, and null bytes',
    () {
      final root = p.join(tmp.path, 'safe_root');
      expect(
        () => safeExtentChildPath(root, '../escape.txt'),
        throwsFormatException,
      );
      expect(
        () => safeExtentChildPath(root, 'a/../../escape.txt'),
        throwsFormatException,
      );
      expect(
        () => safeExtentChildPath(root, '/etc/passwd'),
        throwsFormatException,
      );
      expect(
        () => safeExtentChildPath(root, 'C:\\Windows\\sys'),
        throwsFormatException,
      );
      expect(
        () => safeExtentChildPath(root, 'bad\x00name.txt'),
        throwsFormatException,
      );
      final ok = safeExtentChildPath(root, 'sub/report.pdf');
      expect(p.isWithin(root, ok), isTrue);
    },
  );

  test(
    'OdinRepositoryImpl round-trips v4 raw-extent upload, cut-through link callback, selective single-file download, and full download',
    () async {
      final storedShares = <String, Map<String, Object?>>{};
      final storedParts = <String, Uint8List>{};
      var selectiveRequests = 0;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final path = req.uri.path;
        if (path == '/api/v4/shares' && req.method == 'POST') {
          final body =
              jsonDecode(await utf8.decoder.bind(req).join())
                  as Map<String, dynamic>;
          final id = (body['id'] as String?) ?? 'V4TEST01';
          storedShares[id] = {
            'v': 4,
            'status': 'uploading',
            'layout': body['layout'],
            'salt': body['salt'],
            'manifest': body['manifest'],
            'ctSize': body['ctSize'],
            'partSize': v4PartSize,
            'partCount': v4PartCountFor(body['ctSize'] as int),
            'uploadedParts': <int>[],
            'expiresAt': DateTime.now()
                .toUtc()
                .add(const Duration(days: 1))
                .toIso8601String(),
          };
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode({
                'v': 4,
                'id': id,
                'ownerSecret': 'owner-secret-1234',
                'uploadToken': 'upload-tok-1234',
                'partSize': v4PartSize,
                'partCount': v4PartCountFor(body['ctSize'] as int),
                'expiresAt': storedShares[id]!['expiresAt'],
              }),
            );
          await req.response.close();
          return;
        }
        final partMatch = RegExp(
          r'^/api/v4/shares/([0-9A-Z]+)/parts/(\d+)$',
        ).firstMatch(path);
        if (partMatch != null) {
          final id = partMatch.group(1)!;
          final pIdx = int.parse(partMatch.group(2)!);
          if (req.method == 'PUT') {
            final builder = BytesBuilder(copy: false);
            await for (final chunk in req) {
              builder.add(chunk);
            }
            storedParts['$id/$pIdx'] = builder.takeBytes();
            final share = storedShares[id]!;
            final up = share['uploadedParts'] as List<int>;
            if (!up.contains(pIdx)) up.add(pIdx);
            if (up.length >= (share['partCount'] as int)) {
              share['status'] = 'complete';
            }
            req.response
              ..statusCode = 200
              ..headers.contentType = ContentType.json
              ..write(
                jsonEncode({
                  'part': pIdx,
                  'status': share['status'],
                  'uploadedCount': up.length,
                }),
              );
            await req.response.close();
            return;
          }
          if (req.method == 'GET') {
            final data = storedParts['$id/$pIdx']!;
            final rangeHdr = req.headers.value(HttpHeaders.rangeHeader);
            if (rangeHdr != null) {
              selectiveRequests++;
              final m = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(rangeHdr)!;
              final start = int.parse(m.group(1)!);
              final end = int.parse(m.group(2)!);
              final slice = Uint8List.sublistView(data, start, end + 1);
              req.response
                ..statusCode = 206
                ..headers.set(
                  HttpHeaders.contentRangeHeader,
                  'bytes $start-$end/${data.length}',
                )
                ..headers.contentLength = slice.length
                ..add(slice);
              await req.response.close();
              return;
            }
            req.response
              ..statusCode = 200
              ..headers.contentLength = data.length
              ..add(data);
            await req.response.close();
            return;
          }
        }
        final infoMatch = RegExp(
          r'^/api/v3/files/([0-9A-Z]+)$',
        ).firstMatch(path);
        if (infoMatch != null && req.method == 'GET') {
          final share = storedShares[infoMatch.group(1)!];
          if (share == null) {
            req.response.statusCode = 404;
            await req.response.close();
            return;
          }
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(share));
          await req.response.close();
          return;
        }
        if (path.endsWith('/received')) {
          req.response.statusCode = 204;
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final repo = OdinRepositoryImpl(
        config: OdinClientConfig(
          environment: OdinEnvironment(
            apiUrl: 'http://127.0.0.1:${server.port}/',
            apiVersion: 'v3',
            successfulStatusCode: 200,
          ),
          appVersion: '2.0.0',
        ),
      );
      addTearDown(repo.close);

      final folder = Directory(p.join(tmp.path, 'docs'));
      await folder.create();
      final aBytes = Uint8List.fromList(utf8.encode('alpha document contents'));
      final bBytes = Uint8List.fromList(
        List.generate(50 * 1024, (i) => (i * 13) & 0xff),
      );
      await File(p.join(folder.path, 'a.txt')).writeAsBytes(aBytes);
      await File(p.join(folder.path, 'b.bin')).writeAsBytes(bBytes);

      ShareCode? earlyCode;
      final upRes = await repo.uploadV4Extent([
        folder.path,
      ], onLinkReady: (c) => earlyCode = c);
      expect(upRes, isA<Success<UploadResult, OdinFailure>>());
      final uploaded = (upRes as Success<UploadResult, OdinFailure>).value;
      expect(earlyCode, isNotNull);
      expect(earlyCode!.id, uploaded.code.id);

      // Fetch info via unified v3/v4 open endpoint.
      final infoRes = await repo.fetchInfo(uploaded.code);
      final info = (infoRes as Success<FileInfo, OdinFailure>).value;
      expect(info.isV4, isTrue);
      expect(info.isExtent, isTrue);
      expect(info.supportsSelectiveDownload, isTrue);
      expect(info.files.map((f) => f.path).toList(), ['a.txt', 'b.bin']);

      // Selective single-file download of file index 1 (`b.bin`).
      final singleDir = p.join(tmp.path, 'single_out');
      final singleRes = await repo.downloadSingleFile(
        uploaded.code,
        1,
        singleDir,
      );
      final single = (singleRes as Success<DownloadResult, OdinFailure>).value;
      expect(selectiveRequests, 1);
      expect(await File(single.path).readAsBytes(), bBytes);

      // Full download extracts directly into folder with zero temp zip.
      final fullDir = p.join(tmp.path, 'full_out');
      final fullRes = await repo.download(uploaded.code, fullDir);
      final full = (fullRes as Success<DownloadResult, OdinFailure>).value;
      expect(full.extracted, isTrue);
      expect(await File(p.join(full.path, 'a.txt')).readAsBytes(), aBytes);
      expect(await File(p.join(full.path, 'b.bin')).readAsBytes(), bBytes);
    },
  );

  test(
    'safeExtentChildPath prefixes Windows reserved names revealed after 200-byte tail truncation',
    () {
      final paddedCon = 'a${' ' * 200}CON.txt';
      final out1 = safeExtentChildPath('/tmp/odin-root', paddedCon);
      expect(p.basename(out1), '_CON.txt');

      final paddedNul = 'x${' ' * 200}NUL...';
      final out2 = safeExtentChildPath('/tmp/odin-root', paddedNul);
      expect(p.basename(out2), '_NUL');
    },
  );

  test(
    'FileInfo.fromManifest rejects truncated or non-contiguous v4 extent file tables',
    () {
      expect(
        () => FileInfo.fromManifest(
          {
            'name': 'docs',
            'size': 20,
            'zipped': false,
            'fileCount': 2,
            'files': [
              {'path': 'a.txt', 'size': 10, 'offset': 0},
            ],
          },
          ctSize: ctLen(20),
          expiresAt: DateTime.now().add(const Duration(hours: 1)),
          version: 4,
          layout: 'extent',
        ),
        throwsFormatException,
      );
      expect(
        () => FileInfo.fromManifest(
          {
            'name': 'docs',
            'size': 20,
            'zipped': false,
            'fileCount': 2,
            'files': [
              {'path': 'a.txt', 'size': 10, 'offset': 0},
              {'path': 'b.txt', 'size': 10, 'offset': 12},
            ],
          },
          ctSize: ctLen(20),
          expiresAt: DateTime.now().add(const Duration(hours: 1)),
          version: 4,
          layout: 'extent',
        ),
        throwsFormatException,
      );
    },
  );

  test(
    'decryptExtentDirectToDir preserves both NFC and NFD colliding filenames without data loss',
    () async {
      final tmp = await Directory.systemTemp.createTemp('odin_nfc_nfd_');
      addTearDown(() => tmp.delete(recursive: true));
      final a = Uint8List.fromList(utf8.encode('nfc-payload'));
      final b = Uint8List.fromList(utf8.encode('nfd-payload'));
      final entries = [
        FileEntry(path: 'caf\u00e9.txt', size: a.length, offset: 0),
        FileEntry(path: 'cafe\u0301.txt', size: b.length, offset: a.length),
      ];
      final combined = Uint8List(a.length + b.length)
        ..setRange(0, a.length, a)
        ..setRange(a.length, a.length + b.length, b);
      await decryptExtentDirectToDir(
        Stream.value(combined),
        entries,
        tmp.path,
      );
      final written = tmp.listSync().whereType<File>().toList();
      expect(written.length, 2);
      final payloads = [for (final f in written) utf8.decode(await f.readAsBytes())]..sort();
      expect(payloads, ['nfc-payload', 'nfd-payload']);
    },
  );
}

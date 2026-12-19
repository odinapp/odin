import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'fake_worker.dart';

const _mib = 1024 * 1024;

Uint8List _patternBytes(int n, [int seed = 0]) {
  final out = Uint8List(n);
  for (var i = 0; i < n; i++) {
    out[i] = (i * 31 + seed) % 251;
  }
  return out;
}

T _ok<T>(Result<T, OdinFailure> r) =>
    r.resolve((v) => v, (f) => fail('expected success, got ${f.reason}: $f'));

OdinFailure _err<T>(Result<T, OdinFailure> r) =>
    r.resolve((_) => fail('expected a failure'), (f) => f);

void main() {
  late FakeWorker worker;
  late Directory tmp;
  late OdinRepositoryImpl repo;
  final sleeps = <Duration>[];

  OdinClientConfig configFor(Uri baseUri, {String appVersion = '2.0.1'}) =>
      OdinClientConfig(
        environment: OdinEnvironment(
          apiUrl: baseUri.toString(),
          apiVersion: 'v3',
          successfulStatusCode: 200,
        ),
        appVersion: appVersion,
      );

  Future<File> writeFile(String name, List<int> content) async {
    final f = File(p.join(tmp.path, 'src', name));
    await f.parent.create(recursive: true);
    return f..writeAsBytesSync(content);
  }

  String outDir([String name = 'out']) => p.join(tmp.path, name);

  setUp(() async {
    OdinRepositoryImpl.clearSingleUploadSupportCache();
    sleeps.clear();
    tmp = await Directory.systemTemp.createTemp('odin_transport_perf_test');
    worker = await FakeWorker.start();
    repo = OdinRepositoryImpl(
      config: configFor(worker.baseUri),
      sleep: (d) async => sleeps.add(d),
    );
  });

  tearDown(() async {
    repo.close();
    await worker.close();
    await tmp.delete(recursive: true);
  });

  group('single-shot upload fast path', () {
    for (final (label, size) in [
      ('10 KiB', 10 * 1024),
      ('1 MiB', _mib),
      ('exact 8 MiB (partSize)', partChunks * chunkPt),
    ]) {
      test('$label completes in 1 HTTP RTT and downloads byte-exact', () async {
        final content = _patternBytes(size, 17);
        final src = await writeFile('single_$size.bin', content);
        final job = _ok(await repo.prepareUpload([src.path]));
        expect(job.partCount, 1);
        expect(job.ctSize, lessThanOrEqualTo(partSize));

        final progressEvents = <(int, int)>[];
        final jobUpdates = <String?>[];
        final up = _ok(
          await repo.runUpload(
            job,
            onProgress: (done, total) => progressEvents.add((done, total)),
            onJobUpdate: (j) => jobUpdates.add(j.id),
          ),
        );

        expect(
          worker.log.where((l) => l == 'POST /api/v3/uploads/single'),
          hasLength(1),
        );
        expect(worker.log.where((l) => l == 'POST /api/v3/uploads'), isEmpty);
        expect(worker.partsPut(up.code.id), isEmpty);
        expect(worker.log.where((l) => l.endsWith('/complete')), isEmpty);

        expect(progressEvents, isNotEmpty);
        expect(progressEvents.last, (job.ctSize, job.ctSize));
        expect(jobUpdates, [up.code.id]);
        expect(job.completedExpiresAt, up.expiresAt);

        final down = _ok(await repo.download(up.code, outDir('single_$size')));
        expect(File(down.path).readAsBytesSync(), content);
      });
    }

    test(
      '404 falls back transparently to 3-step multipart and caches origin',
      () async {
        worker.supportSingleUpload = false;

        final c1 = _patternBytes(32 * 1024, 3);
        final f1 = await writeFile('fb1.bin', c1);
        final up1 = _ok(
          await repo.runUpload(_ok(await repo.prepareUpload([f1.path]))),
        );

        expect(
          worker.log.where((l) => l == 'POST /api/v3/uploads/single'),
          hasLength(1),
        );
        expect(
          worker.log.where((l) => l == 'POST /api/v3/uploads'),
          hasLength(1),
        );
        expect(worker.partsPut(up1.code.id), [1]);
        expect(
          worker.log.where(
            (l) => l == 'POST /api/v3/uploads/${up1.code.id}/complete',
          ),
          hasLength(1),
        );

        // Second upload to the same origin must skip /single altogether.
        final c2 = _patternBytes(16 * 1024, 5);
        final f2 = await writeFile('fb2.bin', c2);
        final up2 = _ok(
          await repo.runUpload(_ok(await repo.prepareUpload([f2.path]))),
        );
        expect(
          worker.log.where((l) => l == 'POST /api/v3/uploads/single'),
          hasLength(1),
          reason: 'origin cached as lacking /single after first 404',
        );
        expect(worker.partsPut(up2.code.id), [1]);

        final d1 = _ok(await repo.download(up1.code, outDir('fb1')));
        final d2 = _ok(await repo.download(up2.code, outDir('fb2')));
        expect(File(d1.path).readAsBytesSync(), c1);
        expect(File(d2.path).readAsBytesSync(), c2);
      },
    );

    test('405 on /single falls back cleanly to 3-step multipart', () async {
      final hits = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        hits.add('${req.method} ${req.uri.path}');
        final res = req.response;
        if (req.method == 'POST' && req.uri.path == '/api/v3/uploads/single') {
          await req.drain<void>();
          res
            ..statusCode = 405
            ..write('method not allowed');
          await res.close();
          return;
        }
        if (req.method == 'POST' && req.uri.path == '/api/v3/uploads') {
          final raw = jsonDecode(await utf8.decodeStream(req)) as Map;
          res
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode({
                'id': raw['id'],
                'ownerSecret': 'owner-405',
                'uploadToken': 'tok-405',
                'partSize': partSize,
                'partCount': 1,
              }),
            );
          await res.close();
          return;
        }
        if (req.method == 'PUT' && req.uri.path.contains('/parts/1')) {
          await req.drain<void>();
          res
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'n': 1, 'etag': 'etag-405'}));
          await res.close();
          return;
        }
        if (req.method == 'POST' && req.uri.path.endsWith('/complete')) {
          await req.drain<void>();
          res
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode({
                'id': 'ignored',
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(days: 1))
                    .toIso8601String(),
              }),
            );
          await res.close();
          return;
        }
        await req.drain<void>();
        res.statusCode = 404;
        await res.close();
      });

      final customRepo = OdinRepositoryImpl(
        config: configFor(Uri.parse('http://127.0.0.1:${server.port}/')),
      );
      addTearDown(customRepo.close);

      final f = await writeFile('m405.bin', _patternBytes(4096, 11));
      final up = _ok(
        await customRepo.runUpload(
          _ok(await customRepo.prepareUpload([f.path])),
        ),
      );
      expect(up.ownerSecret, 'owner-405');
      expect(hits.first, 'POST /api/v3/uploads/single');
      expect(hits, contains('POST /api/v3/uploads'));
    });

    test('handles 409, 413, 426, and 429/503 Retry-After on /single', () async {
      final f = await writeFile('err_single.bin', _patternBytes(1024, 9));

      // 409 id taken
      worker
        ..forceNextStatus = 409
        ..forceNextError = 'id taken';
      final f409 = _err(
        await repo.runUpload(_ok(await repo.prepareUpload([f.path]))),
      );
      expect(f409.statusCode, 409);
      expect(f409.reason, OdinFailureReason.unknown);

      // 413 too large
      worker
        ..forceNextStatus = 413
        ..forceNextError = 'file too large for tier';
      final f413 = _err(
        await repo.runUpload(_ok(await repo.prepareUpload([f.path]))),
      );
      expect(f413.statusCode, 413);
      expect(f413.reason, OdinFailureReason.tooLarge);

      // 426 update_required
      worker.minAppVersion = '9.9.9';
      final f426 = _err(
        await repo.runUpload(_ok(await repo.prepareUpload([f.path]))),
      );
      expect(f426.statusCode, 426);
      expect(f426.reason, OdinFailureReason.updateRequired);
      worker.minAppVersion = null;

      // 429 + Retry-After retries once and succeeds
      sleeps.clear();
      worker
        ..forceNextStatus = 429
        ..forceNextHeaders = {'Retry-After': '3'};
      final ok429 = _ok(
        await repo.runUpload(_ok(await repo.prepareUpload([f.path]))),
      );
      expect(ok429.code.id, isNotEmpty);
      expect(sleeps, [const Duration(seconds: 3)]);
    });

    test(
      'retries transient 503 on /single up to 3 attempts with backoff',
      () async {
        final content = _patternBytes(48 * 1024, 15);
        final src = await writeFile('single_503.bin', content);

        // Two 503s -> 3rd attempt succeeds.
        sleeps.clear();
        worker.log.clear();
        worker.failSingle503Count = 2;
        final up = _ok(
          await repo.runUpload(_ok(await repo.prepareUpload([src.path]))),
        );
        expect(
          worker.log.where((l) => l == 'POST /api/v3/uploads/single'),
          hasLength(3),
        );
        expect(sleeps, hasLength(2));
        final down = _ok(await repo.download(up.code, outDir('single_503')));
        expect(File(down.path).readAsBytesSync(), content);

        // Three consecutive 503s -> exhausts 3 attempts and returns Failure.
        sleeps.clear();
        worker.log.clear();
        worker.failSingle503Count = 3;
        final failRes = _err(
          await repo.runUpload(_ok(await repo.prepareUpload([src.path]))),
        );
        expect(failRes.statusCode, 503);
        expect(
          worker.log.where((l) => l == 'POST /api/v3/uploads/single'),
          hasLength(3),
        );
        expect(sleeps, hasLength(2));
      },
    );

    test(
      'multi-chunk VirtualZipLayout single-shot upload encrypts in parallel and extracts intact',
      () async {
        final aBytes = _patternBytes(1200 * 1024, 3);
        final bBytes = _patternBytes(1300 * 1024, 7);
        final cBytes = _patternBytes(900 * 1024, 11);
        final fA = await writeFile('vzip_single/a.bin', aBytes);
        final fB = await writeFile('vzip_single/b.bin', bBytes);
        final fC = await writeFile('vzip_single/c.bin', cBytes);

        final job = _ok(await repo.prepareUpload([fA.path, fB.path, fC.path]));
        expect(job.virtualZip, isNotNull);
        expect(job.partCount, 1);
        expect(job.sourceSize, greaterThan(chunkPt));

        final up = _ok(await repo.runUpload(job));
        expect(
          worker.log.where((l) => l == 'POST /api/v3/uploads/single'),
          hasLength(1),
        );

        final down = _ok(await repo.download(up.code, outDir('vzip_single')));
        expect(down.extracted, isTrue);
        expect(
          File(p.join(down.path, 'a.bin')).readAsBytesSync(),
          equals(aBytes),
        );
        expect(
          File(p.join(down.path, 'b.bin')).readAsBytesSync(),
          equals(bBytes),
        );
        expect(
          File(p.join(down.path, 'c.bin')).readAsBytesSync(),
          equals(cBytes),
        );
      },
    );

    test(
      'injected custom Dio returning 404 on /single falls back cleanly',
      () async {
        final paths = <String>[];
        final dio = Dio(
          BaseOptions(
            baseUrl: 'http://127.0.0.1:1/api/v3/',
            validateStatus: (_) => true,
          ),
        )..httpClientAdapter = _Fallback404Adapter(paths);
        addTearDown(() => dio.close(force: true));

        final injectedRepo = OdinRepositoryImpl(
          config: configFor(Uri.parse('http://127.0.0.1:1/')),
          dio: dio,
        );
        addTearDown(injectedRepo.close);

        final f = await writeFile('dio_fb.bin', _patternBytes(2048, 2));
        final up = _ok(
          await injectedRepo.runUpload(
            _ok(await injectedRepo.prepareUpload([f.path])),
          ),
        );
        expect(up.ownerSecret, 'mock-owner');
        expect(paths, [
          'POST uploads/single',
          'POST uploads',
          'PUT uploads/${up.code.id}/parts/1',
          'POST uploads/${up.code.id}/complete',
        ]);
      },
    );
  });

  group('high-throughput parallel multipart upload', () {
    test('24 MiB multi-part upload round-trips byte-exact', () async {
      final content = _patternBytes(24 * _mib + 13, 21);
      final src = await writeFile('big_up.bin', content);
      final job = _ok(await repo.prepareUpload([src.path]));
      expect(job.partCount, 4);

      final progress = <int>[];
      final up = _ok(
        await repo.runUpload(
          job,
          onProgress: (done, total) {
            expect(total, job.ctSize);
            progress.add(done);
          },
        ),
      );
      expect(worker.partsPut(up.code.id).toSet(), {1, 2, 3, 4});
      expect(progress.first, 0);
      expect(progress.last, job.ctSize);

      final down = _ok(await repo.download(up.code, outDir('big_up')));
      expect(File(down.path).readAsBytesSync(), content);
    });

    test('transient 503 on one part retries and completes intact', () async {
      final content = _patternBytes(24 * _mib, 33);
      final src = await writeFile('retry_part.bin', content);
      final job = _ok(await repo.prepareUpload([src.path]));
      expect(job.partCount, 3);

      worker.failPart503Count = 1;
      final up = _ok(await repo.runUpload(job));
      expect(worker.partsPut(up.code.id), hasLength(4));
      expect(sleeps, [const Duration(seconds: 2)]);

      final down = _ok(await repo.download(up.code, outDir('retry_part')));
      expect(File(down.path).readAsBytesSync(), content);
    });

    test(
      'source modified mid-upload aborts and deletes server upload',
      () async {
        final content = _patternBytes(24 * _mib, 41);
        final src = await writeFile('mut_up.bin', content);
        final job = _ok(await repo.prepareUpload([src.path]));

        var mutated = false;
        worker.onPartComplete = (id, n) async {
          if (mutated) return;
          mutated = true;
          src.writeAsBytesSync([7, 8, 9], mode: FileMode.append);
        };

        final f = _err(await repo.runUpload(job));
        expect(f.reason, OdinFailureReason.sourceChanged);
        expect(worker.log, contains('DELETE /api/v3/uploads/${job.id}'));
        expect(worker.log.where((l) => l.endsWith('/complete')), isEmpty);
        expect(worker.records, isEmpty);
      },
    );

    test(
      'in-place same-length mtime change before part retry aborts instead of re-encrypting',
      () async {
        final content = _patternBytes(16 * _mib, 43);
        final src = await writeFile('mut_same_len.bin', content);
        final job = _ok(await repo.prepareUpload([src.path]));
        expect(job.partCount, 2);

        worker.failPart503Count = 1;
        // Mutate same length + bump mtime while backoff sleeps before retry.
        final origMtime = src.lastModifiedSync();
        var touched = false;
        final retryRepo = OdinRepositoryImpl(
          config: configFor(worker.baseUri),
          sleep: (d) async {
            sleeps.add(d);
            if (!touched) {
              touched = true;
              final mutated = Uint8List.fromList(content);
              mutated[0] ^= 0xff;
              src.writeAsBytesSync(mutated);
              src.setLastModifiedSync(
                origMtime.add(const Duration(seconds: 5)),
              );
            }
          },
        );
        addTearDown(retryRepo.close);

        final f = _err(await retryRepo.runUpload(job));
        expect(f.reason, OdinFailureReason.sourceChanged);
        expect(worker.log, contains('DELETE /api/v3/uploads/${job.id}'));
        expect(worker.log.where((l) => l.endsWith('/complete')), isEmpty);
      },
    );
  });

  group('parallel chunk-aligned range download & _open cache', () {
    test(
      '24 MiB download uses multiple chunk-aligned Range streams and leaves no temp files',
      () async {
        final content = _patternBytes(24 * _mib + 7, 51);
        final src = await writeFile('par_dl.bin', content);
        final up = _ok(
          await repo.runUpload(_ok(await repo.prepareUpload([src.path]))),
        );

        worker.ranges.clear();
        final save = outDir('par_dl');
        final down = _ok(await repo.download(up.code, save));

        expect(File(down.path).readAsBytesSync(), content);
        // 25 chunks -> 3 parallel closed ranges (>= 8 MiB each).
        expect(worker.ranges.length, greaterThanOrEqualTo(2));
        for (final r in worker.ranges) {
          expect(r, matches(RegExp(r'^bytes=\d+-\d+$')));
        }
        expect(Directory(save).listSync().map((e) => p.basename(e.path)), [
          'par_dl.bin',
        ], reason: 'no .odin-part or .odin-part.map left behind');
      },
    );

    test(
      'resumes parallel download via .odin-part.map without re-downloading verified chunks',
      () async {
        final content = _patternBytes(24 * _mib, 61);
        final src = await writeFile('par_resume.bin', content);
        final up = _ok(
          await repo.runUpload(_ok(await repo.prepareUpload([src.path]))),
        );

        worker.payloadChunkDelay = const Duration(milliseconds: 8);
        final save = outDir('par_resume');
        final cancel = CancelToken();
        final first = await repo.download(
          up.code,
          save,
          cancelToken: cancel,
          onProgress: (done, total) {
            if (done >= 3 * _mib && !cancel.isCancelled) {
              cancel.cancel('pause');
            }
          },
        );
        expect(_err(first).reason, OdinFailureReason.cancelled);

        final partFile = File(
          p.join(save, 'par_resume.bin.${up.code.id}.odin-part'),
        );
        final mapFile = File('${partFile.path}.map');
        expect(partFile.existsSync(), isTrue);
        expect(mapFile.existsSync(), isTrue);

        // Resume: should request strictly fewer bytes than full ciphertext.
        worker.payloadChunkDelay = Duration.zero;
        worker.ranges.clear();
        final resumed = _ok(await repo.download(up.code, save));
        expect(File(resumed.path).readAsBytesSync(), content);
        expect(partFile.existsSync(), isFalse);
        expect(mapFile.existsSync(), isFalse);

        var resumedRequestedBytes = 0;
        for (final r in worker.ranges) {
          final m = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(r ?? '');
          expect(
            m,
            isNotNull,
            reason: 'expected Range header on resume, got $r',
          );
          final start = int.parse(m![1]!);
          final end = m[2]!.isEmpty
              ? ctLen(content.length) - 1
              : int.parse(m[2]!);
          resumedRequestedBytes += end - start + 1;
        }
        expect(
          resumedRequestedBytes,
          lessThan(ctLen(content.length)),
          reason: 'already-verified chunks must not be re-downloaded',
        );
      },
    );

    test(
      'tampered chunk during parallel download aborts and deletes both .odin-part and .map',
      () async {
        final content = _patternBytes(24 * _mib, 71);
        final src = await writeFile('par_tamper.bin', content);
        final up = _ok(
          await repo.runUpload(_ok(await repo.prepareUpload([src.path]))),
        );

        // Corrupt a byte inside chunk 18 (3rd range stream).
        worker.corruptPayloadByte(up.code.id, 18 * chunkCt + 42);
        final save = outDir('par_tamper');
        final f = _err(await repo.download(up.code, save));
        expect(f.reason, OdinFailureReason.corrupted);
        expect(
          Directory(save).listSync(),
          isEmpty,
          reason:
              'both .odin-part and .odin-part.map must be deleted on tamper',
        );
      },
    );

    test(
      'server ignoring Range (200) during parallel download falls back cleanly',
      () async {
        final content = _patternBytes(24 * _mib, 81);
        final src = await writeFile('par_200.bin', content);
        final up = _ok(
          await repo.runUpload(_ok(await repo.prepareUpload([src.path]))),
        );

        worker.ignoreRange = true;
        final save = outDir('par_200');
        final down = _ok(await repo.download(up.code, save));
        expect(File(down.path).readAsBytesSync(), content);
        expect(Directory(save).listSync().map((e) => p.basename(e.path)), [
          'par_200.bin',
        ]);
      },
    );

    test(
      '_open cache: fetchInfo() -> download() sends only 1 GET /files/:id and delete invalidates',
      () async {
        final content = _patternBytes(64 * 1024, 91);
        final src = await writeFile('cache_hit.bin', content);
        final up = _ok(
          await repo.runUpload(_ok(await repo.prepareUpload([src.path]))),
        );

        final infoPath = 'GET /api/v3/files/${up.code.id}';
        final info = _ok(await repo.fetchInfo(up.code));
        expect(info.name, 'cache_hit.bin');
        expect(worker.log.where((l) => l == infoPath), hasLength(1));

        final down = _ok(await repo.download(up.code, outDir('cache_hit')));
        expect(File(down.path).readAsBytesSync(), content);
        expect(
          worker.log.where((l) => l == infoPath),
          hasLength(1),
          reason: 'download() must reuse _open cache from fetchInfo()',
        );

        // delete() invalidates the _open cache.
        _ok(await repo.delete(up.code.id, up.ownerSecret));
        final afterDelete = _err(await repo.fetchInfo(up.code));
        expect(afterDelete.reason, OdinFailureReason.notFound);
        expect(worker.log.where((l) => l == infoPath), hasLength(2));
      },
    );

    test('prewarmConnection and repo.close() shut down cleanly', () async {
      await repo.prewarmConnection();
      final content = _patternBytes(16 * _mib + 5, 99);
      final src = await writeFile('close_test.bin', content);
      final up = _ok(
        await repo.runUpload(_ok(await repo.prepareUpload([src.path]))),
      );
      final down = _ok(await repo.download(up.code, outDir('close_test')));
      expect(File(down.path).readAsBytesSync(), content);

      // Calling close() twice is idempotent and leaves no hanging isolates.
      repo.close();
      repo.close();
      await repo.prewarmConnection(); // safe no-op after close()
    });

    test(
      'gzipped JSON responses (Cloudflare Edge / wrangler dev) succeed for config, single-shot, multipart, and download',
      () async {
        worker.gzipJson = true;

        // 1. GET /api/v3/config
        worker.minAppVersion = '1.0.0';
        final cfg = _ok(await repo.getConfig());
        expect(cfg.minAppVersion, '1.0.0');

        // 2. Single-shot upload (<= 8 MiB) + fetchInfo + download
        final smallBytes = _patternBytes(128 * 1024, 101);
        final smallFile = await writeFile('gz_small.bin', smallBytes);
        final smallUp = _ok(
          await repo.runUpload(_ok(await repo.prepareUpload([smallFile.path]))),
        );
        expect(
          worker.log.where((l) => l == 'POST /api/v3/uploads/single'),
          hasLength(1),
        );
        final smallInfo = _ok(await repo.fetchInfo(smallUp.code));
        expect(smallInfo.name, 'gz_small.bin');
        final smallDown = _ok(
          await repo.download(smallUp.code, outDir('gz_small')),
        );
        expect(File(smallDown.path).readAsBytesSync(), equals(smallBytes));

        // 3. Multipart upload (> 8 MiB) + parallel download
        final bigBytes = _patternBytes(16 * _mib + 7, 103);
        final bigFile = await writeFile('gz_big.bin', bigBytes);
        final bigUp = _ok(
          await repo.runUpload(_ok(await repo.prepareUpload([bigFile.path]))),
        );
        expect(worker.partsPut(bigUp.code.id).toSet(), {1, 2, 3});
        final bigDown = _ok(await repo.download(bigUp.code, outDir('gz_big')));
        expect(File(bigDown.path).readAsBytesSync(), equals(bigBytes));

        // 4. Delete
        _ok(await repo.delete(smallUp.code.id, smallUp.ownerSecret));
      },
    );

    test(
      'corrupt or .tmp-only .odin-part.map resets to 0 instead of trusting sparse partLen',
      () async {
        final content = _patternBytes(24 * _mib, 111);
        final src = await writeFile('corrupt_map.bin', content);
        final up = _ok(
          await repo.runUpload(_ok(await repo.prepareUpload([src.path]))),
        );

        // Case 1: corrupt .odin-part.map + 20 MiB zero-filled sparse .odin-part
        final save1 = outDir('corrupt_map_1');
        Directory(save1).createSync(recursive: true);
        final part1 = File(
          p.join(save1, 'corrupt_map.bin.${up.code.id}.odin-part'),
        );
        final map1 = File('${part1.path}.map');
        // Write sparse/zero-filled file of 20 MiB (simulating crash after an
        // out-of-order range wrote near offset 20 MiB).
        part1.writeAsBytesSync(Uint8List(20 * _mib));
        map1.writeAsBytesSync([0x4F, 0x44, 0x4D]); // truncated corrupt map

        worker.ranges.clear();
        final down1 = _ok(await repo.download(up.code, save1));
        expect(
          File(down1.path).readAsBytesSync(),
          equals(content),
          reason: 'corrupt map must never trust zero-filled sparse prefix',
        );
        // Must have requested chunk 0 (offset 0) and full ciphertext bytes.
        var reqBytes1 = 0;
        for (final r in worker.ranges) {
          final m = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(r ?? '')!;
          final start = int.parse(m[1]!);
          final end = m[2]!.isEmpty
              ? ctLen(content.length) - 1
              : int.parse(m[2]!);
          reqBytes1 += end - start + 1;
        }
        expect(reqBytes1, ctLen(content.length));
        expect(Directory(save1).listSync().map((e) => p.basename(e.path)), [
          'corrupt_map.bin',
        ]);

        // Case 2: stray .odin-part.map.tmp without .map + 20 MiB zero-filled .odin-part
        final save2 = outDir('corrupt_map_2');
        Directory(save2).createSync(recursive: true);
        final part2 = File(
          p.join(save2, 'corrupt_map.bin.${up.code.id}.odin-part'),
        );
        final mapTmp2 = File('${part2.path}.map.tmp');
        part2.writeAsBytesSync(Uint8List(20 * _mib));
        mapTmp2.writeAsBytesSync([1, 2, 3, 4]);

        worker.ranges.clear();
        final down2 = _ok(await repo.download(up.code, save2));
        expect(
          File(down2.path).readAsBytesSync(),
          equals(content),
          reason: 'stray .map.tmp without .map must reset to 0',
        );
        expect(Directory(save2).listSync().map((e) => p.basename(e.path)), [
          'corrupt_map.bin',
        ]);
      },
    );

    test(
      'single-shot upload recovers idempotently when reply drops after server commit',
      () async {
        final content = _patternBytes(64 * 1024, 33);
        final src = await writeFile('lost_reply.bin', content);
        final job = _ok(await repo.prepareUpload([src.path]));

        worker.dropSingleReplyAfterCommitCount = 1;
        final up = _ok(await repo.runUpload(job));

        // First attempt committed then dropped TCP; second attempt replayed 200.
        expect(
          worker.log.where((l) => l == 'POST /api/v3/uploads/single').length,
          2,
        );
        final down = _ok(await repo.download(up.code, outDir('lost_reply')));
        expect(File(down.path).readAsBytesSync(), equals(content));

        // Owner secret from idempotent replay can delete the share.
        _ok(await repo.delete(up.code.id, up.ownerSecret));
        expect(
          _err(await repo.fetchInfo(up.code)).reason,
          OdinFailureReason.notFound,
        );
      },
    );

    test(
      'parallel download spanning multiple periodic map flushes does not race RandomAccessFile',
      () async {
        final content = _patternBytes(20 * _mib + 512, 41);
        final src = await writeFile('slow_parallel.bin', content);
        final job = _ok(await repo.prepareUpload([src.path]));
        final up = _ok(await repo.runUpload(job));

        // Throttle payload chunks and fire flushTimer every 40 ms so multiple
        // periodic map snapshots and per-writer flushes overlap with active writes.
        worker.payloadChunkDelay = const Duration(milliseconds: 2);
        final slowRepo = OdinRepositoryImpl(
          config: configFor(worker.baseUri),
          parallelMapFlushInterval: const Duration(milliseconds: 40),
          sleep: (d) async => sleeps.add(d),
        );
        addTearDown(slowRepo.close);

        final save = outDir('slow_parallel');
        final down = _ok(await slowRepo.download(up.code, save));
        expect(File(down.path).readAsBytesSync(), equals(content));
        expect(Directory(save).listSync().map((e) => p.basename(e.path)), [
          'slow_parallel.bin',
        ]);
      },
    );
  });
}

final class _Fallback404Adapter implements HttpClientAdapter {
  _Fallback404Adapter(this.paths);

  final List<String> paths;
  String? _id;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    paths.add('${options.method} ${options.path}');
    if (requestStream != null) {
      await requestStream.drain<void>();
    }
    if (options.method == 'POST' && options.path == OdinEndPoint.singleUpload) {
      return ResponseBody.fromString(
        jsonEncode({'error': 'not found'}),
        404,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    if (options.method == 'POST' && options.path == OdinEndPoint.uploads) {
      _id = (options.data as Map)['id'] as String? ?? 'K7QM3XPA';
      return ResponseBody.fromString(
        jsonEncode({
          'id': _id,
          'ownerSecret': 'mock-owner',
          'uploadToken': 'mock-tok',
          'partSize': partSize,
          'partCount': 1,
        }),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    if (options.method == 'PUT' && options.path.contains('/parts/')) {
      return ResponseBody.fromString(
        jsonEncode({'n': 1, 'etag': 'mock-etag'}),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    if (options.method == 'POST' && options.path.endsWith('/complete')) {
      return ResponseBody.fromString(
        jsonEncode({
          'id': _id,
          'expiresAt': DateTime.now()
              .toUtc()
              .add(const Duration(days: 1))
              .toIso8601String(),
        }),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    return ResponseBody.fromString('not found', 404);
  }

  @override
  void close({bool force = false}) {}
}

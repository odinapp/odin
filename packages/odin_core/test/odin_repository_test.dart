import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'fake_worker.dart';

const mib = 1024 * 1024;

late FakeWorker worker;
late Directory tmp;
late OdinRepository repo;

OdinClientConfig testConfig() => OdinClientConfig(
  environment: OdinEnvironment(
    apiUrl: worker.baseUri.toString(),
    apiVersion: 'v3',
    successfulStatusCode: 200,
  ),
);

Uint8List bytes(int n, [int seed = 0]) =>
    Uint8List.fromList([for (var i = 0; i < n; i++) (i * 31 + seed) % 251]);

Future<File> writeFile(String name, List<int> content) async {
  final f = File(p.join(tmp.path, 'src', name));
  await f.parent.create(recursive: true);
  return f..writeAsBytesSync(content);
}

T ok<T>(Result<T, OdinFailure> r) =>
    r.resolve((v) => v, (f) => fail('expected success, got ${f.reason}: $f'));

OdinFailure err<T>(Result<T, OdinFailure> r) =>
    r.resolve((_) => fail('expected a failure'), (f) => f);

Future<UploadResult> upload(List<String> paths) async =>
    ok(await repo.runUpload(ok(await repo.prepareUpload(paths))));

String outDir([String name = 'out']) => p.join(tmp.path, name);

void main() {
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('odin_repo_test');
    worker = await FakeWorker.start();
    repo = OdinRepositoryImpl(
      config: OdinClientConfig(
        environment: OdinEnvironment(
          apiUrl: worker.baseUri.toString(),
          apiVersion: 'v3',
          successfulStatusCode: 200,
        ),
      ),
    );
  });

  tearDown(() async {
    repo.close();
    await worker.close();
    await tmp.delete(recursive: true);
  });

  group('upload, then download', () {
    for (final size in [0, 1, 20 * mib + 3]) {
      test('$size bytes round trip', () async {
        final content = bytes(size);
        final src = await writeFile('file-$size.bin', content);
        final up = await upload([src.path]);
        expect(up.code.id, matches(RegExp(r'^[0-9A-Z]{8}$')));

        final down = ok(await repo.download(up.code, outDir()));
        expect(down.extracted, isFalse);
        expect(p.basename(down.path), 'file-$size.bin');
        expect(File(down.path).readAsBytesSync(), content);
        expect(Directory(outDir()).listSync().map((e) => p.basename(e.path)), [
          'file-$size.bin',
        ]);
      });
    }

    test('a lone folder downloads as that folder, not nested twice', () async {
      final dir = Directory(p.join(tmp.path, 'src', 'photos'));
      await writeFile('photos/a.txt', utf8.encode('alpha'));
      await writeFile('photos/nested/b.txt', utf8.encode('beta'));

      final up = await upload([dir.path]);
      final down = ok(await repo.download(up.code, outDir()));

      expect(down.extracted, isTrue);
      expect(p.basename(down.path), 'photos');
      expect(File(p.join(down.path, 'a.txt')).readAsStringSync(), 'alpha');
      expect(
        File(p.join(down.path, 'nested', 'b.txt')).readAsStringSync(),
        'beta',
      );
    });

    test('a folder plus a file is zipped, then extracted', () async {
      final dir = Directory(p.join(tmp.path, 'src', 'photos'));
      await writeFile('photos/a.txt', utf8.encode('alpha'));
      await writeFile('photos/nested/b.bin', bytes(3 * mib));
      final extra = await writeFile('notes.txt', utf8.encode('notes'));

      final job = ok(await repo.prepareUpload([dir.path, extra.path]));
      expect(job.isTempZip, isTrue);
      expect(job.manifest['zipped'], isTrue);
      expect(job.manifest['fileCount'], 3);
      final up = ok(await repo.runUpload(job));
      expect(File(job.sourcePath).existsSync(), isFalse, reason: 'temp zip');

      final info = ok(await repo.fetchInfo(up.code));
      expect(info.name, 'Odin files.zip');
      expect(info.files.map((f) => f.path).toSet(), {
        'photos/a.txt',
        'photos/nested/b.bin',
        'notes.txt',
      });

      final down = ok(await repo.download(up.code, outDir()));
      expect(down.extracted, isTrue);
      expect(p.basename(down.path), 'Odin files');
      String read(String rel) =>
          File(p.join(down.path, rel)).readAsStringSync(encoding: latin1);
      expect(read('photos/a.txt'), 'alpha');
      expect(read('notes.txt'), 'notes');
      expect(
        File(p.join(down.path, 'photos/nested/b.bin')).readAsBytesSync(),
        bytes(3 * mib),
      );
      expect(Directory(outDir()).listSync().map((e) => p.basename(e.path)), [
        'Odin files',
      ], reason: 'no .odin-part left behind');

      // Repeated downloads collide cleanly with the space in "Odin files".
      final again = ok(await repo.download(up.code, outDir()));
      expect(again.extracted, isTrue);
      expect(p.basename(again.path), 'Odin files (1)');

      final zip1 = ok(
        await repo.download(up.code, outDir(), autoExtract: false),
      );
      final zip2 = ok(
        await repo.download(up.code, outDir(), autoExtract: false),
      );
      expect(zip1.extracted, isFalse);
      expect(p.basename(zip1.path), 'Odin files.zip');
      expect(p.basename(zip2.path), 'Odin files (1).zip');
    });
  });

  test('kill after part 2, resume from the persisted job', () async {
    final content = bytes(40 * mib, 7);
    final src = await writeFile('big.bin', content);
    final job = ok(await repo.prepareUpload([src.path]));
    expect(job.partCount, 5);

    final cancel = CancelToken();
    String? saved;
    final first = await repo.runUpload(
      job,
      cancelToken: cancel,
      onJobUpdate: (j) {
        saved = jsonEncode(j.toJson());
        if (j.etags.length >= 2) cancel.cancel();
      },
    );
    expect(err(first).reason, OdinFailureReason.cancelled);

    final resumed = UploadJob.fromJson(
      jsonDecode(saved!) as Map<String, dynamic>,
    );
    final persisted = resumed.etags.keys.toSet();
    expect(persisted.length, inInclusiveRange(2, 4));
    final id = resumed.id!;
    final putsBefore = worker.partsPut(id).length;

    final up = ok(await repo.runUpload(resumed));
    expect(up.code.id, id);
    expect(worker.log.where((l) => l == 'POST /api/v3/uploads'), hasLength(1));
    expect(worker.partsPut(id).skip(putsBefore).toSet(), {
      for (var n = 1; n <= 5; n++)
        if (!persisted.contains(n)) n,
    });

    final down = ok(await repo.download(up.code, outDir()));
    expect(File(down.path).readAsBytesSync(), content);
  });

  test('source changed between attempts: sourceChanged and DELETE', () async {
    final src = await writeFile('doc.bin', bytes(10 * mib));
    final job = ok(await repo.prepareUpload([src.path]));
    final cancel = CancelToken();
    String? saved;
    await repo.runUpload(
      job,
      cancelToken: cancel,
      onJobUpdate: (j) {
        saved = jsonEncode(j.toJson());
        cancel.cancel();
      },
    );
    final resumed = UploadJob.fromJson(
      jsonDecode(saved!) as Map<String, dynamic>,
    );
    expect(resumed.id, isNotNull);

    src.writeAsBytesSync([1, 2, 3], mode: FileMode.append);
    final r = await repo.runUpload(resumed);
    expect(err(r).reason, OdinFailureReason.sourceChanged);
    expect(worker.log, contains('DELETE /api/v3/uploads/${resumed.id}'));
    expect(worker.records, isEmpty);
  });

  test('wrong secret gives wrongCode, unknown id gives notFound', () async {
    final up = await upload([
      (await writeFile('x.txt', [1, 2, 3])).path,
    ]);
    var wrong = ShareCode.newSecret();
    while (wrong == up.code.secret) {
      wrong = ShareCode.newSecret();
    }
    final wrongCode = ShareCode(up.code.id, wrong);
    expect(
      err(await repo.fetchInfo(wrongCode)).reason,
      OdinFailureReason.wrongCode,
    );
    expect(
      err(await repo.download(wrongCode, outDir())).reason,
      OdinFailureReason.wrongCode,
    );

    final unknown = ShareCode('ZZZZZZZZ', up.code.secret);
    expect(
      err(await repo.fetchInfo(unknown)).reason,
      OdinFailureReason.notFound,
    );
  });

  test('download resumes with Range after a stop', () async {
    final content = bytes(12 * mib + 5, 3);
    final up = await upload([(await writeFile('movie.bin', content)).path]);

    final cancel = CancelToken();
    final first = await repo.download(
      up.code,
      outDir(),
      cancelToken: cancel,
      onProgress: (done, _) {
        if (done > 5 * mib) cancel.cancel();
      },
    );
    expect(err(first).reason, OdinFailureReason.cancelled);
    final part = File(p.join(outDir(), 'movie.bin.${up.code.id}.odin-part'));
    expect(part.existsSync(), isTrue);
    expect(part.lengthSync(), greaterThanOrEqualTo(chunkPt));

    final down = ok(await repo.download(up.code, outDir()));
    final range = worker.ranges.last;
    expect(range, matches(RegExp(r'^bytes=\d+-$')));
    final offset = int.parse(RegExp(r'\d+').firstMatch(range!)![0]!);
    expect(offset, greaterThan(0));
    expect(offset % chunkCt, 0);
    expect(File(down.path).readAsBytesSync(), content);
    expect(part.existsSync(), isFalse);
  });

  test('zip-slip: ../ and absolute entries are rejected', () async {
    final outside = p.join(tmp.path, 'abs-evil.txt');
    for (final evil in ['../evil.txt', '../../evil.txt', outside]) {
      final archive = Archive()
        ..add(ArchiveFile.bytes('ok.txt', utf8.encode('fine')))
        ..add(ArchiveFile.bytes(evil, utf8.encode('pwned')));
      final zip = await writeFile('evil.zip', ZipEncoder().encode(archive));
      final job = ok(await repo.prepareUpload([zip.path]));
      job.manifest['zipped'] = true; // A hostile sender can claim anything.
      final up = ok(await repo.runUpload(job));

      final save = outDir('save');
      final r = await repo.download(up.code, save);
      expect(err(r).reason, OdinFailureReason.corrupted, reason: evil);
      expect(err(r).message, contains('Unsafe path'), reason: evil);
      expect(File(p.join(tmp.path, 'evil.txt')).existsSync(), isFalse);
      expect(File(p.join(save, '..', 'evil.txt')).existsSync(), isFalse);
      expect(File(outside).existsSync(), isFalse);
      expect(Directory(save).listSync(), isEmpty, reason: evil);
    }
  });

  test('delete twice succeeds both times', () async {
    final up = await upload([
      (await writeFile('d.txt', [9])).path,
    ]);
    ok(await repo.delete(up.code.id, up.ownerSecret));
    ok(await repo.delete(up.code.id, up.ownerSecret));
    expect(worker.log.where((l) => l.startsWith('DELETE')), hasLength(2));
    expect(
      err(await repo.fetchInfo(up.code)).reason,
      OdinFailureReason.notFound,
    );
  });

  test('delete with the wrong owner secret fails', () async {
    final up = await upload([
      (await writeFile('d.txt', [9])).path,
    ]);
    final r = await repo.delete(up.code.id, 'nope');
    expect(err(r).statusCode, 403);
    ok(await repo.fetchInfo(up.code));
  });

  test('pending upload survives a JSON round trip', () async {
    final job = ok(
      await repo.prepareUpload([
        (await writeFile('j.txt', [1])).path,
      ]),
    );
    job
      ..id = 'K7QM3XPA'
      ..ownerSecret = 'owner'
      ..uploadToken = 'tok'
      ..etags[1] = 'e1';
    final pending = PendingUpload(
      id: 'K7QM3XPA',
      code: ShareCode('K7QM3XPA', job.secret),
      ownerSecret: 'owner',
      expiresAt: DateTime.fromMillisecondsSinceEpoch(2000),
      createdAt: DateTime.fromMillisecondsSinceEpoch(1000),
      job: job,
    );
    final back = PendingUpload.fromJson(
      jsonDecode(jsonEncode(pending.toJson())) as Map<String, dynamic>,
    );
    expect(back.code, pending.code);
    expect(back.ownerSecret, 'owner');
    expect(back.job!.salt, job.salt);
    expect(back.job!.etags, {1: 'e1'});
    expect(back.job!.manifest, job.manifest);
    expect(back.isFinished, isFalse);
  });

  test('safeFileName keeps only a base name', () {
    expect(safeFileName('../../etc/passwd'), 'passwd');
    expect(safeFileName(r'..\..\win.ini'), 'win.ini');
    expect(safeFileName('/abs/x.txt'), 'x.txt');
    expect(safeFileName('..'), 'download');
    expect(safeFileName(''), 'download');
    expect(safeFileName('a\u0000b:c.txt'), 'a_b_c.txt');
  });

  group('upload hardening & resume edge cases', () {
    test(
      'same-size in-place edit mid-upload triggers sourceChanged and aborts',
      () async {
        final src = await writeFile('edit.bin', bytes(16 * mib + 1, 1));
        final job = ok(await repo.prepareUpload([src.path]));
        expect(job.partCount, 3);

        var mutated = false;
        worker.onPartComplete = (id, n) async {
          if (mutated) return;
          mutated = true;
          src.writeAsBytesSync(bytes(job.sourceSize, 99));
          src.setLastModifiedSync(
            DateTime.fromMillisecondsSinceEpoch(job.sourceMtimeMs + 5000),
          );
        };

        final r = await repo.runUpload(job);
        expect(err(r).reason, OdinFailureReason.sourceChanged);
        expect(worker.log, contains('DELETE /api/v3/uploads/${job.id}'));
        expect(worker.log.where((l) => l.endsWith('/complete')), isEmpty);
        expect(worker.records, isEmpty);
      },
    );

    test(
      'resume after crash post-_complete with deleted temp zip succeeds',
      () async {
        final f1 = await writeFile('a.txt', utf8.encode('alpha'));
        final f2 = await writeFile('b.txt', utf8.encode('beta'));
        final job = ok(
          await repo.prepareUpload([f1.path, f2.path], tempDirectory: tmp),
        );
        expect(job.isTempZip, isTrue);

        final first = ok(await repo.runUpload(job));
        expect(File(job.sourcePath).existsSync(), isFalse);
        expect(job.etags.length, job.partCount);

        final persisted = UploadJob.fromJson(
          jsonDecode(jsonEncode(job.toJson())) as Map<String, dynamic>,
        );
        final resumed = ok(await repo.runUpload(persisted));
        expect(resumed.code, first.code);
        expect(worker.log.where((l) => l.startsWith('DELETE ')), isEmpty);

        final down = ok(await repo.download(resumed.code, outDir()));
        expect(File(p.join(down.path, 'a.txt')).readAsStringSync(), 'alpha');
        expect(File(p.join(down.path, 'b.txt')).readAsStringSync(), 'beta');
      },
    );

    test(
      'server-side delete during upload returns 400 invalidRequest and stops',
      () async {
        final src = await writeFile('vanish.bin', bytes(32 * mib, 5));
        final job = ok(await repo.prepareUpload([src.path]));
        expect(job.partCount, 4);

        var deleted = false;
        worker.onPartComplete = (id, n) async {
          if (deleted) return;
          deleted = true;
          worker.records.remove(id);
        };

        final r = await repo.runUpload(job);
        final f = err(r);
        expect(f.reason, OdinFailureReason.invalidRequest);
        expect(f.statusCode, 400);
        expect(f.message, 'part upload failed');
        expect(worker.log.where((l) => l.endsWith('/complete')), isEmpty);
      },
    );

    test(
      'expired upload token maps 401 to notFound with friendly message',
      () async {
        final src = await writeFile('exp.bin', bytes(16 * mib, 2));
        final job = ok(await repo.prepareUpload([src.path]));
        final cancel = CancelToken();
        await repo.runUpload(
          job,
          cancelToken: cancel,
          onJobUpdate: (_) => cancel.cancel(),
        );
        expect(job.id, isNotNull);
        worker.expireToken(job.id!);

        final f = err(await repo.runUpload(job));
        expect(f.reason, OdinFailureReason.notFound);
        expect(f.statusCode, 401);
        expect(f.message, 'The upload expired. Start it again.');
      },
    );

    test('_complete retries 404 until KV catches up and succeeds', () async {
      final fastRepo = OdinRepositoryImpl(
        config: testConfig(),
        completeRetryWindow: const Duration(seconds: 5),
        completeRetryInitialWait: const Duration(milliseconds: 20),
      );
      addTearDown(fastRepo.close);

      final src = await writeFile('kv.txt', utf8.encode('hello'));
      final job = ok(await fastRepo.prepareUpload([src.path]));
      worker.failCompleteNotFoundCount = 2;

      final up = ok(await fastRepo.runUpload(job));
      expect(
        worker.log.where(
          (l) => l == 'POST /api/v3/uploads/${up.code.id}/complete',
        ),
        hasLength(3),
      );
    });

    test(
      'cancelling during _complete 404 backoff returns immediately',
      () async {
        final slowBackoffRepo = OdinRepositoryImpl(
          config: testConfig(),
          completeRetryWindow: const Duration(seconds: 30),
          completeRetryInitialWait: const Duration(seconds: 10),
        );
        addTearDown(slowBackoffRepo.close);

        final src = await writeFile('cancel_backoff.txt', utf8.encode('hi'));
        final job = ok(await slowBackoffRepo.prepareUpload([src.path]));
        worker.failCompleteNotFoundCount = 10;

        final cancel = CancelToken();
        Timer? timer;
        final sw = Stopwatch()..start();
        final r = await slowBackoffRepo.runUpload(
          job,
          cancelToken: cancel,
          onJobUpdate: (j) {
            if (j.etags.length == j.partCount) {
              timer ??= Timer(
                const Duration(milliseconds: 80),
                () => cancel.cancel(),
              );
            }
          },
        );
        sw.stop();
        timer?.cancel();

        expect(err(r).reason, OdinFailureReason.cancelled);
        expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
      },
    );

    group('delete 404 retry', () {
      late OdinRepository fast;
      setUp(() {
        fast = OdinRepositoryImpl(
          config: testConfig(),
          completeRetryWindow: const Duration(seconds: 5),
          completeRetryInitialWait: const Duration(milliseconds: 20),
        );
      });
      tearDown(() => fast.close());

      int deletes(String id) =>
          worker.log.where((l) => l == 'DELETE /api/v3/uploads/$id').length;

      test('a fresh upload retries 404 until KV shows it', () async {
        final up = await upload([
          (await writeFile('f.txt', [1])).path,
        ]);
        worker.failDeleteNotFoundCount = 2;
        ok(
          await fast.delete(
            up.code.id,
            up.ownerSecret,
            createdAt: DateTime.now(),
          ),
        );
        expect(deletes(up.code.id), 3);
        expect(worker.records.containsKey(up.code.id), isFalse);
      });

      test('an old upload treats 404 as gone without retrying', () async {
        final up = await upload([
          (await writeFile('g.txt', [1])).path,
        ]);
        worker.failDeleteNotFoundCount = 2;
        ok(
          await fast.delete(
            up.code.id,
            up.ownerSecret,
            createdAt: DateTime.now().subtract(const Duration(minutes: 3)),
          ),
        );
        ok(await fast.delete(up.code.id, up.ownerSecret));
        expect(deletes(up.code.id), 2);
      });

      test('a fresh 404 that never clears ends as success', () async {
        final short = OdinRepositoryImpl(
          config: testConfig(),
          completeRetryWindow: const Duration(milliseconds: 200),
          completeRetryInitialWait: const Duration(milliseconds: 20),
        );
        addTearDown(short.close);
        worker.failDeleteNotFoundCount = 1000;
        ok(await short.delete('ABCDEFGH', 'x', createdAt: DateTime.now()));
        expect(deletes('ABCDEFGH'), greaterThan(1));
      });

      test('cancelling stops the wait', () async {
        final slow = OdinRepositoryImpl(
          config: testConfig(),
          completeRetryWindow: const Duration(seconds: 30),
          completeRetryInitialWait: const Duration(seconds: 10),
        );
        addTearDown(slow.close);
        worker.failDeleteNotFoundCount = 1000;
        final cancel = CancelToken();
        Timer(const Duration(milliseconds: 100), cancel.cancel);
        final sw = Stopwatch()..start();
        final r = await slow.delete(
          'ABCDEFGH',
          'x',
          createdAt: DateTime.now(),
          cancelToken: cancel,
        );
        expect(err(r).reason, OdinFailureReason.cancelled);
        expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
      });

      test('abortUpload retries for a job created just now', () async {
        final job = ok(
          await fast.prepareUpload([
            (await writeFile('h.txt', [1])).path,
          ]),
        );
        ok(await fast.runUpload(job));
        worker.failDeleteNotFoundCount = 2;
        ok(await fast.abortUpload(job));
        expect(deletes(job.id!), 3);
      });

      test(
        'double abortUpload does not send a second DELETE or retry 404',
        () async {
          final slow = OdinRepositoryImpl(
            config: testConfig(),
            completeRetryWindow: const Duration(seconds: 30),
            completeRetryInitialWait: const Duration(seconds: 10),
          );
          addTearDown(slow.close);

          final job = ok(
            await slow.prepareUpload([
              (await writeFile('dup_abort.txt', [1])).path,
            ]),
          );
          ok(await slow.runUpload(job));
          ok(await slow.abortUpload(job));
          expect(deletes(job.id!), 1);

          worker.failDeleteNotFoundCount = 100;
          final sw = Stopwatch()..start();
          ok(await slow.abortUpload(job));
          sw.stop();
          expect(deletes(job.id!), 1);
          expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
        },
      );

      test(
        'abortUpload after sourceChanged does not send a second DELETE',
        () async {
          final slow = OdinRepositoryImpl(
            config: testConfig(),
            completeRetryWindow: const Duration(seconds: 30),
            completeRetryInitialWait: const Duration(seconds: 10),
          );
          addTearDown(slow.close);

          final src = await writeFile('sc_abort.bin', bytes(16 * mib + 1, 8));
          final job = ok(await slow.prepareUpload([src.path]));
          var mutated = false;
          worker.onPartComplete = (id, n) async {
            if (mutated) return;
            mutated = true;
            src.writeAsBytesSync([9], mode: FileMode.append);
          };

          expect(
            err(await slow.runUpload(job)).reason,
            OdinFailureReason.sourceChanged,
          );
          expect(deletes(job.id!), 1);

          worker.failDeleteNotFoundCount = 100;
          final sw = Stopwatch()..start();
          ok(await slow.abortUpload(job));
          sw.stop();
          expect(deletes(job.id!), 1);
          expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
        },
      );

      test(
        '422 on complete skips 404 retry on subsequent abortUpload',
        () async {
          final slow = OdinRepositoryImpl(
            config: testConfig(),
            completeRetryWindow: const Duration(seconds: 30),
            completeRetryInitialWait: const Duration(seconds: 10),
          );
          addTearDown(slow.close);

          final job = ok(
            await slow.prepareUpload([
              (await writeFile('c422.txt', utf8.encode('abc'))).path,
            ]),
          );
          worker.onPartComplete = (id, n) async {
            worker.records.remove(id);
            worker.forceNextStatus = 422;
            worker.forceNextError = 'stored wrong size';
          };

          final r = await slow.runUpload(job);
          expect(err(r).statusCode, 422);
          expect(job.skipNotFoundRetry, isTrue);

          final sw = Stopwatch()..start();
          ok(await slow.abortUpload(job));
          sw.stop();
          expect(deletes(job.id!), 1);
          expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
        },
      );

      test('abortUpload respects cancelToken during 404 backoff', () async {
        final slow = OdinRepositoryImpl(
          config: testConfig(),
          completeRetryWindow: const Duration(seconds: 30),
          completeRetryInitialWait: const Duration(seconds: 10),
        );
        addTearDown(slow.close);

        final job = ok(
          await slow.prepareUpload([
            (await writeFile('abort_cancel.txt', [1])).path,
          ]),
        );
        ok(await slow.runUpload(job));
        worker.failDeleteNotFoundCount = 1000;

        final cancel = CancelToken();
        Timer(const Duration(milliseconds: 100), cancel.cancel);
        final sw = Stopwatch()..start();
        final r = await slow.abortUpload(job, cancelToken: cancel);
        sw.stop();

        expect(err(r).reason, OdinFailureReason.cancelled);
        expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
        expect(job.abortedOnServer, isFalse);
      });

      test(
        'delayed runUpload refreshes createdAt so immediate abortUpload retries 404',
        () async {
          final job = ok(
            await fast.prepareUpload([
              (await writeFile('delayed.txt', [1])).path,
            ]),
          );
          final stale = DateTime.now().subtract(const Duration(minutes: 5));
          job.createdAt = stale;

          ok(await fast.runUpload(job));
          expect(job.createdAt, isNotNull);
          expect(job.createdAt!.isAfter(stale), isTrue);

          worker.failDeleteNotFoundCount = 2;
          ok(await fast.abortUpload(job));
          expect(deletes(job.id!), 3);
          expect(worker.records.containsKey(job.id!), isFalse);
        },
      );

      test(
        'delete on fresh upload fails immediately on 403 and 500 in 1 request',
        () async {
          final up = await upload([
            (await writeFile('non404.txt', [1])).path,
          ]);
          final r403 = await fast.delete(
            up.code.id,
            'wrong-secret',
            createdAt: DateTime.now(),
          );
          expect(err(r403).statusCode, 403);
          expect(deletes(up.code.id), 1);

          worker.forceNextStatus = 500;
          final r500 = await fast.delete(
            up.code.id,
            up.ownerSecret,
            createdAt: DateTime.now(),
          );
          expect(err(r500).statusCode, 500);
          expect(deletes(up.code.id), 2);
        },
      );

      test('delete with pre-cancelled CancelToken sends 0 requests', () async {
        final cancel = CancelToken()..cancel();
        final r = await fast.delete(
          'PRECAN01',
          'secret',
          createdAt: DateTime.now(),
          cancelToken: cancel,
        );
        expect(err(r).reason, OdinFailureReason.cancelled);
        expect(deletes('PRECAN01'), 0);
      });

      test(
        'future-skewed createdAt treats 404 as gone without retrying',
        () async {
          final up = await upload([
            (await writeFile('skew.txt', [1])).path,
          ]);
          worker.failDeleteNotFoundCount = 2;
          ok(
            await fast.delete(
              up.code.id,
              up.ownerSecret,
              createdAt: DateTime.now().add(const Duration(minutes: 3)),
            ),
          );
          expect(deletes(up.code.id), 1);
        },
      );

      test(
        'UploadJob.createdAt JSON round-trip and absent-field compatibility',
        () async {
          final job = ok(
            await repo.prepareUpload([
              (await writeFile('created_at.txt', [1])).path,
            ]),
          );
          final ts = DateTime.fromMillisecondsSinceEpoch(1700000000000);
          job.createdAt = ts;
          final roundTripped = UploadJob.fromJson(
            jsonDecode(jsonEncode(job.toJson())) as Map<String, dynamic>,
          );
          expect(roundTripped.createdAt, ts);

          final withoutField =
              jsonDecode(jsonEncode(job.toJson())) as Map<String, dynamic>;
          withoutField.remove('createdAt');
          final legacy = UploadJob.fromJson(withoutField);
          expect(legacy.createdAt, isNull);
          expect(legacy.toJson().containsKey('createdAt'), isFalse);
        },
      );
    });

    test(
      'abortUpload preserves temp zip on server failure and deletes on success',
      () async {
        final f1 = await writeFile('k1.txt', utf8.encode('1'));
        final f2 = await writeFile('k2.txt', utf8.encode('2'));
        final job = ok(
          await repo.prepareUpload([f1.path, f2.path], tempDirectory: tmp),
        );
        final cancel = CancelToken();
        await repo.runUpload(
          job,
          cancelToken: cancel,
          onJobUpdate: (_) => cancel.cancel(),
        );
        expect(job.id, isNotNull);
        expect(File(job.sourcePath).existsSync(), isTrue);

        worker.forceNextStatus = 500;
        final failed = await repo.abortUpload(job);
        expect(err(failed).statusCode, 500);
        expect(File(job.sourcePath).existsSync(), isTrue);

        ok(await repo.abortUpload(job));
        expect(File(job.sourcePath).existsSync(), isFalse);
      },
    );

    test(
      'onJobUpdate throwing on part 1 does not poison subsequent updates',
      () async {
        final src = await writeFile('resilient.bin', bytes(16 * mib + 1, 4));
        final job = ok(await repo.prepareUpload([src.path]));
        expect(job.partCount, 3);

        var calls = 0;
        var callsAfterThrow = 0;
        var threwOnce = false;
        final up = ok(
          await repo.runUpload(
            job,
            onJobUpdate: (j) {
              calls++;
              if (calls == 2 && !threwOnce) {
                threwOnce = true;
                throw StateError('transient persistence error');
              }
              if (threwOnce) callsAfterThrow++;
            },
          ),
        );
        expect(threwOnce, isTrue);
        expect(calls, 4);
        expect(callsAfterThrow, 2);
        expect(job.etags.length, 3);
        final down = ok(await repo.download(up.code, outDir()));
        expect(File(down.path).lengthSync(), 16 * mib + 1);
      },
    );

    test(
      'cancelled upload does not invoke late onJobUpdate callbacks',
      () async {
        final src = await writeFile('late.bin', bytes(32 * mib, 6));
        final job = ok(await repo.prepareUpload([src.path]));
        final cancel = CancelToken();
        var updatesAfterCancel = 0;

        final r = await repo.runUpload(
          job,
          cancelToken: cancel,
          onJobUpdate: (j) {
            if (cancel.isCancelled) {
              updatesAfterCancel++;
              return;
            }
            if (j.etags.isNotEmpty) {
              cancel.cancel();
            }
          },
        );
        expect(err(r).reason, OdinFailureReason.cancelled);
        expect(updatesAfterCancel, 0);
      },
    );

    test('mismatched partSize in init response aborts server upload', () async {
      final src = await writeFile('mismatch.txt', utf8.encode('abc'));
      final job = ok(await repo.prepareUpload([src.path]));
      worker.overrideInitPartSize = 12345;

      final r = await repo.runUpload(job);
      expect(err(r).reason, OdinFailureReason.unknown);
      expect(worker.log.where((l) => l.startsWith('DELETE ')), hasLength(1));
      expect(worker.records, isEmpty);
    });
  });

  group('safeFileName, zip extraction, and path safety', () {
    test(
      'safeFileName neutralizes slashes, reserved names, BiDi, long names',
      () {
        expect(safeFileName('/'), 'download');
        expect(safeFileName('///'), 'download');
        expect(safeFileName(r'\'), 'download');
        expect(safeFileName(r'\\\'), 'download');
        expect(safeFileName('CON'), '_CON');
        expect(safeFileName('CON.txt'), '_CON.txt');
        expect(safeFileName('com1.zip'), '_com1.zip');
        expect(safeFileName('nul'), '_nul');
        expect(safeFileName('evil\u202Etxt.exe'), 'evil_txt.exe');
        expect(safeFileName('foo.  '), 'foo');

        final longName = '${'a' * 300}.txt';
        final truncated = safeFileName(longName);
        expect(utf8.encode(truncated).length, lessThanOrEqualTo(200));
        expect(truncated, endsWith('.txt'));

        final emojiLong = '${'🔥' * 100}.png';
        final emojiTrunc = safeFileName(emojiLong);
        expect(utf8.encode(emojiTrunc).length, lessThanOrEqualTo(200));
        expect(emojiTrunc, endsWith('.png'));
      },
    );

    test(
      'hostile manifest names stay inside saveDir and avoid ENAMETOOLONG',
      () async {
        final content = utf8.encode('payload');
        final src = await writeFile('hostile.bin', content);
        for (final hostile in [
          '/',
          '///',
          r'\',
          'CON.txt',
          'evil\u202Etxt.exe',
          '${'x' * 300}.bin',
        ]) {
          final job = ok(await repo.prepareUpload([src.path]));
          job.manifest['name'] = hostile;
          final up = ok(await repo.runUpload(job));

          final save = outDir('safe_${up.code.id}');
          final down = ok(await repo.download(up.code, save));
          expect(
            p.isWithin(p.absolute(save), p.absolute(down.path)),
            isTrue,
            reason: hostile,
          );
          expect(File(down.path).readAsBytesSync(), content);
        }

        final archive = Archive()
          ..add(ArchiveFile.bytes('ok.txt', utf8.encode('inside')));
        final zip = await writeFile('dotzip.zip', ZipEncoder().encode(archive));
        for (final hostileZip in ['..zip', '...zip']) {
          final job = ok(await repo.prepareUpload([zip.path]));
          job.manifest['name'] = hostileZip;
          job.manifest['zipped'] = true;
          final up = ok(await repo.runUpload(job));

          final save = outDir('zip_${up.code.id}');
          final down = ok(await repo.download(up.code, save));
          expect(down.extracted, isTrue);
          expect(
            p.isWithin(p.absolute(save), p.absolute(down.path)),
            isTrue,
            reason: hostileZip,
          );
          expect(
            File(p.join(down.path, 'ok.txt')).readAsStringSync(),
            'inside',
          );
        }
      },
    );

    test('extractZip rejects non-zip and truncated bytes', () async {
      final notZip = await writeFile('bad.zip', utf8.encode('not a zip file'));
      final dest = outDir('not_zip_out');
      await expectLater(
        () => extractZip(notZip.path, dest),
        throwsA(isA<ArchiveException>()),
      );
      expect(Directory(dest).existsSync(), isFalse);

      final valid = Archive()
        ..add(ArchiveFile.bytes('a.txt', utf8.encode('hello world')));
      final encoded = ZipEncoder().encode(valid);
      final truncated = await writeFile(
        'trunc.zip',
        encoded.sublist(0, encoded.length - 10),
      );
      await expectLater(
        () => extractZip(truncated.path, dest),
        throwsA(isA<ArchiveException>()),
      );
      expect(Directory(dest).existsSync(), isFalse);
    });

    test(
      'extractZip rejects backslashes, drive letters, null bytes, and symlinks',
      () async {
        final badCases = <String, Archive>{
          'backslash': Archive()
            ..add(ArchiveFile.bytes(r'..\evil.txt', utf8.encode('pwn'))),
          'drive': Archive()
            ..add(ArchiveFile.bytes(r'C:\evil.txt', utf8.encode('pwn'))),
          'null': Archive()
            ..add(ArchiveFile.bytes('ok\x00.txt', utf8.encode('pwn'))),
          'symlink': Archive()
            ..add(
              ArchiveFile.bytes('link', utf8.encode('/etc/passwd'))
                ..mode = 0xa1ff,
            ),
        };
        for (final entry in badCases.entries) {
          final zip = await writeFile(
            '${entry.key}.zip',
            ZipEncoder().encode(entry.value),
          );
          final dest = outDir('bad_${entry.key}');
          await expectLater(
            () => extractZip(zip.path, dest),
            throwsA(
              isA<ArchiveException>().having(
                (e) => e.message,
                'message',
                contains('Unsafe path'),
              ),
            ),
            reason: entry.key,
          );
          expect(Directory(dest).existsSync(), isFalse, reason: entry.key);
        }
      },
    );

    test('extractZip stops at the byte cap and removes the output', () async {
      final archive = Archive()
        ..add(ArchiveFile.bytes('a.bin', Uint8List(10)))
        ..add(ArchiveFile.bytes('b.bin', Uint8List(10)));
      final zip = await writeFile('cap.zip', ZipEncoder().encode(archive));

      final ok20 = outDir('cap_ok');
      await extractZip(zip.path, ok20, maxBytes: 20);
      expect(File(p.join(ok20, 'b.bin')).lengthSync(), 10);

      final dest = outDir('cap_out');
      await expectLater(
        () => extractZip(zip.path, dest, maxBytes: 15),
        throwsA(
          isA<ArchiveException>().having(
            (e) => e.message,
            'message',
            contains('expands to more than 15 bytes'),
          ),
        ),
      );
      expect(Directory(dest).existsSync(), isFalse);
    });

    test(
      'extractZip allows benign ./ root and creates empty directories',
      () async {
        final archive = Archive()
          ..add(ArchiveFile.directory('./'))
          ..add(ArchiveFile.directory('empty/nested/'))
          ..add(ArchiveFile.bytes('./sub/hello.txt', utf8.encode('world')));
        final zip = await writeFile('benign.zip', ZipEncoder().encode(archive));
        final dest = outDir('benign_out');

        await extractZip(zip.path, dest);
        expect(Directory(p.join(dest, 'empty', 'nested')).existsSync(), isTrue);
        expect(
          File(p.join(dest, 'sub', 'hello.txt')).readAsStringSync(),
          'world',
        );
      },
    );

    test(
      'extractZip rejects deflated zip bomb and cleans up output dir',
      () async {
        final compressed = ZLibCodec(
          raw: true,
        ).encoder.convert(Uint8List(16 * mib));
        expect(compressed.length, lessThan(32 * 1024));
        final zip = await writeFile(
          'bomb.zip',
          _buildRawZip([
            _RawZipEntry(
              'bomb.bin',
              compressed,
              compression: ZipFile.zipCompressionDeflate,
              uncompressedSizeOverride: 16 * mib,
            ),
          ]),
        );
        final dest = outDir('bomb_out');
        await expectLater(
          () => extractZip(zip.path, dest, maxBytes: 1024),
          throwsA(
            isA<ArchiveException>().having(
              (e) => e.message,
              'message',
              contains('expands to more than 1024 bytes'),
            ),
          ),
        );
        expect(Directory(dest).existsSync(), isFalse);
        expect(
          Directory(p.dirname(dest)).listSync().where(
            (e) => p.basename(e.path).startsWith('.odin-extract-'),
          ),
          isEmpty,
        );
      },
    );

    test(
      'extractZip rejects stored entry exceeding maxBytes and cleans up',
      () async {
        final zip = await writeFile(
          'stored_cap.zip',
          _buildRawZip([
            _RawZipEntry(
              'stored.bin',
              Uint8List(2048),
              compression: ZipFile.zipCompressionStore,
            ),
          ]),
        );
        final dest = outDir('stored_cap_out');
        await expectLater(
          () => extractZip(zip.path, dest, maxBytes: 1024),
          throwsA(
            isA<ArchiveException>().having(
              (e) => e.message,
              'message',
              contains('expands to more than 1024 bytes'),
            ),
          ),
        );
        expect(Directory(dest).existsSync(), isFalse);
      },
    );

    test(
      'extractZip counts duplicate entries toward maxBytes and cleans up',
      () async {
        final zip = await writeFile(
          'dup_cap.zip',
          _buildRawZip([
            _RawZipEntry('dup.bin', Uint8List(600)),
            _RawZipEntry('dup.bin', Uint8List(600)),
          ]),
        );
        final dest = outDir('dup_cap_out');
        await expectLater(
          () => extractZip(zip.path, dest, maxBytes: 1000),
          throwsA(
            isA<ArchiveException>().having(
              (e) => e.message,
              'message',
              contains('expands to more than 1000 bytes'),
            ),
          ),
        );
        expect(Directory(dest).existsSync(), isFalse);
      },
    );

    test(
      'extractZip rejects Unix symlink before decompressing payload',
      () async {
        final bomb = ZLibCodec(raw: true).encoder.convert(Uint8List(16 * mib));
        for (final (label, payload, uncompSize) in [
          ('corrupt', const [0xff, 0xff, 0xff, 0xff], 4),
          ('bomb', bomb, 16 * mib),
        ]) {
          final zip = await writeFile(
            'unix_symlink_$label.zip',
            _buildRawZip([
              _RawZipEntry(
                'link',
                payload,
                compression: ZipFile.zipCompressionDeflate,
                versionMadeBy: 0x031e,
                externalFileAttributes: 0xa1ff << 16,
                uncompressedSizeOverride: uncompSize,
              ),
            ]),
          );
          final dest = outDir('unix_symlink_$label');
          await expectLater(
            () => extractZip(zip.path, dest, maxBytes: 1024),
            throwsA(
              isA<ArchiveException>().having(
                (e) => e.message,
                'message',
                contains('Unsafe path'),
              ),
            ),
            reason: label,
          );
          expect(Directory(dest).existsSync(), isFalse, reason: label);
        }
      },
    );

    test(
      'extractZip rejects Zip64 entry with negative compressedSize',
      () async {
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
        final zip = await writeFile(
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
            _RawZipEntry('big.bin', Uint8List(2048)),
          ]),
        );
        final dest = outDir('zip64_neg_out');
        await expectLater(
          () => extractZip(zip.path, dest, maxBytes: 100),
          throwsA(isA<ArchiveException>()),
        );
        expect(Directory(dest).existsSync(), isFalse);
      },
    );

    test(
      'extractZip preserves pre-existing files on cap overflow while cleaning partial output',
      () async {
        final archive = Archive()
          ..add(ArchiveFile.directory('emptydir/'))
          ..add(ArchiveFile.bytes('a.bin', Uint8List(10)))
          ..add(ArchiveFile.bytes('sub/b.bin', Uint8List(10)));
        final zip = await writeFile(
          'preexisting_cap.zip',
          ZipEncoder().encode(archive),
        );
        final dest = outDir('preexisting_out');
        await Directory(dest).create(recursive: true);
        final keep = File(p.join(dest, 'keep.txt'))
          ..writeAsStringSync('keep me');

        await expectLater(
          () => extractZip(zip.path, dest, maxBytes: 15),
          throwsA(
            isA<ArchiveException>().having(
              (e) => e.message,
              'message',
              contains('expands to more than 15 bytes'),
            ),
          ),
        );
        expect(keep.existsSync(), isTrue);
        expect(keep.readAsStringSync(), 'keep me');
        expect(File(p.join(dest, 'a.bin')).existsSync(), isFalse);
        expect(File(p.join(dest, 'sub', 'b.bin')).existsSync(), isFalse);
        expect(Directory(p.join(dest, 'sub')).existsSync(), isFalse);
        expect(Directory(p.join(dest, 'emptydir')).existsSync(), isFalse);
      },
    );

    test(
      'extractZip cleans up earlier files when a later entry has corrupt deflate data',
      () async {
        final zip = await writeFile(
          'corrupt_deflate.zip',
          _buildRawZip([
            _RawZipEntry('ok.txt', utf8.encode('fine')),
            _RawZipEntry('corrupt.bin', const [
              0xff,
              0xff,
              0xff,
              0xff,
            ], compression: ZipFile.zipCompressionDeflate),
          ]),
        );
        final dest = outDir('corrupt_deflate_out');
        await expectLater(() => extractZip(zip.path, dest), throwsException);
        expect(Directory(dest).existsSync(), isFalse);
        expect(File(p.join(dest, 'ok.txt')).existsSync(), isFalse);
        expect(
          Directory(p.dirname(dest)).listSync().where(
            (e) => p.basename(e.path).startsWith('.odin-extract-'),
          ),
          isEmpty,
        );
      },
    );

    test('extractZip rejects encrypted zip entries', () async {
      final zip = await writeFile(
        'encrypted.zip',
        _buildRawZip([
          _RawZipEntry('secret.txt', utf8.encode('cipher'), flags: 0x1),
        ]),
      );
      final dest = outDir('encrypted_out');
      await expectLater(
        () => extractZip(zip.path, dest),
        throwsA(
          isA<ArchiveException>().having(
            (e) => e.message,
            'message',
            contains('Encrypted'),
          ),
        ),
      );
      expect(Directory(dest).existsSync(), isFalse);
    });
  });

  group('download streaming, Range recovery, and _freePath', () {
    test(
      'mid-stream V3AuthException deletes .odin-part and aborts HTTP stream',
      () async {
        final content = bytes(8 * mib, 11);
        final up = await upload([
          (await writeFile('corrupt.bin', content)).path,
        ]);
        worker.corruptPayloadByte(up.code.id, 100);
        worker.payloadChunkDelay = const Duration(milliseconds: 10);

        final save = outDir('auth_fail');
        final r = await repo.download(up.code, save);
        expect(err(r).reason, OdinFailureReason.corrupted);
        expect(Directory(save).listSync(), isEmpty);
        expect(
          worker.lastPayloadAborted || worker.lastPayloadBytesSent < 8 * mib,
          isTrue,
        );
      },
    );

    test(
      'download recovers from ignored Range (200), 416, and bad Content-Range',
      () async {
        final content = bytes(3 * mib + 7, 13);
        final up = await upload([(await writeFile('range.bin', content)).path]);

        Future<void> seedPartial(String dir) async {
          await Directory(dir).create(recursive: true);
          final part = File(p.join(dir, 'range.bin.${up.code.id}.odin-part'));
          await part.writeAsBytes(bytes(chunkPt, 0));
        }

        // 1. Server ignores Range and responds 200 with full body.
        final dir200 = outDir('range_200');
        await seedPartial(dir200);
        worker.ignoreRange = true;
        final d200 = ok(await repo.download(up.code, dir200));
        expect(File(d200.path).readAsBytesSync(), content);
        worker.ignoreRange = false;

        // 2. Server responds 416 on ranged request; client retries full download.
        final dir416 = outDir('range_416');
        await seedPartial(dir416);
        worker.force416 = true;
        final d416 = ok(await repo.download(up.code, dir416));
        expect(File(d416.path).readAsBytesSync(), content);
        worker.force416 = false;

        // 3. Server responds 206 with mismatched Content-Range; client retries full.
        final dirBadCr = outDir('range_bad_cr');
        await seedPartial(dirBadCr);
        worker.overrideContentRange = 'bytes 0-100/999';
        final dBadCr = ok(await repo.download(up.code, dirBadCr));
        expect(File(dBadCr.path).readAsBytesSync(), content);
        worker.overrideContentRange = null;
      },
    );

    test('download retries 404 on /payload after /info succeeded', () async {
      final fastRepo = OdinRepositoryImpl(
        config: testConfig(),
        completeRetryWindow: const Duration(seconds: 5),
        completeRetryInitialWait: const Duration(milliseconds: 20),
      );
      addTearDown(fastRepo.close);

      final content = utf8.encode('eventually consistent');
      final up = await upload([(await writeFile('lag.txt', content)).path]);
      worker.failPayloadNotFoundCount = 2;

      final down = ok(await fastRepo.download(up.code, outDir('lag_out')));
      expect(File(down.path).readAsBytesSync(), content);
    });

    test(
      'download never overwrites existing file or dangling symlink',
      () async {
        final content = utf8.encode('fresh');
        final up = await upload([(await writeFile('note.txt', content)).path]);

        final save = outDir('collision');
        await Directory(save).create(recursive: true);
        final existing = File(p.join(save, 'note.txt'))
          ..writeAsStringSync('keep me');
        final down1 = ok(await repo.download(up.code, save));
        expect(p.basename(down1.path), 'note (1).txt');
        expect(existing.readAsStringSync(), 'keep me');

        final saveSym = outDir('dangling');
        await Directory(saveSym).create(recursive: true);
        final dangling = Link(p.join(saveSym, 'note.txt'))
          ..createSync(p.join(tmp.path, 'does_not_exist'));
        final down2 = ok(await repo.download(up.code, saveSym));
        expect(p.basename(down2.path), 'note (1).txt');
        expect(
          FileSystemEntity.typeSync(dangling.path, followLinks: false),
          FileSystemEntityType.link,
        );
        expect(File(down2.path).readAsBytesSync(), content);
      },
    );
  });

  group('error mapping, manifest validation, and secret hygiene', () {
    test('HTTP status codes and Retry-After map cleanly', () async {
      final code = ShareCode('ABCD1234', ShareCode.newSecret());
      final cases = <(int, OdinFailureReason)>[
        (400, OdinFailureReason.invalidRequest),
        (401, OdinFailureReason.notFound),
        (403, OdinFailureReason.wrongCode),
        (411, OdinFailureReason.invalidRequest),
        (413, OdinFailureReason.tooLarge),
        (422, OdinFailureReason.corrupted),
      ];
      for (final (status, expectedReason) in cases) {
        worker.forceNextStatus = status;
        final f = err(await repo.fetchInfo(code));
        expect(f.reason, expectedReason, reason: 'HTTP $status');
        expect(f.statusCode, status);
      }

      worker.forceNextStatus = 429;
      worker.forceNextError = 'too many requests';
      worker.forceNextHeaders = {'Retry-After': '60'};
      final rateLimit = err(await repo.fetchInfo(code));
      expect(rateLimit.reason, OdinFailureReason.rateLimited);
      expect(rateLimit.statusCode, 429);
      expect(rateLimit.retryAfter, const Duration(seconds: 60));

      final futureUtc = DateTime.now().toUtc().add(const Duration(seconds: 90));
      worker.forceNextStatus = 429;
      worker.forceNextHeaders = {'Retry-After': HttpDate.format(futureUtc)};
      final dateLimit = err(await repo.fetchInfo(code));
      expect(dateLimit.reason, OdinFailureReason.rateLimited);
      expect(dateLimit.retryAfter, isNotNull);
      expect(dateLimit.retryAfter!.inSeconds, inInclusiveRange(70, 95));
    });

    test('malformed metadata and manifests map to corrupted', () async {
      expect(
        () => FileInfo.fromManifest(
          {
            'name': 'a.txt',
            'size': -1,
            'zipped': false,
            'fileCount': 1,
            'files': [
              {'path': 'a.txt', 'size': 0},
            ],
          },
          ctSize: ctLen(0),
          expiresAt: DateTime.now().toUtc(),
        ),
        throwsFormatException,
      );
      expect(
        () => FileInfo.fromManifest(
          {
            'name': 'a.txt',
            'size': 0,
            'zipped': false,
            'fileCount': -1,
            'files': <Object>[],
          },
          ctSize: ctLen(0),
          expiresAt: DateTime.now().toUtc(),
        ),
        throwsFormatException,
      );
      expect(
        () => FileInfo.fromManifest(
          {
            'name': 'a.txt',
            'size': 0,
            'zipped': false,
            'fileCount': 1,
            'files': [
              {'path': 'a.txt', 'size': -5},
            ],
          },
          ctSize: ctLen(0),
          expiresAt: DateTime.now().toUtc(),
        ),
        throwsFormatException,
      );

      final salt = List<int>.generate(16, (i) => i);
      final secret = ShareCode.newSecret();
      final code = ShareCode('MAKF1234', secret);
      final keys = await V3Keys.derive(secret, salt);
      final sealedBad = await sealManifest(keys, {
        'name': 'a.txt',
        'size': 0,
        'zipped': false,
        'fileCount': 1,
        'files': [
          {'path': 'a.txt', 'size': -1},
        ],
      });
      worker.infoOverrides[code.id] = {
        'v': 3,
        'salt': base64Url.encode(salt).replaceAll('=', ''),
        'manifest': base64Url.encode(sealedBad).replaceAll('=', ''),
        'ctSize': ctLen(0),
        'expiresAt': DateTime.now()
            .toUtc()
            .add(const Duration(days: 1))
            .toIso8601String(),
      };
      expect(
        err(await repo.fetchInfo(code)).reason,
        OdinFailureReason.corrupted,
      );

      worker.infoOverrides[code.id] = {
        'v': 2,
        'salt': base64Url.encode(salt).replaceAll('=', ''),
        'manifest': base64Url.encode(sealedBad).replaceAll('=', ''),
        'ctSize': ctLen(0),
        'expiresAt': DateTime.now()
            .toUtc()
            .add(const Duration(days: 1))
            .toIso8601String(),
      };
      expect(
        err(await repo.fetchInfo(code)).reason,
        OdinFailureReason.corrupted,
      );
    });

    test(
      'secrets never leak via toString() or invalid header errors',
      () async {
        final secret = ShareCode.newSecret();
        const ownerSecret = 'OWNER_SECRET_DO_NOT_LEAK';
        const uploadToken = 'UPLOAD_TOKEN_DO_NOT_LEAK';
        final salt = List<int>.generate(16, (i) => i + 1);
        final job = UploadJob(
          sourcePath: '/tmp/a',
          isTempZip: false,
          sourceSize: 1,
          sourceMtimeMs: 1,
          secret: secret,
          salt: salt,
          expiryDays: 1,
          ctSize: ctLen(1),
          partCount: 1,
          manifest: const {
            'name': 'a',
            'size': 1,
            'zipped': false,
            'fileCount': 1,
            'files': <Object>[],
          },
          id: 'K7QM3XPA',
          ownerSecret: ownerSecret,
          uploadToken: uploadToken,
        );
        final code = ShareCode('K7QM3XPA', secret);
        final pending = PendingUpload(
          id: 'K7QM3XPA',
          code: code,
          ownerSecret: ownerSecret,
          expiresAt: DateTime.fromMillisecondsSinceEpoch(2000),
          createdAt: DateTime.fromMillisecondsSinceEpoch(1000),
          job: job,
        );
        final result = UploadResult(
          code: code,
          ownerSecret: ownerSecret,
          expiresAt: DateTime.fromMillisecondsSinceEpoch(2000),
        );

        expect(job.toString(), 'UploadJob(K7QM3XPA)');
        expect(pending.toString(), 'PendingUpload(K7QM3XPA)');
        expect(result.toString(), 'UploadResult(K7QM3XPA)');
        for (final s in [
          job.toString(),
          pending.toString(),
          result.toString(),
        ]) {
          expect(s, isNot(contains(secret)));
          expect(s, isNot(contains(ownerSecret)));
          expect(s, isNot(contains(uploadToken)));
        }

        // Unpadded base64url salt is accepted by UploadJob.fromJson.
        final json = job.toJson();
        json['salt'] = base64Url.encode(salt).replaceAll('=', '');
        final decoded = UploadJob.fromJson(
          jsonDecode(jsonEncode(json)) as Map<String, dynamic>,
        );
        expect(decoded.salt, salt);

        // Invalid header token must never leak secret into OdinFailure.message.
        const badToken = 'SUPER_SECRET_OWNER\r\nINJECTED';
        final del = err(await repo.delete('K7QM3XPA', badToken));
        expect(del.message, isNot(contains('SUPER_SECRET_OWNER')));
        expect(del.message, isNot(contains('Bearer ')));
      },
    );
  });

  group('swarm hardening', () {
    Future<UploadResult> uploadZip(List<int> zip) async {
      final job = ok(
        await repo.prepareUpload([(await writeFile('s.zip', zip)).path]),
      );
      job.manifest['zipped'] = true; // A hostile sender can claim anything.
      return ok(await repo.runUpload(job));
    }

    test('a deflate bomb cannot expand past the downloaded archive', () async {
      final archive = Archive()
        ..add(ArchiveFile.bytes('bomb.bin', Uint8List(4 * mib)));
      final zip = ZipEncoder().encode(archive); // deflate: a few KiB
      expect(zip.length, lessThan(64 * 1024));
      final up = await uploadZip(zip);
      final save = outDir('bomb');
      final r = await repo.download(up.code, save);
      expect(err(r).reason, OdinFailureReason.corrupted);
      expect(Directory(save).listSync(), isEmpty);
    });

    test(
      'duplicate and case- or normalization-colliding entries all survive',
      () async {
        // Archive.add() replaces a same-named entry, so stream them instead.
        final out = OutputMemoryStream();
        final enc = ZipEncoder()..startEncode(out, level: DeflateLevel.none);
        for (final (n, v) in [
          ('d/a.txt', 'one'),
          ('d/a.txt', 'two'),
          ('d/A.txt', 'three'),
          ('d/\u00fc.txt', 'four'),
          ('d/u\u0308.txt', 'five'),
        ]) {
          enc.add(ArchiveFile.bytes(n, utf8.encode(v)));
        }
        enc.endEncode();
        final zip = await writeFile('dup.zip', out.getBytes());
        final dest = outDir('dup');
        await extractZip(zip.path, dest);
        final got =
            Directory(p.join(dest, 'd'))
                .listSync()
                .whereType<File>()
                .map((f) => f.readAsStringSync())
                .toList()
              ..sort();
        expect(got, ['five', 'four', 'one', 'three', 'two']);
      },
    );

    test('names that only some OSes allow are mapped, not fatal', () async {
      final archive = Archive();
      for (final n in [
        'sub/CON.txt',
        'NUL',
        'a:b.txt',
        'C:evil.txt',
        'src/aux.c',
        'x?.md',
      ]) {
        archive.add(ArchiveFile.bytes(n, utf8.encode(n)));
      }
      final zip = await writeFile(
        'names.zip',
        ZipEncoder().encode(archive, level: DeflateLevel.none),
      );
      final dest = outDir('names');
      await extractZip(zip.path, dest);
      String read(String rel) => File(p.join(dest, rel)).readAsStringSync();
      expect(read('sub/_CON.txt'), 'sub/CON.txt');
      expect(read('_NUL'), 'NUL');
      expect(read('a_b.txt'), 'a:b.txt');
      expect(read('C_evil.txt'), 'C:evil.txt'); // drive-relative on Windows
      expect(read('src/_aux.c'), 'src/aux.c');
      expect(read('x_.md'), 'x?.md');
    });

    test('a stalled payload fails (resumable) instead of hanging', () async {
      repo.close();
      repo = OdinRepositoryImpl(
        config: testConfig(),
        stallTimeout: const Duration(milliseconds: 300),
      );
      final up = await upload([
        (await writeFile('slow.bin', bytes(3 * mib))).path,
      ]);
      worker.payloadChunkDelay = const Duration(seconds: 5);
      final sw = Stopwatch()..start();
      final r = await repo.download(up.code, outDir('slow'));
      expect(err(r).reason, OdinFailureReason.unknown);
      expect(sw.elapsed, lessThan(const Duration(seconds: 4)));
    });

    test(
      'a non-JSON 200 (captive portal) is retryable, not permanent',
      () async {
        final portal = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        portal.listen((req) async {
          await req.drain<void>();
          req.response
            ..headers.contentType = ContentType.html
            ..write('<html>Sign in to Wi-Fi</html>');
          await req.response.close();
        });
        final portalRepo = OdinRepositoryImpl(
          config: OdinClientConfig(
            environment: OdinEnvironment(
              apiUrl: 'http://127.0.0.1:${portal.port}/',
              apiVersion: 'v3',
              successfulStatusCode: 200,
            ),
          ),
        );
        try {
          final job = ok(
            await portalRepo.prepareUpload([
              (await writeFile('p.txt', [1, 2, 3])).path,
            ]),
          );
          final f = err(await portalRepo.runUpload(job));
          expect(f.reason, OdinFailureReason.unknown);
        } finally {
          portalRepo.close();
          await portal.close(force: true);
        }
      },
    );

    test('a manifest size past the largest tier is rejected', () async {
      final up = await upload([
        (await writeFile('s.txt', [1])).path,
      ]);
      final code = up.code;
      final salt = List<int>.filled(16, 3);
      final keys = await V3Keys.derive(code.secret, salt);
      const huge = 0x7fffffffffffffff;
      final sealed = await sealManifest(keys, {
        'name': 'h.bin',
        'size': huge,
        'zipped': false,
        'fileCount': 1,
        'files': <Object>[],
      });
      worker.infoOverrides[code.id] = {
        'v': 3,
        'salt': base64Url.encode(salt).replaceAll('=', ''),
        'manifest': base64Url.encode(sealed).replaceAll('=', ''),
        'ctSize': ctLen(huge), // overflows without the cap
        'expiresAt': DateTime.now()
            .toUtc()
            .add(const Duration(days: 1))
            .toIso8601String(),
      };
      expect(
        err(await repo.fetchInfo(code)).reason,
        OdinFailureReason.corrupted,
      );
    });

    test(
      'a symlink planted as the partial download is never followed',
      () async {
        if (Platform.isWindows) return;
        final up = await upload([
          (await writeFile('t.txt', utf8.encode('payload'))).path,
        ]);
        final save = outDir('planted');
        Directory(save).createSync();
        final victim = File(p.join(tmp.path, 'victim.txt'))
          ..writeAsStringSync('keep me');
        Link(
          p.join(save, 't.txt.${up.code.id}.odin-part'),
        ).createSync(victim.path);
        final r = await repo.download(up.code, save);
        expect(r, isA<Failure<DownloadResult, OdinFailure>>());
        expect(victim.readAsStringSync(), 'keep me');
      },
    );

    test('safeFileName drops leading dots, C1 controls and more devices', () {
      expect(safeFileName('.npmrc'), 'npmrc');
      expect(safeFileName('..envrc'), 'envrc');
      expect(safeFileName('a\u009bb.txt'), 'a_b.txt');
      expect(safeFileName('COM¹'), '_COM¹');
      expect(safeFileName('conin\$'), '_conin\$');
      expect(safeFileName('CONOUT\$.txt'), '_CONOUT\$.txt');
    });
  });
}

final class _RawZipEntry {
  const _RawZipEntry(
    this.name,
    this.payload, {
    this.compression = 0,
    this.flags = 0,
    this.versionMadeBy = 20,
    this.externalFileAttributes = 0,
    this.compressedSizeOverride,
    this.uncompressedSizeOverride,
    this.cdExtra = const [],
    this.localExtra = const [],
  });

  final String name;
  final List<int> payload;
  final int compression;
  final int flags;
  final int versionMadeBy;
  final int externalFileAttributes;
  final int? compressedSizeOverride;
  final int? uncompressedSizeOverride;
  final List<int> cdExtra;
  final List<int> localExtra;
}

Uint8List _buildRawZip(List<_RawZipEntry> entries) {
  final out = OutputMemoryStream();
  final offsets = <int>[];
  final names = <Uint8List>[];
  final crcs = <int>[];

  for (final e in entries) {
    offsets.add(out.length);
    final nameBytes = Uint8List.fromList(utf8.encode(e.name));
    names.add(nameBytes);
    final crc = getCrc32(e.payload);
    crcs.add(crc);
    final compSize = e.compressedSizeOverride ?? e.payload.length;
    final uncompSize = e.uncompressedSizeOverride ?? e.payload.length;

    out
      ..writeUint32(ZipFile.zipSignature)
      ..writeUint16(20)
      ..writeUint16(e.flags)
      ..writeUint16(e.compression)
      ..writeUint16(0)
      ..writeUint16(0)
      ..writeUint32(crc)
      ..writeUint32(compSize)
      ..writeUint32(uncompSize)
      ..writeUint16(nameBytes.length)
      ..writeUint16(e.localExtra.length)
      ..writeBytes(nameBytes)
      ..writeBytes(e.localExtra)
      ..writeBytes(e.payload);
  }

  final cdStart = out.length;
  for (var i = 0; i < entries.length; i++) {
    final e = entries[i];
    final nameBytes = names[i];
    final compSize = e.compressedSizeOverride ?? e.payload.length;
    final uncompSize = e.uncompressedSizeOverride ?? e.payload.length;

    out
      ..writeUint32(ZipFileHeader.signature)
      ..writeUint16(e.versionMadeBy)
      ..writeUint16(20)
      ..writeUint16(e.flags)
      ..writeUint16(e.compression)
      ..writeUint16(0)
      ..writeUint16(0)
      ..writeUint32(crcs[i])
      ..writeUint32(compSize)
      ..writeUint32(uncompSize)
      ..writeUint16(nameBytes.length)
      ..writeUint16(e.cdExtra.length)
      ..writeUint16(0)
      ..writeUint16(0)
      ..writeUint16(0)
      ..writeUint32(e.externalFileAttributes)
      ..writeUint32(offsets[i])
      ..writeBytes(nameBytes)
      ..writeBytes(e.cdExtra);
  }
  final cdSize = out.length - cdStart;

  out
    ..writeUint32(ZipDirectory.eocdSignature)
    ..writeUint16(0)
    ..writeUint16(0)
    ..writeUint16(entries.length)
    ..writeUint16(entries.length)
    ..writeUint32(cdSize)
    ..writeUint32(cdStart)
    ..writeUint16(0);

  return out.getBytes();
}

import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'fake_worker.dart';

const mib = 1024 * 1024;

void main() {
  late FakeWorker worker;
  late Directory tmp;
  late OdinRepository repo;
  final sleeps = <Duration>[];

  setUp(() async {
    sleeps.clear();
    tmp = await Directory.systemTemp.createTemp('odin_retry_test');
    worker = await FakeWorker.start();
    repo = OdinRepositoryImpl(
      config: OdinClientConfig(
        environment: OdinEnvironment(
          apiUrl: worker.baseUri.toString(),
          apiVersion: 'v3',
          successfulStatusCode: 200,
        ),
      ),
      sleep: (d) async => sleeps.add(d),
    );
  });

  tearDown(() async {
    repo.close();
    await worker.close();
    await tmp.delete(recursive: true);
  });

  T ok<T>(Result<T, OdinFailure> r) =>
      r.resolve((v) => v, (f) => fail('expected success, got ${f.reason}: $f'));
  OdinFailure err<T>(Result<T, OdinFailure> r) =>
      r.resolve((_) => fail('expected a failure'), (f) => f);

  Uint8List bytes(int n) =>
      Uint8List.fromList([for (var i = 0; i < n; i++) (i * 7 + 3) % 251]);

  Future<File> writeFile(String name, List<int> content) async {
    final f = File(p.join(tmp.path, 'src', name));
    await f.parent.create(recursive: true);
    return f..writeAsBytesSync(content);
  }

  Future<UploadResult> upload(File f) async =>
      ok(await repo.runUpload(ok(await repo.prepareUpload([f.path]))));

  group('upload retries', () {
    test(
      'a part whose connection drops is retried and the upload finishes',
      () async {
        final content = bytes(9 * mib); // two parts
        final job = ok(
          await repo.prepareUpload([(await writeFile('a.bin', content)).path]),
        );
        worker.dropPartCount = 1;
        final up = ok(await repo.runUpload(job));
        final puts = worker.partsPut(job.id!);
        expect(puts, hasLength(3));
        expect(puts.toSet(), {1, 2});
        expect(sleeps, hasLength(1));
        expect(sleeps.single.inMilliseconds, inInclusiveRange(500, 1000));
        final down = ok(await repo.download(up.code, p.join(tmp.path, 'out')));
        expect(File(down.path).readAsBytesSync(), content);
      },
    );

    test('Retry-After on a part 503 is waited out before the retry', () async {
      final job = ok(
        await repo.prepareUpload([(await writeFile('b.bin', bytes(500))).path]),
      );
      worker.failPart503Count = 2;
      ok(await repo.runUpload(job));
      expect(worker.partsPut(job.id!), [1, 1, 1]);
      // Retry-After: 2 beats the 1 s and 2 s backoff.
      expect(sleeps, [const Duration(seconds: 2), const Duration(seconds: 2)]);
    });

    test('backoff grows and stops after 5 tries', () async {
      final job = ok(
        await repo.prepareUpload([(await writeFile('c.bin', bytes(500))).path]),
      );
      worker.dropPartCount = 5;
      final f = err(await repo.runUpload(job));
      expect(f.reason, OdinFailureReason.unknown);
      expect(worker.partsPut(job.id!), hasLength(5));
      expect(sleeps, hasLength(4));
      for (var i = 0; i < 4; i++) {
        final base = 1000 << i;
        expect(sleeps[i].inMilliseconds, inInclusiveRange(base ~/ 2, base));
      }
      // Still resumable.
      ok(await repo.runUpload(job));
    });
  });

  group('download', () {
    test(
      'a body that closes cleanly but short keeps .odin-part and resumes',
      () async {
        final content = bytes(8 * mib + 7); // 9 chunks
        final up = await upload(await writeFile('t.bin', content));
        final save = p.join(tmp.path, 'out');
        final part = File(p.join(save, 't.bin.${up.code.id}.odin-part'));

        // Cut short on every try (one chunk each): the call fails, but nothing
        // verified is lost.
        worker
          ..truncatePayloadCount = 4
          ..truncatePayloadAt = chunkCt + 1000;
        final f = err(await repo.download(up.code, save));
        expect(f.reason, OdinFailureReason.unknown);
        expect(part.lengthSync(), 4 * chunkPt);
        expect(worker.ranges, [
          null,
          for (var c = 1; c < 4; c++) 'bytes=${c * chunkCt}-',
        ]);

        // Cut short once: the call resumes by itself.
        worker.ranges.clear();
        worker.truncatePayloadCount = 1;
        final down = ok(await repo.download(up.code, save));
        expect(File(down.path).readAsBytesSync(), content);
        expect(part.existsSync(), isFalse);
        expect(worker.ranges, [
          'bytes=${4 * chunkCt}-',
          'bytes=${5 * chunkCt}-',
        ]);
      },
    );

    test('a chunk that fails its tag still deletes .odin-part', () async {
      final up = await upload(await writeFile('x.bin', bytes(2 * mib)));
      worker.corruptPayloadByte(up.code.id, chunkCt + 5);
      final save = p.join(tmp.path, 'bad');
      expect(
        err(await repo.download(up.code, save)).reason,
        OdinFailureReason.corrupted,
      );
      expect(Directory(save).listSync(), isEmpty);
    });
  });

  group('failure reasons', () {
    test('ENOSPC is a full disk', () {
      final full = FileSystemException(
        'Write failed',
        'x',
        OSError('No space left on device', Platform.isWindows ? 112 : 28),
      );
      expect(isDiskFullError(full), isTrue);
      expect(
        isDiskFullError(
          const FileSystemException('Write failed', 'x', OSError('EIO', 5)),
        ),
        isFalse,
      );
      expect(isDiskFullError(StateError('x')), isFalse);
    });

    test('a picked file that is gone is sourceMissing', () async {
      final f = err(await repo.prepareUpload([p.join(tmp.path, 'nope.txt')]));
      expect(f.reason, OdinFailureReason.sourceMissing);

      final src = await writeFile('gone.bin', bytes(100));
      final job = ok(await repo.prepareUpload([src.path]));
      await src.delete();
      expect(
        err(await repo.runUpload(job)).reason,
        OdinFailureReason.sourceMissing,
      );
    });

    test('a changed file is still sourceChanged', () async {
      final src = await writeFile('changed.bin', bytes(100));
      final job = ok(await repo.prepareUpload([src.path]));
      src.writeAsBytesSync(bytes(101));
      expect(
        err(await repo.runUpload(job)).reason,
        OdinFailureReason.sourceChanged,
      );
    });
  });

  group('prepare', () {
    test('an empty folder is refused in plain words', () async {
      final empty = Directory(p.join(tmp.path, 'empty', 'sub'))
        ..createSync(recursive: true);
      for (final input in [empty.path, empty.parent.path]) {
        final f = err(await repo.prepareUpload([input], tempDirectory: tmp));
        expect(f.reason, OdinFailureReason.invalidRequest);
        expect(f.message, emptyFolderMessage);
      }
      expect(
        tmp.listSync().where((e) => p.basename(e.path).startsWith('odin-')),
        isEmpty,
      );
    });

    test('a cancel stops zipping and leaves no temp zip', () async {
      final dir = Directory(p.join(tmp.path, 'folder'))..createSync();
      for (var i = 0; i < 3; i++) {
        File(p.join(dir.path, '$i.txt')).writeAsStringSync('$i');
      }
      final zips = Directory(p.join(tmp.path, 'zips'));
      final cancel = CancelToken()..cancel();
      final f = err(
        await repo.prepareUpload(
          [dir.path],
          tempDirectory: zips,
          cancelToken: cancel,
        ),
      );
      expect(f.reason, OdinFailureReason.cancelled);
      expect(zips.existsSync() ? zips.listSync() : [], isEmpty);
    });
  });
}

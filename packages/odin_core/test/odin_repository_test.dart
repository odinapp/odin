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
      expect(info.name, 'files.zip');
      expect(info.files.map((f) => f.path).toSet(), {
        'photos/a.txt',
        'photos/nested/b.bin',
        'notes.txt',
      });

      final down = ok(await repo.download(up.code, outDir()));
      expect(down.extracted, isTrue);
      expect(p.basename(down.path), 'files');
      String read(String rel) =>
          File(p.join(down.path, rel)).readAsStringSync(encoding: latin1);
      expect(read('photos/a.txt'), 'alpha');
      expect(read('notes.txt'), 'notes');
      expect(
        File(p.join(down.path, 'photos/nested/b.bin')).readAsBytesSync(),
        bytes(3 * mib),
      );
      expect(Directory(outDir()).listSync().map((e) => p.basename(e.path)), [
        'files',
      ], reason: 'no .odin-part left behind');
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

  test('fetchConfig reads the v3 config', () async {
    final config = ok(await repo.fetchConfig());
    expect(config['partSize'], partSize);
    expect(worker.log, ['GET /api/v3/config']);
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
}

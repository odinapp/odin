import 'dart:io';

import 'package:dio/dio.dart';
import 'package:odin_core/odin_core.dart';
import 'package:test/test.dart';

import 'fake_worker.dart';

void main() {
  late FakeWorker worker;
  late OdinRepository repo;
  Directory? tmp;

  OdinRepository repoFor(String version) => OdinRepositoryImpl(
    config: OdinClientConfig(
      environment: OdinEnvironment(
        apiUrl: worker.baseUri.toString(),
        apiVersion: 'v3',
        successfulStatusCode: 200,
      ),
      appVersion: version,
    ),
  );

  setUp(() async {
    worker = await FakeWorker.start();
    repo = repoFor('2.0.1');
  });

  tearDown(() async {
    repo.close();
    await worker.close();
    await tmp?.delete(recursive: true);
    tmp = null;
  });

  OdinFailure fail_<T>(Result<T, OdinFailure> r) =>
      r.resolve((_) => throw StateError('expected a failure'), (f) => f);

  group('reportFile', () {
    test('sends the reason and only the fields that are filled in', () async {
      tmp = await Directory.systemTemp.createTemp('odin_cfg_test');
      final f = File('${tmp!.path}/a.txt')..writeAsStringSync('hello odin');
      final job = (await repo.prepareUpload([f.path]))
          .resolve((j) => j, (e) => fail('$e'));
      final up = (await repo.runUpload(job))
          .resolve((u) => u, (e) => fail('$e'));
      final id = up.code.id;
      final r = await repo.reportFile(
        id: id,
        reason: ReportReason.malware,
        details: ' bad file ',
        contact: '',
        link: 'https://odin.test/d/ABCD1234#KEY',
      );
      expect(r.isSuccess(), isTrue);
      expect(worker.reports.single, {
        'id': id,
        'reason': 'malware',
        'details': 'bad file',
        'link': 'https://odin.test/d/ABCD1234#KEY',
      });
    });

    test('an unknown file is notFound', () async {
      final r = await repo.reportFile(
        id: 'NOPE0000',
        reason: ReportReason.other,
      );
      expect(fail_(r).reason, OdinFailureReason.notFound);
      expect(worker.reports, isEmpty);
    });

    test('a rate limit keeps Retry-After', () async {
      worker.forceNextStatus = 429;
      worker.forceNextHeaders = {'Retry-After': '60'};
      final f = fail_(
        await repo.reportFile(id: 'ABCD1234', reason: ReportReason.other),
      );
      expect(f.reason, OdinFailureReason.rateLimited);
      expect(f.retryAfter, const Duration(seconds: 60));
    });
  });

  group('getConfig and the forced update', () {
    test('reads minAppVersion, null when unset', () async {
      var c = (await repo.getConfig()).resolve((v) => v, (_) => fail('fail'));
      expect(c.minAppVersion, isNull);
      worker.minAppVersion = '2.0.2';
      c = (await repo.getConfig()).resolve((v) => v, (_) => fail('fail'));
      expect(c.minAppVersion, '2.0.2');
    });

    test('a server error or a dead server is a failure, not a throw', () async {
      worker.forceNextStatus = 500;
      expect(fail_(await repo.getConfig()).reason, OdinFailureReason.unknown);
      await worker.close();
      expect(
        fail_(await repo.getConfig(timeout: const Duration(seconds: 1))).reason,
        OdinFailureReason.unknown,
      );
    });

    test('an upload from an old version maps 426 to updateRequired', () async {
      tmp = await Directory.systemTemp.createTemp('odin_cfg_test');
      final f = File('${tmp!.path}/a.txt')..writeAsStringSync('hello odin');
      worker.minAppVersion = '2.0.2';

      Future<Result<UploadResult, OdinFailure>> run(OdinRepository r) async {
        final job = (await r.prepareUpload([f.path]))
            .resolve((j) => j, (e) => fail('$e'));
        return r.runUpload(job);
      }

      final old = repoFor('2.0.1+9');
      expect(fail_(await run(old)).reason, OdinFailureReason.updateRequired);
      old.close();
      final current = repoFor('2.0.2+10');
      expect((await run(current)).isSuccess(), isTrue);
      current.close();
      final cli = repoFor('odin-cli/0.1.0');
      expect((await run(cli)).isSuccess(), isTrue);
      cli.close();
    });
  });

  group('isVersionBelow', () {
    test('compares numerically and ignores the build number', () {
      expect(isVersionBelow('2.0.0', '2.0.1'), isTrue);
      expect(isVersionBelow('1.9.9+99', '2.0.0'), isTrue);
      expect(isVersionBelow('2.0.1+9', '2.0.1'), isFalse);
      expect(isVersionBelow('2.10.0', '2.9.0'), isFalse);
      expect(isVersionBelow('odin-cli/0.1.0', '2.0.1'), isFalse);
      expect(isVersionBelow(null, '2.0.1'), isFalse);
      expect(isVersionBelow('1.0.0', null), isFalse);
      expect(isVersionBelow('1.0.0', 'x'), isFalse);
    });
  });
}

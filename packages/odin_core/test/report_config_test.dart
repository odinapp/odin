import 'dart:io';

import 'package:dio/dio.dart';
import 'package:odin_core/odin_core.dart';
import 'package:test/test.dart';

import 'fake_worker.dart';

void main() {
  late FakeWorker worker;
  late OdinRepository repo;
  Directory? tmp;
  final sleeps = <Duration>[];
  void Function()? onSleep;

  OdinRepository repoFor(String version) => OdinRepositoryImpl(
    config: OdinClientConfig(
      environment: OdinEnvironment(
        apiUrl: worker.baseUri.toString(),
        apiVersion: 'v3',
        successfulStatusCode: 200,
      ),
      appVersion: version,
    ),
    sleep: (d) async {
      sleeps.add(d);
      onSleep?.call();
    },
  );

  setUp(() async {
    sleeps.clear();
    onSleep = null;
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
      final job = (await repo.prepareUpload([
        f.path,
      ])).resolve((j) => j, (e) => fail('$e'));
      final up = (await repo.runUpload(
        job,
      )).resolve((u) => u, (e) => fail('$e'));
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

    test('reads the free limit, and ignores a malformed one', () async {
      for (final (tiers, want) in <(Object?, int?)>[
        (
          {
            'free': {
              'maxBytes': 1 << 30,
              'expiryDays': [1],
            },
          },
          1 << 30,
        ),
        (null, null),
        ('free', null),
        ({'free': 5}, null),
        (
          {
            'free': {'maxBytes': '1 GB'},
          },
          null,
        ),
        (
          {
            'free': {'maxBytes': 0},
          },
          null,
        ),
      ]) {
        worker.configTiers = tiers;
        final c = (await repo.getConfig()).resolve(
          (v) => v,
          (_) => fail('fail'),
        );
        expect(c.freeMaxBytes, want, reason: '$tiers');
      }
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

    test(
      'times out cleanly on a slow server without setting sendTimeout',
      () async {
        worker.configDelay = const Duration(milliseconds: 300);
        final timedOut = await repo.getConfig(
          timeout: const Duration(milliseconds: 50),
        );
        expect(fail_(timedOut).reason, OdinFailureReason.unknown);

        worker.configDelay = Duration.zero;
        final config = OdinClientConfig(
          environment: OdinEnvironment(
            apiUrl: worker.baseUri.toString(),
            apiVersion: 'v3',
            successfulStatusCode: 200,
          ),
          appVersion: '2.0.1',
        );
        RequestOptions? captured;
        final dio = Dio(
          BaseOptions(
            baseUrl: config.baseUrl,
            validateStatus: (_) => true,
            headers: {'X-App-Version': config.appVersion},
          ),
        );
        dio.interceptors.add(
          InterceptorsWrapper(
            onRequest: (options, handler) {
              captured = options;
              handler.next(options);
            },
          ),
        );
        final customRepo = OdinRepositoryImpl(config: config, dio: dio);
        addTearDown(() {
          customRepo.close();
          dio.close(force: true);
        });

        const timeout = Duration(milliseconds: 250);
        final res = await customRepo.getConfig(timeout: timeout);
        expect(res.isSuccess(), isTrue);
        expect(captured, isNotNull);
        expect(captured!.sendTimeout, isNull);
        expect(captured!.receiveTimeout, timeout);
      },
    );

    test('an upload from an old version maps 426 to updateRequired', () async {
      tmp = await Directory.systemTemp.createTemp('odin_cfg_test');
      final f = File('${tmp!.path}/a.txt')..writeAsStringSync('hello odin');
      worker.minAppVersion = '2.0.2';

      Future<Result<UploadResult, OdinFailure>> run(OdinRepository r) async {
        final job = (await r.prepareUpload([
          f.path,
        ])).resolve((j) => j, (e) => fail('$e'));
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

  group('paid tiers', () {
    Future<UploadJob> job() async {
      tmp ??= await Directory.systemTemp.createTemp('odin_cfg_test');
      final f = File('${tmp!.path}/a.txt')..writeAsStringSync('hello odin');
      return (await repo.prepareUpload([
        f.path,
      ])).resolve((j) => j, (e) => fail('$e'));
    }

    test(
      'sends X-Odin-Customer on init only when a customerId is set',
      () async {
        expect((await repo.runUpload(await job())).isSuccess(), isTrue);
        expect(
          (await repo.runUpload(
            await job(),
            customerId: r'$RCAnonymousID:abc',
          )).isSuccess(),
          isTrue,
        );
        expect(worker.initCustomers, [null, r'$RCAnonymousID:abc']);
      },
    );

    test('429 daily_limit has its own reason and is never retried', () async {
      worker
        ..forceNextStatus = 429
        ..forceNextError = 'daily_limit'
        ..forceNextHeaders = {'Retry-After': '40000'};
      final j = await job();
      final f = fail_(await repo.runUpload(j));
      expect(f.reason, OdinFailureReason.dailyLimit);
      expect(f.retryAfter, const Duration(seconds: 40000));
      expect(sleeps, isEmpty);
      expect(j.id, isNull);
    });

    void billingDown() => worker
      ..forceNextStatus = 503
      ..forceNextError = 'billing_unavailable'
      ..forceNextHeaders = {'Retry-After': '30'};

    test('503 billing_unavailable is a retryable billingUnavailable', () async {
      final j = await job();
      billingDown();
      onSleep = billingDown; // Still down on the automatic retry.
      final f = fail_(await repo.runUpload(j, customerId: 'cust'));
      expect(f.reason, OdinFailureReason.billingUnavailable);
      expect(f.retryAfter, const Duration(seconds: 30));
      expect(sleeps, [const Duration(seconds: 30)]);
      expect(j.id, isNull);
      onSleep = null;
      // The same job goes through once billing is back.
      expect((await repo.runUpload(j, customerId: 'cust')).isSuccess(), isTrue);
    });

    test('init retries once after Retry-After on 429 and 503', () async {
      for (final status in [429, 503]) {
        sleeps.clear();
        worker
          ..forceNextStatus = status
          ..forceNextHeaders = {'Retry-After': '7'};
        expect((await repo.runUpload(await job())).isSuccess(), isTrue);
        expect(sleeps, [const Duration(seconds: 7)], reason: 'HTTP $status');
      }
      // Too long to wait out: the failure comes back at once.
      sleeps.clear();
      worker
        ..forceNextStatus = 429
        ..forceNextHeaders = {'Retry-After': '600'};
      final f = fail_(await repo.runUpload(await job()));
      expect(f.reason, OdinFailureReason.rateLimited);
      expect(f.retryAfter, const Duration(seconds: 600));
      expect(sleeps, isEmpty);
    });

    test(
      'waitOutRateLimit false hands 429 back at once while 503 still waits',
      () async {
        final noWait = OdinRepositoryImpl(
          config: OdinClientConfig(
            environment: OdinEnvironment(
              apiUrl: worker.baseUri.toString(),
              apiVersion: 'v3',
              successfulStatusCode: 200,
            ),
            appVersion: '2.0.1',
            waitOutRateLimit: false,
          ),
          sleep: (d) async => sleeps.add(d),
        );
        addTearDown(noWait.close);

        expect(
          OdinClientConfig(
            environment: OdinEnvironment(
              apiUrl: worker.baseUri.toString(),
              apiVersion: 'v3',
              successfulStatusCode: 200,
            ),
          ).waitOutRateLimit,
          isTrue,
        );

        // Single-shot upload: 429 comes back at once with retryAfter.
        sleeps.clear();
        worker
          ..supportSingleUpload = true
          ..forceNextStatus = 429
          ..forceNextHeaders = {'Retry-After': '12'};
        final single = fail_(await noWait.runUpload(await job()));
        expect(single.reason, OdinFailureReason.rateLimited);
        expect(single.retryAfter, const Duration(seconds: 12));
        expect(sleeps, isEmpty);

        // Multipart init: 429 comes back at once with retryAfter.
        sleeps.clear();
        worker
          ..supportSingleUpload = false
          ..forceNextStatus = 429
          ..forceNextHeaders = {'Retry-After': '15'};
        final multipart = fail_(await noWait.runUpload(await job()));
        expect(multipart.reason, OdinFailureReason.rateLimited);
        expect(multipart.retryAfter, const Duration(seconds: 15));
        expect(sleeps, isEmpty);

        // Multipart init: 503 still waits and retries.
        sleeps.clear();
        worker
          ..supportSingleUpload = false
          ..forceNextStatus = 503
          ..forceNextHeaders = {'Retry-After': '7'};
        expect((await noWait.runUpload(await job())).isSuccess(), isTrue);
        expect(sleeps, [const Duration(seconds: 7)]);
      },
    );

    test('any other 503 stays unknown', () async {
      void r2Down() => worker
        ..forceNextStatus = 503
        ..forceNextError = 'R2 unavailable';
      r2Down();
      onSleep = r2Down;
      try {
        final f = fail_(await repo.runUpload(await job()));
        expect(f.reason, OdinFailureReason.unknown);
      } finally {
        onSleep = null;
      }
    });
  });

  group('parseAppVersion and isVersionBelow', () {
    test(
      'parses SemVer versions and rejects placeholders, huge ints, and CLI strings',
      () {
        expect(parseAppVersion('2.0.1'), [2, 0, 1]);
        expect(parseAppVersion(' 2.0.0 '), [2, 0, 0]);
        expect(parseAppVersion('2.0.1+9'), [2, 0, 1]);
        expect(parseAppVersion('2.0.1+build.1'), [2, 0, 1]);
        expect(parseAppVersion('2.0.1-rc.1'), [2, 0, 1]);
        expect(parseAppVersion('2.0.1-rc.1+9'), [2, 0, 1]);
        expect(parseAppVersion('0.0.1'), [0, 0, 1]);

        expect(parseAppVersion('0.0.0'), isNull);
        expect(parseAppVersion('0.0.0+1'), isNull);
        expect(parseAppVersion('0.0.0-rc.1'), isNull);
        expect(parseAppVersion('999999999999999999999999999999.0.0'), isNull);
        expect(parseAppVersion('odin-cli/0.1.0'), isNull);
        expect(parseAppVersion('odin-cli-dev'), isNull);
        expect(parseAppVersion(null), isNull);
        expect(parseAppVersion(''), isNull);
        expect(parseAppVersion('x'), isNull);
      },
    );

    test(
      'compares core versions numerically, trims whitespace, and ignores build metadata',
      () {
        expect(isVersionBelow('2.0.0', '2.0.1'), isTrue);
        expect(isVersionBelow('2.0.9', '2.0.10'), isTrue);
        expect(isVersionBelow('2.0.10', '2.0.9'), isFalse);
        expect(isVersionBelow(' 2.0.0 ', ' 2.0.1 '), isTrue);
        expect(isVersionBelow('1.9.9+99', '2.0.0'), isTrue);
        expect(isVersionBelow('2.0.1+9', '2.0.1'), isFalse);
        expect(isVersionBelow('2.0.1+1', '2.0.1+2'), isFalse);
        expect(isVersionBelow('2.10.0', '2.9.0'), isFalse);
      },
    );

    test('follows SemVer 2.0.0 prerelease precedence', () {
      expect(isVersionBelow('2.0.0-rc.1', '2.0.1'), isTrue);
      expect(isVersionBelow('2.0.1-rc.1', '2.0.1'), isTrue);
      expect(isVersionBelow('2.0.1', '2.0.1-rc.1'), isFalse);
      expect(isVersionBelow('2.0.1-rc.1+9', '2.0.1'), isTrue);
      expect(isVersionBelow('2.0.1-rc.1', '2.0.1-rc.1'), isFalse);
      expect(isVersionBelow('2.0.1-alpha.2', '2.0.1-alpha.10'), isTrue);
      expect(isVersionBelow('2.0.1-alpha.10', '2.0.1-alpha.2'), isFalse);
      expect(isVersionBelow('2.0.1-02', '2.0.1-10'), isTrue);
      expect(isVersionBelow('2.0.1-00', '2.0.1-0'), isFalse);
      expect(
        isVersionBelow(
          '2.0.1-999999999999999999999999999998',
          '2.0.1-999999999999999999999999999999',
        ),
        isTrue,
      );
      expect(isVersionBelow('2.0.1-1', '2.0.1-alpha'), isTrue);
      expect(isVersionBelow('2.0.1-alpha', '2.0.1-1'), isFalse);
      expect(isVersionBelow('2.0.1-alpha', '2.0.1-alpha.1'), isTrue);
      expect(isVersionBelow('2.0.1-alpha.1', '2.0.1-alpha'), isFalse);
      expect(isVersionBelow('2.0.1-alpha', '2.0.1-beta'), isTrue);
      expect(isVersionBelow('2.0.1-beta', '2.0.1-alpha'), isFalse);
      expect(isVersionBelow('2.0.2-beta.1', '2.0.1'), isFalse);
    });

    test(
      'returns false for placeholders, huge integers, CLI strings, and garbage',
      () {
        expect(isVersionBelow('0.0.0', '2.0.1'), isFalse);
        expect(isVersionBelow('2.0.1', '0.0.0'), isFalse);
        expect(
          isVersionBelow('999999999999999999999999999999.0.0', '2.0.1'),
          isFalse,
        );
        expect(
          isVersionBelow('2.0.1', '999999999999999999999999999999.0.0'),
          isFalse,
        );
        expect(isVersionBelow('odin-cli/0.1.0', '2.0.1'), isFalse);
        expect(isVersionBelow('odin-cli-dev', '2.0.1'), isFalse);
        expect(isVersionBelow(null, '2.0.1'), isFalse);
        expect(isVersionBelow('1.0.0', null), isFalse);
        expect(isVersionBelow('1.0.0', 'x'), isFalse);
      },
    );
  });
}

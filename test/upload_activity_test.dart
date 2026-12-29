import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/odin_storage_impl.dart';
import 'package:odin/services/transfer_tracker.dart';
import 'package:odin/services/upload_activity.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.odin.odin/upload_activity');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<(String, Map<Object?, Object?>)> calls;

  setUp(() {
    calls = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add((call.method, call.arguments as Map<Object?, Object?>));
      return null;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  void setUpStorage() {
    SharedPreferences.setMockInitialValues({});
    locator.registerSingleton<EnvironmentService>(
      EnvironmentService()..setEnvironmentForTesting(
        core.OdinEnvironment(
          apiUrl: 'https://odin.prismwalls.com/',
          apiVersion: 'v3',
          successfulStatusCode: 200,
        ),
      ),
    );
    locator.registerSingleton<core.OdinStorage>(OdinStorageImpl());
    addTearDown(locator.reset);
  }

  void run(
    String name,
    Future<void> Function(WidgetTester time, TransferTracker tracker) body,
  ) => testWidgets(name, (time) async {
    // `pump` moves both the timers and this clock.
    final tracker = TransferTracker(
      null,
      activity: UploadActivity(clock: time.binding.clock.now),
    );
    await body(time, tracker);
    tracker.dispose();
  });

  run('one upload: getting ready, sending, finishing, done', (
    time,
    tracker,
  ) async {
    final t = tracker.begin(upload: true, name: 'Goa beach.mov');
    await time.pump();
    expect(calls.single.$1, 'show');
    expect(calls.single.$2['phase'], 'preparing');
    expect(calls.single.$2['kind'], 'film');

    tracker.progress(t, 20, 100);
    await time.pumpFor(const Duration(seconds: 1));
    tracker.progress(t, 40, 100);
    await time.pumpFor(const Duration(seconds: 1));
    expect(calls.last.$2['phase'], 'sending');
    expect(calls.last.$2['done'], 40);
    expect(calls.last.$2['left'], isNotNull);

    tracker.progress(t, 100, 100);
    await time.pumpFor(const Duration(seconds: 1));
    expect(calls.last.$2['phase'], 'finishing');

    tracker.end(t, outcome: TransferOutcome.done);
    await time.pump();
    expect(calls.last.$1, 'end');
    expect(calls.last.$2['phase'], 'done');
    expect(calls.last.$2['name'], 'Goa beach.mov');
    final count = calls.length;
    await time.pumpFor(const Duration(minutes: 1));
    expect(calls.length, count);
  });

  run('no progress shows as waiting, and the card keeps its heartbeat', (
    time,
    tracker,
  ) async {
    final t = tracker.begin(upload: true, name: 'a.zip');
    tracker.progress(t, 10, 100);
    await time.pumpFor(const Duration(seconds: 12));
    expect(calls.last.$2['phase'], 'waiting');
    final count = calls.length;
    await time.pumpFor(const Duration(seconds: 60));
    expect(calls.length, count + 3);
    tracker.progress(t, 11, 100);
    await time.pumpFor(const Duration(seconds: 1));
    expect(calls.last.$2['phase'], 'sending');
  });

  run('a batch keeps one card and ends with the last real outcome', (
    time,
    tracker,
  ) async {
    final batch = tracker.begin(upload: true);
    final a = tracker.begin(upload: true, name: 'a.pdf');
    tracker.progress(a, 50, 100);
    await time.pumpFor(const Duration(seconds: 1));
    expect(calls.last.$2['name'], 'a.pdf');
    tracker.end(a, outcome: TransferOutcome.done);
    await time.pump();
    expect(calls.where((c) => c.$1 == 'end'), isEmpty);
    tracker.end(batch);
    await time.pump();
    expect(calls.last.$1, 'end');
    expect(calls.last.$2['phase'], 'done');
  });

  run('the handle around a batch is not an upload', (time, tracker) async {
    final batch = tracker.begin(upload: true);
    final a = tracker.begin(upload: true, name: 'a.pdf');
    await time.pump();
    expect(calls.map((c) => c.$2['name']), ['a.pdf']);
    tracker.progress(a, 40, 100);
    await time.pumpFor(const Duration(seconds: 1));
    tracker.end(a, outcome: TransferOutcome.paused);
    tracker.end(batch);
    await time.pump();
    final (method, card) = calls.last;
    expect(
      (method, card['phase'], card['name'], card['done'], card['total']),
      ('end', 'paused', 'a.pdf', 40, 100),
    );
  });

  run('a long time getting ready is not a stall', (time, tracker) async {
    final t = tracker.begin(upload: true, name: 'a.zip');
    await time.pumpFor(const Duration(seconds: 15));
    expect(calls.last.$2['phase'], 'preparing');
    tracker.progress(t, 0, 100);
    await time.pumpFor(const Duration(seconds: 1));
    expect(calls.last.$2['phase'], 'sending');
  });

  run('the bytes a resumed upload already had are not speed', (
    time,
    tracker,
  ) async {
    final batch = tracker.begin(upload: true);
    final a = tracker.begin(upload: true, name: 'a.zip');
    for (var i = 1; i <= 3; i++) {
      tracker.progress(a, i, 100);
      await time.pumpFor(const Duration(seconds: 1));
    }
    tracker.end(a, outcome: TransferOutcome.paused);
    final b = tracker.begin(upload: true, name: 'b.zip');
    tracker.progress(b, 500, 1000);
    await time.pumpFor(const Duration(seconds: 1));
    expect(calls.last.$2['left'], isNull);
    tracker.progress(b, 501, 1000);
    await time.pumpFor(const Duration(seconds: 1));
    expect(calls.last.$2['left'], 'about 9 min left');
    tracker.end(b);
    tracker.end(batch);
  });

  test('the Android notification of several files is unchanged', () async {
    final host = _Host();
    final notifier = OdinNotifier(
      transferHost: host,
      keepScreenOn: (_) async {},
    );
    addTearDown(notifier.dispose);
    await notifier.upload([File('/nonexistent/a'), File('/nonexistent/b')]);
    expect(host.started, ['Sending · 0%']);
  });

  run('downloads never show it', (time, tracker) async {
    final d = tracker.begin(upload: false, name: 'a.zip');
    tracker.progress(d, 1, 2);
    await time.pumpFor(const Duration(seconds: 5));
    tracker.end(d, outcome: TransferOutcome.done);
    await time.pump();
    expect(calls, isEmpty);
  });

  run('iOS says when it will keep Odin running, until the upload ends', (
    time,
    tracker,
  ) async {
    final activity = tracker.activity!;
    var changes = 0;
    activity.onChanged = () => changes++;
    void says(bool on) => messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(MethodCall('keepsSending', on)),
      null,
    );
    final t = tracker.begin(upload: true);
    says(true);
    await time.pump();
    expect((activity.keepsSending, changes), (true, 1));
    tracker.end(t, outcome: TransferOutcome.done);
    expect(activity.keepsSending, false);
    says(true); // Late: nothing is uploading any more.
    await time.pump();
    expect(activity.keepsSending, false);
  });

  run(
    'ending before the next tick sends the latest progress, not stale bytes',
    (time, tracker) async {
      final t = tracker.begin(upload: true, name: 'clip.mov');
      await time.pump();
      expect(calls.length, 1);
      tracker.progress(t, 80, 100);
      tracker.end(t, outcome: TransferOutcome.paused);
      await time.pump();
      expect(calls.length, 2, reason: 'no extra show before end');
      final (method, card) = calls.last;
      expect(
        (method, card['phase'], card['done'], card['total'], card['left']),
        ('end', 'paused', 80, 100, null),
      );
    },
  );

  run(
    'ending the last upload in a batch before the next tick keeps its latest progress',
    (time, tracker) async {
      final batch = tracker.begin(upload: true);
      final a = tracker.begin(upload: true, name: 'clip.mov');
      await time.pump();
      tracker.progress(a, 80, 100);
      tracker.end(a, outcome: TransferOutcome.paused);
      tracker.end(batch);
      await time.pump();
      final (method, card) = calls.last;
      expect(
        (method, card['phase'], card['done'], card['total'], card['left']),
        ('end', 'paused', 80, 100, null),
      );
    },
  );

  run('a batch with no real upload sends no spurious end', (
    time,
    tracker,
  ) async {
    final batch = tracker.begin(upload: true);
    await time.pump();
    tracker.end(batch);
    await time.pump();
    expect(calls, isEmpty);
  });

  run('same-size sequential uploads in a batch reset speed and stall time', (
    time,
    tracker,
  ) async {
    final batch = tracker.begin(upload: true);
    final a = tracker.begin(upload: true, name: 'a.zip');
    tracker.progress(a, 100, 1000);
    await time.pumpFor(const Duration(seconds: 1));
    tracker.progress(a, 200, 1000);
    await time.pumpFor(const Duration(seconds: 12));
    expect(calls.last.$2['phase'], 'waiting');
    tracker.end(a, outcome: TransferOutcome.paused);

    final b = tracker.begin(upload: true, name: 'b.zip');
    // Same total (1000) and same done (200) as `a`: must not inherit `a`'s
    // stall time or speed.
    tracker.progress(b, 200, 1000);
    await time.pumpFor(const Duration(seconds: 1));
    expect(calls.last.$2['phase'], 'sending');
    expect(calls.last.$2['left'], isNull);

    tracker.progress(b, 201, 1000);
    await time.pumpFor(const Duration(seconds: 1));
    expect(calls.last.$2['left'], 'about 14 min left');
    tracker.end(b);
    tracker.end(batch);
  });

  run('dispose prevents unwinding uploads from restarting the timer', (
    time,
    tracker,
  ) async {
    final activity = tracker.activity!;
    var changes = 0;
    activity.onChanged = () => changes++;
    final a = tracker.begin(upload: true, name: 'a.pdf');
    final b = tracker.begin(upload: true, name: 'b.pdf');
    await time.pump();
    final before = calls.length;

    tracker.dispose();
    tracker.end(a, outcome: TransferOutcome.paused);
    await time.pumpFor(const Duration(seconds: 5));
    expect(calls.length, before);

    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(const MethodCall('keepsSending', true)),
      null,
    );
    expect((activity.keepsSending, changes), (false, 0));
    tracker.end(b, outcome: TransferOutcome.paused);
  });

  testWidgets(
    'resumePendingUploads keeps one card across a second pass and shows nameless jobs',
    (time) async {
      setUpStorage();

      final first = Completer<void>();
      final releaseFirst = Completer<void>();
      var runs = 0;
      final notifier = OdinNotifier(
        repositoryFactory: (_) => _FakeRepo((job) async {
          runs++;
          if (runs == 1) {
            first.complete();
            await releaseFirst.future;
            return const core.Failure(
              core.OdinFailure(core.OdinFailureReason.unknown),
            );
          }
          return core.Success(
            core.UploadResult(
              code: core.ShareCode(job.id!, job.secret),
              ownerSecret: 'owner',
              expiresAt: DateTime.now().add(const Duration(hours: 24)),
            ),
          );
        }),
        uploadActivity: UploadActivity(clock: time.binding.clock.now),
        keepScreenOn: (_) async {},
        appVersion: () => '9.9.9',
      );
      addTearDown(notifier.dispose);

      // Pending upload has no fileSummary (legacy item).
      await locator<core.OdinStorage>().savePendingUploads([
        _pending('K7QM3XPA'),
      ]);
      await notifier.refreshPendingUploads();

      final pass = notifier.resumePendingUploads();
      await first.future;
      await time.pump();
      // Even with fileSummary == null, iOS shows the card immediately.
      expect(
        calls.any((c) => c.$1 == 'show' && c.$2['name'] == 'Your files'),
        isTrue,
      );

      // A connectivity event asks for a second pass while pass 1 is running.
      final secondPass = notifier.resumePendingUploads();
      releaseFirst.complete();
      await Future.wait([pass, secondPass]);
      await time.pump();

      expect(runs, 2);
      expect(calls.where((c) => c.$1 == 'end').length, 1);
      expect(calls.last.$2['phase'], 'done');
    },
  );

  for (final timeout in [false, true]) {
    testWidgets(
      timeout
          ? 'Android: a pass after the service timed out starts it again'
          : 'Android: the service stays up between two passes',
      (time) async {
        setUpStorage();
        final host = _EventHost();
        final first = Completer<void>();
        final releaseFirst = Completer<void>();
        var runs = 0;
        final notifier = OdinNotifier(
          transferHost: host,
          repositoryFactory: (_) => _FakeRepo((job) async {
            if (++runs == 1) {
              first.complete();
              await releaseFirst.future;
            }
            return const core.Failure(
              core.OdinFailure(core.OdinFailureReason.unknown),
            );
          }),
          keepScreenOn: (_) async {},
          appVersion: () => '9.9.9',
        );
        addTearDown(notifier.dispose);
        await locator<core.OdinStorage>().savePendingUploads([
          _pending('K7QM3XPA'),
        ]);
        await notifier.refreshPendingUploads();

        final pass = notifier.resumePendingUploads();
        await first.future;
        if (timeout) host.listener!('timeout');
        final second = notifier.resumePendingUploads(); // Odin was opened.
        releaseFirst.complete();
        await Future.wait([pass, second]);

        expect(runs, 2);
        expect(
          host.calls,
          timeout ? ['start', 'start', 'stop'] : ['start', 'stop'],
        );
        expect(notifier.transfers.activeCount, 0);
      },
    );
  }
}

core.PendingUpload _pending(String id) => core.PendingUpload(
  id: id,
  code: core.ShareCode(id, '7XK2QF9MPR4TW8ZDH3NV'),
  ownerSecret: 'owner',
  expiresAt: DateTime.now().add(const Duration(hours: 12)),
  createdAt: DateTime.now(),
  job: core.UploadJob(
    sourcePath: '/nonexistent/$id.txt',
    isTempZip: false,
    sourceSize: 128,
    sourceMtimeMs: 1700000000000,
    secret: '7XK2QF9MPR4TW8ZDH3NV',
    salt: List<int>.filled(16, 7),
    expiryDays: 1,
    ctSize: 160,
    partCount: 1,
    manifest: const {'name': 'a.txt', 'size': 128},
    id: id,
    ownerSecret: 'owner',
    uploadToken: 'tok',
  ),
);

class _EventHost implements TransferHostEvents {
  final calls = <String>[];
  void Function(String event)? listener;
  @override
  set onEvent(void Function(String event)? l) => listener = l;
  @override
  Future<void> start(String text, {required bool upload}) async =>
      calls.add('start');
  @override
  Future<void> update(String text, {required bool upload}) async {}
  @override
  Future<void> stop() async => calls.add('stop');
  @override
  Future<void> finished(
    String text, {
    required bool upload,
    required bool canCopy,
  }) async {}
}

class _FakeRepo implements core.OdinRepository {
  _FakeRepo(this._run);
  final Future<core.Result<core.UploadResult, core.OdinFailure>> Function(
    core.UploadJob job,
  )
  _run;

  @override
  Future<core.Result<core.UploadJob, core.OdinFailure>> prepareUpload(
    List<String> inputPaths, {
    CancelToken? cancelToken,
    int expiryDays = 1,
    Directory? tempDirectory,
  }) => throw UnimplementedError();

  @override
  Future<core.Result<core.UploadResult, core.OdinFailure>> runUpload(
    core.UploadJob job, {
    core.OdinProgress? onProgress,
    CancelToken? cancelToken,
    FutureOr<void> Function(core.UploadJob job)? onJobUpdate,
    String? customerId,
  }) => _run(job);

  @override
  Future<core.Result<void, core.OdinFailure>> abortUpload(
    core.UploadJob job, {
    CancelToken? cancelToken,
  }) async => const core.Success(null);

  @override
  Future<core.Result<core.FileInfo, core.OdinFailure>> fetchInfo(
    core.ShareCode code, {
    CancelToken? cancelToken,
  }) => throw UnimplementedError();

  @override
  Future<core.Result<core.DownloadResult, core.OdinFailure>> download(
    core.ShareCode code,
    String saveDir, {
    core.OdinProgress? onProgress,
    CancelToken? cancelToken,
    bool autoExtract = true,
  }) => throw UnimplementedError();

  @override
  Future<core.Result<void, core.OdinFailure>> delete(
    String id,
    String ownerSecret, {
    DateTime? createdAt,
    CancelToken? cancelToken,
  }) async => const core.Success(null);

  @override
  Future<core.Result<void, core.OdinFailure>> reportFile({
    required String id,
    required core.ReportReason reason,
    String? details,
    String? contact,
    String? link,
    CancelToken? cancelToken,
  }) async => const core.Success(null);

  @override
  Future<core.Result<core.RemoteConfig, core.OdinFailure>> getConfig({
    Duration timeout = const Duration(seconds: 5),
    CancelToken? cancelToken,
  }) async => const core.Success(core.RemoteConfig());

  @override
  Future<core.Result<core.LinkActivity?, core.OdinFailure>> linkActivity(
    String id,
    String ownerSecret, {
    CancelToken? cancelToken,
  }) async => const core.Success(null);

  @override
  void close() {}
}

class _Host implements TransferHost {
  final started = <String>[];
  @override
  Future<void> start(String text, {required bool upload}) async =>
      started.add(text);
  @override
  Future<void> update(String text, {required bool upload}) async {}
  @override
  Future<void> stop() async {}
}

extension on WidgetTester {
  /// One second at a time, as the card's timer runs.
  Future<void> pumpFor(Duration time) async {
    for (var s = 0; s < time.inSeconds; s++) {
      await pump(const Duration(seconds: 1));
    }
  }
}

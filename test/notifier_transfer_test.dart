import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fake_async/fake_async.dart';
import 'package:odin/pages/pro/paywall_sheet.dart' show knownUploadBytes;
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/odin_storage_impl.dart';
import 'package:odin/services/share_intake.dart';
import 'package:odin/services/transfer_tracker.dart';
import 'package:odin/services/upload_activity.dart';
import 'package:odin/utilities/networking.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:shared_preferences/shared_preferences.dart';

const _id = 'K7QM3XPA';
const _secret = '7XK2QF9MPR4TW8ZDH3NV';
const _link = 'https://odin.prismwalls.com/d/$_id#$_secret';
const _otherLink =
    'https://odin.prismwalls.com/d/M8RN4YQB#8YM3RG0NQS5VX9AEJ4PW';

typedef _Run =
    Future<core.Result<core.UploadResult, core.OdinFailure>> Function(
      core.UploadJob job,
      CancelToken? cancel,
      FutureOr<void> Function(core.UploadJob job)? onJobUpdate,
    );

core.UploadJob _job({String? id}) => core.UploadJob(
  sourcePath: '/nonexistent/a.txt',
  isTempZip: false,
  sourceSize: 128,
  sourceMtimeMs: 1700000000000,
  secret: _secret,
  salt: List<int>.filled(16, 7),
  expiryDays: 1,
  ctSize: 160,
  partCount: 1,
  manifest: {
    'name': 'a.txt',
    'size': 128,
    'zipped': false,
    'fileCount': 1,
    'files': [
      {'path': 'a.txt', 'size': 128},
    ],
  },
  fileSummary: 'a.txt',
  id: id,
  ownerSecret: id == null ? null : 'owner',
  uploadToken: id == null ? null : 'tok',
);

core.PendingUpload _pending({DateTime? expiresAt}) => core.PendingUpload(
  id: _id,
  code: core.ShareCode(_id, _secret),
  ownerSecret: 'owner',
  expiresAt: expiresAt ?? DateTime.now().add(const Duration(hours: 12)),
  createdAt: DateTime.now(),
  fileSummary: 'a.txt',
  job: _job(id: _id),
);

final _info = core.FileInfo(
  name: 'photo.jpg',
  size: 2048,
  zipped: false,
  fileCount: 1,
  files: const [core.FileEntry(path: 'photo.jpg', size: 2048)],
  ctSize: 2080,
  expiresAt: DateTime.utc(2026, 12, 20),
);

core.UploadResult _done(core.UploadJob job) => core.UploadResult(
  code: core.ShareCode(job.id!, job.secret),
  ownerSecret: 'owner',
  expiresAt: DateTime.now().add(const Duration(hours: 24)),
);

/// Init: gives the job its id and saves it, like the real repository.
Future<void> _init(
  core.UploadJob job,
  FutureOr<void> Function(core.UploadJob job)? onJobUpdate,
) async {
  job
    ..id ??= _id
    ..ownerSecret ??= 'owner'
    ..uploadToken ??= 'tok';
  await onJobUpdate?.call(job);
}

class _FlakyStorage implements core.OdinStorage {
  _FlakyStorage(this._load);

  final List<core.PendingUpload> Function() _load;

  @override
  Future<void> init() async {}

  @override
  Future<List<core.PendingUpload>> loadPendingUploads() async => _load();

  @override
  Future<void> savePendingUploads(List<core.PendingUpload> list) async {}
}

class _Repo implements core.OdinRepository {
  _Repo(this.calls, {this.run, this.download_, this.delete_});

  final List<String> calls;
  final _Run? run;
  final Future<core.Result<core.DownloadResult, core.OdinFailure>> Function(
    String saveDir,
    CancelToken? cancel,
  )?
  download_;
  final Future<core.Result<void, core.OdinFailure>> Function(String id)?
  delete_;

  @override
  Future<core.Result<core.UploadJob, core.OdinFailure>> prepareUpload(
    List<String> inputPaths, {
    CancelToken? cancelToken,
    int expiryDays = 1,
    Directory? tempDirectory,
  }) async {
    calls.add('prepare');
    return core.Success(_job());
  }

  @override
  Future<core.Result<core.UploadResult, core.OdinFailure>> runUpload(
    core.UploadJob job, {
    core.OdinProgress? onProgress,
    CancelToken? cancelToken,
    FutureOr<void> Function(core.UploadJob job)? onJobUpdate,
    String? customerId,
  }) async {
    calls.add('run:${job.id}');
    if (run != null) return run!(job, cancelToken, onJobUpdate);
    await _init(job, onJobUpdate);
    return core.Success(_done(job));
  }

  @override
  Future<core.Result<void, core.OdinFailure>> abortUpload(
    core.UploadJob job, {
    CancelToken? cancelToken,
  }) async => const core.Success(null);

  @override
  Future<core.Result<core.FileInfo, core.OdinFailure>> fetchInfo(
    core.ShareCode code, {
    CancelToken? cancelToken,
  }) async => core.Success(_info);

  @override
  Future<core.Result<core.DownloadResult, core.OdinFailure>> download(
    core.ShareCode code,
    String saveDir, {
    core.OdinProgress? onProgress,
    CancelToken? cancelToken,
    bool autoExtract = true,
  }) async {
    calls.add('download');
    return download_!(saveDir, cancelToken);
  }

  @override
  Future<core.Result<void, core.OdinFailure>> delete(
    String id,
    String ownerSecret, {
    DateTime? createdAt,
    CancelToken? cancelToken,
  }) async =>
      delete_?.call(id) ?? const core.Success<void, core.OdinFailure>(null);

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

typedef _Server = (int, Map<String, Object?>) Function(RequestOptions options);

class _Adapter implements HttpClientAdapter {
  _Adapter(this.server);
  final _Server server;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final (status, body) = server(options);
    return ResponseBody.fromString(jsonEncode(body), status);
  }

  @override
  void close({bool force = false}) {}
}

/// Reports a whole body sent, then refuses it with [retryAfter]; accepts
/// attempt number [acceptAt].
class _BusyRepo extends _Repo {
  _BusyRepo(super.calls, {required this.retryAfter, this.acceptAt = 0});

  final Duration retryAfter;
  final int acceptAt;
  int attempts = 0;

  @override
  Future<core.Result<core.UploadResult, core.OdinFailure>> runUpload(
    core.UploadJob job, {
    core.OdinProgress? onProgress,
    CancelToken? cancelToken,
    FutureOr<void> Function(core.UploadJob job)? onJobUpdate,
    String? customerId,
  }) async {
    onProgress?.call(job.ctSize, job.ctSize);
    if (++attempts != acceptAt) {
      return core.Failure(
        core.OdinFailure(
          core.OdinFailureReason.rateLimited,
          statusCode: 429,
          retryAfter: retryAfter,
        ),
      );
    }
    await _init(job, onJobUpdate);
    return core.Success(_done(job));
  }
}

class _Host implements TransferHost {
  @override
  Future<void> start(String text, {required bool upload}) async {}
  @override
  Future<void> update(String text, {required bool upload}) async {}
  @override
  Future<void> stop() async {}
}

class _EventsHost extends _Host implements TransferHostEvents {
  final finishedTexts = <String>[];
  void Function(String event)? listener;

  @override
  set onEvent(void Function(String event)? l) => listener = l;

  @override
  Future<void> finished(
    String text, {
    required bool upload,
    required bool canCopy,
  }) async => finishedTexts.add(text);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<String> calls;
  late List<bool> screen;
  late Directory tmp;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls = [];
    screen = [];
    tmp = Directory.systemTemp.createTempSync('odin_notifier_');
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
  });

  tearDown(() async {
    await locator.reset();
    tmp.deleteSync(recursive: true);
  });

  OdinNotifier make({
    _Run? run,
    Future<core.Result<core.DownloadResult, core.OdinFailure>> Function(
      String saveDir,
      CancelToken? cancel,
    )?
    download,
    Future<int?> Function(String dir)? freeSpace,
    Future<String?> Function(String path)? publish,
    TransferHost? host,
    UploadActivity? activity,
    Duration retryWait = Duration.zero,
  }) {
    final n = OdinNotifier(
      repositoryFactory: (_) => _Repo(calls, run: run, download_: download),
      saveDirProvider: () async => tmp.path,
      transferHost: host ?? _Host(),
      uploadActivity: activity,
      backgroundRetryWait: retryWait,
      publishDownload: publish,
      cachedCopyRoots: const [],
      appVersion: () => '9.9.9',
      keepScreenOn: (on) async => screen.add(on),
      freeSpace: freeSpace ?? (_) async => null,
    );
    addTearDown(n.dispose);
    return n;
  }

  File file() => File('${tmp.path}/a.txt')..writeAsStringSync('hello');

  group('network lost in the background on iOS', () {
    const lost = core.Failure<core.UploadResult, core.OdinFailure>(
      core.OdinFailure(core.OdinFailureReason.unknown),
    );
    late UploadActivity activity;

    void goTo(AppLifecycleState state) => TestWidgetsFlutterBinding.instance
        .handleAppLifecycleStateChanged(state);

    setUp(() {
      activity = UploadActivity();
      goTo(AppLifecycleState.paused);
    });
    tearDown(() => goTo(AppLifecycleState.resumed));

    /// Fails [failures] times with [failure], then finishes.
    _Run flaky(
      int failures, {
      core.Result<core.UploadResult, core.OdinFailure> failure = lost,
      bool granted = true,
    }) {
      var left = failures;
      return (job, cancel, onJobUpdate) async {
        activity.keepsSending = granted;
        await _init(job, onJobUpdate);
        return left-- > 0 ? failure : core.Success(_done(job));
      };
    }

    int runs() => calls.where((c) => c.startsWith('run:')).length;

    test('keeps trying the same upload until it is done', () async {
      final n = make(run: flaky(3), activity: activity);
      await n.upload([file()]);
      expect(calls, [
        'prepare',
        'run:null',
        for (var i = 0; i < 3; i++) 'run:$_id',
      ]);
      expect(n.apiStatus, ApiStatus.success);
      expect(n.pendingItems.single.job, isNull, reason: 'finished');
    });

    test('a resumed upload keeps trying too', () async {
      await locator<core.OdinStorage>().savePendingUploads([_pending()]);
      final n = make(run: flaky(2), activity: activity);
      await n.refreshPendingUploads();
      expect(await n.resumeUpload(n.pendingItems.single), isNull);
      expect(runs(), 3);
    });

    test('stops when iOS has not agreed, or Odin is open', () async {
      final refused = make(run: flaky(3, granted: false), activity: activity);
      await refused.upload([file()]);
      expect((runs(), refused.apiStatus), (1, ApiStatus.failed));

      calls.clear();
      goTo(AppLifecycleState.resumed);
      final open = make(run: flaky(3), activity: activity);
      await open.upload([file()]);
      expect((runs(), open.apiStatus), (1, ApiStatus.failed));
    });

    test('never repeats what the server refused', () async {
      const refused = core.Failure<core.UploadResult, core.OdinFailure>(
        core.OdinFailure(core.OdinFailureReason.unknown, statusCode: 409),
      );
      final n = make(
        run: flaky(3, failure: refused),
        activity: activity,
      );
      await n.upload([file()]);
      expect(runs(), 1);
    });

    test('Cancel does not wait for the next try', () async {
      final failed = Completer<void>();
      final n = make(
        retryWait: const Duration(minutes: 5),
        activity: activity,
        run: (job, cancel, onJobUpdate) async {
          activity.keepsSending = true;
          if (cancel!.isCancelled) {
            return const core.Failure(
              core.OdinFailure(core.OdinFailureReason.cancelled),
            );
          }
          await _init(job, onJobUpdate);
          failed.complete();
          return lost;
        },
      );
      final upload = n.upload([file()]);
      await failed.future;
      await pumpEventQueue();
      expect(n.hasForegroundTransfer, isTrue, reason: 'waiting to try again');
      await n.cancelUpload().timeout(const Duration(seconds: 5));
      await upload;
      expect(runs(), 2);
      expect(n.pendingItems, isEmpty);
    });

    test('opening Odin ends the wait, with one run of the upload', () async {
      final n = make(
        activity: activity,
        run: flaky(
          1,
          failure: const core.Failure(
            core.OdinFailure(
              core.OdinFailureReason.unknown,
              statusCode: 503,
              retryAfter: Duration(hours: 1),
            ),
          ),
        ),
      )..autoResume(const Stream.empty());
      final upload = n.upload([file()]);
      await pumpEventQueue();
      expect(n.hasForegroundTransfer, isTrue, reason: 'waiting to try again');
      goTo(AppLifecycleState.hidden);
      goTo(AppLifecycleState.inactive);
      goTo(AppLifecycleState.resumed);
      await upload.timeout(const Duration(seconds: 5));
      await pumpEventQueue();
      expect((runs(), n.apiStatus), (2, ApiStatus.success));
    });

    test('dispose stops an upload the user left that has no id yet', () async {
      final cancelled = <bool>[];
      final again = Completer<void>();
      final n = OdinNotifier(
        repositoryFactory: (_) => _Repo(
          calls,
          run: (job, cancel, onJobUpdate) async {
            activity.keepsSending = true;
            cancelled.add(cancel!.isCancelled);
            if (cancelled.length == 2) again.complete();
            return lost;
          },
        ),
        transferHost: _Host(),
        uploadActivity: activity,
        backgroundRetryWait: const Duration(minutes: 5),
        cachedCopyRoots: const [],
        appVersion: () => '9.9.9',
        keepScreenOn: (_) async {},
      );
      unawaited(n.upload([file()]));
      await pumpEventQueue();
      n.leaveUpload();
      n.dispose();
      await again.future.timeout(const Duration(seconds: 5));
      expect(cancelled, [false, true]);
    });

    test(
      'rate-limited upload waits, counts down, and retries until accepted',
      () {
        fakeAsync((async) {
          final start = DateTime(2026, 12, 29, 12, 0, 0);
          var attempts = 0;
          final n = OdinNotifier(
            repositoryFactory: (_) => _Repo(
              calls,
              run: (job, cancel, onJobUpdate) async {
                attempts++;
                await _init(job, onJobUpdate);
                if (attempts <= 2) {
                  return const core.Failure(
                    core.OdinFailure(
                      core.OdinFailureReason.rateLimited,
                      statusCode: 429,
                      retryAfter: Duration(seconds: 3),
                    ),
                  );
                }
                return core.Success(_done(job));
              },
            ),
            saveDirProvider: () async => tmp.path,
            transferHost: _Host(),
            cachedCopyRoots: const [],
            appVersion: () => '9.9.9',
            keepScreenOn: (_) async {},
            clock: () => start.add(async.elapsed),
          );
          addTearDown(n.dispose);

          final seen = <Duration?>[];
          n.addListener(() => seen.add(n.uploadTurnIn));

          var done = false;
          final files = [file()];
          knownUploadBytes[files] = 5;
          unawaited(n.upload(files).then((_) => done = true));
          async.flushMicrotasks();

          expect(attempts, 1);
          expect(n.uploadTurnIn, const Duration(seconds: 3));
          expect(done, isFalse);

          async.elapse(const Duration(seconds: 1));
          expect(n.uploadTurnIn, const Duration(seconds: 2));

          async.elapse(const Duration(seconds: 1));
          expect(n.uploadTurnIn, const Duration(seconds: 1));

          async.elapse(const Duration(seconds: 1));
          expect(attempts, 2);
          expect(n.uploadTurnIn, const Duration(seconds: 3));

          async.elapse(const Duration(seconds: 3));
          expect(attempts, 3);
          expect(done, isTrue);
          expect(n.uploadTurnIn, isNull);
          expect(n.apiStatus, ApiStatus.success);
          expect(seen.contains(const Duration(seconds: 2)), isTrue);
          expect(seen.contains(const Duration(seconds: 1)), isTrue);
        });
      },
    );

    test(
      'cancelling during rate-limit wait ends at once and sends nothing more',
      () {
        fakeAsync((async) {
          final start = DateTime(2026, 12, 29, 12, 0, 0);
          var attempts = 0;
          final n = OdinNotifier(
            repositoryFactory: (_) => _Repo(
              calls,
              run: (job, cancel, onJobUpdate) async {
                attempts++;
                await _init(job, onJobUpdate);
                return const core.Failure(
                  core.OdinFailure(
                    core.OdinFailureReason.rateLimited,
                    statusCode: 429,
                    retryAfter: Duration(seconds: 30),
                  ),
                );
              },
            ),
            saveDirProvider: () async => tmp.path,
            transferHost: _Host(),
            cachedCopyRoots: const [],
            appVersion: () => '9.9.9',
            keepScreenOn: (_) async {},
            clock: () => start.add(async.elapsed),
          );
          addTearDown(n.dispose);

          var uploadDone = false;
          final files = [file()];
          knownUploadBytes[files] = 5;
          unawaited(n.upload(files).then((_) => uploadDone = true));
          async.flushMicrotasks();
          expect(attempts, 1);
          expect(n.uploadTurnIn, const Duration(seconds: 30));

          var cancelDone = false;
          unawaited(n.cancelUpload().then((_) => cancelDone = true));
          async.flushMicrotasks();
          expect(uploadDone, isTrue);
          expect(cancelDone, isTrue);
          expect(n.uploadTurnIn, isNull);

          async.elapse(const Duration(minutes: 2));
          expect(attempts, 1);
        });
      },
    );

    test(
      'leaving the page during rate-limit wait finishes in the background',
      () {
        fakeAsync((async) {
          final start = DateTime(2026, 12, 29, 12, 0, 0);
          var attempts = 0;
          final n = OdinNotifier(
            repositoryFactory: (_) => _Repo(
              calls,
              run: (job, cancel, onJobUpdate) async {
                attempts++;
                await _init(job, onJobUpdate);
                if (attempts == 1) {
                  return const core.Failure(
                    core.OdinFailure(
                      core.OdinFailureReason.rateLimited,
                      statusCode: 429,
                      retryAfter: Duration(seconds: 2),
                    ),
                  );
                }
                return core.Success(_done(job));
              },
            ),
            saveDirProvider: () async => tmp.path,
            transferHost: _Host(),
            cachedCopyRoots: const [],
            appVersion: () => '9.9.9',
            keepScreenOn: (_) async {},
            clock: () => start.add(async.elapsed),
          );
          addTearDown(n.dispose);

          var done = false;
          final files = [file()];
          knownUploadBytes[files] = 5;
          unawaited(n.upload(files).then((_) => done = true));
          async.flushMicrotasks();
          expect(n.uploadTurnIn, const Duration(seconds: 2));

          n.leaveUpload();
          expect(n.uploadTurnIn, isNull);
          expect(done, isFalse);

          async.elapse(const Duration(seconds: 1));
          expect(n.uploadTurnIn, isNull);

          async.elapse(const Duration(seconds: 1));
          expect(attempts, 2);
          expect(done, isTrue);
          expect(n.pendingItems.single.job, isNull);
        });
      },
    );

    /// An upload of one file against [repo], inside [async].
    OdinNotifier busyUpload(
      FakeAsync async,
      _BusyRepo repo, {
      TransferHost? host,
      Duration Function()? clockShift,
    }) {
      final start = DateTime(2026, 12, 29, 12);
      final n = OdinNotifier(
        repositoryFactory: (_) => repo,
        saveDirProvider: () async => tmp.path,
        transferHost: host ?? _Host(),
        cachedCopyRoots: const [],
        appVersion: () => '9.9.9',
        keepScreenOn: (_) async {},
        clock: () =>
            start.add(async.elapsed + (clockShift?.call() ?? Duration.zero)),
      );
      addTearDown(n.dispose);
      final files = [file()];
      knownUploadBytes[files] = 5;
      unawaited(n.upload(files));
      async.flushMicrotasks();
      return n;
    }

    test('a clock set back does not stretch the rate-limit wait', () {
      fakeAsync((async) {
        var shift = Duration.zero;
        final repo = _BusyRepo(
          calls,
          retryAfter: const Duration(seconds: 40),
          acceptAt: 2,
        );
        final n = busyUpload(async, repo, clockShift: () => shift);
        final seen = <Duration>[];
        n.addListener(() => seen.add(n.uploadTurnIn ?? Duration.zero));
        async.elapse(const Duration(seconds: 10));
        shift = const Duration(hours: -1);
        async.elapse(const Duration(seconds: 41));
        expect(seen.every((d) => d <= const Duration(seconds: 40)), isTrue);
        expect(repo.attempts, 2);
        expect(n.apiStatus, ApiStatus.success);
      });
    });

    test('a zero Retry-After still leaves a second between tries', () {
      fakeAsync((async) {
        final repo = _BusyRepo(calls, retryAfter: Duration.zero, acceptAt: 50);
        busyUpload(async, repo);
        expect(repo.attempts, 1);
        async.elapse(const Duration(seconds: 3));
        expect(repo.attempts, 4);
      });
    });

    test('a refused upload shows no progress while it waits', () {
      fakeAsync((async) {
        final repo = _BusyRepo(calls, retryAfter: const Duration(seconds: 40));
        final n = busyUpload(async, repo);
        expect(n.uploadTurnIn, const Duration(seconds: 40));
        expect((n.progress, n.progressPercentage, n.transferDone), (0, 0, 0));
        expect(n.uploadPhase, UploadPhase.uploading);
      });
    });

    test('Android ending the service during the wait does not promise a saved '
        'upload the server never got', () {
      fakeAsync((async) {
        final host = _EventsHost();
        final repo = _BusyRepo(calls, retryAfter: const Duration(seconds: 40));
        final n = busyUpload(async, repo, host: host);
        host.listener!('timeout');
        async.flushMicrotasks();
        expect(n.apiStatus, ApiStatus.failed);
        expect(n.uploadFailure?.reason, core.OdinFailureReason.cancelled);
        expect(n.uploadSaved, isFalse);
        expect(n.pendingItems, isEmpty);
        async.elapse(const Duration(minutes: 2));
        expect(repo.attempts, 1);
      });
    });

    test('dailyLimit never waits and fails at once', () {
      fakeAsync((async) {
        var attempts = 0;
        final n = OdinNotifier(
          repositoryFactory: (_) => _Repo(
            calls,
            run: (job, cancel, onJobUpdate) async {
              attempts++;
              return const core.Failure(
                core.OdinFailure(
                  core.OdinFailureReason.dailyLimit,
                  statusCode: 429,
                  retryAfter: Duration(hours: 12),
                ),
              );
            },
          ),
          saveDirProvider: () async => tmp.path,
          transferHost: _Host(),
          cachedCopyRoots: const [],
          appVersion: () => '9.9.9',
          keepScreenOn: (_) async {},
        );
        addTearDown(n.dispose);

        var done = false;
        final files = [file()];
        knownUploadBytes[files] = 5;
        unawaited(n.upload(files).then((_) => done = true));
        async.flushMicrotasks();

        expect(attempts, 1);
        expect(done, isTrue);
        expect(n.uploadTurnIn, isNull);
        expect(n.apiStatus, ApiStatus.failed);
        expect(n.uploadFailure?.reason, core.OdinFailureReason.dailyLimit);
      });
    });

    test('opening Odin does not end a rate-limit wait', () {
      fakeAsync((async) {
        final start = DateTime(2026, 12, 29, 12, 0, 0);
        var attempts = 0;
        final n = OdinNotifier(
          repositoryFactory: (_) => _Repo(
            calls,
            run: (job, cancel, onJobUpdate) async {
              attempts++;
              await _init(job, onJobUpdate);
              if (attempts == 1) {
                return const core.Failure(
                  core.OdinFailure(
                    core.OdinFailureReason.rateLimited,
                    statusCode: 429,
                    retryAfter: Duration(seconds: 5),
                  ),
                );
              }
              return core.Success(_done(job));
            },
          ),
          saveDirProvider: () async => tmp.path,
          transferHost: _Host(),
          uploadActivity: activity,
          cachedCopyRoots: const [],
          appVersion: () => '9.9.9',
          keepScreenOn: (_) async {},
          clock: () => start.add(async.elapsed),
        )..autoResume(const Stream.empty());
        addTearDown(n.dispose);

        var done = false;
        final files = [file()];
        knownUploadBytes[files] = 5;
        unawaited(n.upload(files).then((_) => done = true));
        async.flushMicrotasks();
        expect(attempts, 1);
        expect(n.uploadTurnIn, const Duration(seconds: 5));

        goTo(AppLifecycleState.hidden);
        goTo(AppLifecycleState.inactive);
        goTo(AppLifecycleState.resumed);
        async.flushMicrotasks();

        expect(attempts, 1);
        expect(done, isFalse);
        expect(n.uploadTurnIn, const Duration(seconds: 5));

        async.elapse(const Duration(seconds: 5));
        expect(attempts, 2);
        expect(done, isTrue);
      });
    });

    test(
      'uploading an unmeasured folder does not throw on file.length()',
      () async {
        final folder = Directory('${tmp.path}/Trip')..createSync();
        File('${folder.path}/a.txt').writeAsStringSync('hi');
        final n = make(
          run: (job, cancel, onJobUpdate) async {
            await _init(job, onJobUpdate);
            return core.Success(_done(job));
          },
        );
        await n.upload([File(folder.path)]);
        expect(n.apiStatus, ApiStatus.success);
        expect(n.selectedFilesSize, 0);
      },
    );

    core.OdinRepository realRepo(_Server server) => core.OdinRepositoryImpl(
      config: core.OdinClientConfig(
        environment: locator<EnvironmentService>().environment,
        appVersion: '9.9.9',
      ),
      dio: Dio(
        BaseOptions(
          baseUrl: 'https://odin.test/',
          validateStatus: (_) => true,
          responseType: ResponseType.plain,
        ),
      )..httpClientAdapter = _Adapter(server),
      sleep: (_) async {},
    );

    Future<core.UploadJob> prepared(core.OdinRepository repo) async =>
        (await repo.prepareUpload([file().path])
                as core.Success<core.UploadJob, core.OdinFailure>)
            .value;

    test(
      'a small file whose reply was lost finishes on the next run',
      () async {
        // Like the worker: a repeat counts only with the same owner secret.
        String? owner;
        var requests = 0;
        final repo = realRepo((options) {
          final meta =
              jsonDecode(
                    utf8.decode(
                      base64Url.decode(
                        base64Url.normalize(
                          options.headers['X-Odin-Meta'] as String,
                        ),
                      ),
                    ),
                  )
                  as Map<String, dynamic>;
          owner ??= meta['ownerSecret'] as String;
          // The first run gets no reply at all.
          if (++requests <= 3) throw const SocketException('lost');
          if (meta['ownerSecret'] != owner) return (409, {'error': 'id taken'});
          return (
            200,
            {
              'id': meta['id'],
              'ownerSecret': owner,
              'expiresAt': '2027-01-01T00:00:00.000Z',
            },
          );
        });
        final job = await prepared(repo);
        final first = await repo.runUpload(job);
        expect(
          core.isRetryableFailure(
            (first as core.Failure<core.UploadResult, core.OdinFailure>).value,
          ),
          isTrue,
        );
        expect(requests, 3);
        expect(
          await repo.runUpload(job),
          isA<core.Success<core.UploadResult, core.OdinFailure>>(),
        );
      },
    );

    test('a server with other part sizes is not asked again', () async {
      final repo = realRepo(
        (options) => options.path.endsWith('single')
            ? (404, const {})
            : (200, {'partSize': 1, 'partCount': 1}),
      );
      final result = await repo.runUpload(await prepared(repo));
      final failure =
          (result as core.Failure<core.UploadResult, core.OdinFailure>).value;
      expect(failure.message, contains('part layout'));
      expect(core.isRetryableFailure(failure), isFalse);
    });
  });

  group('leaveUpload', () {
    test('keeps the upload running under Your uploads', () async {
      final started = Completer<void>();
      final finish = Completer<void>();
      CancelToken? token;
      final n = make(
        run: (job, cancel, onJobUpdate) async {
          token = cancel;
          await _init(job, onJobUpdate);
          started.complete();
          await finish.future;
          return core.Success(_done(job));
        },
      );
      final upload = n.upload([file()]);
      await started.future;
      expect(screen, [true]);

      n.leaveUpload();

      expect(token!.isCancelled, isFalse);
      expect(n.hasForegroundTransfer, isFalse);
      expect(screen, [true, false]);
      expect(n.pendingItems.single.id, _id);
      expect(n.isUploading(n.pendingItems.single), isTrue);

      finish.complete();
      await upload;
      expect(n.pendingItems.single.job, isNull, reason: 'finished');
      expect(n.uploadResult, isNull, reason: 'the page no longer follows it');
    });

    test('a second upload leaves the first running', () async {
      final started = Completer<void>();
      final finish = Completer<void>();
      CancelToken? first;
      var runs = 0;
      final n = make(
        run: (job, cancel, onJobUpdate) async {
          if (runs++ > 0) return core.Success(_done(job..id = 'M8RN4YQB'));
          first = cancel;
          await _init(job, onJobUpdate);
          started.complete();
          await finish.future;
          return core.Success(_done(job));
        },
      );
      final one = n.upload([file()]);
      await started.future;
      await n.upload([file()]);
      expect(first!.isCancelled, isFalse);
      expect(n.uploadResult!.code.id, 'M8RN4YQB');
      finish.complete();
      await one;
    });
  });

  group('review fixes', () {
    /// Runs until cancelled the first time, then waits on [finish].
    _Run stopThenWait(Completer<void> started, Completer<void> finish) {
      var first = true;
      return (job, cancel, onJobUpdate) async {
        await _init(job, onJobUpdate);
        if (first) {
          first = false;
          started.complete();
          await cancel!.whenCancel;
          return const core.Failure(
            core.OdinFailure(core.OdinFailureReason.cancelled),
          );
        }
        await finish.future;
        return core.Success(_done(job));
      };
    }

    test('Cancel on the notification stops an upload the user left', () async {
      final host = _EventsHost();
      final started = Completer<void>();
      final n = make(host: host, run: stopThenWait(started, Completer<void>()));
      final upload = n.upload([file()]);
      await started.future;
      n.leaveUpload();

      host.listener!('cancel');

      await upload.timeout(const Duration(seconds: 2));
      expect(n.isUploading(n.pendingItems.single), isFalse);
      calls.clear();
      await n.resumePendingUploads();
      expect(calls, isEmpty, reason: 'stopped by the user: stays paused');
    });

    test('a download does not cancel the upload on screen', () async {
      final started = Completer<void>();
      final finish = Completer<void>();
      CancelToken? token;
      final n = make(
        run: (job, cancel, onJobUpdate) async {
          token = cancel;
          await _init(job, onJobUpdate);
          started.complete();
          await finish.future;
          return core.Success(_done(job));
        },
        download: (_, _) async => const core.Failure(
          core.OdinFailure(core.OdinFailureReason.unknown),
        ),
      );
      final upload = n.upload([file()]);
      await started.future;

      // A share link opened over the upload page.
      await n.lookUp(_link);
      await n.download();

      expect(token!.isCancelled, isFalse);
      expect(n.isUploading(n.pendingItems.single), isTrue);
      finish.complete();
      await upload;
      expect(n.pendingItems.single.job, isNull, reason: 'finished');
    });

    test('two taps on Try again run the upload once', () async {
      final started = Completer<void>();
      final finish = Completer<void>();
      final n = make(run: stopThenWait(started, finish));
      final upload = n.upload([file()]);
      await started.future;
      n.cancelCurrentRequest();
      await upload;
      calls.clear();

      final one = n.retryUpload();
      final two = n.retryUpload();
      await pumpEventQueue();

      expect(calls, ['run:$_id']);
      finish.complete();
      await Future.wait([one, two]);
      expect(n.apiStatus, ApiStatus.success);
    });

    test('Try again shows the link when a resume finished it', () async {
      var fail = true;
      final n = make(
        run: (job, cancel, onJobUpdate) async {
          await _init(job, onJobUpdate);
          if (fail) {
            fail = false;
            return const core.Failure(
              core.OdinFailure(core.OdinFailureReason.unknown),
            );
          }
          return core.Success(_done(job));
        },
      );
      await n.upload([file()]);
      expect(n.apiStatus, ApiStatus.failed);
      // The network came back and the automatic resume finished it.
      await n.resumePendingUploads();
      expect(n.pendingItems.single.job, isNull);
      calls.clear();

      await n.retryUpload();

      expect(calls, isEmpty, reason: 'not sent a second time');
      expect(n.apiStatus, ApiStatus.success);
      expect(n.uploadResult!.code.id, _id);
      expect(n.pendingItems, hasLength(1));
    });

    test('Cancel upload confirmed after it failed still deletes it', () async {
      final n = make(
        run: (job, cancel, onJobUpdate) async {
          await _init(job, onJobUpdate);
          return const core.Failure(
            core.OdinFailure(core.OdinFailureReason.unknown),
          );
        },
      );
      await n.upload([file()]);
      expect(n.pendingItems.single.job, isNotNull, reason: 'would resume');

      await n.cancelUpload();

      expect(n.pendingItems, isEmpty);
    });

    test('an upload that failed for good is not called paused', () async {
      final binding = TestWidgetsFlutterBinding.instance;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      addTearDown(() {
        for (final state in [
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          binding.handleAppLifecycleStateChanged(state);
        }
      });
      final host = _EventsHost();
      final n = make(
        host: host,
        run: (job, cancel, onJobUpdate) async {
          await _init(job, onJobUpdate);
          return const core.Failure(
            core.OdinFailure(core.OdinFailureReason.notFound),
          );
        },
      );
      await n.upload([file()]);
      await pumpEventQueue();
      expect(host.finishedTexts, ['Upload failed. Tap to open Odin.']);
    });
  });

  group('retryUpload', () {
    test('resumes the saved job when the server has it', () async {
      var fail = true;
      final n = make(
        run: (job, cancel, onJobUpdate) async {
          await _init(job, onJobUpdate);
          if (fail) {
            fail = false;
            return const core.Failure(
              core.OdinFailure(core.OdinFailureReason.unknown),
            );
          }
          return core.Success(_done(job));
        },
      );
      await n.upload([file()]);
      expect(n.apiStatus, ApiStatus.failed);
      expect(screen, [true, false], reason: 'screen off after a failure');

      await n.retryUpload();

      expect(calls, ['prepare', 'run:null', 'run:$_id']);
      expect(n.apiStatus, ApiStatus.success);
      expect(n.uploadResult!.code.id, _id);
      expect(n.uploadFailure, isNull);
    });

    test('starts again when the server never got it', () async {
      var fail = true;
      final n = make(
        run: (job, cancel, onJobUpdate) async {
          if (fail) {
            fail = false;
            return const core.Failure(
              core.OdinFailure(core.OdinFailureReason.unknown),
            );
          }
          await _init(job, onJobUpdate);
          return core.Success(_done(job));
        },
      );
      await n.upload([file()]);
      await n.retryUpload();
      expect(calls, ['prepare', 'run:null', 'prepare', 'run:null']);
      expect(n.apiStatus, ApiStatus.success);
    });
  });

  group('auto resume', () {
    Future<void> savePending([core.PendingUpload? u]) =>
        OdinStorageImpl().savePendingUploads([u ?? _pending()]);

    test('skips a paused upload, also after a restart', () async {
      await savePending();
      final n = make();
      await n.refreshPendingUploads();
      await n.pauseUpload(n.pendingItems.single);
      await n.resumePendingUploads();
      expect(calls, isEmpty);

      final restarted = make();
      await restarted.resumePendingUploads();
      expect(calls, isEmpty);

      // Resume by hand clears the pause.
      await restarted.resumeUpload(restarted.pendingItems.single);
      expect(calls, ['run:$_id']);
    });

    test('a stopped foreground upload is not resumed on its own', () async {
      final started = Completer<void>();
      final n = make(
        run: (job, cancel, onJobUpdate) async {
          await _init(job, onJobUpdate);
          started.complete();
          await cancel!.whenCancel;
          return const core.Failure(
            core.OdinFailure(core.OdinFailureReason.cancelled),
          );
        },
      );
      final upload = n.upload([file()]);
      await started.future;
      n.cancelCurrentRequest();
      await upload;
      expect(screen, [true, false]);
      calls.clear();
      await n.resumePendingUploads();
      expect(calls, isEmpty);
      expect(n.pendingItems.single.job, isNotNull, reason: 'still saved');
    });

    test('resumes when the network returns', () async {
      await savePending();
      final online = StreamController<Object?>();
      make().autoResume(online.stream);
      online.add(null);
      await pumpEventQueue();
      expect(calls, ['run:$_id']);
      await online.close();
    });

    test('resumes when the app comes back to the foreground', () async {
      await savePending();
      final binding = TestWidgetsFlutterBinding.instance;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      make().autoResume(const Stream.empty());
      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        binding.handleAppLifecycleStateChanged(state);
      }
      await pumpEventQueue();
      expect(calls, ['run:$_id']);
    });

    test('a finished link remembers the files on a computer, not the copies '
        'a phone makes', () async {
      final picked = file();
      final computer = make();
      await computer.upload([picked]);
      expect(computer.pendingItems.single.sources, [picked.path]);

      SharedPreferences.setMockInitialValues({});
      final phone = OdinNotifier(
        repositoryFactory: (_) => _Repo(calls),
        transferHost: _Host(),
        cachedCopyRoots: [tmp.path],
        appVersion: () => '9.9.9',
        keepScreenOn: (_) async {},
      );
      addTearDown(phone.dispose);
      await phone.upload([picked]);
      expect(phone.pendingItems.first.sources, isNull);
    });

    test('tells the UI when an upload expired', () async {
      await savePending(
        _pending(expiresAt: DateTime.now().subtract(const Duration(hours: 1))),
      );
      final n = make();
      final expired = n.expiredUploads.first;
      await n.refreshPendingUploads();
      expect((await expired).single.id, _id);
      expect(n.pendingItems, isEmpty);
    });

    test('forgetEndedLink before load keeps live links in storage', () async {
      final live = core.PendingUpload(
        id: 'K2QM3XPA',
        code: core.ShareCode('K2QM3XPA', _secret),
        ownerSecret: 'owner',
        expiresAt: DateTime.now().add(const Duration(hours: 12)),
        createdAt: DateTime.now(),
        fileSummary: 'live.txt',
      );
      final ended = core.PendingUpload(
        id: 'E2QM3XPB',
        expiresAt: DateTime.now().subtract(const Duration(hours: 2)),
        createdAt: DateTime.now().subtract(const Duration(days: 1)),
        fileSummary: 'ended.txt',
      );
      await OdinStorageImpl().savePendingUploads([live, ended]);

      final n = make();
      await n.forgetEndedLink(ended);
      expect(n.pendingItems.map((u) => u.id), ['K2QM3XPA']);
      expect(n.yourLinks.map((u) => u.id), ['K2QM3XPA']);
      final stored = await OdinStorageImpl().loadPendingUploads();
      expect(stored.map((u) => u.id), ['K2QM3XPA']);
    });

    test('forgetEndedLink removes a link that expired before refresh and '
        'scrubs its secrets from storage', () async {
      var now = DateTime.now();
      final expiring = core.PendingUpload(
        id: 'X2QM3XPC',
        code: core.ShareCode('X2QM3XPC', _secret),
        ownerSecret: 'owner',
        expiresAt: now.add(const Duration(minutes: 5)),
        createdAt: now,
        fileSummary: 'expiring.txt',
      );
      await OdinStorageImpl().savePendingUploads([expiring]);

      final n = OdinNotifier(
        repositoryFactory: (_) => _Repo(calls),
        saveDirProvider: () async => tmp.path,
        transferHost: _Host(),
        cachedCopyRoots: const [],
        appVersion: () => '9.9.9',
        keepScreenOn: (_) async {},
        clock: () => now,
      );
      addTearDown(n.dispose);
      await n.refreshPendingUploads();
      expect(n.pendingItems.single.id, 'X2QM3XPC');

      now = now.add(const Duration(minutes: 10));
      await n.forgetEndedLink(expiring);
      expect(n.pendingItems, isEmpty);
      expect(n.yourLinks, isEmpty);
      expect(await OdinStorageImpl().loadPendingUploads(), isEmpty);
    });

    test('delete while ending does not resurrect the link as ended', () async {
      final gate = Completer<core.Result<void, core.OdinFailure>>();
      final u = core.PendingUpload(
        id: 'D2QM3XPD',
        code: core.ShareCode('D2QM3XPD', _secret),
        ownerSecret: 'owner',
        expiresAt: DateTime.now().add(const Duration(milliseconds: 50)),
        createdAt: DateTime.now(),
        fileSummary: 'dying.txt',
      );
      await OdinStorageImpl().savePendingUploads([u]);

      final n = OdinNotifier(
        repositoryFactory: (_) => _Repo(calls, delete_: (_) => gate.future),
        saveDirProvider: () async => tmp.path,
        transferHost: _Host(),
        cachedCopyRoots: const [],
        appVersion: () => '9.9.9',
        keepScreenOn: (_) async {},
      );
      addTearDown(n.dispose);
      await n.refreshPendingUploads();

      final deleting = n.deletePendingUpload(u);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await n.refreshPendingUploads();
      gate.complete(const core.Success(null));
      expect(await deleting, isTrue);

      expect(n.yourLinks, isEmpty);
      expect(await OdinStorageImpl().loadPendingUploads(), isEmpty);
    });

    test(
      'load deduplicates ended links and retries cleanly after a failure',
      () async {
        final ended = core.PendingUpload(
          id: 'E2QM3XPE',
          expiresAt: DateTime.now().subtract(const Duration(hours: 1)),
          createdAt: DateTime.now().subtract(const Duration(days: 1)),
          fileSummary: 'dup.txt',
        );
        final live = core.PendingUpload(
          id: 'K2QM3XPF',
          code: core.ShareCode('K2QM3XPF', _secret),
          ownerSecret: 'owner',
          expiresAt: DateTime.now().add(const Duration(hours: 6)),
          createdAt: DateTime.now(),
          fileSummary: 'ok.txt',
        );
        var failOnce = true;
        await locator.unregister<core.OdinStorage>();
        locator.registerSingleton<core.OdinStorage>(
          _FlakyStorage(() {
            if (failOnce) {
              failOnce = false;
              throw StateError('disk busy');
            }
            return [live, ended, ended];
          }),
        );

        final n = make();
        await expectLater(n.refreshPendingUploads(), throwsStateError);
        await n.refreshPendingUploads();
        expect(n.pendingItems.map((u) => u.id), ['K2QM3XPF']);
        expect(n.yourLinks.map((u) => u.id), ['K2QM3XPF', 'E2QM3XPE']);
      },
    );

    test('PendingUpload.fromJson tolerates malformed sources', () {
      final now = DateTime.now();
      final u1 = core.PendingUpload.fromJson({
        'id': 'M1QM3XPG',
        'expiresAt': now.millisecondsSinceEpoch,
        'createdAt': now.millisecondsSinceEpoch,
        'sources': ['/ok.txt', 42, null],
      });
      expect(u1.sources, ['/ok.txt']);
      final u2 = core.PendingUpload.fromJson({
        'id': 'M2QM3XPH',
        'expiresAt': now.millisecondsSinceEpoch,
        'createdAt': now.millisecondsSinceEpoch,
        'sources': 'not-a-list',
      });
      expect(u2.sources, isNull);
    });
  });

  group('download', () {
    Future<OdinNotifier> lookedUp(OdinNotifier n) async {
      await n.lookUp(_link);
      expect(n.fileInfo, isNotNull);
      return n;
    }

    test('stops before starting when the disk is too full', () async {
      final n = await lookedUp(make(freeSpace: (_) async => 1000));
      await n.download();
      expect(calls, isNot(contains('download')));
      expect(n.downloadSpaceNeeded, 2048);
      expect(n.downloadFailure!.message, 'Not enough free space.');
      expect(screen, [true, false]);
    });

    test('deletes the partial file when the disk fills up', () async {
      final part = File('${tmp.path}/photo.jpg.$_id.odin-part')
        ..writeAsStringSync('half');
      final n = await lookedUp(
        make(
          download: (_, _) async => const core.Failure(
            core.OdinFailure(
              core.OdinFailureReason.unknown,
              message:
                  'FileSystemException: writeFrom failed '
                  '(OS Error: No space left on device, errno = 28)',
            ),
          ),
        ),
      );
      await n.download();
      expect(part.existsSync(), isFalse);
      expect(n.downloadSpaceNeeded, 2048);
      expect(n.downloadFailure!.message, 'Not enough free space.');
    });

    test('flags a download that could not be moved to Downloads', () async {
      final n = await lookedUp(
        make(
          download: (dir, _) async => core.Success(
            core.DownloadResult(
              path: '$dir/photo.jpg',
              extracted: false,
              info: _info,
            ),
          ),
          publish: (_) async => throw Exception('MediaStore said no'),
        ),
      );
      await n.download();
      expect(n.downloadResult, isNotNull);
      expect(n.publishFailed, isTrue);
    });

    test('a new page for the same code keeps the download running', () async {
      final finish = Completer<void>();
      CancelToken? token;
      final n = await lookedUp(
        make(
          download: (dir, cancel) async {
            token = cancel;
            await Future.any([finish.future, cancel!.whenCancel]);
            return const core.Failure(
              core.OdinFailure(core.OdinFailureReason.cancelled),
            );
          },
        ),
      );
      final download = n.download();
      await pumpEventQueue();

      // What a receive page does in initState for a deep link.
      n.resetDownload();
      n.apiStatus = ApiStatus.init;
      await n.lookUp(_link);
      expect(token!.isCancelled, isFalse);
      expect(n.isDownloadingCode(_link), isTrue);
      expect(n.apiStatus, ApiStatus.loading);

      // Another code stops it.
      await n.lookUp(_otherLink);
      expect(token!.isCancelled, isTrue);
      await download;
    });
  });

  test('shares during a transfer are queued, not dropped', () {
    final queued = <File>[];
    final messages = <String>[];
    openSharedUpload(
      files: [File('/cache/shared/a.jpg')],
      hasForegroundTransfer: true,
      isOnUploadRoute: true,
      pushUpload: (_) => fail('push'),
      replaceUpload: (_) => fail('replace'),
      showMessage: messages.add,
      queue: queued.addAll,
    );
    expect(queued.single.path, '/cache/shared/a.jpg');
    expect(messages.single, contains('when the current transfer is done'));
  });

  test('shared text gets a plain message', () {
    final messages = <String>[];
    routeSharedItems(
      [
        {'error': ''},
      ],
      openUpload: (_) => fail('open'),
      showMessage: messages.add,
    );
    expect(messages, ['Odin sends files, not links or text.']);
  });
}

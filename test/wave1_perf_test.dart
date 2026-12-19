import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/constants/app.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/pages/home/home_page.dart';
import 'package:odin/pages/pro/paywall_sheet.dart';
import 'package:odin/pages/upload/view.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/transfer_tracker.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _id = 'K7QM3XPA';
const _secret = '7XK2QF9MPR4TW8ZDH3NV';
const _link = 'https://odin.prismwalls.com/d/$_id#$_secret';
const _mib = 1024 * 1024;

class _CountingStorage implements core.OdinStorage {
  List<core.PendingUpload> saved = const [];
  int saveCalls = 0;
  Completer<void>? blockNextSave;

  @override
  Future<void> init() async {}

  @override
  Future<List<core.PendingUpload>> loadPendingUploads() async => List.of(saved);

  @override
  Future<void> savePendingUploads(List<core.PendingUpload> list) async {
    saveCalls++;
    if (blockNextSave case final gate?) {
      blockNextSave = null;
      await gate.future;
    }
    saved = List.of(list);
  }
}

class _CountingHost implements TransferHost {
  final calls = <String>[];

  @override
  Future<void> start(String text, {required bool upload}) async =>
      calls.add('start:$text');

  @override
  Future<void> update(String text, {required bool upload}) async =>
      calls.add('update:$text');

  @override
  Future<void> stop() async => calls.add('stop');
}

class _CountingRepo implements core.OdinRepository {
  _CountingRepo({this.onRunUpload, this.onDownload, this.onClose});

  final Future<core.Result<core.UploadResult, core.OdinFailure>> Function(
    core.UploadJob job,
    core.OdinProgress? onProgress,
    CancelToken? cancelToken,
    FutureOr<void> Function(core.UploadJob job)? onJobUpdate,
  )?
  onRunUpload;

  final Future<core.Result<core.DownloadResult, core.OdinFailure>> Function(
    core.ShareCode code,
    String saveDir,
    core.OdinProgress? onProgress,
    CancelToken? cancelToken,
  )?
  onDownload;

  final VoidCallback? onClose;

  int getConfigCalls = 0;
  int fetchInfoCalls = 0;
  int reportCalls = 0;
  int prepareCalls = 0;

  @override
  Future<core.Result<core.UploadJob, core.OdinFailure>> prepareUpload(
    List<String> inputPaths, {
    CancelToken? cancelToken,
    int expiryDays = 1,
    Directory? tempDirectory,
  }) async {
    prepareCalls++;
    return core.Success(
      core.UploadJob(
        sourcePath: inputPaths.first,
        isTempZip: false,
        sourceSize: 1000,
        sourceMtimeMs: 0,
        secret: _secret,
        salt: List.filled(16, 1),
        expiryDays: expiryDays,
        ctSize: 1000,
        partCount: 10,
        manifest: const {'name': 'a.bin', 'size': 1000},
        fileSummary: 'a.bin',
      ),
    );
  }

  @override
  Future<core.Result<core.UploadResult, core.OdinFailure>> runUpload(
    core.UploadJob job, {
    core.OdinProgress? onProgress,
    CancelToken? cancelToken,
    FutureOr<void> Function(core.UploadJob job)? onJobUpdate,
    String? customerId,
  }) async {
    if (onRunUpload != null) {
      return onRunUpload!(job, onProgress, cancelToken, onJobUpdate);
    }
    job
      ..id ??= _id
      ..ownerSecret ??= 'owner'
      ..uploadToken ??= 'tok';
    await onJobUpdate?.call(job);
    return core.Success(
      core.UploadResult(
        code: core.ShareCode(job.id!, job.secret),
        ownerSecret: job.ownerSecret!,
        expiresAt: DateTime.now().add(const Duration(hours: 24)),
      ),
    );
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
  }) async {
    fetchInfoCalls++;
    return core.Success(
      core.FileInfo(
        name: 'a.bin',
        size: 1000,
        zipped: false,
        fileCount: 1,
        files: const [core.FileEntry(path: 'a.bin', size: 1000)],
        ctSize: 1032,
        expiresAt: DateTime.now().add(const Duration(hours: 24)),
      ),
    );
  }

  @override
  Future<core.Result<core.DownloadResult, core.OdinFailure>> download(
    core.ShareCode code,
    String saveDir, {
    core.OdinProgress? onProgress,
    CancelToken? cancelToken,
    bool autoExtract = true,
  }) async {
    if (onDownload != null) {
      return onDownload!(code, saveDir, onProgress, cancelToken);
    }
    return core.Success(
      core.DownloadResult(
        path: '$saveDir/a.bin',
        extracted: false,
        info: core.FileInfo(
          name: 'a.bin',
          size: 1000,
          zipped: false,
          fileCount: 1,
          files: const [core.FileEntry(path: 'a.bin', size: 1000)],
          ctSize: 1032,
          expiresAt: DateTime.now().add(const Duration(hours: 24)),
        ),
      ),
    );
  }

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
  }) async {
    reportCalls++;
    return const core.Success(null);
  }

  @override
  Future<core.Result<core.RemoteConfig, core.OdinFailure>> getConfig({
    Duration timeout = const Duration(seconds: 5),
    CancelToken? cancelToken,
  }) async {
    getConfigCalls++;
    return const core.Success(core.RemoteConfig());
  }

  @override
  void close() => onClose?.call();
}

class _BlockingBilling extends BillingService {
  _BlockingBilling({this.confirmed = false, this.upgradeOnConfigure = false});

  bool confirmed;
  final bool upgradeOnConfigure;
  int configureCalls = 0;
  final configureGate = Completer<void>();

  @override
  bool get isAvailable => true;

  @override
  bool get tierConfirmed => confirmed;

  @override
  String? get appUserId => r'$RCAnonymousID:perf';

  @override
  String? get managementUrl => null;

  @override
  Future<void> configure() async {
    configureCalls++;
    await configureGate.future;
    confirmed = true;
    if (upgradeOnConfigure) {
      tier = SharingPolicy.month;
    }
  }

  @override
  Future<List<ProPlan>> offerings() async => const [];

  @override
  Future<BillingResult> purchase(ProPlan plan) async => BillingResult.done;

  @override
  Future<BillingResult> restore() async => BillingResult.done;
}

class _CountingFile extends Fake implements File {
  _CountingFile(this.path, this._size);

  @override
  final String path;
  final int _size;
  int lengthCalls = 0;
  int lengthSyncCalls = 0;

  @override
  Future<int> length() async {
    lengthCalls++;
    return _size;
  }

  @override
  int lengthSync() {
    lengthSyncCalls++;
    return _size;
  }
}

class _NoopRouter extends AppRouter {
  @override
  void pop<T extends Object?>([T? result]) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _CountingStorage storage;
  late EnvironmentService envService;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    storage = _CountingStorage();
    envService = EnvironmentService()
      ..setEnvironmentForTesting(
        core.OdinEnvironment(
          apiUrl: 'https://odin.prismwalls.com/',
          apiVersion: 'v3',
          successfulStatusCode: 200,
        ),
      );
    locator.registerSingleton<EnvironmentService>(envService);
    locator.registerSingleton<core.OdinStorage>(storage);
  });

  tearDown(() async {
    oApp.currentContext = null;
    await locator.reset();
  });

  group('progress throttling', () {
    test('OdinNotifier throttles upload progress ticks while delivering '
        '0%, phase transitions, and completion immediately', () async {
      var now = DateTime.utc(2026, 12, 18, 12, 0, 0);
      final observedDone = <int>[];
      final observedPhases = <UploadPhase>[];
      late OdinNotifier notifier;

      notifier = OdinNotifier(
        clock: () => now,
        progressThrottle: const Duration(milliseconds: 60),
        repositoryFactory: (_) => _CountingRepo(
          onRunUpload: (job, onProgress, _, onJobUpdate) async {
            job
              ..id = _id
              ..ownerSecret = 'owner'
              ..uploadToken = 'tok';
            await onJobUpdate?.call(job);

            // Initial 0% update -> delivered immediately.
            onProgress?.call(0, 1000);

            // 40 rapid ticks within 20 ms -> throttled!
            for (var i = 1; i <= 40; i++) {
              now = now.add(const Duration(microseconds: 500));
              onProgress?.call(i * 10, 1000);
            }

            // Advance past throttle window -> delivered immediately.
            now = now.add(const Duration(milliseconds: 65));
            onProgress?.call(500, 1000);

            // Another rapid burst -> throttled!
            for (var i = 51; i <= 90; i++) {
              now = now.add(const Duration(microseconds: 500));
              onProgress?.call(i * 10, 1000);
            }

            // Completion (done >= total, phase -> finishing) -> immediate!
            now = now.add(const Duration(milliseconds: 1));
            onProgress?.call(1000, 1000);

            return core.Success(
              core.UploadResult(
                code: core.ShareCode(job.id!, job.secret),
                ownerSecret: job.ownerSecret!,
                expiresAt: DateTime.now().add(const Duration(hours: 24)),
              ),
            );
          },
        ),
      );
      addTearDown(notifier.dispose);

      var progressNotifications = 0;
      notifier.addListener(() {
        if (notifier.transferTotal == 1000) {
          progressNotifications++;
          observedDone.add(notifier.transferDone);
          observedPhases.add(notifier.uploadPhase);
        }
      });

      await notifier.upload([_CountingFile('/virtual/a.bin', 1000)]);

      // 0% + 500 (after 65ms) + 1000 (completion) + post-run status updates.
      // Nowhere near 82 raw progress ticks!
      expect(observedDone, containsAllInOrder([0, 500, 1000]));
      expect(observedPhases, contains(UploadPhase.uploading));
      expect(observedPhases, contains(UploadPhase.finishing));
      expect(progressNotifications, lessThan(10));
    });

    test('OdinNotifier throttles download progress ticks while delivering '
        '0% and completion immediately', () async {
      var now = DateTime.utc(2026, 12, 18, 12, 0, 0);
      final observedDone = <int>[];
      final tmp = Directory.systemTemp.createTempSync('odin_dl_throttle_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final notifier = OdinNotifier(
        clock: () => now,
        progressThrottle: const Duration(milliseconds: 60),
        saveDirProvider: () async => tmp.path,
        repositoryFactory: (_) => _CountingRepo(
          onDownload: (code, saveDir, onProgress, _) async {
            onProgress?.call(0, 1000);
            for (var i = 1; i < 50; i++) {
              now = now.add(const Duration(milliseconds: 1));
              onProgress?.call(i * 20, 1000);
            }
            onProgress?.call(1000, 1000);
            return core.Success(
              core.DownloadResult(
                path: '$saveDir/a.bin',
                extracted: false,
                info: core.FileInfo(
                  name: 'a.bin',
                  size: 1000,
                  zipped: false,
                  fileCount: 1,
                  files: const [core.FileEntry(path: 'a.bin', size: 1000)],
                  ctSize: 1032,
                  expiresAt: DateTime.now().add(const Duration(hours: 24)),
                ),
              ),
            );
          },
        ),
      );
      addTearDown(notifier.dispose);

      await notifier.lookUp(_link);
      var notifications = 0;
      notifier.addListener(() {
        if (notifier.transferTotal == 1000) {
          notifications++;
          observedDone.add(notifier.transferDone);
        }
      });

      await notifier.download();

      expect(observedDone.first, 0);
      expect(observedDone, contains(1000));
      expect(notifications, lessThan(6));
    });

    test('TransferTracker throttles intermediate updates to 250ms and '
        'delivers completion immediately', () {
      var now = DateTime.utc(2026, 12, 18, 12, 0, 0);
      final host = _CountingHost();
      final tracker = TransferTracker(
        host,
        clock: () => now,
        progressThrottle: const Duration(milliseconds: 250),
      );
      addTearDown(tracker.dispose);

      final handle = tracker.begin(upload: true, name: 'clip.mp4');
      // First progress with total > 0 delivers immediately.
      tracker.progress(handle, 10, 100);
      // Rapid percentage bumps within 250 ms are throttled.
      for (var pct = 11; pct <= 50; pct++) {
        now = now.add(const Duration(milliseconds: 5));
        tracker.progress(handle, pct, 100);
      }
      // Advancing past 250 ms delivers the next update.
      now = now.add(const Duration(milliseconds: 60));
      tracker.progress(handle, 60, 100);
      // Immediate completion always delivers regardless of throttle window.
      now = now.add(const Duration(milliseconds: 1));
      tracker.progress(handle, 100, 100);
      tracker.end(handle);

      expect(host.calls, [
        'start:Sending clip.mp4 · 0%',
        'update:Sending clip.mp4 · 10%',
        'update:Sending clip.mp4 · 60%',
        'update:Sending clip.mp4 · 100%',
        'stop',
      ]);
    });
  });

  group('debounced pending upload persistence', () {
    test('flushes immediately on init and completion while debouncing part '
        'updates without blocking onJobUpdate', () async {
      final afterParts = Completer<void>();
      final finishUpload = Completer<void>();
      late int savesAfterInit;
      late int savesAfterBurst;
      late bool partUpdateWasSync;

      final notifier = OdinNotifier(
        pendingSaveDebounce: const Duration(milliseconds: 80),
        repositoryFactory: (_) => _CountingRepo(
          onRunUpload: (job, _, _, onJobUpdate) async {
            // Init: id first assigned -> must flush immediately.
            job
              ..id = _id
              ..ownerSecret = 'owner'
              ..uploadToken = 'tok';
            await onJobUpdate?.call(job);
            savesAfterInit = storage.saveCalls;

            // Simulate 8 rapid part updates; onJobUpdate must return
            // immediately (non-Future) and coalesce disk writes.
            partUpdateWasSync = true;
            for (var part = 1; part <= 8; part++) {
              job.etags[part] = 'etag-$part';
              final res = onJobUpdate?.call(job);
              if (res is Future) partUpdateWasSync = false;
            }
            savesAfterBurst = storage.saveCalls;
            afterParts.complete();

            await finishUpload.future;
            return core.Success(
              core.UploadResult(
                code: core.ShareCode(job.id!, job.secret),
                ownerSecret: job.ownerSecret!,
                expiresAt: DateTime.now().add(const Duration(hours: 24)),
              ),
            );
          },
        ),
      );
      addTearDown(notifier.dispose);

      final uploadFuture = notifier.upload([
        _CountingFile('/virtual/a.bin', 1000),
      ]);
      await afterParts.future;

      expect(savesAfterInit, 1);
      expect(partUpdateWasSync, isTrue);
      expect(savesAfterBurst, 1, reason: '8 rapid parts coalesced by debounce');
      expect(
        notifier.pendingItems.single.job!.etags,
        hasLength(8),
        reason: 'in-memory pending list updates immediately',
      );

      // Wait for debounce timer to flush the 8 parts in a single write.
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(storage.saveCalls, 2);
      expect(storage.saved.single.job!.etags, hasLength(8));

      // Completion flushes immediately before upload() returns.
      finishUpload.complete();
      await uploadFuture;
      expect(storage.saveCalls, 3);
      expect(storage.saved.single.isFinished, isTrue);
    });

    test('flushes debounced part progress immediately on retryable error '
        'before returning', () async {
      final notifier = OdinNotifier(
        pendingSaveDebounce: const Duration(seconds: 30),
        repositoryFactory: (_) => _CountingRepo(
          onRunUpload: (job, _, _, onJobUpdate) async {
            job
              ..id = _id
              ..ownerSecret = 'owner'
              ..uploadToken = 'tok';
            await onJobUpdate?.call(job);
            expect(storage.saveCalls, 1);

            job.etags[1] = 'etag-1';
            job.etags[2] = 'etag-2';
            await onJobUpdate?.call(job);
            expect(storage.saveCalls, 1, reason: 'debounced while running');

            return const core.Failure(
              core.OdinFailure(core.OdinFailureReason.unknown),
            );
          },
        ),
      );
      addTearDown(notifier.dispose);

      await notifier.upload([_CountingFile('/virtual/a.bin', 1000)]);

      expect(storage.saveCalls, 2, reason: 'flushed immediately on failure');
      expect(storage.saved.single.job!.etags, {1: 'etag-1', 2: 'etag-2'});
    });
  });

  group('non-blocking RevenueCat check and stat deduplication', () {
    testWidgets('checkSendSize allows <= 100 MiB immediately without awaiting '
        'billing.configure()', (tester) async {
      final billing = _BlockingBilling(confirmed: false);
      locator.registerSingleton<BillingService>(billing);

      late BuildContext ctx;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) {
              ctx = c;
              return const Scaffold();
            },
          ),
        ),
      );

      final file = _CountingFile('/virtual/small.bin', 100 * _mib);
      final files = <File>[file];
      final ok = await checkSendSize(ctx, files);

      expect(ok, isTrue);
      expect(billing.configureCalls, 0);
      expect(file.lengthSyncCalls, 1);
      expect(knownUploadBytes[files], 100 * _mib);
    });

    testWidgets('checkSendSize awaits billing.configure() when > 100 MiB and '
        'tier is not yet confirmed', (tester) async {
      final billing = _BlockingBilling(
        confirmed: false,
        upgradeOnConfigure: true,
      );
      locator.registerSingleton<BillingService>(billing);

      late BuildContext ctx;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) {
              ctx = c;
              return const Scaffold();
            },
          ),
        ),
      );

      final files = <File>[_CountingFile('/virtual/big.bin', 200 * _mib)];
      var finished = false;
      final checkFuture = checkSendSize(ctx, files).then((ok) {
        finished = true;
        return ok;
      });
      await tester.pump();

      expect(billing.configureCalls, 1);
      expect(finished, isFalse);

      billing.configureGate.complete();
      expect(await checkFuture, isTrue);
    });

    testWidgets('UploadPage skips billing.configure() for <= 100 MiB and '
        'reuses measured size without double-stating', (tester) async {
      tester.view.physicalSize = const Size(1170, 2532);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      final billing = _BlockingBilling(confirmed: false);
      final repo = _CountingRepo();
      final notifier = OdinNotifier(
        repositoryFactory: (_) => repo,
        billing: billing,
      );
      final router = _NoopRouter();
      addTearDown(() {
        router.dispose();
        notifier.dispose();
      });

      locator.registerSingleton<BillingService>(billing);
      locator.registerSingleton<OdinNotifier>(notifier);
      locator.registerSingleton<AppRouter>(router);

      final file = _CountingFile('/virtual/photo.jpg', 5 * _mib);
      final files = <File>[file];

      await tester.pumpWidget(
        ChangeNotifierProvider<OdinNotifier>.value(
          value: notifier,
          child: MaterialApp(
            theme: ThemeData.dark(),
            home: UploadPage(uploadFiles: files),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(billing.configureCalls, 0);
      expect(repo.prepareCalls, 1);
      expect(notifier.selectedFilesSize, 5 * _mib);
      expect(
        file.lengthCalls,
        1,
        reason: 'UploadPage and OdinNotifier share knownUploadBytes',
      );
    });
  });

  group('repository reuse', () {
    test('reuses a single repository across operations, recreates on apiUrl '
        'change, and closes on dispose', () async {
      final tmp = Directory.systemTemp.createTempSync('odin_repo_reuse_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      var factoryCalls = 0;
      var closes = 0;
      final repos = <_CountingRepo>[];
      var disposed = false;

      final notifier = OdinNotifier(
        saveDirProvider: () async => tmp.path,
        repositoryFactory: (_) {
          factoryCalls++;
          final repo = _CountingRepo(onClose: () => closes++);
          repos.add(repo);
          return repo;
        },
      );
      addTearDown(() {
        if (!disposed) notifier.dispose();
      });

      await notifier.checkMinVersion();
      await notifier.lookUp(_link);
      await notifier.download();
      await notifier.upload([_CountingFile('/virtual/a.bin', 1000)]);
      await notifier.reportFile(reason: core.ReportReason.other);

      expect(factoryCalls, 1);
      expect(closes, 0);
      expect(repos.single.getConfigCalls, 1);
      expect(repos.single.fetchInfoCalls, 1);
      expect(repos.single.prepareCalls, 1);
      expect(repos.single.reportCalls, 1);

      // Changing apiUrl closes the previous repo and creates a fresh one.
      envService.setEnvironmentForTesting(
        core.OdinEnvironment(
          apiUrl: 'https://staging.odin.prismwalls.com/',
          apiVersion: 'v3',
          successfulStatusCode: 200,
        ),
      );
      await notifier.checkMinVersion();
      expect(factoryCalls, 2);
      expect(closes, 1);

      // Disposing closes the active repo.
      disposed = true;
      notifier.dispose();
      expect(closes, 2);
    });
  });

  group('.odin-part sidecar cleanup', () {
    test(
      'sweepCaches removes old .odin-part, .odin-part.map, and .odin-part.map.tmp sidecars',
      () async {
        final saveDir = Directory.systemTemp.createTempSync(
          'odin_sweep_sidecar_',
        );
        final sysTmp = Directory.systemTemp.createTempSync('odin_sweep_tmp_');
        addTearDown(() {
          saveDir.deleteSync(recursive: true);
          sysTmp.deleteSync(recursive: true);
        });

        final oldTime = DateTime.now().subtract(const Duration(days: 3));
        File make(String name, {bool old = true}) {
          final f = File('${saveDir.path}/$name')..writeAsBytesSync([1, 2, 3]);
          if (old) f.setLastModifiedSync(oldTime);
          return f;
        }

        final oldPart = make('clip.mp4.$_id.odin-part');
        final oldMap = make('clip.mp4.$_id.odin-part.map');
        final oldTmp = make('clip.mp4.$_id.odin-part.map.tmp');
        final freshMap = make('fresh.mp4.$_id.odin-part.map', old: false);
        final keepUserFile = make('notes.txt');

        final notifier = OdinNotifier(
          saveDirProvider: () async => saveDir.path,
          repositoryFactory: (_) => _CountingRepo(),
        );
        addTearDown(notifier.dispose);

        await notifier.sweepCaches(systemTemp: sysTmp);

        expect(oldPart.existsSync(), isFalse);
        expect(oldMap.existsSync(), isFalse);
        expect(oldTmp.existsSync(), isFalse);
        expect(freshMap.existsSync(), isTrue);
        expect(keepUserFile.existsSync(), isTrue);
      },
    );

    test(
      'disk-full download failure cleans up .odin-part, .odin-part.map, and .odin-part.map.tmp for that share id',
      () async {
        final saveDir = Directory.systemTemp.createTempSync('odin_diskfull_');
        addTearDown(() => saveDir.deleteSync(recursive: true));

        final part = File('${saveDir.path}/a.bin.$_id.odin-part')
          ..writeAsBytesSync([1]);
        final map = File('${saveDir.path}/a.bin.$_id.odin-part.map')
          ..writeAsBytesSync([2]);
        final mapTmp = File('${saveDir.path}/a.bin.$_id.odin-part.map.tmp')
          ..writeAsBytesSync([3]);
        final otherMap = File(
          '${saveDir.path}/other.bin.OTHERID1.odin-part.map',
        )..writeAsBytesSync([4]);

        final notifier = OdinNotifier(
          saveDirProvider: () async => saveDir.path,
          repositoryFactory: (_) => _CountingRepo(
            onDownload: (_, _, _, _) async => const core.Failure(
              core.OdinFailure(core.OdinFailureReason.diskFull),
            ),
          ),
        );
        addTearDown(notifier.dispose);

        await notifier.lookUp(_link);
        await notifier.download();

        expect(part.existsSync(), isFalse);
        expect(map.existsSync(), isFalse);
        expect(mapTmp.existsSync(), isFalse);
        expect(otherMap.existsSync(), isTrue);
      },
    );
  });
}

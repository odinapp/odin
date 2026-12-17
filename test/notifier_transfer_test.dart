import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/odin_storage_impl.dart';
import 'package:odin/services/share_intake.dart';
import 'package:odin/services/transfer_tracker.dart';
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

class _Repo implements core.OdinRepository {
  _Repo(this.calls, {this.run, this.download_});

  final List<String> calls;
  final _Run? run;
  final Future<core.Result<core.DownloadResult, core.OdinFailure>> Function(
    String saveDir,
    CancelToken? cancel,
  )?
  download_;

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
  void close() {}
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
  }) {
    final n = OdinNotifier(
      repositoryFactory: (_) => _Repo(calls, run: run, download_: download),
      saveDirProvider: () async => tmp.path,
      transferHost: host ?? _Host(),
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

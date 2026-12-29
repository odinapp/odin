import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/amenities/app_info/amenity.dart';
import 'package:odin/booters/config/config_booter.dart';
import 'package:odin/constants/app.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/pages/download/view.dart';
import 'package:odin/pages/home/home_page.dart';
import 'package:odin/pages/links/links.dart';
import 'package:odin/pages/upload/view.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/cache_sweeper.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/share_intake.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/link_reminders.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/logger.dart';
import 'package:odin/services/odin_storage_impl.dart';
import 'package:odin/utilities/networking.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'background_and_share_test.dart' show FakeTransferHost;

const _id1 = 'K7QM3XPA';
const _secret1 = '7XK2QF9MPR4TW8ZDH3NV';
const _id2 = 'M8RN4YQB';
const _secret2 = '8YM3RG0NQS5VX9AEJ4PW';
const _sampleLink = 'https://odin.prismwalls.com/d/$_id1#$_secret1';

core.UploadJob _makeJob({
  String? id = _id1,
  String secret = _secret1,
  String? ownerSecret = 'owner-1',
  String sourcePath = '/nonexistent/sample.txt',
  int sourceSize = 128,
  String fileSummary = 'sample.txt',
}) {
  return core.UploadJob(
    sourcePath: sourcePath,
    isTempZip: false,
    sourceSize: sourceSize,
    sourceMtimeMs: 1700000000000,
    secret: secret,
    salt: List<int>.filled(16, 7),
    expiryDays: 1,
    ctSize: sourceSize + 32,
    partCount: 1,
    manifest: {
      'name': fileSummary,
      'size': sourceSize,
      'zipped': false,
      'fileCount': 1,
      'files': [
        {'path': fileSummary, 'size': sourceSize},
      ],
    },
    fileSummary: fileSummary,
    id: id,
    ownerSecret: ownerSecret,
    uploadToken: 'upload-tok',
  );
}

core.PendingUpload _makePending({
  String id = _id1,
  String secret = _secret1,
  String ownerSecret = 'owner-1',
  bool finished = false,
  DateTime? expiresAt,
  String fileSummary = 'sample.txt',
}) {
  final now = DateTime.now();
  return core.PendingUpload(
    id: id,
    code: core.ShareCode(id, secret),
    ownerSecret: ownerSecret,
    expiresAt: expiresAt ?? now.add(const Duration(hours: 12)),
    createdAt: now,
    fileSummary: fileSummary,
    job: finished
        ? null
        : _makeJob(
            id: id,
            secret: secret,
            ownerSecret: ownerSecret,
            fileSummary: fileSummary,
          ),
  );
}

core.FileInfo _sampleFileInfo({
  String name = 'photo.jpg',
  int size = 2048,
  bool zipped = false,
  int fileCount = 1,
  List<core.FileEntry>? files,
}) {
  return core.FileInfo(
    name: name,
    size: size,
    zipped: zipped,
    fileCount: fileCount,
    files: files ?? [core.FileEntry(path: name, size: size)],
    ctSize: size + 32,
    expiresAt: DateTime.utc(2026, 12, 20),
  );
}

class _DelayedEnvironmentService extends EnvironmentService {
  _DelayedEnvironmentService(this._completer);

  final Completer<core.OdinEnvironment> _completer;
  int initCalls = 0;

  @override
  Future<core.OdinEnvironment> init() {
    initCalls++;
    if (isInitialized) return Future.value(environment);
    return _completer.future.then((env) {
      setEnvironmentForTesting(env);
      return env;
    });
  }
}

class _TestRouteInformationProvider extends RouteInformationProvider
    with ChangeNotifier {
  _TestRouteInformationProvider(this._value);

  RouteInformation _value;

  @override
  RouteInformation get value => _value;

  void pushRoute(Uri uri) {
    _value = RouteInformation(uri: uri);
    notifyListeners();
  }
}

class _FakeOdinRepository implements core.OdinRepository {
  _FakeOdinRepository({
    this.onPrepareUpload,
    this.onRunUpload,
    this.onAbortUpload,
    this.onFetchInfo,
    this.onDownload,
    this.onDelete,
    this.onClose,
  });

  final Future<core.Result<core.UploadJob, core.OdinFailure>> Function(
    List<String> inputPaths,
    int expiryDays,
  )?
  onPrepareUpload;
  final Future<core.Result<core.UploadResult, core.OdinFailure>> Function(
    core.UploadJob job,
    core.OdinProgress? onProgress,
    CancelToken? cancelToken,
    FutureOr<void> Function(core.UploadJob job)? onJobUpdate,
  )?
  onRunUpload;
  final Future<core.Result<void, core.OdinFailure>> Function(
    core.UploadJob job,
    CancelToken? cancelToken,
  )?
  onAbortUpload;
  final Future<core.Result<core.FileInfo, core.OdinFailure>> Function(
    core.ShareCode code,
    CancelToken? cancelToken,
  )?
  onFetchInfo;
  final Future<core.Result<core.DownloadResult, core.OdinFailure>> Function(
    core.ShareCode code,
    String saveDir,
    core.OdinProgress? onProgress,
    CancelToken? cancelToken,
    bool autoExtract,
  )?
  onDownload;
  final Future<core.Result<void, core.OdinFailure>> Function(
    String id,
    DateTime? createdAt,
    CancelToken? cancelToken,
  )?
  onDelete;
  final VoidCallback? onClose;

  /// The customerId of each runUpload call, in order.
  final List<String?> customerIds = [];

  @override
  Future<core.Result<core.UploadJob, core.OdinFailure>> prepareUpload(
    List<String> inputPaths, {
    CancelToken? cancelToken,
    int expiryDays = 1,
    Directory? tempDirectory,
  }) async {
    if (onPrepareUpload != null) {
      return onPrepareUpload!(inputPaths, expiryDays);
    }
    return core.Success(_makeJob(id: null));
  }

  @override
  Future<core.Result<core.UploadResult, core.OdinFailure>> runUpload(
    core.UploadJob job, {
    core.OdinProgress? onProgress,
    CancelToken? cancelToken,
    FutureOr<void> Function(core.UploadJob job)? onJobUpdate,
    String? customerId,
  }) async {
    customerIds.add(customerId);
    if (onRunUpload != null) {
      return onRunUpload!(job, onProgress, cancelToken, onJobUpdate);
    }
    job
      ..id ??= _id1
      ..ownerSecret ??= 'owner-1';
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
  }) async {
    if (onAbortUpload != null) return onAbortUpload!(job, cancelToken);
    return const core.Success(null);
  }

  @override
  Future<core.Result<core.FileInfo, core.OdinFailure>> fetchInfo(
    core.ShareCode code, {
    CancelToken? cancelToken,
  }) async {
    if (onFetchInfo != null) return onFetchInfo!(code, cancelToken);
    return core.Success(_sampleFileInfo());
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
      return onDownload!(code, saveDir, onProgress, cancelToken, autoExtract);
    }
    return core.Success(
      core.DownloadResult(
        path: '$saveDir/photo.jpg',
        extracted: false,
        info: _sampleFileInfo(),
      ),
    );
  }

  @override
  Future<core.Result<void, core.OdinFailure>> delete(
    String id,
    String ownerSecret, {
    DateTime? createdAt,
    CancelToken? cancelToken,
  }) async {
    if (onDelete != null) return onDelete!(id, createdAt, cancelToken);
    return const core.Success(null);
  }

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
  void close() => onClose?.call();
}

class _FakeFile extends Fake implements File {
  _FakeFile(this.path, this._len);

  @override
  final String path;
  final int _len;

  @override
  Future<int> length() async => _len;

  @override
  int lengthSync() => _len;
}

/// Taps Send on "Ready to send", once the sizes are in.
Future<void> tapSend(WidgetTester tester) async {
  await tester.pump();
  await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() async {
    oApp.currentContext = null;
    await locator.reset();
  });

  group('boot-order safety', () {
    test('ConfigBooter waits for EnvironmentService.init and '
        'AppInfoAmenity has a safe pre-boot default', () async {
      SharedPreferences.setMockInitialValues({});
      final envCompleter = Completer<core.OdinEnvironment>();
      final envService = _DelayedEnvironmentService(envCompleter);

      // Neither environment nor AppInfoAmenity throws before bootUp/init.
      expect(envService.isInitialized, isFalse);
      expect(envService.environment.apiUrl, core.OdinEnvironment.defaultApiUrl);
      expect(AppInfoAmenity.instance.info.version, isNotEmpty);

      final notifier = OdinNotifier(
        repositoryFactory: (_) => _FakeOdinRepository(),
      );
      addTearDown(notifier.dispose);

      locator.registerSingleton<EnvironmentService>(envService);
      locator.registerSingleton<core.OdinStorage>(OdinStorageImpl());
      locator.registerSingleton<OdinNotifier>(notifier);
      locator.registerSingleton<BillingService>(NoBillingService());
      locator.registerSingleton<LinkReminders>(LinkReminders());

      var booted = false;
      final bootFuture = ConfigBooter.instance.bootUp().then(
        (_) => booted = true,
      );
      await Future<void>.delayed(Duration.zero);

      // ConfigBooter must wait for envService.init().
      expect(booted, isFalse);

      envCompleter.complete(
        core.OdinEnvironment(
          apiUrl: 'http://127.0.0.1:8787/',
          apiVersion: 'v3',
          successfulStatusCode: 200,
        ),
      );
      await bootFuture;

      expect(envService.isInitialized, isTrue);
    });
  });

  group('App Links deep linking', () {
    Future<(AppRouter, OdinNotifier, List<core.ShareCode>)>
    setUpRouter() async {
      SharedPreferences.setMockInitialValues({});
      final envService = EnvironmentService()
        ..setEnvironmentForTesting(
          core.OdinEnvironment(
            apiUrl: 'https://odin.prismwalls.com/',
            apiVersion: 'v3',
            successfulStatusCode: 200,
          ),
        );
      final fetchedCodes = <core.ShareCode>[];
      final notifier = OdinNotifier(
        repositoryFactory: (_) => _FakeOdinRepository(
          onFetchInfo: (code, _) async {
            fetchedCodes.add(code);
            return core.Success(_sampleFileInfo());
          },
        ),
      );
      final router = AppRouter();
      locator.registerSingleton<EnvironmentService>(envService);
      locator.registerSingleton<core.OdinStorage>(OdinStorageImpl());
      locator.registerSingleton<OdinNotifier>(notifier);
      locator.registerSingleton<AppRouter>(router);
      return (router, notifier, fetchedCodes);
    }

    testWidgets(
      'cold-start App Link opens DownloadPage with fragment preserved',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 2400);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.reset);

        final (router, notifier, fetchedCodes) = await setUpRouter();
        addTearDown(() {
          router.dispose();
          notifier.dispose();
        });

        final provider = _TestRouteInformationProvider(
          RouteInformation(uri: Uri.parse(_sampleLink)),
        );
        addTearDown(provider.dispose);

        await tester.pumpWidget(
          ChangeNotifierProvider<OdinNotifier>.value(
            value: notifier,
            child: MaterialApp.router(
              theme: ThemeData.dark(),
              routerDelegate: router.delegate(
                deepLinkBuilder: shareLinkDeepLink,
              ),
              routeInformationParser: router.defaultRouteParser(),
              routeInformationProvider: provider,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(DownloadPage), findsOneWidget);
        final page = tester.widget<DownloadPage>(find.byType(DownloadPage));
        expect(page.initialCode, _sampleLink);
        expect(fetchedCodes, [core.ShareCode(_id1, _secret1)]);
      },
    );

    for (final link in [
      _sampleLink,
      'https://odin.prismwalls.com/d/#acid-acorn-acre-acts-afar',
      _sampleLink.replaceFirst('/d/', '/D/'),
      'https://odin.prismwalls.com/D/#acid-acorn-acre-acts-afar',
    ]) {
      testWidgets(
        'a link that arrives while the app is running opens DownloadPage: $link',
        (tester) async {
          tester.view.physicalSize = const Size(1200, 2400);
          tester.view.devicePixelRatio = 3;
          addTearDown(tester.view.reset);

          final (router, notifier, fetchedCodes) = await setUpRouter();
          addTearDown(() {
            router.dispose();
            notifier.dispose();
          });

          await tester.pumpWidget(
            ChangeNotifierProvider<OdinNotifier>.value(
              value: notifier,
              child: MaterialApp.router(
                theme: ThemeData.dark(),
                routerConfig: router.config(deepLinkBuilder: shareLinkDeepLink),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.byType(HomePage), findsOneWidget);

          // What Android sends on onNewIntent for an App Link (warm start).
          await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
            SystemChannels.navigation.name,
            SystemChannels.navigation.codec.encodeMethodCall(
              MethodCall('pushRouteInformation', {
                'location': link,
                'state': null,
              }),
            ),
            (_) {},
          );
          // The lock turns while words are checked, so settle by hand.
          for (var i = 0; i < 10; i++) {
            await tester.pump(const Duration(milliseconds: 100));
          }

          expect(find.byType(DownloadPage), findsOneWidget);
          final page = tester.widget<DownloadPage>(find.byType(DownloadPage));
          expect(page.initialCode, link);
        },
      );
    }

    testWidgets('upper-case /D/ App Link opens DownloadPage', (tester) async {
      tester.view.physicalSize = const Size(1200, 2400);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      final (router, notifier, fetchedCodes) = await setUpRouter();
      addTearDown(() {
        router.dispose();
        notifier.dispose();
      });

      final link = _sampleLink.replaceFirst('/d/', '/D/');
      final provider = _TestRouteInformationProvider(
        RouteInformation(uri: Uri.parse(link)),
      );
      addTearDown(provider.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider<OdinNotifier>.value(
          value: notifier,
          child: MaterialApp.router(
            theme: ThemeData.dark(),
            routerDelegate: router.delegate(deepLinkBuilder: shareLinkDeepLink),
            routeInformationParser: router.defaultRouteParser(),
            routeInformationProvider: provider,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(DownloadPage), findsOneWidget);
      expect(
        tester.widget<DownloadPage>(find.byType(DownloadPage)).initialCode,
        link,
      );
      expect(fetchedCodes, [core.ShareCode(_id1, _secret1)]);
    });

    testWidgets(
      'warm-start App Link routes to DownloadPage with fragment preserved',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 2400);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.reset);

        final (router, notifier, fetchedCodes) = await setUpRouter();
        addTearDown(() {
          router.dispose();
          notifier.dispose();
        });

        final provider = _TestRouteInformationProvider(
          RouteInformation(uri: Uri.parse('/')),
        );
        addTearDown(provider.dispose);

        await tester.pumpWidget(
          ChangeNotifierProvider<OdinNotifier>.value(
            value: notifier,
            child: MaterialApp.router(
              theme: ThemeData.dark(),
              routerDelegate: router.delegate(
                deepLinkBuilder: shareLinkDeepLink,
              ),
              routeInformationParser: router.defaultRouteParser(),
              routeInformationProvider: provider,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(HomePage), findsOneWidget);
        expect(find.byType(DownloadPage), findsNothing);

        provider.pushRoute(Uri.parse(_sampleLink));
        await tester.pumpAndSettle();

        expect(find.byType(DownloadPage), findsOneWidget);
        final page = tester.widget<DownloadPage>(find.byType(DownloadPage));
        expect(page.initialCode, _sampleLink);
        expect(fetchedCodes, [core.ShareCode(_id1, _secret1)]);
      },
    );

    testWidgets(
      'cold-start odin-share://open lands on HomePage without opening DownloadPage',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 2400);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.reset);

        final (router, notifier, fetchedCodes) = await setUpRouter();
        addTearDown(() {
          router.dispose();
          notifier.dispose();
        });

        final provider = _TestRouteInformationProvider(
          RouteInformation(uri: Uri.parse('odin-share://open')),
        );
        addTearDown(provider.dispose);

        await tester.pumpWidget(
          ChangeNotifierProvider<OdinNotifier>.value(
            value: notifier,
            child: MaterialApp.router(
              theme: ThemeData.dark(),
              routerDelegate: router.delegate(
                deepLinkBuilder: shareLinkDeepLink,
              ),
              routeInformationParser: router.defaultRouteParser(),
              routeInformationProvider: provider,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(HomePage), findsOneWidget);
        expect(find.byType(DownloadPage), findsNothing);
        expect(fetchedCodes, isEmpty);
      },
    );
  });

  group('OdinStorageImpl v1 -> v3 migration and resilience', () {
    test(
      'ignores legacy v1 key, skips malformed v3 entries, and keeps valid v3',
      () async {
        final valid = _makePending(id: _id1, secret: _secret1, finished: true);
        SharedPreferences.setMockInitialValues({
          'pending_uploads_v1': jsonEncode([
            {'token': 'legacy-token', 'expiresAt': 'not-an-int'},
          ]),
          'pending_uploads_v3': jsonEncode([
            {'id': 42, 'expiresAt': 'corrupted'},
            'not-a-map',
            valid.toJson(),
          ]),
        });

        final storage = OdinStorageImpl();
        final loaded = await storage.loadPendingUploads();

        expect(loaded, hasLength(1));
        expect(loaded.first.id, _id1);
        expect(loaded.first.code, core.ShareCode(_id1, _secret1));
      },
    );

    test('returns empty list when stored v3 JSON is unparseable', () async {
      SharedPreferences.setMockInitialValues({
        'pending_uploads_v3': '{not valid json',
      });
      final loaded = await OdinStorageImpl().loadPendingUploads();
      expect(loaded, isEmpty);
    });
  });

  group('OdinNotifier upload, cancel, resume, and download state', () {
    late EnvironmentService envService;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      envService = EnvironmentService()
        ..setEnvironmentForTesting(
          core.OdinEnvironment(
            apiUrl: 'https://odin.prismwalls.com/',
            apiVersion: 'v3',
            successfulStatusCode: 200,
          ),
        );
      locator.registerSingleton<EnvironmentService>(envService);
      locator.registerSingleton<core.OdinStorage>(OdinStorageImpl());
    });

    test(
      'cancelling an active upload sets cancelled failure, shows paused copy, '
      'and keeps job resumable',
      () async {
        final tmpDir = Directory.systemTemp.createTempSync('odin_cancel_');
        addTearDown(() => tmpDir.deleteSync(recursive: true));
        final file = File('${tmpDir.path}/note.txt')
          ..writeAsStringSync('hello');

        final started = Completer<void>();
        var closes = 0;
        var disposed = false;
        final notifier = OdinNotifier(
          repositoryFactory: (_) => _FakeOdinRepository(
            onPrepareUpload: (paths, _) async =>
                core.Success(_makeJob(id: null, sourcePath: paths.first)),
            onRunUpload: (job, _, cancelToken, onJobUpdate) async {
              job
                ..id = _id1
                ..ownerSecret = 'owner-1';
              await onJobUpdate?.call(job);
              started.complete();
              await cancelToken!.whenCancel;
              return const core.Failure(
                core.OdinFailure(core.OdinFailureReason.cancelled),
              );
            },
            onClose: () => closes++,
          ),
        );
        addTearDown(() {
          if (!disposed) notifier.dispose();
        });

        final uploadFuture = notifier.upload([file]);
        await started.future;

        notifier.cancelCurrentRequest();
        expect(notifier.apiStatus, ApiStatus.failed);
        expect(
          notifier.uploadFailure?.reason,
          core.OdinFailureReason.cancelled,
        );
        expect(
          uploadFailureMessage(notifier.uploadFailure),
          'Upload paused. You can resume it from the home screen.',
        );
        expect(
          uploadFailureMessage(notifier.uploadFailure),
          isNot(contains('Check your connection')),
        );

        await uploadFuture;
        expect(notifier.pendingItems, hasLength(1));
        expect(notifier.pendingItems.first.id, _id1);
        expect(notifier.pendingItems.first.isFinished, isFalse);
        expect(closes, 0);
        disposed = true;
        notifier.dispose();
        expect(closes, 1);
      },
    );

    test('concurrent resumeUpload calls only invoke runUpload once', () async {
      final pending = _makePending(id: _id1, secret: _secret1);
      await locator<core.OdinStorage>().savePendingUploads([pending]);

      var runCalls = 0;
      final gate = Completer<void>();
      final notifier = OdinNotifier(
        repositoryFactory: (_) => _FakeOdinRepository(
          onRunUpload: (job, _, _, _) async {
            runCalls++;
            await gate.future;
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

      await notifier.refreshPendingUploads();
      final item = notifier.pendingItems.single;

      final f1 = notifier.resumeUpload(item);
      final f2 = notifier.resumeUpload(item);
      expect(notifier.isUploading(item), isTrue);

      gate.complete();
      await Future.wait([f1, f2]);

      expect(runCalls, 1);
    });

    test(
      'download waits for cancelled prior download and ignores stale failure',
      () async {
        final tmpDir = Directory.systemTemp.createTempSync('odin_dl_');
        addTearDown(() => tmpDir.deleteSync(recursive: true));

        final dl1Started = Completer<void>();
        final dl1Release = Completer<void>();
        var dl2Started = false;
        var downloadCall = 0;
        final result2 = core.DownloadResult(
          path: '${tmpDir.path}/photo.jpg',
          extracted: false,
          info: _sampleFileInfo(),
        );

        final notifier = OdinNotifier(
          saveDirProvider: () async => tmpDir.path,
          repositoryFactory: (_) => _FakeOdinRepository(
            onDownload: (code, saveDir, _, cancelToken, _) async {
              downloadCall++;
              if (downloadCall == 1) {
                dl1Started.complete();
                await dl1Release.future;
                return const core.Failure(
                  core.OdinFailure(
                    core.OdinFailureReason.unknown,
                    message: 'late stale error',
                  ),
                );
              }
              dl2Started = true;
              return core.Success(result2);
            },
          ),
        );
        addTearDown(notifier.dispose);

        await notifier.lookUp(_sampleLink);
        expect(notifier.miniApiStatus, ApiStatus.success);

        final dl1 = notifier.download();
        await dl1Started.future;

        notifier.cancelCurrentRequest();
        expect(notifier.apiStatus, ApiStatus.init);
        expect(
          notifier.downloadFailure?.reason,
          core.OdinFailureReason.cancelled,
        );

        final dl2 = notifier.download();
        await Future<void>.delayed(Duration.zero);
        // Download 2 must wait until Download 1 closes its .odin-part handle.
        expect(dl2Started, isFalse);

        dl1Release.complete();
        await Future.wait([dl1, dl2]);

        expect(dl2Started, isTrue);
        expect(notifier.downloadResult, same(result2));
        expect(notifier.downloadFailure, isNull);
        expect(notifier.apiStatus, ApiStatus.init);
      },
    );

    test(
      'permanent upload failures abort and remove item from pendingItems',
      () async {
        final tmpDir = Directory.systemTemp.createTempSync('odin_perm_');
        addTearDown(() => tmpDir.deleteSync(recursive: true));
        final file = File('${tmpDir.path}/bad.bin')..writeAsStringSync('data');

        for (final reason in [
          core.OdinFailureReason.invalidRequest,
          core.OdinFailureReason.corrupted,
          core.OdinFailureReason.notFound,
          core.OdinFailureReason.tooLarge,
          core.OdinFailureReason.sourceChanged,
        ]) {
          SharedPreferences.setMockInitialValues({});
          var abortedId = '';
          final notifier = OdinNotifier(
            repositoryFactory: (_) => _FakeOdinRepository(
              onPrepareUpload: (paths, _) async =>
                  core.Success(_makeJob(id: null, sourcePath: paths.first)),
              onRunUpload: (job, _, _, onJobUpdate) async {
                job
                  ..id = _id1
                  ..ownerSecret = 'owner-1';
                await onJobUpdate?.call(job);
                return core.Failure(core.OdinFailure(reason));
              },
              onAbortUpload: (job, _) async {
                abortedId = job.id ?? '';
                return const core.Success(null);
              },
            ),
          );

          await notifier.upload([file]);
          expect(abortedId, _id1, reason: 'should abort for $reason');
          expect(
            notifier.pendingItems,
            isEmpty,
            reason: 'should remove pending item for $reason',
          );
          notifier.dispose();
        }
      },
    );
  });

  group('background transfer service lifecycle', () {
    late FakeTransferHost host;

    setUp(() {
      host = FakeTransferHost();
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
    });

    File tempFile() {
      final dir = Directory.systemTemp.createTempSync('odin_fgs_');
      addTearDown(() => dir.deleteSync(recursive: true));
      return File('${dir.path}/note.txt')..writeAsStringSync('hello');
    }

    void expectNoSecrets() {
      for (final call in host.calls) {
        expect(call, isNot(contains(_id1)));
        expect(call, isNot(contains(_secret1)));
      }
    }

    test('a finished upload starts, updates and stops the service', () async {
      final notifier = OdinNotifier(
        transferHost: host,
        repositoryFactory: (_) => _FakeOdinRepository(
          onPrepareUpload: (paths, _) async => core.Success(
            _makeJob(id: null, secret: _secret1, sourcePath: paths.first),
          ),
          onRunUpload: (job, onProgress, _, onJobUpdate) async {
            job
              ..id = _id1
              ..ownerSecret = 'owner-1';
            await onJobUpdate?.call(job);
            onProgress?.call(42, 100);
            onProgress?.call(100, 100);
            return core.Success(
              core.UploadResult(
                code: core.ShareCode(job.id!, job.secret),
                ownerSecret: 'owner-1',
                expiresAt: DateTime.now().add(const Duration(hours: 24)),
              ),
            );
          },
        ),
      );
      addTearDown(notifier.dispose);

      await notifier.upload([tempFile()]);
      expect(notifier.apiStatus, ApiStatus.success);
      expect(host.calls, [
        'start:Sending note.txt · 0%:up',
        'update:Sending note.txt · 42%:up',
        'update:Sending note.txt · 100%:up',
        'stop',
      ]);
      expectNoSecrets();
    });

    test('cancelling an upload stops the service', () async {
      final started = Completer<void>();
      final notifier = OdinNotifier(
        transferHost: host,
        repositoryFactory: (_) => _FakeOdinRepository(
          onRunUpload: (job, _, cancelToken, onJobUpdate) async {
            job.id = _id1;
            await onJobUpdate?.call(job);
            started.complete();
            await cancelToken!.whenCancel;
            return const core.Failure(
              core.OdinFailure(core.OdinFailureReason.cancelled),
            );
          },
        ),
      );
      addTearDown(notifier.dispose);

      final upload = notifier.upload([tempFile()]);
      await started.future;
      expect(notifier.transfers.activeCount, 1);
      notifier.cancelCurrentRequest();
      await upload;
      expect(notifier.transfers.activeCount, 0);
      expect(host.calls, ['start:Sending note.txt · 0%:up', 'stop']);
    });

    test('a failed or throwing upload stops the service', () async {
      final failing = OdinNotifier(
        transferHost: host,
        repositoryFactory: (_) => _FakeOdinRepository(
          onPrepareUpload: (_, _) async => const core.Failure(
            core.OdinFailure(core.OdinFailureReason.tooLarge),
          ),
        ),
      );
      addTearDown(failing.dispose);
      await failing.upload([tempFile()]);
      expect(failing.apiStatus, ApiStatus.failed);
      expect(host.calls, ['start:Sending note.txt · 0%:up', 'stop']);

      host.calls.clear();
      final throwing = OdinNotifier(
        transferHost: host,
        repositoryFactory: (_) => _FakeOdinRepository(
          onPrepareUpload: (_, _) => throw const FileSystemException('gone'),
        ),
      );
      addTearDown(throwing.dispose);
      await throwing.upload([tempFile()]);
      expect(throwing.apiStatus, ApiStatus.failed);
      expect(host.calls, ['start:Sending note.txt · 0%:up', 'stop']);
    });

    test('resumed uploads keep it running until the last ends', () async {
      await locator<core.OdinStorage>().savePendingUploads([
        _makePending(id: _id1, secret: _secret1),
        _makePending(id: _id2, secret: _secret2),
      ]);
      final gates = {_id1: Completer<void>(), _id2: Completer<void>()};
      final notifier = OdinNotifier(
        transferHost: host,
        repositoryFactory: (_) => _FakeOdinRepository(
          onRunUpload: (job, _, _, _) async {
            await gates[job.id]!.future;
            return const core.Failure(
              core.OdinFailure(core.OdinFailureReason.unknown),
            );
          },
        ),
      );
      addTearDown(notifier.dispose);
      await notifier.refreshPendingUploads();

      final runs = [
        for (final u in notifier.pendingItems) notifier.resumeUpload(u),
      ];
      expect(notifier.transfers.activeCount, 2);
      gates[_id1]!.complete();
      await runs.first.catchError((_) => null);
      await pumpEventQueue();
      expect(host.calls, isNot(contains('stop')));

      gates[_id2]!.complete();
      await Future.wait(runs);
      // One upload names its file; two together do not.
      expect(host.calls, [
        'start:Sending sample.txt · 0%:up',
        'update:Sending · 0%:up',
        'update:Sending sample.txt · 0%:up',
        'stop',
      ]);
    });

    test('resumePendingUploads keeps the service up across uploads', () async {
      await locator<core.OdinStorage>().savePendingUploads([
        _makePending(id: _id1, secret: _secret1),
        _makePending(id: _id2, secret: _secret2),
      ]);
      final ran = <String?>[];
      final notifier = OdinNotifier(
        transferHost: host,
        repositoryFactory: (_) => _FakeOdinRepository(
          onRunUpload: (job, _, _, _) async {
            ran.add(job.id);
            await pumpEventQueue();
            return const core.Failure(
              core.OdinFailure(core.OdinFailureReason.unknown),
            );
          },
        ),
      );
      addTearDown(notifier.dispose);

      await notifier.resumePendingUploads();
      expect(ran, [_id1, _id2]);
      expect(host.calls, ['start:Sending · 0%:up', 'stop']);
      expect(notifier.transfers.activeCount, 0);
    });

    test('resumePendingUploads without work never touches the host', () async {
      await locator<core.OdinStorage>().savePendingUploads([
        _makePending(id: _id1, secret: _secret1, finished: true),
      ]);
      final notifier = OdinNotifier(
        transferHost: host,
        repositoryFactory: (_) => _FakeOdinRepository(),
      );
      addTearDown(notifier.dispose);

      await notifier.resumePendingUploads();
      expect(host.calls, isEmpty);
      expect(notifier.transfers.activeCount, 0);
    });

    test('hasForegroundTransfer tracks uploads and downloads only', () async {
      final tmpDir = Directory.systemTemp.createTempSync('odin_fgs_flag_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      await locator<core.OdinStorage>().savePendingUploads([
        _makePending(id: _id2, secret: _secret2),
      ]);
      final uploadStarted = Completer<void>();
      final downloadStarted = Completer<void>();
      final downloadGate = Completer<void>();
      final resumeStarted = Completer<void>();
      final resumeGate = Completer<void>();
      final notifier = OdinNotifier(
        transferHost: host,
        saveDirProvider: () async => tmpDir.path,
        repositoryFactory: (_) => _FakeOdinRepository(
          onRunUpload: (job, _, cancelToken, onJobUpdate) async {
            if (job.id == _id2) {
              resumeStarted.complete();
              await resumeGate.future;
            } else {
              job.id = _id1;
              await onJobUpdate?.call(job);
              uploadStarted.complete();
              await cancelToken!.whenCancel;
            }
            return const core.Failure(
              core.OdinFailure(core.OdinFailureReason.cancelled),
            );
          },
          onDownload: (code, saveDir, _, _, _) async {
            downloadStarted.complete();
            await downloadGate.future;
            return core.Success(
              core.DownloadResult(
                path: '$saveDir/photo.jpg',
                extracted: false,
                info: _sampleFileInfo(),
              ),
            );
          },
        ),
      );
      addTearDown(notifier.dispose);
      expect(notifier.hasForegroundTransfer, isFalse);

      final upload = notifier.upload([tempFile()]);
      await uploadStarted.future;
      expect(notifier.hasForegroundTransfer, isTrue);
      notifier.cancelCurrentRequest();
      await upload;
      expect(notifier.hasForegroundTransfer, isFalse);

      await notifier.refreshPendingUploads();
      final resume = notifier.resumeUpload(
        notifier.pendingItems.firstWhere((u) => u.id == _id2),
      );
      await resumeStarted.future;
      expect(notifier.transfers.activeCount, 1);
      expect(notifier.hasForegroundTransfer, isFalse);
      resumeGate.complete();
      await resume;

      await notifier.lookUp(_sampleLink);
      final download = notifier.download();
      await downloadStarted.future;
      expect(notifier.hasForegroundTransfer, isTrue);
      downloadGate.complete();
      await download;
      expect(notifier.hasForegroundTransfer, isFalse);
    });

    test('a download starts and stops the service, success or not', () async {
      final tmpDir = Directory.systemTemp.createTempSync('odin_fgs_dl_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      var fail = false;
      final notifier = OdinNotifier(
        transferHost: host,
        saveDirProvider: () async => tmpDir.path,
        repositoryFactory: (_) => _FakeOdinRepository(
          onDownload: (code, saveDir, onProgress, _, _) async {
            onProgress?.call(10, 100);
            if (fail) {
              return const core.Failure(
                core.OdinFailure(core.OdinFailureReason.unknown),
              );
            }
            return core.Success(
              core.DownloadResult(
                path: '$saveDir/photo.jpg',
                extracted: false,
                info: _sampleFileInfo(),
              ),
            );
          },
        ),
      );
      addTearDown(notifier.dispose);

      await notifier.lookUp(_sampleLink);
      await notifier.download();
      expect(notifier.downloadResult, isNotNull);
      fail = true;
      await notifier.download();
      expect(notifier.downloadFailure, isNotNull);

      const once = [
        'start:Receiving photo.jpg · 0%:down',
        'update:Receiving photo.jpg · 10%:down',
        'stop',
      ];
      expect(host.calls, [...once, ...once]);
      expectNoSecrets();
    });

    test(
      'download clears hasForegroundTransfer and transfers before notifying listeners',
      () async {
        final tmpDir = Directory.systemTemp.createTempSync('odin_dl_notify_');
        addTearDown(() => tmpDir.deleteSync(recursive: true));
        var fail = false;
        final notifier = OdinNotifier(
          transferHost: host,
          saveDirProvider: () async => tmpDir.path,
          repositoryFactory: (_) => _FakeOdinRepository(
            onDownload: (code, saveDir, _, _, _) async {
              if (fail) {
                return const core.Failure(
                  core.OdinFailure(core.OdinFailureReason.unknown),
                );
              }
              return core.Success(
                core.DownloadResult(
                  path: '$saveDir/photo.jpg',
                  extracted: false,
                  info: _sampleFileInfo(),
                ),
              );
            },
          ),
        );
        addTearDown(notifier.dispose);

        await notifier.lookUp(_sampleLink);

        final snapshots = <(ApiStatus?, bool, int)>[];
        notifier.addListener(() {
          snapshots.add((
            notifier.apiStatus,
            notifier.hasForegroundTransfer,
            notifier.transfers.activeCount,
          ));
        });

        await notifier.download();
        expect(snapshots.map((s) => (s.$1, s.$2)), [
          (ApiStatus.loading, true),
          (ApiStatus.init, false),
        ]);
        expect(snapshots.last.$3, 0);

        snapshots.clear();
        fail = true;
        await notifier.download();
        expect(snapshots.map((s) => (s.$1, s.$2)), [
          (ApiStatus.loading, true),
          (ApiStatus.init, false),
        ]);
        expect(snapshots.last.$3, 0);
      },
    );
  });

  group('pending uploads deletion and persistence safety', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      final envService = EnvironmentService()
        ..setEnvironmentForTesting(
          core.OdinEnvironment(
            apiUrl: 'https://odin.prismwalls.com/',
            apiVersion: 'v3',
            successfulStatusCode: 200,
          ),
        );
      locator.registerSingleton<EnvironmentService>(envService);
      locator.registerSingleton<core.OdinStorage>(OdinStorageImpl());
    });

    test(
      'deletePendingUpload cancels active upload, awaits completion before '
      'abortUpload, tracks isDeleting, and keeps item on abort failure',
      () async {
        final pending = _makePending(id: _id1, secret: _secret1);
        await locator<core.OdinStorage>().savePendingUploads([pending]);

        final events = <String>[];
        final runStarted = Completer<void>();
        final allowRunFinish = Completer<void>();
        var abortShouldFail = true;

        final notifier = OdinNotifier(
          repositoryFactory: (_) => _FakeOdinRepository(
            onRunUpload: (job, _, cancelToken, _) async {
              runStarted.complete();
              await cancelToken!.whenCancel;
              await allowRunFinish.future;
              events.add('runUpload_finished');
              return const core.Failure(
                core.OdinFailure(core.OdinFailureReason.cancelled),
              );
            },
            onAbortUpload: (job, _) async {
              events.add('abortUpload_called');
              if (abortShouldFail) {
                return const core.Failure(
                  core.OdinFailure(core.OdinFailureReason.unknown),
                );
              }
              return const core.Success(null);
            },
          ),
        );
        addTearDown(notifier.dispose);

        await notifier.refreshPendingUploads();
        final item = notifier.pendingItems.single;

        final resumeFuture = notifier.resumeUpload(item);
        await runStarted.future;

        final deleteFuture = notifier.deletePendingUpload(item);
        expect(notifier.isDeleting(item), isTrue);

        // Concurrent duplicate delete is rejected.
        expect(await notifier.deletePendingUpload(item), isFalse);
        await Future<void>.delayed(Duration.zero);
        expect(events, isEmpty);

        allowRunFinish.complete();
        expect(await deleteFuture, isFalse);
        await resumeFuture;

        expect(events, ['runUpload_finished', 'abortUpload_called']);
        expect(notifier.isDeleting(item), isFalse);
        expect(notifier.pendingItems.map((u) => u.id), [_id1]);

        abortShouldFail = false;
        expect(await notifier.deletePendingUpload(item), isTrue);
        expect(notifier.isDeleting(item), isFalse);
        expect(notifier.pendingItems, isEmpty);
      },
    );

    test(
      'deletePendingUpload passes createdAt for a finished upload',
      () async {
        final pending = _makePending(
          id: _id1,
          secret: _secret1,
          finished: true,
        );
        await locator<core.OdinStorage>().savePendingUploads([pending]);
        final seen = <DateTime?>[];
        final notifier = OdinNotifier(
          repositoryFactory: (_) => _FakeOdinRepository(
            onDelete: (_, createdAt, _) async {
              seen.add(createdAt);
              return const core.Success(null);
            },
          ),
        );
        addTearDown(notifier.dispose);
        await notifier.refreshPendingUploads();

        expect(
          await notifier.deletePendingUpload(notifier.pendingItems.single),
          isTrue,
        );
        expect(seen.map((d) => d?.millisecondsSinceEpoch), [
          pending.createdAt.millisecondsSinceEpoch,
        ]);
      },
    );

    test('dispose cancels in-flight deletePendingUpload tokens for finished '
        'and unfinished uploads', () async {
      final finished = _makePending(id: _id1, secret: _secret1, finished: true);
      await locator<core.OdinStorage>().savePendingUploads([finished]);

      final deleteStarted = Completer<void>();
      CancelToken? deleteToken;
      var finishedDisposed = false;
      final finishedNotifier = OdinNotifier(
        repositoryFactory: (_) => _FakeOdinRepository(
          onDelete: (_, _, cancelToken) async {
            deleteToken = cancelToken;
            deleteStarted.complete();
            await cancelToken!.whenCancel;
            return const core.Failure(
              core.OdinFailure(core.OdinFailureReason.cancelled),
            );
          },
        ),
      );
      addTearDown(() {
        if (!finishedDisposed) finishedNotifier.dispose();
      });

      await finishedNotifier.refreshPendingUploads();
      final deleteFuture = finishedNotifier.deletePendingUpload(
        finishedNotifier.pendingItems.single,
      );
      await deleteStarted.future;

      expect(deleteToken, isNotNull);
      expect(deleteToken!.isCancelled, isFalse);

      finishedDisposed = true;
      finishedNotifier.dispose();

      expect(deleteToken!.isCancelled, isTrue);
      expect(await deleteFuture, isFalse);

      final unfinished = _makePending(
        id: _id2,
        secret: _secret2,
        finished: false,
      );
      await locator<core.OdinStorage>().savePendingUploads([unfinished]);

      final abortStarted = Completer<void>();
      CancelToken? abortToken;
      var unfinishedDisposed = false;
      final unfinishedNotifier = OdinNotifier(
        repositoryFactory: (_) => _FakeOdinRepository(
          onAbortUpload: (_, cancelToken) async {
            abortToken = cancelToken;
            abortStarted.complete();
            await cancelToken!.whenCancel;
            return const core.Failure(
              core.OdinFailure(core.OdinFailureReason.cancelled),
            );
          },
        ),
      );
      addTearDown(() {
        if (!unfinishedDisposed) unfinishedNotifier.dispose();
      });

      await unfinishedNotifier.refreshPendingUploads();
      final abortFuture = unfinishedNotifier.deletePendingUpload(
        unfinishedNotifier.pendingItems.single,
      );
      await abortStarted.future;

      expect(abortToken, isNotNull);
      expect(abortToken!.isCancelled, isFalse);

      unfinishedDisposed = true;
      unfinishedNotifier.dispose();

      expect(abortToken!.isCancelled, isTrue);
      expect(await abortFuture, isFalse);
    });

    test(
      'resumePendingUploads skips an upload deleted while an earlier one ran',
      () async {
        final u1 = _makePending(id: _id1, secret: _secret1);
        final u2 = _makePending(id: _id2, secret: _secret2);
        await locator<core.OdinStorage>().savePendingUploads([u1, u2]);

        final resumedIds = <String>[];
        late OdinNotifier notifier;
        notifier = OdinNotifier(
          repositoryFactory: (_) => _FakeOdinRepository(
            onRunUpload: (job, _, _, _) async {
              resumedIds.add(job.id!);
              if (job.id == _id1) {
                await notifier.deletePendingUpload(u2);
              }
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

        await notifier.refreshPendingUploads();
        await notifier.resumePendingUploads();

        expect(resumedIds, [_id1]);
        expect(notifier.pendingItems.map((u) => u.id), [_id1]);
      },
    );

    test('early upload before refreshPendingUploads preserves previously saved '
        'uploads', () async {
      final existing = _makePending(id: _id1, secret: _secret1, finished: true);
      await locator<core.OdinStorage>().savePendingUploads([existing]);

      final tmpDir = Directory.systemTemp.createTempSync('odin_early_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final file = File('${tmpDir.path}/new.txt')..writeAsStringSync('hi');

      final notifier = OdinNotifier(
        repositoryFactory: (_) => _FakeOdinRepository(
          onPrepareUpload: (paths, _) async => core.Success(
            _makeJob(
              id: null,
              secret: _secret2,
              sourcePath: paths.first,
              sourceSize: 0,
            ),
          ),
          onRunUpload: (job, _, _, onJobUpdate) async {
            job
              ..id = _id2
              ..ownerSecret = 'owner-2';
            await onJobUpdate?.call(job);
            return core.Success(
              core.UploadResult(
                code: core.ShareCode(_id2, _secret2),
                ownerSecret: 'owner-2',
                expiresAt: DateTime.now().add(const Duration(hours: 24)),
              ),
            );
          },
        ),
      );
      addTearDown(notifier.dispose);

      // Intentionally upload BEFORE calling refreshPendingUploads().
      await notifier.upload([file]);

      expect(notifier.pendingItems.map((u) => u.id), containsAll([_id1, _id2]));
      final persisted = await locator<core.OdinStorage>().loadPendingUploads();
      expect(persisted.map((u) => u.id), containsAll([_id1, _id2]));
    });
  });

  group('logger secret redaction', () {
    test('redacts share link fragments, bearer tokens, and typed codes', () {
      expect(
        sanitizeLogMessage('GET $_sampleLink failed'),
        'GET https://odin.prismwalls.com/d/$_id1#[REDACTED] failed',
      );
      // ShareCode.parse accepts upper-cased links, so the logger must too.
      expect(
        sanitizeLogMessage('GET HTTPS://ODIN.PRISMWALLS.COM/D/$_id1#SECRET1'),
        'GET HTTPS://ODIN.PRISMWALLS.COM/D/$_id1#[REDACTED]',
      );
      expect(
        sanitizeLogMessage('Authorization: Bearer super_secret_token_99'),
        'Authorization: Bearer [REDACTED]',
      );
      expect(
        sanitizeLogMessage('Typed K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NV in input'),
        'Typed K7QM3XPA-[REDACTED] in input',
      );
      expect(
        sanitizeLogMessage(
          'Plain request id 550e8400-e29b-41d4-a716-446655440000',
        ),
        'Plain request id 550e8400-e29b-41d4-a716-446655440000',
      );
    });
  });

  group('SharingPolicy, download helpers, and UI guards', () {
    test('SharingPolicy tiers match odin-worker tier definitions', () {
      const mib = 1024 * 1024;
      const gib = 1024 * mib;
      expect(SharingPolicy.free.maxBytes, gib);
      expect(SharingPolicy.free.expiryDays, [1]);
      expect(SharingPolicy.week.maxBytes, 5 * gib);
      expect(SharingPolicy.week.expiryDays, [1, 7]);
      expect(SharingPolicy.month.maxBytes, 5 * gib);
      expect(SharingPolicy.month.expiryDays, [1, 7, 30]);
      expect(SharingPolicy.month.maxLabel, '5 GB');
    });

    test('the server can move the free limit, within reason', () {
      addTearDown(() => SharingPolicy.useServerFreeLimit(null));
      const mib = 1024 * 1024;
      expect(SharingPolicy.useServerFreeLimit(500 * mib), isTrue);
      expect(SharingPolicy.free.maxBytes, 500 * mib);
      expect(SharingPolicy.free.maxLabel, '500 MB');
      expect(SharingPolicy.useServerFreeLimit(500 * mib), isFalse);
      expect(SharingPolicy.useServerFreeLimit(1536 * mib), isTrue);
      expect(SharingPolicy.free.maxLabel, '1.5 GB');
      expect(SharingPolicy.month.maxBytes, 5 * 1024 * mib);
      // Missing or absurd values fall back to the built-in limit.
      for (final bad in [null, 0, -1, 9000 * 1024 * mib]) {
        SharingPolicy.useServerFreeLimit(bad);
        expect(SharingPolicy.free.maxLabel, '1 GB', reason: '$bad');
      }
    });

    test('fileInfoSummary and downloadedFiles handle edge cases safely', () {
      expect(
        fileInfoSummary(
          _sampleFileInfo(fileCount: 1, files: const [], size: 2048),
        ),
        '1 file · 2.0 KB',
      );
      expect(
        fileInfoSummary(
          _sampleFileInfo(
            fileCount: 1,
            files: const [
              core.FileEntry(path: r'C:\Users\alice\report.pdf', size: 2048),
            ],
            size: 2048,
          ),
        ),
        'report.pdf · 2.0 KB',
      );
      expect(
        fileInfoSummary(
          _sampleFileInfo(fileCount: 3, files: const [], size: 2048),
        ),
        '3 files · 2.0 KB',
      );

      final missingExtracted = core.DownloadResult(
        path: '/nonexistent/odin_extracted_dir_for_test',
        extracted: true,
        info: _sampleFileInfo(zipped: true),
      );
      expect(downloadedFiles(missingExtracted.path, extracted: true), isEmpty);
    });

    testWidgets('the upload failure button says Back to home', (tester) async {
      tester.view.physicalSize = const Size(1200, 2400);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      final envService = EnvironmentService()
        ..setEnvironmentForTesting(
          core.OdinEnvironment(
            apiUrl: 'https://odin.prismwalls.com/',
            apiVersion: 'v3',
            successfulStatusCode: 200,
          ),
        );
      final notifier = OdinNotifier(
        repositoryFactory: (_) => _FakeOdinRepository(
          onPrepareUpload: (paths, _) async => core.Success(
            _makeJob(id: null, sourcePath: paths.first, sourceSize: 0),
          ),
          onRunUpload: (job, _, _, _) async => const core.Failure(
            core.OdinFailure(core.OdinFailureReason.unknown, message: 'boom'),
          ),
        ),
      );
      final router = AppRouter();
      addTearDown(() {
        router.dispose();
        notifier.dispose();
      });
      locator.registerSingleton<EnvironmentService>(envService);
      locator.registerSingleton<core.OdinStorage>(OdinStorageImpl());
      locator.registerSingleton<OdinNotifier>(notifier);
      locator.registerSingleton<AppRouter>(router);

      await tester.pumpWidget(
        ChangeNotifierProvider<OdinNotifier>.value(
          value: notifier,
          child: MaterialApp(
            theme: ThemeData.dark(),
            home: UploadPage(uploadFiles: [_FakeFile('/virtual/x.txt', 3)]),
          ),
        ),
      );
      await tapSend(tester);
      await tester.pumpAndSettle();

      // An unknown failure can be retried, so it reads as a lost connection.
      expect(find.text('we got cut off'), findsOneWidget);
      expect(find.text('Back to home'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
    });

    testWidgets(
      'desktop UploadPage failure screen renders Back to home without '
      'overflow at 720x512',
      (tester) async {
        tester.view.physicalSize = const Size(720, 512);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final envService = EnvironmentService()
          ..setEnvironmentForTesting(
            core.OdinEnvironment(
              apiUrl: 'https://odin.prismwalls.com/',
              apiVersion: 'v3',
              successfulStatusCode: 200,
            ),
          );
        final notifier = OdinNotifier(
          repositoryFactory: (_) => _FakeOdinRepository(
            onPrepareUpload: (paths, _) async => core.Success(
              _makeJob(id: null, sourcePath: paths.first, sourceSize: 0),
            ),
            onRunUpload: (job, _, _, _) async => const core.Failure(
              core.OdinFailure(core.OdinFailureReason.unknown, message: 'boom'),
            ),
          ),
        );
        final router = AppRouter();
        addTearDown(() {
          router.dispose();
          notifier.dispose();
        });
        locator.registerSingleton<EnvironmentService>(envService);
        locator.registerSingleton<core.OdinStorage>(OdinStorageImpl());
        locator.registerSingleton<OdinNotifier>(notifier);
        locator.registerSingleton<AppRouter>(router);

        await tester.pumpWidget(
          ChangeNotifierProvider<OdinNotifier>.value(
            value: notifier,
            child: MaterialApp(
              theme: ThemeData.dark(),
              home: UploadPage(uploadFiles: [_FakeFile('/virtual/x.txt', 3)]),
            ),
          ),
        );
        await tapSend(tester);
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.byType(FailedBody), findsOneWidget);
        expect(find.text('Back to home'), findsOneWidget);

        final cardRect = tester.getRect(find.byType(FailedBody));
        final labelRect = tester.getRect(find.text('Back to home'));
        expect(labelRect.left, greaterThanOrEqualTo(cardRect.left));
        expect(labelRect.right, lessThanOrEqualTo(cardRect.right));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );

    testWidgets(
      'FailedBody renders Back to home without overflow at 600x512 and '
      'scaled text',
      (tester) async {
        tester.view.physicalSize = const Size(600, 512);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        final notifier = OdinNotifier()
          ..uploadFailure = const core.OdinFailure(
            core.OdinFailureReason.unknown,
            message: 'boom',
          );
        addTearDown(notifier.dispose);

        await tester.pumpWidget(
          ChangeNotifierProvider<OdinNotifier>.value(
            value: notifier,
            child: MaterialApp(
              theme: ThemeData.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (context) => MediaQuery(
                    data: MediaQuery.of(
                      context,
                    ).copyWith(textScaler: const TextScaler.linear(1.3)),
                    child: Builder(
                      builder: (context) {
                        oApp.currentContext = context;
                        return Center(
                          child: FailedBody(color: OColor.withContext(context)),
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.byType(FailedBody), findsOneWidget);
        expect(find.text('Back to home'), findsOneWidget);

        final cardRect = tester.getRect(find.byType(FailedBody));
        final labelRect = tester.getRect(find.text('Back to home'));
        expect(labelRect.left, greaterThanOrEqualTo(cardRect.left));
        expect(labelRect.right, lessThanOrEqualTo(cardRect.right));
      },
    );

    testWidgets(
      'UploadPage does not flash prior ApiStatus.success on frame 1',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 2400);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final file = _FakeFile('/virtual/next.txt', 3);

        final envService = EnvironmentService()
          ..setEnvironmentForTesting(
            core.OdinEnvironment(
              apiUrl: 'https://odin.prismwalls.com/',
              apiVersion: 'v3',
              successfulStatusCode: 200,
            ),
          );
        final uploadStarted = Completer<void>();
        final uploadGate = Completer<void>();
        final notifier = OdinNotifier(
          repositoryFactory: (_) => _FakeOdinRepository(
            onPrepareUpload: (paths, _) async => core.Success(
              _makeJob(
                id: null,
                secret: _secret2,
                sourcePath: paths.first,
                sourceSize: 0,
              ),
            ),
            onRunUpload: (job, _, _, onJobUpdate) async {
              if (!uploadStarted.isCompleted) uploadStarted.complete();
              await uploadGate.future;
              job
                ..id = _id2
                ..ownerSecret = 'owner-2';
              await onJobUpdate?.call(job);
              return core.Success(
                core.UploadResult(
                  code: core.ShareCode(_id2, _secret2),
                  ownerSecret: 'owner-2',
                  expiresAt: DateTime.now().add(const Duration(hours: 24)),
                ),
              );
            },
          ),
        );
        final router = AppRouter();
        addTearDown(() {
          router.dispose();
          notifier.dispose();
        });

        // Simulate stale success state from an earlier upload.
        notifier.uploadResult = core.UploadResult(
          code: core.ShareCode(_id1, _secret1),
          ownerSecret: 'owner-1',
          expiresAt: DateTime.utc(2026, 12, 20),
        );
        notifier.apiStatus = ApiStatus.success;

        locator.registerSingleton<EnvironmentService>(envService);
        locator.registerSingleton<core.OdinStorage>(OdinStorageImpl());
        locator.registerSingleton<OdinNotifier>(notifier);
        locator.registerSingleton<AppRouter>(router);

        await tester.pumpWidget(
          ChangeNotifierProvider<OdinNotifier>.value(
            value: notifier,
            child: MaterialApp(
              theme: ThemeData.dark(),
              home: UploadPage(uploadFiles: [file]),
            ),
          ),
        );

        // Frame 1 (before post-frame callback rebuilds): must show loading,
        // NOT the previous upload's ticket.
        expect(find.byType(LinkTicket), findsNothing);
        expect(find.text('your link is ready'), findsNothing);
        expect(find.text('ready to send'), findsOneWidget);
        await tapSend(tester);
        expect(find.byType(LinkTicket), findsNothing);

        // Pump microtasks so the new upload starts, then complete it.
        await tester.pump();
        expect(uploadStarted.isCompleted, isTrue);
        uploadGate.complete();
        await tester.pumpAndSettle();

        expect(find.byType(LinkTicket), findsOneWidget);
        expect(find.text(core.ShareCode(_id2, _secret2).typed), findsOneWidget);
        expect(find.text(core.ShareCode(_id1, _secret1).typed), findsNothing);
      },
    );

    testWidgets(
      'mobile DownloadPage handles short keyboard viewport without overflow '
      'and disables input while downloading',
      (tester) async {
        // Logical 390x320 simulates mobile screen with soft keyboard open.
        tester.view.physicalSize = const Size(1170, 960);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final envService = EnvironmentService()
          ..setEnvironmentForTesting(
            core.OdinEnvironment(
              apiUrl: 'https://odin.prismwalls.com/',
              apiVersion: 'v3',
              successfulStatusCode: 200,
            ),
          );
        final dlGate = Completer<void>();
        final notifier = OdinNotifier(
          saveDirProvider: () async => Directory.systemTemp.path,
          repositoryFactory: (_) => _FakeOdinRepository(
            onDownload: (code, saveDir, _, cancelToken, _) async {
              await dlGate.future;
              return const core.Failure(
                core.OdinFailure(core.OdinFailureReason.cancelled),
              );
            },
          ),
        );
        final router = AppRouter();
        addTearDown(() {
          router.dispose();
          notifier.dispose();
        });

        locator.registerSingleton<EnvironmentService>(envService);
        locator.registerSingleton<core.OdinStorage>(OdinStorageImpl());
        locator.registerSingleton<OdinNotifier>(notifier);
        locator.registerSingleton<AppRouter>(router);

        await tester.pumpWidget(
          ChangeNotifierProvider<OdinNotifier>.value(
            value: notifier,
            child: MaterialApp(
              theme: ThemeData.dark(),
              home: const DownloadPage(initialCode: _sampleLink),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final dlFuture = notifier.download();
        await tester.pump();

        // A link that opened by itself keeps its raw URL out of sight.
        expect(find.byType(TextField), findsNothing);
        expect(find.text('Cancel'), findsOneWidget);

        notifier.cancelCurrentRequest();
        dlGate.complete();
        await dlFuture;
        await tester.pump();
      },
    );

    testWidgets(
      'PendingUploadsHomeSection shows inline dismissible error notice in '
      'sheet mode when manual resume fails',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final envService = EnvironmentService()
          ..setEnvironmentForTesting(
            core.OdinEnvironment(
              apiUrl: 'https://odin.prismwalls.com/',
              apiVersion: 'v3',
              successfulStatusCode: 200,
            ),
          );
        final storage = OdinStorageImpl();
        await storage.savePendingUploads([
          _makePending(id: _id1, secret: _secret1),
        ]);

        final notifier = OdinNotifier(
          repositoryFactory: (_) => _FakeOdinRepository(
            onRunUpload: (job, _, _, _) async => const core.Failure(
              core.OdinFailure(core.OdinFailureReason.dailyLimit),
            ),
          ),
        );
        addTearDown(notifier.dispose);

        locator.registerSingleton<EnvironmentService>(envService);
        locator.registerSingleton<core.OdinStorage>(storage);
        locator.registerSingleton<OdinNotifier>(notifier);

        await tester.pumpWidget(
          ChangeNotifierProvider<OdinNotifier>.value(
            value: notifier,
            child: MaterialApp(
              theme: ThemeData.dark(),
              home: const LinksPage(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await notifier.refreshPendingUploads(); // Home does this.
        await tester.pump();
        await tester.tap(find.byTooltip(RegExp('^Resume')));
        await tester.pumpAndSettle();

        expect(
          find.textContaining('Everyone on this network shares one free limit'),
          findsOneWidget,
        );
      },
    );
  });

  group('Android transfer Back with AppRouter', () {
    Future<bool> sendPredictiveBack(
      WidgetTester tester, {
      bool commit = true,
    }) async {
      bool? claimed;
      Future<void> send(String method, [Map<String, Object?>? args]) async {
        final data = const StandardMethodCodec().encodeMethodCall(
          MethodCall(method, args),
        );
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'flutter/backgesture',
          data,
          (reply) {
            if (method == 'startBackGesture' && reply != null) {
              claimed =
                  const StandardMethodCodec().decodeEnvelope(reply) as bool?;
            }
          },
        );
        await tester.pump();
      }

      await send('startBackGesture', <String, Object?>{
        'touchOffset': <double>[5.0, 300.0],
        'progress': 0.0,
        'swipeEdge': 0,
      });
      await send('updateBackGestureProgress', <String, Object?>{
        'touchOffset': <double>[120.0, 300.0],
        'progress': 0.5,
        'swipeEdge': 0,
      });
      await send(commit ? 'commitBackGesture' : 'cancelBackGesture');
      return claimed ?? false;
    }

    List<String> captureSystemNavigatorPops(WidgetTester tester) {
      final pops = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'SystemNavigator.pop') {
          pops.add(call.method);
        }
        return null;
      });
      // Odin backgrounds itself through its own channel (moveTaskToBack).
      const transfers = MethodChannel('com.odin.odin/transfers');
      messenger.setMockMethodCallHandler(transfers, (call) async {
        if (call.method == 'background') pops.add(call.method);
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
        messenger.setMockMethodCallHandler(transfers, null);
      });
      return pops;
    }

    testWidgets(
      'UploadPage: predictive back backgrounds while uploading and pops after finish',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 2400);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final envService = EnvironmentService()
          ..setEnvironmentForTesting(
            core.OdinEnvironment(
              apiUrl: 'https://odin.prismwalls.com/',
              apiVersion: 'v3',
              successfulStatusCode: 200,
            ),
          );
        final started = Completer<void>();
        final finishUpload = Completer<void>();
        var cancelled = false;
        final notifier = OdinNotifier(
          repositoryFactory: (_) => _FakeOdinRepository(
            onPrepareUpload: (paths, _) async => core.Success(
              _makeJob(id: null, sourcePath: paths.first, sourceSize: 5),
            ),
            onRunUpload: (job, onProgress, cancelToken, onJobUpdate) async {
              job
                ..id = _id1
                ..ownerSecret = 'owner-1';
              await onJobUpdate?.call(job);
              // Core reports the starting point before the first part.
              onProgress?.call(0, job.ctSize);
              if (!started.isCompleted) started.complete();
              cancelToken!.whenCancel.then((_) {
                cancelled = true;
                if (!finishUpload.isCompleted) finishUpload.complete();
              });
              await finishUpload.future;
              if (cancelToken.isCancelled) {
                return const core.Failure(
                  core.OdinFailure(core.OdinFailureReason.cancelled),
                );
              }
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
        final router = AppRouter();
        addTearDown(() {
          if (!finishUpload.isCompleted) finishUpload.complete();
          router.dispose();
          notifier.dispose();
        });
        locator.registerSingleton<EnvironmentService>(envService);
        locator.registerSingleton<core.OdinStorage>(OdinStorageImpl());
        locator.registerSingleton<OdinNotifier>(notifier);
        locator.registerSingleton<AppRouter>(router);

        final systemPops = captureSystemNavigatorPops(tester);

        await tester.pumpWidget(
          ChangeNotifierProvider<OdinNotifier>.value(
            value: notifier,
            child: MaterialApp.router(
              theme: ThemeData.dark(),
              routerConfig: router.config(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        router.push(UploadRoute(uploadFiles: [_FakeFile('/virtual/a.txt', 5)]));
        await tester.pumpAndSettle();
        await tapSend(tester);
        await tester.pumpAndSettle();
        await started.future;
        await tester.pump();

        expect(find.byType(UploadPage), findsOneWidget);
        expect(notifier.hasForegroundTransfer, isTrue);

        // Predictive back swipe during upload backgrounds instead of popping/cancelling.
        final claimedDuring = await sendPredictiveBack(tester, commit: true);
        await tester.pumpAndSettle();
        expect(claimedDuring, isFalse);
        expect(systemPops, ['background']);
        expect(cancelled, isFalse);
        expect(find.byType(UploadPage), findsOneWidget);

        // Once the upload finishes, predictive back pops back to HomePage.
        finishUpload.complete();
        await tester.pumpAndSettle();
        expect(notifier.hasForegroundTransfer, isFalse);
        expect(find.text('your link is ready'), findsOneWidget);

        final claimedAfter = await sendPredictiveBack(tester, commit: true);
        await tester.pumpAndSettle();
        expect(claimedAfter, isTrue);
        expect(systemPops, ['background']);
        expect(find.byType(UploadPage), findsNothing);
        expect(find.byType(HomePage), findsOneWidget);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'UploadPage: in-app Back keeps sending and Cancel asks, then cancels, on Android',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 2400);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final envService = EnvironmentService()
          ..setEnvironmentForTesting(
            core.OdinEnvironment(
              apiUrl: 'https://odin.prismwalls.com/',
              apiVersion: 'v3',
              successfulStatusCode: 200,
            ),
          );
        late Completer<void> started;
        var cancelCount = 0;
        final notifier = OdinNotifier(
          repositoryFactory: (_) => _FakeOdinRepository(
            onPrepareUpload: (paths, _) async => core.Success(
              _makeJob(id: null, sourcePath: paths.first, sourceSize: 5),
            ),
            onRunUpload: (job, onProgress, cancelToken, onJobUpdate) async {
              job
                ..id = _id1
                ..ownerSecret = 'owner-1';
              await onJobUpdate?.call(job);
              onProgress?.call(0, job.ctSize);
              if (!started.isCompleted) started.complete();
              await cancelToken!.whenCancel;
              cancelCount++;
              return const core.Failure(
                core.OdinFailure(core.OdinFailureReason.cancelled),
              );
            },
          ),
        );
        final router = AppRouter();
        addTearDown(() {
          router.dispose();
          notifier.dispose();
        });
        locator.registerSingleton<EnvironmentService>(envService);
        locator.registerSingleton<core.OdinStorage>(OdinStorageImpl());
        locator.registerSingleton<OdinNotifier>(notifier);
        locator.registerSingleton<AppRouter>(router);

        final systemPops = captureSystemNavigatorPops(tester);

        await tester.pumpWidget(
          ChangeNotifierProvider<OdinNotifier>.value(
            value: notifier,
            child: MaterialApp.router(
              theme: ThemeData.dark(),
              routerConfig: router.config(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Cancel asks first; Keep sending stays, Cancel upload cancels and pops.
        started = Completer<void>();
        router.push(UploadRoute(uploadFiles: [_FakeFile('/virtual/a.txt', 5)]));
        await tester.pumpAndSettle();
        await tapSend(tester);
        await tester.pumpAndSettle();
        await started.future;
        await tester.pump();

        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(find.text('cancel this upload?'), findsOneWidget);
        await tester.tap(find.text('Keep sending'));
        await tester.pumpAndSettle();
        expect(find.byType(UploadPage), findsOneWidget);
        expect(cancelCount, 0);

        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Cancel upload'));
        await tester.pumpAndSettle();
        expect(find.byType(UploadPage), findsNothing);
        expect(find.byType(HomePage), findsOneWidget);
        expect(cancelCount, 1);
        expect(notifier.transfers.activeCount, 0);
        expect(systemPops, isEmpty);

        // The in-app Back arrow pops but the upload keeps going.
        started = Completer<void>();
        router.push(UploadRoute(uploadFiles: [_FakeFile('/virtual/b.txt', 5)]));
        await tester.pumpAndSettle();
        await tapSend(tester);
        await tester.pumpAndSettle();
        await started.future;
        await tester.pump();

        await tester.tap(find.byTooltip('Back'));
        await tester.pumpAndSettle();
        expect(find.byType(UploadPage), findsNothing);
        expect(find.byType(HomePage), findsOneWidget);
        expect(
          find.text('Still sending. You can keep using Odin.'),
          findsOneWidget,
        );
        expect(cancelCount, 1);
        expect(notifier.transfers.activeCount, 1);
        expect(systemPops, isEmpty);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'a share that replaces a finished UploadPage starts the new upload',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 2400);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final envService = EnvironmentService()
          ..setEnvironmentForTesting(
            core.OdinEnvironment(
              apiUrl: 'https://odin.prismwalls.com/',
              apiVersion: 'v3',
              successfulStatusCode: 200,
            ),
          );
        final prepared = <String>[];
        final notifier = OdinNotifier(
          repositoryFactory: (_) => _FakeOdinRepository(
            onPrepareUpload: (paths, _) async {
              prepared.add(paths.first);
              return core.Success(
                _makeJob(id: null, sourcePath: paths.first, sourceSize: 5),
              );
            },
          ),
        );
        final router = AppRouter();
        addTearDown(() {
          router.dispose();
          notifier.dispose();
        });
        locator.registerSingleton<EnvironmentService>(envService);
        locator.registerSingleton<core.OdinStorage>(OdinStorageImpl());
        locator.registerSingleton<OdinNotifier>(notifier);
        locator.registerSingleton<AppRouter>(router);

        await tester.pumpWidget(
          ChangeNotifierProvider<OdinNotifier>.value(
            value: notifier,
            child: MaterialApp.router(
              theme: ThemeData.dark(),
              routerConfig: router.config(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        router.push(sharedUploadRoute([_FakeFile('/virtual/a.txt', 5)]));
        await tester.pumpAndSettle();
        await tapSend(tester);
        await tester.pumpAndSettle();
        expect(prepared, ['/virtual/a.txt']);
        expect(notifier.hasForegroundTransfer, isFalse);

        // A second share while the first result is on screen: the same path
        // main.dart takes (openSharedUpload -> replaceUpload).
        router.replace(sharedUploadRoute([_FakeFile('/virtual/b.txt', 5)]));
        await tester.pumpAndSettle();
        await tapSend(tester);
        await tester.pumpAndSettle();
        expect(prepared, ['/virtual/a.txt', '/virtual/b.txt']);
        expect(find.byType(UploadPage), findsOneWidget);
      },
    );

    testWidgets(
      'DownloadPage: predictive back backgrounds while downloading, pops when idle/done, and in-app Back cancels',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 2400);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final envService = EnvironmentService()
          ..setEnvironmentForTesting(
            core.OdinEnvironment(
              apiUrl: 'https://odin.prismwalls.com/',
              apiVersion: 'v3',
              successfulStatusCode: 200,
            ),
          );
        var dlStarted = Completer<void>();
        var dlFinish = Completer<void>();
        var cancelled = false;
        final notifier = OdinNotifier(
          saveDirProvider: () async => Directory.systemTemp.path,
          repositoryFactory: (_) => _FakeOdinRepository(
            onDownload: (code, saveDir, _, cancelToken, _) async {
              if (!dlStarted.isCompleted) dlStarted.complete();
              cancelToken!.whenCancel.then((_) {
                cancelled = true;
                if (!dlFinish.isCompleted) dlFinish.complete();
              });
              await dlFinish.future;
              if (cancelToken.isCancelled) {
                return const core.Failure(
                  core.OdinFailure(core.OdinFailureReason.cancelled),
                );
              }
              return core.Success(
                core.DownloadResult(
                  path: '$saveDir/photo.jpg',
                  extracted: false,
                  info: _sampleFileInfo(),
                ),
              );
            },
          ),
        );
        final router = AppRouter();
        addTearDown(() {
          if (!dlFinish.isCompleted) dlFinish.complete();
          router.dispose();
          notifier.dispose();
        });
        locator.registerSingleton<EnvironmentService>(envService);
        locator.registerSingleton<core.OdinStorage>(OdinStorageImpl());
        locator.registerSingleton<OdinNotifier>(notifier);
        locator.registerSingleton<AppRouter>(router);

        final systemPops = captureSystemNavigatorPops(tester);

        await tester.pumpWidget(
          ChangeNotifierProvider<OdinNotifier>.value(
            value: notifier,
            child: MaterialApp.router(
              theme: ThemeData.dark(),
              routerConfig: router.config(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Idle DownloadPage: predictive back pops back to HomePage.
        router.push(DownloadRoute(initialCode: _sampleLink));
        await tester.pumpAndSettle();
        expect(find.byType(DownloadPage), findsOneWidget);

        final claimedIdle = await sendPredictiveBack(tester, commit: true);
        await tester.pumpAndSettle();
        expect(claimedIdle, isTrue);
        expect(systemPops, isEmpty);
        expect(find.byType(DownloadPage), findsNothing);

        // Active download on DownloadPage: predictive back backgrounds instead of popping.
        router.push(DownloadRoute(initialCode: _sampleLink));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Download'));
        await tester.pump();
        await dlStarted.future;
        await tester.pump();

        expect(notifier.hasForegroundTransfer, isTrue);
        final claimedActive = await sendPredictiveBack(tester, commit: true);
        await tester.pump();
        expect(claimedActive, isFalse);
        expect(systemPops, ['background']);
        expect(cancelled, isFalse);
        expect(find.byType(DownloadPage), findsOneWidget);

        // In-app Back arrow while downloading cancels and pops.
        await tester.tap(find.byTooltip('Back'));
        await tester.pumpAndSettle();
        expect(find.text('stop downloading?'), findsOneWidget);
        await tester.tap(find.text('Stop'));
        await tester.pumpAndSettle();
        expect(cancelled, isTrue);
        expect(systemPops, ['background']);
        expect(find.byType(DownloadPage), findsNothing);
        expect(find.byType(HomePage), findsOneWidget);

        // After a download completes, predictive back pops cleanly.
        dlStarted = Completer<void>();
        dlFinish = Completer<void>();
        cancelled = false;
        router.push(DownloadRoute(initialCode: _sampleLink));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Download'));
        await tester.pump();
        await dlStarted.future;
        dlFinish.complete();
        await tester.pumpAndSettle();

        expect(find.text('delivered!'), findsOneWidget);
        expect(notifier.hasForegroundTransfer, isFalse);

        final claimedDone = await sendPredictiveBack(tester, commit: true);
        await tester.pumpAndSettle();
        expect(claimedDone, isTrue);
        expect(systemPops, ['background']);
        expect(find.byType(DownloadPage), findsNothing);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'idle DownloadPage Back pops without cancelling a resumed pending upload',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 2400);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final envService = EnvironmentService()
          ..setEnvironmentForTesting(
            core.OdinEnvironment(
              apiUrl: 'https://odin.prismwalls.com/',
              apiVersion: 'v3',
              successfulStatusCode: 200,
            ),
          );
        final storage = OdinStorageImpl();
        await storage.savePendingUploads([
          _makePending(id: _id2, secret: _secret2),
        ]);

        final resumeStarted = Completer<void>();
        final resumeGate = Completer<void>();
        var resumeCancelled = false;
        final notifier = OdinNotifier(
          repositoryFactory: (_) => _FakeOdinRepository(
            onRunUpload: (job, onProgress, cancelToken, _) async {
              onProgress?.call(0, job.ctSize);
              if (!resumeStarted.isCompleted) resumeStarted.complete();
              cancelToken!.whenCancel.then((_) {
                resumeCancelled = true;
                if (!resumeGate.isCompleted) resumeGate.complete();
              });
              await resumeGate.future;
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
        final router = AppRouter();
        addTearDown(() async {
          if (!resumeGate.isCompleted) resumeGate.complete();
          router.dispose();
          notifier.dispose();
        });
        locator.registerSingleton<EnvironmentService>(envService);
        locator.registerSingleton<core.OdinStorage>(storage);
        locator.registerSingleton<OdinNotifier>(notifier);
        locator.registerSingleton<AppRouter>(router);

        final systemPops = captureSystemNavigatorPops(tester);

        await notifier.refreshPendingUploads();
        final resumeFuture = notifier.resumeUpload(
          notifier.pendingItems.single,
        );
        await resumeStarted.future;
        expect(notifier.transfers.activeCount, 1);
        expect(notifier.hasForegroundTransfer, isFalse);

        await tester.pumpWidget(
          ChangeNotifierProvider<OdinNotifier>.value(
            value: notifier,
            child: MaterialApp.router(
              theme: ThemeData.dark(),
              routerConfig: router.config(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        router.push(DownloadRoute());
        await tester.pumpAndSettle();
        expect(find.byType(DownloadPage), findsOneWidget);

        // Predictive back on idle DownloadPage returns to Home without cancelling the resumed upload.
        final claimed = await sendPredictiveBack(tester, commit: true);
        await tester.pumpAndSettle();
        expect(claimed, isTrue);
        expect(systemPops, isEmpty);
        expect(find.byType(DownloadPage), findsNothing);
        expect(find.byType(HomePage), findsOneWidget);
        expect(resumeCancelled, isFalse);
        expect(notifier.transfers.activeCount, 1);

        resumeGate.complete();
        await resumeFuture;
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  });

  group('cancel deletes, downloads move, cached copies expire', () {
    setUp(() {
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
    });

    Directory tempDir(String prefix) {
      final dir = Directory.systemTemp.createTempSync(prefix);
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      return dir;
    }

    test('Cancel aborts the upload on the server and forgets it', () async {
      final copies = tempDir('odin_copies_');
      final picked = File('${copies.path}/note.txt')..writeAsStringSync('hi');
      final started = Completer<void>();
      final aborted = <String?>[];
      final notifier = OdinNotifier(
        cachedCopyRoots: [copies.path],
        repositoryFactory: (_) => _FakeOdinRepository(
          onPrepareUpload: (paths, _) async => core.Success(
            _makeJob(id: null, secret: _secret1, sourcePath: paths.first),
          ),
          onRunUpload: (job, _, cancelToken, onJobUpdate) async {
            job
              ..id = _id1
              ..ownerSecret = 'owner-1';
            await onJobUpdate?.call(job);
            started.complete();
            await cancelToken!.whenCancel;
            return const core.Failure(
              core.OdinFailure(core.OdinFailureReason.cancelled),
            );
          },
          onAbortUpload: (job, _) async {
            aborted.add(job.id);
            return const core.Success(null);
          },
        ),
      );
      addTearDown(notifier.dispose);

      final upload = notifier.upload([picked]);
      await started.future;
      expect(notifier.pendingItems.map((u) => u.id), [_id1]);

      await notifier.cancelUpload();
      await upload;

      expect(aborted, [_id1]);
      expect(notifier.pendingItems, isEmpty);
      expect(await locator<core.OdinStorage>().loadPendingUploads(), isEmpty);
      expect(picked.existsSync(), isFalse, reason: 'cached copy is dropped');
    });

    test(
      'a successful upload drops cached copies but never user files',
      () async {
        final copies = tempDir('odin_copies_');
        final own = tempDir('odin_own_');
        final copy = File('${copies.path}/a.txt')..writeAsStringSync('a');
        final mine = File('${own.path}/b.txt')..writeAsStringSync('b');
        final notifier = OdinNotifier(
          cachedCopyRoots: [copies.path],
          repositoryFactory: (_) => _FakeOdinRepository(),
        );
        addTearDown(notifier.dispose);

        await notifier.upload([copy, mine]);
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(notifier.apiStatus, ApiStatus.success);
        expect(copy.existsSync(), isFalse);
        expect(mine.existsSync(), isTrue);
      },
    );

    Future<OdinNotifier> downloadWith(
      Directory saveDir,
      Future<String?> Function(String path) publish,
    ) async {
      final notifier = OdinNotifier(
        saveDirProvider: () async => saveDir.path,
        publishDownload: publish,
        repositoryFactory: (_) => _FakeOdinRepository(
          onDownload: (code, dir, _, _, _) async {
            final file = File('$dir/photo.jpg')..writeAsStringSync('jpg');
            return core.Success(
              core.DownloadResult(
                path: file.path,
                extracted: false,
                info: _sampleFileInfo(),
              ),
            );
          },
        ),
      );
      addTearDown(notifier.dispose);
      await notifier.lookUp(_sampleLink);
      await notifier.download();
      return notifier;
    }

    test('a finished download moves to the published path', () async {
      final saveDir = tempDir('odin_save_');
      final notifier = await downloadWith(
        saveDir,
        (path) async => '/storage/emulated/0/Download/photo.jpg',
      );
      expect(
        notifier.downloadResult?.path,
        '/storage/emulated/0/Download/photo.jpg',
      );
      expect(File('${saveDir.path}/photo.jpg').existsSync(), isFalse);
    });

    test('a download stays put when publishing is skipped or fails', () async {
      final skipped = tempDir('odin_save_');
      final a = await downloadWith(skipped, (_) async => null);
      expect(a.downloadResult?.path, '${skipped.path}/photo.jpg');
      expect(File('${skipped.path}/photo.jpg').existsSync(), isTrue);

      final failed = tempDir('odin_save_');
      final b = await downloadWith(
        failed,
        (_) async => throw Exception('MediaStore refused'),
      );
      expect(b.downloadResult?.path, '${failed.path}/photo.jpg');
      expect(b.downloadFailure, isNull);
      expect(File('${failed.path}/photo.jpg').existsSync(), isTrue);
    });

    test('sweepOldFiles deletes only old matching files', () async {
      final dir = tempDir('odin_sweep_');
      final now = DateTime.now();
      File make(String name, Duration age) {
        final f = File('${dir.path}/$name')..createSync(recursive: true);
        f.setLastModifiedSync(now.subtract(age));
        return f;
      }

      final old = make('sub/old.bin', const Duration(days: 3));
      final fresh = make('fresh.bin', const Duration(hours: 1));
      final oldPart = make('x.odin-part', const Duration(days: 3));
      final oldNested = make('sub/y.odin-part', const Duration(days: 3));

      expect(
        await sweepOldFiles(
          dir,
          recursive: false,
          where: (f) => f.path.endsWith('.odin-part'),
        ),
        1,
      );
      expect(oldPart.existsSync(), isFalse);
      expect(oldNested.existsSync(), isTrue, reason: 'not recursive');
      expect(old.existsSync(), isTrue, reason: 'filtered out');

      expect(await sweepOldFiles(dir), 2);
      expect(old.existsSync(), isFalse);
      expect(oldNested.existsSync(), isFalse);
      expect(fresh.existsSync(), isTrue);
      expect(await sweepOldFiles(Directory('${dir.path}/missing')), 0);
    });

    test(
      'sweepOldFiles prunes old empty subfolders only when recursive',
      () async {
        final dir = tempDir('odin_sweep_dirs_');
        final nested = Directory('${dir.path}/a/b')
          ..createSync(recursive: true);
        final keep = File('${dir.path}/c/keep.bin')
          ..createSync(recursive: true);
        final later = DateTime.now().add(const Duration(days: 3));

        expect(await sweepOldFiles(dir), 0, reason: 'folders are not old yet');
        expect(nested.existsSync(), isTrue);

        await sweepOldFiles(dir, recursive: false, now: later);
        expect(nested.existsSync(), isTrue, reason: 'flat sweeps keep folders');

        await sweepOldFiles(dir, now: later, where: (_) => false);
        expect(Directory('${dir.path}/a').existsSync(), isFalse);
        expect(keep.existsSync(), isTrue);
        expect(dir.existsSync(), isTrue, reason: 'the root stays');
      },
    );

    test(
      'sweepOldFiles prunes nested and emptied old folders on a real clock without following symlinks',
      () async {
        final dir = tempDir('odin_sweep_real_clock_');
        final externalOld = tempDir('odin_sweep_external_');
        final nestedParent = Directory('${dir.path}/a');
        final nestedChild = Directory('${dir.path}/a/b')
          ..createSync(recursive: true);
        final emptiedDir = Directory('${dir.path}/d')..createSync();
        final oldFile = File('${emptiedDir.path}/old.bin')..createSync();
        final freshDir = Directory('${dir.path}/fresh')..createSync();
        final ancientInFresh = File('${freshDir.path}/ancient.bin')
          ..createSync()
          ..setLastModifiedSync(DateTime(2020));
        final linkOut = Link('${dir.path}/link_out')
          ..createSync(externalOld.path);
        final holder = Directory('${dir.path}/holder')..createSync();
        final dangling = Link('${holder.path}/dangling')
          ..createSync('${dir.path}/does_not_exist');

        final touch = Process.runSync('touch', [
          '-t',
          '202001010000',
          nestedChild.path,
          nestedParent.path,
          oldFile.path,
          emptiedDir.path,
          externalOld.path,
          holder.path,
        ]);
        expect(touch.exitCode, 0, reason: '${touch.stderr}');

        expect(await sweepOldFiles(dir), 2);
        expect(nestedChild.existsSync(), isFalse);
        expect(
          nestedParent.existsSync(),
          isFalse,
          reason: 'deleting child dir must not hide old parent mtime',
        );
        expect(oldFile.existsSync(), isFalse);
        expect(
          emptiedDir.existsSync(),
          isFalse,
          reason: 'deleting old file must not hide old parent mtime',
        );
        expect(ancientInFresh.existsSync(), isFalse);
        expect(
          freshDir.existsSync(),
          isTrue,
          reason: 'fresh folder stays even after its old file is swept',
        );
        expect(externalOld.existsSync(), isTrue, reason: 'never follow links');
        expect(linkOut.existsSync(), isTrue);
        expect(holder.existsSync(), isTrue, reason: 'broken symlink stays');
        expect(
          FileSystemEntity.typeSync(dangling.path, followLinks: false),
          FileSystemEntityType.link,
        );
        expect(dir.existsSync(), isTrue, reason: 'the root stays');

        // A symlinked root keeps both the link and target while pruning inside.
        final realRoot = tempDir('odin_sweep_real_root_');
        final oldSub = Directory('${realRoot.path}/old_sub')..createSync();
        final touchSub = Process.runSync('touch', [
          '-t',
          '202001010000',
          oldSub.path,
        ]);
        expect(touchSub.exitCode, 0, reason: '${touchSub.stderr}');
        final linkParent = tempDir('odin_sweep_link_parent_');
        final linkRoot = Link('${linkParent.path}/root_link')
          ..createSync(realRoot.path);

        await sweepOldFiles(Directory(linkRoot.path));
        expect(oldSub.existsSync(), isFalse);
        expect(realRoot.existsSync(), isTrue);
        expect(
          FileSystemEntity.typeSync(linkRoot.path, followLinks: false),
          FileSystemEntityType.link,
        );
      },
      skip: Platform.isWindows
          ? 'uses POSIX touch -t for directory mtime'
          : null,
    );

    test('isCachedCopy only matches files inside a copy root', () {
      const roots = ['/data/cache/file_picker', '/data/cache/shared'];
      const direct = ['/var/mobile/app/tmp'];
      expect(isCachedCopy('/data/cache/file_picker/1/a.txt', roots), isTrue);
      expect(isCachedCopy('/data/cache/shared/u/b.txt', roots), isTrue);
      expect(isCachedCopy('/data/cache/file_picker2/a.txt', roots), isFalse);
      expect(isCachedCopy('/sdcard/Download/a.txt', roots), isFalse);
      expect(isCachedCopy('/data/cache/file_picker', roots), isFalse);
      expect(
        isCachedCopy('/var/mobile/app/tmp/doc.pdf', roots, directRoots: direct),
        isTrue,
      );
      expect(
        isCachedCopy(
          '/var/mobile/app/tmp/sub/doc.pdf',
          roots,
          directRoots: direct,
        ),
        isFalse,
      );
      expect(
        isCachedCopy('/var/mobile/app/tmp', roots, directRoots: direct),
        isFalse,
      );
    });

    test(
      'Cancel after completion or resetUpload does not delete a finished share',
      () async {
        final deleted = <String>[];
        final notifier = OdinNotifier(
          repositoryFactory: (_) => _FakeOdinRepository(
            onDelete: (id, _, _) async {
              deleted.add(id);
              return const core.Success(null);
            },
          ),
        );
        addTearDown(notifier.dispose);

        final own = tempDir('odin_own_');
        final f1 = File('${own.path}/a.txt')..writeAsStringSync('a');
        final f2 = File('${own.path}/b.txt')..writeAsStringSync('b');

        await notifier.upload([f1]);
        expect(notifier.apiStatus, ApiStatus.success);
        expect(notifier.pendingItems.map((u) => u.id), [_id1]);

        await notifier.cancelUpload();
        expect(deleted, isEmpty);
        expect(notifier.pendingItems.map((u) => u.id), [_id1]);

        notifier.resetUpload([f2]);
        await notifier.cancelUpload();
        expect(deleted, isEmpty);
        expect(notifier.pendingItems.map((u) => u.id), [_id1]);
      },
    );

    test(
      'Cancel at 100% while complete wins the race deletes the share',
      () async {
        final copies = tempDir('odin_copies_');
        final picked = File('${copies.path}/done.txt')..writeAsStringSync('hi');
        final completing = Completer<void>();
        final releaseComplete = Completer<void>();
        final deleted = <String>[];
        final notifier = OdinNotifier(
          cachedCopyRoots: [copies.path],
          repositoryFactory: (_) => _FakeOdinRepository(
            onPrepareUpload: (paths, _) async => core.Success(
              _makeJob(id: null, secret: _secret1, sourcePath: paths.first),
            ),
            onRunUpload: (job, _, cancelToken, onJobUpdate) async {
              job
                ..id = _id1
                ..ownerSecret = 'owner-1';
              await onJobUpdate?.call(job);
              completing.complete();
              await releaseComplete.future;
              return core.Success(
                core.UploadResult(
                  code: core.ShareCode(_id1, _secret1),
                  ownerSecret: 'owner-1',
                  expiresAt: DateTime.now().add(const Duration(hours: 24)),
                ),
              );
            },
            onDelete: (id, _, _) async {
              deleted.add(id);
              return const core.Success(null);
            },
          ),
        );
        addTearDown(notifier.dispose);

        final upload = notifier.upload([picked]);
        await completing.future;

        final cancel = notifier.cancelUpload();
        releaseComplete.complete();
        await Future.wait([upload, cancel]);

        expect(notifier.apiStatus, isNot(ApiStatus.success));
        expect(deleted, [_id1]);
        expect(notifier.pendingItems, isEmpty);
        expect(await locator<core.OdinStorage>().loadPendingUploads(), isEmpty);
        expect(picked.existsSync(), isFalse);
      },
    );

    test(
      'double-tap Cancel and a new upload starting while Cancel settles do not touch the new upload',
      () async {
        final own = tempDir('odin_own_');
        final f1 = File('${own.path}/1.txt')..writeAsStringSync('1');
        final f2 = File('${own.path}/2.txt')..writeAsStringSync('2');
        final firstStarted = Completer<void>();
        final releaseFirst = Completer<void>();
        final secondStarted = Completer<void>();
        final releaseSecond = Completer<void>();
        final aborted = <String?>[];
        var runCount = 0;

        final notifier = OdinNotifier(
          repositoryFactory: (_) => _FakeOdinRepository(
            onPrepareUpload: (paths, _) async {
              final first = paths.first == f1.path;
              return core.Success(
                _makeJob(
                  id: null,
                  secret: first ? _secret1 : _secret2,
                  sourcePath: paths.first,
                ),
              );
            },
            onRunUpload: (job, _, cancelToken, onJobUpdate) async {
              final n = ++runCount;
              job
                ..id = n == 1 ? _id1 : _id2
                ..ownerSecret = 'owner-$n';
              await onJobUpdate?.call(job);
              if (n == 1) {
                firstStarted.complete();
                await cancelToken!.whenCancel;
                await releaseFirst.future;
                return const core.Failure(
                  core.OdinFailure(core.OdinFailureReason.cancelled),
                );
              }
              secondStarted.complete();
              await releaseSecond.future;
              return core.Success(
                core.UploadResult(
                  code: core.ShareCode(_id2, _secret2),
                  ownerSecret: 'owner-2',
                  expiresAt: DateTime.now().add(const Duration(hours: 24)),
                ),
              );
            },
            onAbortUpload: (job, _) async {
              aborted.add(job.id);
              return const core.Success(null);
            },
          ),
        );
        addTearDown(notifier.dispose);

        final upload1 = notifier.upload([f1]);
        await firstStarted.future;

        final cancel1 = notifier.cancelUpload();
        final cancelDoubleTap = notifier.cancelUpload();

        // Start Upload #2 before Upload #1's cancel finishes unwinding.
        final upload2 = notifier.upload([f2]);
        await secondStarted.future;

        releaseFirst.complete();
        await Future.wait([upload1, cancel1, cancelDoubleTap]);

        expect(aborted, [_id1]);
        expect(notifier.pendingItems.map((u) => u.id), [_id2]);
        expect(notifier.apiStatus, ApiStatus.loading);

        releaseSecond.complete();
        await upload2;
        expect(notifier.apiStatus, ApiStatus.success);
        expect(notifier.pendingItems.map((u) => u.id), [_id2]);
      },
    );

    test(
      'Cancel during init after server assigns an id (without onJobUpdate) aborts and cleans temp zip',
      () async {
        final copies = tempDir('odin_copies_');
        final picked = File('${copies.path}/a.txt')..writeAsStringSync('a');
        final zip = File('${copies.path}/odin_upload_temp.zip')
          ..writeAsStringSync('zip');
        final inInit = Completer<void>();
        final aborted = <String?>[];

        final notifier = OdinNotifier(
          cachedCopyRoots: [copies.path],
          repositoryFactory: (_) => _FakeOdinRepository(
            onPrepareUpload: (paths, _) async => core.Success(
              core.UploadJob(
                sourcePath: zip.path,
                isTempZip: true,
                sourceSize: 3,
                sourceMtimeMs: 1700000000000,
                secret: _secret1,
                salt: List<int>.filled(16, 7),
                expiryDays: 1,
                ctSize: 35,
                partCount: 1,
                manifest: const {},
                fileSummary: '2 files',
              ),
            ),
            onRunUpload: (job, _, cancelToken, onJobUpdate) async {
              inInit.complete();
              await cancelToken!.whenCancel;
              // Simulate POST /api/v3/uploads returning 200 right as cancel
              // fired so jobChanged() skipped onJobUpdate.
              job
                ..id = _id1
                ..ownerSecret = 'owner-1';
              return const core.Failure(
                core.OdinFailure(core.OdinFailureReason.cancelled),
              );
            },
            onAbortUpload: (job, _) async {
              aborted.add(job.id);
              return const core.Success(null);
            },
          ),
        );
        addTearDown(notifier.dispose);

        final upload = notifier.upload([picked]);
        await inInit.future;

        await notifier.cancelUpload();
        await upload;

        expect(aborted, [_id1]);
        expect(zip.existsSync(), isFalse);
        expect(picked.existsSync(), isFalse);
        expect(notifier.pendingItems, isEmpty);
      },
    );

    test(
      'Cancel forgets locally before server DELETE finishes and stays forgotten offline',
      () async {
        final copies = tempDir('odin_copies_');
        final picked = File('${copies.path}/secret.txt')
          ..writeAsStringSync('s');
        final started = Completer<void>();
        final abortStarted = Completer<void>();
        final releaseAbort = Completer<void>();

        final notifier = OdinNotifier(
          cachedCopyRoots: [copies.path],
          repositoryFactory: (_) => _FakeOdinRepository(
            onPrepareUpload: (paths, _) async => core.Success(
              _makeJob(id: null, secret: _secret1, sourcePath: paths.first),
            ),
            onRunUpload: (job, _, cancelToken, onJobUpdate) async {
              job
                ..id = _id1
                ..ownerSecret = 'owner-1';
              await onJobUpdate?.call(job);
              started.complete();
              await cancelToken!.whenCancel;
              return const core.Failure(
                core.OdinFailure(core.OdinFailureReason.cancelled),
              );
            },
            onAbortUpload: (job, _) async {
              abortStarted.complete();
              await releaseAbort.future;
              return const core.Failure(
                core.OdinFailure(core.OdinFailureReason.unknown),
              );
            },
          ),
        );
        addTearDown(notifier.dispose);

        final upload = notifier.upload([picked]);
        await started.future;
        expect(
          await locator<core.OdinStorage>().loadPendingUploads(),
          hasLength(1),
        );

        final cancel = notifier.cancelUpload();
        await abortStarted.future;

        // Already removed from storage before server DELETE completes: killing
        // the app here will never resurrect and auto-resume the upload.
        expect(notifier.pendingItems, isEmpty);
        expect(await locator<core.OdinStorage>().loadPendingUploads(), isEmpty);

        releaseAbort.complete();
        await Future.wait([upload, cancel]);

        expect(notifier.pendingItems, isEmpty);
        expect(await locator<core.OdinStorage>().loadPendingUploads(), isEmpty);
        expect(picked.existsSync(), isFalse);
      },
    );

    test(
      'success and Cancel keep a cached copy still needed by another paused or resuming upload',
      () async {
        final copies = tempDir('odin_copies_');
        final picked = File('${copies.path}/shared.pdf')
          ..writeAsStringSync('pdf');
        final firstStarted = Completer<void>();
        final resumeStarted = Completer<void>();
        final releaseResume = Completer<void>();
        final thirdStarted = Completer<void>();
        var call = 0;

        final notifier = OdinNotifier(
          cachedCopyRoots: [copies.path],
          repositoryFactory: (_) => _FakeOdinRepository(
            onPrepareUpload: (paths, _) async => core.Success(
              _makeJob(id: null, secret: _secret1, sourcePath: paths.first),
            ),
            onRunUpload: (job, _, cancelToken, onJobUpdate) async {
              final n = ++call;
              if (n == 1) {
                job
                  ..id = _id1
                  ..ownerSecret = 'owner-1';
                await onJobUpdate?.call(job);
                firstStarted.complete();
                await cancelToken!.whenCancel;
                return const core.Failure(
                  core.OdinFailure(core.OdinFailureReason.cancelled),
                );
              }
              if (n == 2) {
                // Second upload with the same cached file succeeds.
                job
                  ..id = _id2
                  ..ownerSecret = 'owner-2';
                await onJobUpdate?.call(job);
                return core.Success(
                  core.UploadResult(
                    code: core.ShareCode(_id2, _secret2),
                    ownerSecret: 'owner-2',
                    expiresAt: DateTime.now().add(const Duration(hours: 24)),
                  ),
                );
              }
              if (n == 3) {
                // Resume of Upload #1 runs in the background.
                resumeStarted.complete();
                await releaseResume.future;
                return core.Success(
                  core.UploadResult(
                    code: core.ShareCode(_id1, _secret1),
                    ownerSecret: 'owner-1',
                    expiresAt: DateTime.now().add(const Duration(hours: 24)),
                  ),
                );
              }
              // Upload #3 with the same cached file is cancelled while #1 resumes.
              job
                ..id = 'N9SP5ZRC'
                ..ownerSecret = 'owner-3';
              await onJobUpdate?.call(job);
              thirdStarted.complete();
              await cancelToken!.whenCancel;
              return const core.Failure(
                core.OdinFailure(core.OdinFailureReason.cancelled),
              );
            },
          ),
        );
        addTearDown(notifier.dispose);

        // Pause Upload #1 (Back arrow) so it stays in pendingItems.
        final upload1 = notifier.upload([picked]);
        await firstStarted.future;
        notifier.cancelCurrentRequest();
        await upload1;
        expect(picked.existsSync(), isTrue);

        // Upload #2 succeeds with the same file: must NOT delete Upload #1's copy.
        await notifier.upload([picked]);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(notifier.apiStatus, ApiStatus.success);
        expect(picked.existsSync(), isTrue);

        // Resume Upload #1, and cancel Upload #3 with the same file while #1 runs.
        final paused1 = notifier.pendingItems.firstWhere((u) => u.id == _id1);
        final resume = notifier.resumeUpload(paused1);
        await resumeStarted.future;

        final upload3 = notifier.upload([picked]);
        await thirdStarted.future;
        await notifier.cancelUpload();
        await upload3;
        expect(picked.existsSync(), isTrue);

        // Once Upload #1 finishes resuming, nothing needs the copy anymore.
        releaseResume.complete();
        await resume;
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(picked.existsSync(), isFalse);
      },
    );

    test(
      'sweepCaches protects old files needed by pending uploads and sweeps directRoots non-recursively',
      () async {
        final direct = tempDir('odin_ios_tmp_');
        final saveDir = tempDir('odin_save_');
        final oldTime = DateTime.now().subtract(const Duration(days: 5));

        final referenced = File('${direct.path}/old_2023.pdf')
          ..writeAsStringSync('keep')
          ..setLastModifiedSync(oldTime);
        final orphan = File('${direct.path}/old_orphan.pdf')
          ..writeAsStringSync('drop')
          ..setLastModifiedSync(oldTime);
        final nested = File('${direct.path}/com.apple.sys/state.db')
          ..createSync(recursive: true)
          ..writeAsStringSync('sys')
          ..setLastModifiedSync(oldTime);

        final storage = locator<core.OdinStorage>();
        await storage.savePendingUploads([
          core.PendingUpload(
            id: _id1,
            code: core.ShareCode(_id1, _secret1),
            ownerSecret: 'owner-1',
            expiresAt: DateTime.now().add(const Duration(hours: 12)),
            createdAt: DateTime.now(),
            fileSummary: 'old_2023.pdf',
            job: _makeJob(sourcePath: referenced.path),
          ),
        ]);

        final notifier = OdinNotifier(
          saveDirProvider: () async => saveDir.path,
          directCopyRoots: [direct.path],
          repositoryFactory: (_) => _FakeOdinRepository(),
        );
        addTearDown(notifier.dispose);

        await notifier.sweepCaches(systemTemp: direct);

        expect(
          referenced.existsSync(),
          isTrue,
          reason: 'referenced by a pending upload despite old mtime',
        );
        expect(orphan.existsSync(), isFalse);
        expect(
          nested.existsSync(),
          isTrue,
          reason: 'direct roots (iOS tmp/) are never swept recursively',
        );
      },
    );

    test(
      'defaultCopyRoots never returns temp roots on desktop or web',
      () async {
        var tempCalled = false;
        Future<String?> fakeTemp() async {
          tempCalled = true;
          return '/tmp';
        }

        final desktop = await defaultCopyRoots(
          isWeb: false,
          isAndroid: false,
          isIOS: false,
          temporaryDir: fakeTemp,
          systemTempPath: () => '/tmp',
        );
        expect(desktop.recursive, isEmpty);
        expect(desktop.direct, isEmpty);
        expect(tempCalled, isFalse);

        final web = await defaultCopyRoots(
          isWeb: true,
          isAndroid: true,
          isIOS: true,
          temporaryDir: fakeTemp,
          systemTempPath: () => '/tmp',
        );
        expect(web.recursive, isEmpty);
        expect(web.direct, isEmpty);

        final android = await defaultCopyRoots(
          isWeb: false,
          isAndroid: true,
          isIOS: false,
          temporaryDir: () async => '/data/user/0/com.odin.odin/cache',
          systemTempPath: () => '/tmp',
        );
        expect(android.recursive, [
          '/data/user/0/com.odin.odin/cache/file_picker',
          '/data/user/0/com.odin.odin/cache/shared',
        ]);
        // Camera captures land right in the cache folder.
        expect(android.direct, ['/data/user/0/com.odin.odin/cache']);

        final ios = await defaultCopyRoots(
          isWeb: false,
          isAndroid: false,
          isIOS: true,
          temporaryDir: fakeTemp,
          systemTempPath: () => '/private/var/mobile/tmp',
        );
        expect(ios.recursive, [
          '/private/var/mobile/tmp/picked',
          '/private/var/mobile/tmp/shared',
        ]);
        expect(ios.direct, ['/private/var/mobile/tmp']);
      },
    );

    test('cached folders are deleted recursively unless an upload still needs '
        'them or a file inside them', () async {
      final root = tempDir('odin_picked_');
      final picked = Directory('${root.path}/picked')..createSync();
      final free = Directory('${picked.path}/uuid1/Holiday')
        ..createSync(recursive: true);
      File('${free.path}/a.jpg').writeAsStringSync('photo');
      final kept = Directory('${picked.path}/uuid2/Trip')
        ..createSync(recursive: true);
      final keptChild = File('${kept.path}/b.jpg')..writeAsStringSync('pic');
      final keptExact = Directory('${picked.path}/uuid3/Docs')
        ..createSync(recursive: true);
      File('${keptExact.path}/c.pdf').writeAsStringSync('pdf');
      final outside = Directory('${root.path}/UserDocs')..createSync();
      File('${outside.path}/keep.txt').writeAsStringSync('user');

      final storage = locator<core.OdinStorage>();
      await storage.savePendingUploads([
        core.PendingUpload(
          id: _id1,
          code: core.ShareCode(_id1, _secret1),
          ownerSecret: 'owner',
          expiresAt: DateTime.now().add(const Duration(hours: 12)),
          createdAt: DateTime.now(),
          fileSummary: 'Trip',
          job: core.UploadJob(
            sourcePath: keptChild.path,
            isTempZip: false,
            sourceSize: 3,
            sourceMtimeMs: 0,
            secret: _secret1,
            salt: List.filled(16, 1),
            expiryDays: 1,
            ctSize: 35,
            partCount: 1,
            manifest: const {},
            id: _id1,
            ownerSecret: 'owner',
            uploadToken: 'tok',
          ),
        ),
        core.PendingUpload(
          id: _id2,
          code: core.ShareCode(_id2, _secret2),
          ownerSecret: 'owner',
          expiresAt: DateTime.now().add(const Duration(hours: 12)),
          createdAt: DateTime.now(),
          fileSummary: 'Docs',
          job: core.UploadJob(
            sourcePath: keptExact.path,
            isTempZip: false,
            sourceSize: 3,
            sourceMtimeMs: 0,
            secret: _secret2,
            salt: List.filled(16, 2),
            expiryDays: 1,
            ctSize: 35,
            partCount: 1,
            manifest: const {},
            id: _id2,
            ownerSecret: 'owner',
            uploadToken: 'tok',
          ),
        ),
      ]);

      final notifier = OdinNotifier(
        cachedCopyRoots: [picked.path],
        directCopyRoots: const [],
      );
      addTearDown(notifier.dispose);

      await notifier.discardSharedCopies([
        File(free.path),
        File(kept.path),
        File(keptExact.path),
        File(outside.path),
      ]);

      expect(free.existsSync(), isFalse);
      expect(kept.existsSync(), isTrue);
      expect(keptExact.existsSync(), isTrue);
      expect(outside.existsSync(), isTrue);

      // A successful upload deletes its cached folder copy too.
      final sent = Directory('${picked.path}/uuid4/SentFolder')
        ..createSync(recursive: true);
      File('${sent.path}/file.txt').writeAsStringSync('done');
      final uploader = OdinNotifier(
        cachedCopyRoots: [picked.path],
        directCopyRoots: const [],
        repositoryFactory: (_) => _FakeOdinRepository(
          onRunUpload: (job, _, _, _) async => core.Success(
            core.UploadResult(
              code: core.ShareCode(_id1, _secret1),
              ownerSecret: 'owner',
              expiresAt: DateTime.now().add(const Duration(hours: 24)),
            ),
          ),
        ),
      );
      addTearDown(uploader.dispose);
      await uploader.upload([File(sent.path)]);
      await pumpEventQueue();
      expect(sent.existsSync(), isFalse);
    });

    test(
      'a download stays put when publish returns the same path or empty string',
      () async {
        final sameDir = tempDir('odin_save_');
        final same = await downloadWith(sameDir, (path) async => path);
        expect(same.downloadResult?.path, '${sameDir.path}/photo.jpg');
        expect(File('${sameDir.path}/photo.jpg').existsSync(), isTrue);

        final emptyDir = tempDir('odin_save_');
        final empty = await downloadWith(emptyDir, (_) async => '');
        expect(empty.downloadResult?.path, '${emptyDir.path}/photo.jpg');
        expect(File('${emptyDir.path}/photo.jpg').existsSync(), isTrue);
      },
    );

    testWidgets(
      'openPublishedDownload and sharePublishedDownload use the Android downloads channel',
      (tester) async {
        const channel = MethodChannel('test/odin_downloads');
        final messenger = tester.binding.defaultBinaryMessenger;
        final calls = <MethodCall>[];
        Object? response = true;
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (response case final Exception e) throw e;
          return response;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

        // Non-Android or non-Downloads paths bypass the channel.
        expect(
          await OdinNotifier.openPublishedDownload(
            '/storage/emulated/0/Download/photo.jpg',
            extracted: false,
            isAndroid: false,
            channel: channel,
          ),
          isNull,
        );
        expect(
          await OdinNotifier.openPublishedDownload(
            '/storage/emulated/0/Android/data/com.odin.odin/files/photo.jpg',
            extracted: false,
            isAndroid: true,
            channel: channel,
          ),
          isNull,
        );
        expect(calls, isEmpty);

        // Published Android file: handled via MediaStore without OpenFilex.
        expect(
          await OdinNotifier.openPublishedDownload(
            '/storage/emulated/0/Download/photo.jpg',
            extracted: false,
            isAndroid: true,
            channel: channel,
          ),
          '',
        );
        expect(
          await OdinNotifier.sharePublishedDownload(
            '/storage/emulated/0/Download/photos',
            extracted: true,
            isAndroid: true,
            channel: channel,
          ),
          isTrue,
        );
        expect(
          [
            for (final c in calls) {'method': c.method, 'args': c.arguments},
          ],
          [
            {
              'method': 'open',
              'args': {
                'path': '/storage/emulated/0/Download/photo.jpg',
                'extracted': false,
              },
            },
            {
              'method': 'share',
              'args': {
                'path': '/storage/emulated/0/Download/photos',
                'extracted': true,
              },
            },
          ],
        );

        // Native error surfaces message; missing plugin falls back.
        response = PlatformException(code: 'open', message: 'No app found.');
        expect(
          await OdinNotifier.openPublishedDownload(
            '/storage/emulated/0/Download/photo.jpg',
            extracted: false,
            isAndroid: true,
            channel: channel,
          ),
          'No app found.',
        );
        response = MissingPluginException();
        expect(
          await OdinNotifier.openPublishedDownload(
            '/storage/emulated/0/Download/photo.jpg',
            extracted: false,
            isAndroid: true,
            channel: channel,
          ),
          isNull,
        );
        expect(
          await OdinNotifier.sharePublishedDownload(
            '/storage/emulated/0/Download/photo.jpg',
            extracted: false,
            isAndroid: true,
            channel: channel,
          ),
          isFalse,
        );
      },
    );
  });
}

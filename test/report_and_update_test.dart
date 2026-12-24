import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/constants/theme.dart';
import 'package:odin/main.dart';
import 'package:odin/pages/download/view.dart';
import 'package:odin/pages/download/widgets/report_sheet.dart';
import 'package:odin/pages/home/home_page.dart';
import 'package:odin/pages/update/update_required_page.dart';
import 'package:odin/pages/upload/view.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/odin_storage_impl.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _id = 'K7QM3XPA';
const _secret = '7XK2QF9MPR4TW8ZDH3NV';
const _link = 'https://odin.prismwalls.com/d/$_id#$_secret';

class _Repo extends Fake implements core.OdinRepository {
  _Repo({
    this.reportResult,
    this.minVersion,
    this.configResult,
    this.runUploadResult,
  });

  final core.Result<void, core.OdinFailure>? reportResult;
  final String? minVersion;
  final core.Result<core.RemoteConfig, core.OdinFailure>? configResult;
  final core.Result<core.UploadResult, core.OdinFailure>? runUploadResult;
  final reports = <Map<String, Object?>>[];

  @override
  Future<core.Result<core.FileInfo, core.OdinFailure>> fetchInfo(
    core.ShareCode code, {
    CancelToken? cancelToken,
  }) async => core.Success(
    core.FileInfo(
      name: 'photo.jpg',
      size: 2048,
      zipped: false,
      fileCount: 1,
      files: [core.FileEntry(path: 'photo.jpg', size: 2048)],
      ctSize: 2080,
      expiresAt: DateTime.utc(2026, 12, 20),
    ),
  );

  @override
  Future<core.Result<void, core.OdinFailure>> reportFile({
    required String id,
    required core.ReportReason reason,
    String? details,
    String? contact,
    String? link,
    CancelToken? cancelToken,
  }) async {
    reports.add({
      'id': id,
      'reason': reason,
      'details': details,
      'contact': contact,
      'link': link,
    });
    return reportResult ?? const core.Success(null);
  }

  @override
  Future<core.Result<core.RemoteConfig, core.OdinFailure>> getConfig({
    Duration timeout = const Duration(seconds: 5),
    CancelToken? cancelToken,
  }) async =>
      configResult ??
      core.Success(core.RemoteConfig(minAppVersion: minVersion));

  @override
  Future<core.Result<core.UploadJob, core.OdinFailure>> prepareUpload(
    List<String> inputPaths, {
    CancelToken? cancelToken,
    int expiryDays = 1,
    Directory? tempDirectory,
  }) async {
    final file = File(inputPaths.first);
    final stat = await file.stat();
    return core.Success(
      core.UploadJob(
        sourcePath: file.path,
        isTempZip: false,
        sourceSize: stat.size,
        sourceMtimeMs: stat.modified.millisecondsSinceEpoch,
        secret: _secret,
        salt: List<int>.filled(16, 1),
        expiryDays: expiryDays,
        ctSize: core.ctLen(stat.size),
        partCount: 1,
        manifest: const <String, Object?>{},
        fileSummary: 'a.txt',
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
  }) async =>
      runUploadResult ??
      const core.Failure(
        core.OdinFailure(
          core.OdinFailureReason.updateRequired,
          statusCode: 426,
        ),
      );

  @override
  Future<core.Result<void, core.OdinFailure>> abortUpload(
    core.UploadJob job, {
    CancelToken? cancelToken,
  }) async => const core.Success(null);

  @override
  void close() {}
}

Future<OdinNotifier> _setup(
  _Repo repo, {
  String appVersion = '2.0.1',
  bool registerTheme = false,
}) async {
  SharedPreferences.setMockInitialValues({});
  final env = EnvironmentService()
    ..setEnvironmentForTesting(
      core.OdinEnvironment(
        apiUrl: 'https://odin.prismwalls.com/',
        apiVersion: 'v3',
        successfulStatusCode: 200,
      ),
    );
  final notifier = OdinNotifier(
    repositoryFactory: (_) => repo,
    appVersion: () => appVersion,
  );
  locator.registerSingleton<EnvironmentService>(env);
  locator.registerSingleton<core.OdinStorage>(OdinStorageImpl());
  locator.registerSingleton<OdinNotifier>(notifier);
  locator.registerSingleton<AppRouter>(AppRouter());
  if (registerTheme) {
    locator.registerSingleton<OColor>(OColor());
    locator.registerSingleton<OTheme>(OTheme());
  }
  return notifier;
}

Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 3; i++) {
    await tester.pump(const Duration(milliseconds: 400));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async => locator.reset());
  tearDown(() async => locator.reset());

  for (final mobile in [true, false]) {
    testWidgets(
      'report from the ${mobile ? 'mobile' : 'desktop'} receive page',
      (tester) async {
        tester.view.physicalSize = mobile
            ? const Size(1170, 2400)
            : const Size(2400, 1600);
        tester.view.devicePixelRatio = mobile ? 3 : 2;
        addTearDown(tester.view.reset);
        final repo = _Repo();
        final notifier = await _setup(repo);
        addTearDown(notifier.dispose);

        await tester.pumpWidget(
          ChangeNotifierProvider<OdinNotifier>.value(
            value: notifier,
            child: MaterialApp(
              theme: ThemeData.dark(),
              home: const Scaffold(body: DownloadPage()),
            ),
          ),
        );
        await tester.pumpAndSettle();
        // Nothing to report until a valid link is open.
        expect(find.text(mobile ? 'Report' : 'Report this file'), findsNothing);

        await tester.enterText(find.byType(TextField), _link);
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pumpAndSettle();
        await tester.tap(find.text(mobile ? 'Report' : 'Report this file'));
        await tester.pumpAndSettle();

        expect(find.text('what’s wrong?'), findsOneWidget);
        for (final label in [
          'Illegal content',
          'Child sexual abuse material',
          'Malware or phishing',
          'Copyright infringement',
          'Harassment',
          'Something else',
          'Include the link',
        ]) {
          expect(find.text(label), findsOneWidget, reason: label);
        }
        expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
        // Send stays off until a reason is picked.
        expect(
          tester
              .widget<ElevatedButton>(
                find.widgetWithText(ElevatedButton, 'Send report'),
              )
              .onPressed,
          isNull,
        );

        await tester.tap(find.text('Malware or phishing'));
        await tester.pump();
        await tester.enterText(
          find.widgetWithText(TextField, 'Details (optional)'),
          'bad',
        );
        await tester.tap(find.text('Send report'));
        await tester.pumpAndSettle();

        expect(repo.reports.single['id'], _id);
        expect(repo.reports.single['reason'], core.ReportReason.malware);
        expect(repo.reports.single['details'], 'bad');
        expect(repo.reports.single['link'], _link);
        expect(find.text('Report sent. Thank you.'), findsOneWidget);
      },
    );
  }

  testWidgets('switching the key off sends no link, and an error shows', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1170, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final repo = _Repo(
      reportResult: const core.Failure(
        core.OdinFailure(core.OdinFailureReason.notFound),
      ),
    );
    final notifier = await _setup(repo);
    addTearDown(notifier.dispose);
    await notifier.lookUp(_link);

    await tester.pumpWidget(
      ChangeNotifierProvider<OdinNotifier>.value(
        value: notifier,
        child: MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showReportSheet(context),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Switch));
    await tester.tap(find.text('Harassment'));
    await tester.pump();
    await tester.tap(find.text('Send report'));
    await tester.pumpAndSettle();

    expect(repo.reports.single['link'], isNull);
    expect(find.textContaining('no longer available'), findsOneWidget);
  });

  group('forced update', () {
    for (final c in [
      (
        name: 'older version flags update',
        app: '2.0.0',
        min: '2.0.1',
        want: true,
      ),
      (
        name: 'matching version allows',
        app: '2.0.1',
        min: '2.0.1',
        want: false,
      ),
      (
        name: 'prerelease below release flags update',
        app: '2.0.1-rc.1',
        min: '2.0.1',
        want: true,
      ),
      (
        name: 'pre-boot 0.0.0 never false-locks',
        app: '0.0.0',
        min: '2.0.1',
        want: false,
      ),
      (name: 'null minVersion allows', app: '2.0.1', min: null, want: false),
    ]) {
      test('checkMinVersion: ${c.name}', () async {
        final notifier = await _setup(
          _Repo(minVersion: c.min),
          appVersion: c.app,
        );
        addTearDown(notifier.dispose);
        await notifier.checkMinVersion();
        expect(notifier.updateRequired, c.want);
      });
    }

    test('the boot check takes the free limit from the server and tells the '
        'screens', () async {
      addTearDown(() => SharingPolicy.useServerFreeLimit(null));
      final notifier = await _setup(
        _Repo(
          configResult: const core.Success(
            core.RemoteConfig(freeMaxBytes: 500 * 1024 * 1024),
          ),
        ),
        appVersion: '2.4.0',
      );
      addTearDown(notifier.dispose);
      var told = 0;
      notifier.addListener(() => told++);
      await notifier.checkMinVersion();
      expect(SharingPolicy.free.maxLabel, '500 MB');
      expect(told, 1);
    });

    test('checkMinVersion: getConfig failure allows', () async {
      final notifier = await _setup(
        _Repo(
          configResult: const core.Failure(
            core.OdinFailure(
              core.OdinFailureReason.unknown,
              message: 'offline',
            ),
          ),
        ),
        appVersion: '2.0.0',
      );
      addTearDown(notifier.dispose);
      await notifier.checkMinVersion();
      expect(notifier.updateRequired, isFalse);
    });

    const update426 = core.Failure<core.UploadResult, core.OdinFailure>(
      core.OdinFailure(core.OdinFailureReason.updateRequired, statusCode: 426),
    );

    test(
      'an upload refused with 426 from runUpload flags the update page',
      () async {
        final notifier = await _setup(_Repo(runUploadResult: update426));
        addTearDown(notifier.dispose);
        final dir = Directory.systemTemp.createTempSync('odin_upd');
        addTearDown(() => dir.deleteSync(recursive: true));
        final f = File('${dir.path}/a.txt')..writeAsStringSync('hi');
        await notifier.upload([f]);
        expect(notifier.updateRequired, isTrue);
      },
    );

    test('resuming an upload refused with 426 flags the update page', () async {
      final notifier = await _setup(_Repo(runUploadResult: update426));
      addTearDown(notifier.dispose);
      final dir = Directory.systemTemp.createTempSync('odin_resume_upd');
      addTearDown(() => dir.deleteSync(recursive: true));
      final f = File('${dir.path}/a.txt')..writeAsStringSync('hi');
      final stat = f.statSync();
      final pending = core.PendingUpload(
        id: _id,
        code: core.ShareCode(_id, _secret),
        ownerSecret: 'owner',
        expiresAt: DateTime.now().add(const Duration(hours: 24)),
        createdAt: DateTime.now(),
        fileSummary: 'a.txt',
        job: core.UploadJob(
          sourcePath: f.path,
          isTempZip: false,
          sourceSize: stat.size,
          sourceMtimeMs: stat.modified.millisecondsSinceEpoch,
          secret: _secret,
          salt: List<int>.filled(16, 1),
          expiryDays: 1,
          ctSize: core.ctLen(stat.size),
          partCount: 1,
          manifest: const <String, Object?>{},
          fileSummary: 'a.txt',
          id: _id,
          ownerSecret: 'owner',
          uploadToken: 'token',
        ),
      );
      final failure = await notifier.resumeUpload(pending);
      expect(failure?.reason, core.OdinFailureReason.updateRequired);
      expect(notifier.updateRequired, isTrue);
    });

    testWidgets(
      'MyApp gates only the send screen, over its dialogs, and Not now goes '
      'home',
      (tester) async {
        tester.view.physicalSize = const Size(1170, 2400);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.reset);
        final notifier = await _setup(_Repo(), registerTheme: true);
        addTearDown(notifier.dispose);
        final dir = Directory.systemTemp.createTempSync('odin_gate_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final file = File('${dir.path}/a.txt')..writeAsStringSync('hello');

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<OdinNotifier>.value(value: notifier),
            ],
            child: const MyApp(),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(HomePage), findsOneWidget);

        // Home (and receiving) stays usable when the app is too old.
        notifier.requireUpdate();
        await tester.pumpAndSettle();
        expect(find.byType(UpdateRequiredPage), findsNothing);
        expect(find.byType(HomePage).hitTestable(), findsOneWidget);

        // The send screen is covered, dialogs on it included.
        unawaited(locator<AppRouter>().push(UploadRoute(uploadFiles: [file])));
        // The send screen's progress bar never settles: pump by time.
        await settle(tester);
        expect(find.byType(UpdateRequiredPage), findsOneWidget);
        expect(find.text('time to update'), findsOneWidget);
        unawaited(
          showDialog<void>(
            context: tester.element(find.byType(UploadPage)),
            builder: (_) => const AlertDialog(title: Text('Open dialog')),
          ),
        );
        await settle(tester);
        expect(find.text('Open dialog').hitTestable(), findsNothing);
        expect(find.byType(UpdateRequiredPage), findsOneWidget);

        // So are full pages opened from it, like the paywall or the QR code.
        unawaited(
          Navigator.of(tester.element(find.byType(UploadPage))).push(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('Open page')),
            ),
          ),
        );
        await settle(tester);
        expect(find.byType(UpdateRequiredPage), findsOneWidget);

        // Not now leaves the send screen in one tap.
        await tester.tap(find.text('Not now'));
        await tester.tap(find.text('Not now')); // A double tap keeps Home.
        await settle(tester);
        expect(find.byType(UpdateRequiredPage), findsNothing);
        expect(find.byType(UploadPage), findsNothing);
        expect(find.text('Open dialog'), findsNothing);
        expect(find.text('Open page'), findsNothing);
        expect(find.byType(HomePage).hitTestable(), findsOneWidget);
      },
    );

    for (final (name, size, phone) in const [
      ('phones get the white snackbar', Size(390, 844), true),
      ('desktop keeps its dark snackbar', Size(1280, 800), false),
    ]) {
      testWidgets(name, (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final notifier = await _setup(_Repo(), registerTheme: true);
        addTearDown(notifier.dispose);
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<OdinNotifier>.value(value: notifier),
            ],
            child: const MyApp(),
          ),
        );
        await tester.pumpAndSettle();
        showOdinHomeSnackBar(tester.element(find.byType(HomePage)), 'Hello');
        await tester.pumpAndSettle();
        final material = tester.widget<Material>(
          find
              .descendant(
                of: find.byType(SnackBar),
                matching: find.byType(Material),
              )
              .first,
        );
        expect(material.color == Colors.white, phone);
      });
    }

    testWidgets('a share queued during a transfer opens once the user leaves '
        'the upload screen', (tester) async {
      tester.view.physicalSize = const Size(1170, 2400);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final notifier = await _setup(
        _Repo(
          runUploadResult: const core.Failure(
            core.OdinFailure(core.OdinFailureReason.unknown),
          ),
        ),
        registerTheme: true,
      );
      addTearDown(notifier.dispose);
      final dir = Directory.systemTemp.createTempSync('odin_queue_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final first = File('${dir.path}/a.txt')..writeAsStringSync('hello');
      final shared = File('${dir.path}/b.txt')..writeAsStringSync('again');

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<OdinNotifier>.value(value: notifier),
          ],
          child: const MyApp(),
        ),
      );
      await tester.pumpAndSettle();
      final router = locator<AppRouter>();
      unawaited(router.push(UploadRoute(uploadFiles: [first])));
      await settle(tester);
      await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
      await settle(tester);
      expect(notifier.hasForegroundTransfer, isTrue);

      // Shared while it runs, and still on the upload screen when it ends
      // (showing its result or failure): the share waits.
      notifier.queueShare([shared]);
      // The upload reads the file size with real I/O.
      for (var i = 0; i < 5 && notifier.hasForegroundTransfer; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await settle(tester);
      }
      expect(notifier.hasForegroundTransfer, isFalse, reason: 'it ended');

      expect(notifier.queuedShares, hasLength(1));
      expect(notifier.selectedFiles.single.path, first.path);

      router.pop();
      await settle(tester);
      expect(notifier.queuedShares, isEmpty);
      expect(find.byType(UploadPage), findsOneWidget);
      expect(notifier.selectedFiles.single.path, shared.path);
      // It waits for Send like any other.
      expect(find.text('ready to send'), findsOneWidget);

      // Leaving that one opens nothing more.
      router.pop();
      await settle(tester);
      expect(find.byType(UploadPage), findsNothing);
      expect(find.byType(HomePage).hitTestable(), findsOneWidget);
    });

    testWidgets('the update page has one button and cannot be popped', (
      tester,
    ) async {
      var opened = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: UpdateRequiredPage(
            onUpdate: () async {
              opened++;
              return true;
            },
          ),
        ),
      );
      expect(find.text('time to update'), findsOneWidget);
      expect(find.byType(ElevatedButton), findsOneWidget);
      expect(tester.widget<PopScope>(find.byType(PopScope)).canPop, isFalse);
      await tester.tap(find.text('Update Odin'));
      expect(opened, 1);
    });

    testWidgets('the update page renders without overflow on tiny landscape', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(400, 260);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: UpdateRequiredPage(onUpdate: () async => true),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('time to update'), findsOneWidget);
      await tester.ensureVisible(find.text('Update Odin'));
      expect(find.text('Update Odin'), findsOneWidget);
    });

    test('store links per platform', () {
      expect(updateUrls(android: true, ios: false), [
        'market://details?id=com.odin.odin',
        'https://play.google.com/store/apps/details?id=com.odin.odin',
      ]);
      expect(updateUrls(android: false, ios: true), [
        'https://apps.apple.com/app/id6761715226',
      ]);
      expect(updateUrls(android: false, ios: false), [
        'https://github.com/odinapp/odin/releases/latest',
      ]);
    });
  });
}

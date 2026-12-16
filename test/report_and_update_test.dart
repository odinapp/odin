import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/pages/download/view.dart';
import 'package:odin/pages/download/widgets/report_sheet.dart';
import 'package:odin/pages/update/update_required_page.dart';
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
  _Repo({this.reportResult, this.minVersion});

  final core.Result<void, core.OdinFailure>? reportResult;
  final String? minVersion;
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
  }) async => core.Success(core.RemoteConfig(minAppVersion: minVersion));

  @override
  Future<core.Result<core.UploadJob, core.OdinFailure>> prepareUpload(
    List<String> inputPaths, {
    int expiryDays = 1,
    Directory? tempDirectory,
  }) async => const core.Failure(
    core.OdinFailure(core.OdinFailureReason.updateRequired, statusCode: 426),
  );

  @override
  void close() {}
}

Future<OdinNotifier> _setup(_Repo repo) async {
  SharedPreferences.setMockInitialValues({});
  final env = EnvironmentService()
    ..setEnvironmentForTesting(
      core.OdinEnvironment(
        apiUrl: 'https://odin.prismwalls.com/',
        apiVersion: 'v3',
        successfulStatusCode: 200,
      ),
    );
  final notifier = OdinNotifier(repositoryFactory: (_) => repo);
  locator.registerSingleton<EnvironmentService>(env);
  locator.registerSingleton<core.OdinStorage>(OdinStorageImpl());
  locator.registerSingleton<OdinNotifier>(notifier);
  locator.registerSingleton<AppRouter>(AppRouter());
  return notifier;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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
        expect(find.text('Report'), findsNothing);

        await tester.enterText(find.byType(TextField), _link);
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Report'));
        await tester.pumpAndSettle();

        expect(find.text('Report this file'), findsOneWidget);
        for (final label in [
          'Illegal content',
          'Child sexual abuse material',
          'Malware or phishing',
          'Copyright infringement',
          'Harassment',
          'Something else',
          'Include the key so Odin can review the file',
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
    test('checkMinVersion flags only a version below the minimum', () async {
      // The pre-boot app version is 0.0.0.
      var notifier = await _setup(_Repo(minVersion: '2.0.1'));
      await notifier.checkMinVersion();
      expect(notifier.updateRequired, isTrue);
      notifier.dispose();
      await locator.reset();

      notifier = await _setup(_Repo(minVersion: '0.0.0'));
      await notifier.checkMinVersion();
      expect(notifier.updateRequired, isFalse);
      notifier.dispose();
      await locator.reset();

      notifier = await _setup(_Repo());
      await notifier.checkMinVersion();
      expect(notifier.updateRequired, isFalse);
      notifier.dispose();
    });

    test('an upload refused with 426 flags the update page', () async {
      final notifier = await _setup(_Repo());
      addTearDown(notifier.dispose);
      final dir = Directory.systemTemp.createTempSync('odin_upd');
      addTearDown(() => dir.deleteSync(recursive: true));
      final f = File('${dir.path}/a.txt')..writeAsStringSync('hi');
      await notifier.upload([f]);
      expect(notifier.updateRequired, isTrue);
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
      expect(find.text('Update Odin'), findsOneWidget);
      expect(find.byType(ElevatedButton), findsOneWidget);
      expect(tester.widget<PopScope>(find.byType(PopScope)).canPop, isFalse);
      await tester.tap(find.text('Update'));
      expect(opened, 1);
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

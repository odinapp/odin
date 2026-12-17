import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/constants/app.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/pages/pro/paywall_sheet.dart';
import 'package:odin/pages/upload/view.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/odin_storage_impl.dart';
import 'package:odin/utilities/networking.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _mib = 1024 * 1024;
const _words = 'acid acorn acre acts afar';

class _Billing extends BillingService {
  _Billing(SharingTier initial) {
    tier = initial;
  }

  @override
  bool get isAvailable => true;
  @override
  String? get appUserId => null;
  @override
  String? get managementUrl => null;
  @override
  Future<void> configure() async {}
  @override
  Future<List<ProPlan>> offerings() async => const [];
  @override
  Future<BillingResult> purchase(ProPlan plan) async => BillingResult.done;
  @override
  Future<BillingResult> restore() async => BillingResult.done;
}

class _SlowBilling extends _Billing {
  _SlowBilling() : super(SharingPolicy.free);

  final gate = Completer<void>();

  @override
  Future<void> configure() => gate.future;
}

class _Repo extends Fake implements core.OdinRepository {
  int prepared = 0;

  /// The next runUpload fails with this.
  core.OdinFailure? failNext;

  /// Holds prepareUpload / runUpload until completed.
  Completer<void>? prepareGate;
  Completer<void>? runGate;

  @override
  Future<core.Result<core.UploadJob, core.OdinFailure>> prepareUpload(
    List<String> inputPaths, {
    CancelToken? cancelToken,
    int expiryDays = 1,
    Directory? tempDirectory,
  }) async {
    prepared++;
    await prepareGate?.future;
    return core.Success(
      core.UploadJob(
        sourcePath: inputPaths.first,
        isTempZip: false,
        sourceSize: 5,
        sourceMtimeMs: 0,
        secret: '7XK2QF9MPR4TW8ZDH3NV',
        salt: List.filled(16, 7),
        expiryDays: expiryDays,
        ctSize: 37,
        partCount: 1,
        manifest: const {},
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
    onProgress?.call(5, 10);
    await runGate?.future;
    if (failNext case final f?) {
      failNext = null;
      return core.Failure(f);
    }
    return core.Success(
      core.UploadResult(
        code: core.ShareCode.restore('0123456789ABCDEF', _words),
        ownerSecret: 'owner',
        expiresAt: DateTime.now().add(const Duration(days: 1)),
      ),
    );
  }

  @override
  Future<core.Result<void, core.OdinFailure>> abortUpload(
    core.UploadJob job, {
    CancelToken? cancelToken,
  }) async => const core.Success(null);

  @override
  void close() {}
}

class _FakeFile extends Fake implements File {
  _FakeFile(this.path, this._len);

  @override
  final String path;
  final int _len;

  @override
  Future<int> length() async => _len;
}

class _Router extends AppRouter {
  var pops = 0;

  @override
  void pop<T extends Object?>([T? result]) => pops++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() async {
    oApp.currentContext = null;
    await locator.reset();
  });

  Future<(_Repo, _Router, OdinNotifier)> pump(
    WidgetTester tester, {
    List<File>? files,
    _Repo? repo,
    BillingService? billing,
    bool settle = true,
  }) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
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
    final theRepo = repo ?? _Repo();
    final router = _Router();
    final notifier = OdinNotifier(
      repositoryFactory: (_) => theRepo,
      billing: billing,
    );
    addTearDown(() {
      // Let a held upload finish so nothing is left pending.
      for (final g in [theRepo.prepareGate, theRepo.runGate]) {
        if (g != null && !g.isCompleted) g.complete();
      }
      router.dispose();
      notifier.dispose();
    });
    if (billing != null) locator.registerSingleton<BillingService>(billing);
    locator.registerSingleton<OdinNotifier>(notifier);
    locator.registerSingleton<AppRouter>(router);
    await tester.pumpWidget(
      ChangeNotifierProvider<OdinNotifier>.value(
        value: notifier,
        child: MaterialApp(
          theme: ThemeData.dark(),
          home: UploadPage(
            uploadFiles: files ?? [_FakeFile('/virtual/a.bin', 3 * _mib)],
          ),
        ),
      ),
    );
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await tester.pump();
      await tester.pump();
    }
    return (theRepo, router, notifier);
  }

  group('failure', () {
    testWidgets('a lost connection offers Try again, which uploads again', (
      tester,
    ) async {
      final repo = _Repo()
        ..failNext = const core.OdinFailure(core.OdinFailureReason.unknown);
      await pump(tester, repo: repo);

      expect(find.text('Upload stopped'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();

      expect(repo.prepared, 2);
      expect(find.text('Upload stopped'), findsNothing);
      expect(find.text('Your link is ready'), findsOneWidget);
    });

    testWidgets('too big on free offers Odin Pro, not Try again', (
      tester,
    ) async {
      final repo = _Repo()
        ..failNext = const core.OdinFailure(core.OdinFailureReason.tooLarge);
      await pump(tester, repo: repo, billing: _Billing(SharingPolicy.free));

      expect(find.text('Too big for free'), findsOneWidget);
      expect(find.text('See Odin Pro'), findsOneWidget);
      expect(find.text('Try again'), findsNothing);
    });

    test('each failure says what happened and what to do', () {
      String msg(
        core.OdinFailureReason reason, {
        String? message,
        int? status,
        int percent = 0,
      }) => uploadFailureMessage(
        core.OdinFailure(reason, message: message, statusCode: status),
        percent: percent,
      );

      expect(
        msg(core.OdinFailureReason.unknown, percent: 37),
        'Lost connection. Your upload is saved at 37%.',
      );
      expect(
        msg(core.OdinFailureReason.notFound),
        'This upload expired. Send the files again.',
      );
      expect(
        msg(
          core.OdinFailureReason.invalidRequest,
          message: 'PathNotFoundException: No such file',
        ),
        'The original file is gone. Pick it again.',
      );
      expect(
        msg(core.OdinFailureReason.unknown, message: 'No space left on device'),
        startsWith('Your device is out of space.'),
      );
      expect(
        msg(core.OdinFailureReason.unknown, status: 503, percent: 10),
        'Odin is having trouble right now. Try again in a minute. '
        'Your upload is saved at 10%.',
      );
      expect(uploadCanRetry(null), isTrue);
      expect(
        uploadCanRetry(const core.OdinFailure(core.OdinFailureReason.notFound)),
        isFalse,
      );
    });
  });

  group('progress', () {
    testWidgets('says what it is doing and does not claim to upload early', (
      tester,
    ) async {
      final repo = _Repo()..prepareGate = Completer<void>();
      await pump(
        tester,
        repo: repo,
        files: [
          _FakeFile('/virtual/a.bin', _mib),
          _FakeFile('/virtual/b.bin', _mib),
        ],
        settle: false,
      );

      expect(find.text('Getting your files ready…'), findsOneWidget);
      expect(find.text('Uploading…'), findsNothing);
      expect(find.text('These will be sent together as one ZIP.'), findsOne);
      expect(find.text('Link lasts 24 hours.'), findsOneWidget);

      repo.prepareGate!.complete();
      repo.runGate = Completer<void>();
      await tester.pump();
      await tester.pump();
      expect(find.text('Uploading…'), findsOneWidget);
      expect(find.textContaining('5 B of 10 B'), findsOneWidget);
    });
  });

  group('review fixes', () {
    test('a missing source file is not offered Try again', () {
      const gone = core.OdinFailure(core.OdinFailureReason.sourceMissing);
      expect(uploadCanRetry(gone), isFalse);
      expect(uploadFailureTitle(gone), 'Upload failed');
    });

    testWidgets('Back before the upload starts does not say Still sending', (
      tester,
    ) async {
      final billing = _SlowBilling();
      addTearDown(billing.gate.complete);
      final (_, router, notifier) = await pump(
        tester,
        billing: billing,
        settle: false,
      );
      // What an earlier upload the user left behind leaves in apiStatus.
      notifier.apiStatus = ApiStatus.loading;
      await tester.pump();

      await tester.tap(find.byTooltip('Back'));
      await tester.pump();

      expect(router.pops, 1);
      expect(find.textContaining('Still sending'), findsNothing);
    });

    testWidgets('files Home already cleared do not meet the paywall again', (
      tester,
    ) async {
      final files = <File>[_FakeFile('/virtual/a.bin', 300 * _mib)];
      sizeCleared[files] = true;
      final (repo, router, _) = await pump(
        tester,
        billing: _Billing(SharingPolicy.free),
        files: files,
        settle: false,
      );
      await tester.pump(const Duration(seconds: 1));

      expect(find.byType(PaywallSheet), findsNothing);
      expect(repo.prepared, 1);
      expect(router.pops, 0);
    });
  });

  group('leaving', () {
    testWidgets('Back keeps sending, says so, and pops once', (tester) async {
      final repo = _Repo()..runGate = Completer<void>();
      final (_, router, _) = await pump(tester, repo: repo, settle: false);

      await tester.tap(find.byTooltip('Back'));
      await tester.tap(find.byTooltip('Back'));
      await tester.pump();

      expect(router.pops, 1);
      expect(
        find.text('Still sending. Find it under Your uploads.'),
        findsOneWidget,
      );
    });

    testWidgets('Cancel asks first', (tester) async {
      final repo = _Repo()..runGate = Completer<void>();
      final (_, router, _) = await pump(tester, repo: repo, settle: false);

      await tester.tap(find.text('Cancel'));
      await tester.pump();
      expect(find.text('Cancel this upload?'), findsOneWidget);
      expect(find.text("You'll need to send the files again."), findsOneWidget);

      await tester.tap(find.text('Keep sending'));
      await tester.pump();
      expect(find.text('Cancel this upload?'), findsNothing);
      expect(router.pops, 0);

      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await tester.tap(find.text('Cancel upload'));
      await tester.pump();
      expect(router.pops, 1);
    });
  });

  group('paywall', () {
    testWidgets('declining explains the limit and goes back', (tester) async {
      final (repo, router, _) = await pump(
        tester,
        billing: _Billing(SharingPolicy.free),
        files: [_FakeFile('/virtual/a.bin', 300 * _mib)],
        settle: false,
      );
      await tester.pump(const Duration(seconds: 1));

      expect(find.text('Uploading…'), findsNothing);
      // The sheet fills a phone screen, so decline with its Close button.
      await tester.tap(find.byTooltip('Close'));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));

      expect(repo.prepared, 0);
      expect(router.pops, 1);
      expect(
        find.text(
          'That is 300 MB. Free sends up to 100 MB. Choose fewer files or '
          'get Pro.',
        ),
        findsOneWidget,
      );
    });
  });

  group('result', () {
    testWidgets('shows the 5 words large and wrapped, with share and copy', (
      tester,
    ) async {
      final (_, router, _) = await pump(tester);

      expect(find.text('Your link is ready'), findsOneWidget);
      expect(find.text('Share link'), findsOneWidget);
      expect(find.text('Copy link'), findsOneWidget);
      expect(find.text('Or read out these 5 words'), findsOneWidget);
      expect(
        find.ancestor(of: find.text(_words), matching: find.byType(FittedBox)),
        findsNothing,
      );

      final words = tester.widget<SelectableText>(
        find.widgetWithText(SelectableText, _words),
      );
      expect(words.style!.fontSize, greaterThanOrEqualTo(22));
      expect(find.textContaining('1 file, 3 MB · link works until'), findsOne);
      expect(find.byTooltip('Copy the words'), findsOneWidget);

      await tester.ensureVisible(find.text('Send more files'));
      await tester.tap(find.text('Send more files'));
      expect(router.pops, 1);
    });

    test('the share message names the expiry and holds the link', () {
      final expires = DateTime(2026, 12, 17, 15, 45); // A Thursday.
      expect(
        shareMessage(
          'https://odin.prismwalls.com/d/#acid-acorn-acre-acts-afar',
          expires,
          DateTime(2026, 12, 16, 15, 45),
        ),
        'I sent you files with Odin. Open the link on any phone or computer, '
        'no app needed. It works until Thu 3:45 PM:\n'
        'https://odin.prismwalls.com/d/#acid-acorn-acre-acts-afar',
      );
    });
  });
}

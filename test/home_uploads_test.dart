import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/constants/app.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/pages/home/home_page.dart';
import 'package:odin/pages/pro/paywall_sheet.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/file_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _mib = 1024 * 1024;

class _Storage implements core.OdinStorage {
  _Storage(this.items);
  final List<core.PendingUpload> items;

  @override
  Future<void> init() async {}

  @override
  Future<List<core.PendingUpload>> loadPendingUploads() async => items;

  @override
  Future<void> savePendingUploads(List<core.PendingUpload> list) async {}
}

class _Billing extends BillingService {
  _Billing() {
    tier = SharingPolicy.free;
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

/// A file that claims a size without holding the bytes.
class _BigFile extends Fake implements File {
  _BigFile(this.size);
  final int size;

  @override
  String get path => '/virtual/big.bin';

  @override
  int lengthSync() => size;
}

class _Router extends AppRouter {
  final pushed = <Object>[];

  @override
  Future<T?> push<T extends Object?>(route, {onFailure}) async {
    pushed.add(route);
    return null;
  }
}

core.PendingUpload _finished() => core.PendingUpload(
  id: 'K7QM3XPA',
  code: core.ShareCode('K7QM3XPA', '7XK2QF9MPR4TW8ZDH3NV'),
  ownerSecret: 'owner',
  expiresAt: DateTime.now().add(const Duration(hours: 23, minutes: 30)),
  createdAt: DateTime.now(),
  fileSummary: 'Holiday.zip',
);

core.PendingUpload _paused() => core.PendingUpload(
  id: 'P2QM3XPB',
  expiresAt: DateTime.now().add(const Duration(hours: 5)),
  createdAt: DateTime.now(),
  fileSummary: 'Trip.mov',
  job: core.UploadJob(
    sourcePath: '/tmp/trip.mov',
    isTempZip: false,
    sourceSize: 8,
    sourceMtimeMs: 0,
    secret: '7XK2QF9MPR4TW8ZDH3NV',
    salt: List.filled(16, 1),
    expiryDays: 1,
    ctSize: 8,
    partCount: 8,
    manifest: const {},
    etags: {1: 'a', 2: 'b', 3: 'c'},
  ),
);

void main() {
  late OdinNotifier notifier;
  late _Router router;

  Future<void> pumpHome(
    WidgetTester tester, {
    List<core.PendingUpload> items = const [],
    BillingService? billing,
    double textScale = 1,
    Size size = const Size(1170, 2532),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    router = _Router();
    notifier = OdinNotifier();
    locator.registerSingleton<EnvironmentService>(
      EnvironmentService()..setEnvironmentForTesting(
        core.OdinEnvironment(
          apiUrl: 'https://odin.prismwalls.com/',
          apiVersion: 'v3',
          successfulStatusCode: 200,
        ),
      ),
    );
    locator.registerSingleton<core.OdinStorage>(_Storage(items));
    locator.registerSingleton<FileService>(FileService());
    locator.registerSingleton<AppRouter>(router);
    locator.registerSingleton<OdinNotifier>(notifier);
    if (billing != null) locator.registerSingleton<BillingService>(billing);
    addTearDown(() {
      router.dispose();
      notifier.dispose();
    });
    await tester.pumpWidget(
      ChangeNotifierProvider<OdinNotifier>.value(
        value: notifier,
        child: MaterialApp(
          theme: ThemeData.dark(),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
          home: const HomePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  tearDown(() async {
    oApp.currentContext = null;
    await locator.reset();
  });

  testWidgets('Home says what Odin is and shows paused and finished uploads', (
    tester,
  ) async {
    final done = _finished();
    await pumpHome(tester, items: [done, _paused()]);

    expect(find.text('Send big files to anyone'), findsOneWidget);
    expect(find.text('Send files'), findsOneWidget);
    expect(find.text('I have a link or 5 words'), findsOneWidget);
    expect(find.text('Your uploads (2)'), findsOneWidget);

    expect(find.text('Holiday.\u2060zip'), findsOneWidget);
    expect(find.text('Link works 23 h more'), findsOneWidget);
    expect(find.text('Share'), findsOneWidget);
    expect(find.text('Trip.\u2060mov'), findsOneWidget);
    expect(find.text('Paused at 37%'), findsOneWidget);
    expect(find.text('Resume'), findsOneWidget);

    // Tapping a finished row reopens the link, QR and the full code.
    await tester.tap(find.text('Holiday.\u2060zip'));
    await tester.pumpAndSettle();
    expect(find.text('Share link'), findsOneWidget);
    expect(find.text('Copy link'), findsOneWidget);
    expect(find.bySemanticsLabel('QR code of the share link'), findsOneWidget);
    expect(find.text(done.code!.typed), findsOneWidget);
  });

  testWidgets('Home fits a small phone at the largest text size', (
    tester,
  ) async {
    await pumpHome(tester, textScale: 2, size: const Size(1125, 2001));
    expect(tester.takeException(), isNull);
    expect(find.text('I have a link or 5 words'), findsOneWidget);
  });

  testWidgets('delete asks by name and sits in the overflow menu', (
    tester,
  ) async {
    await pumpHome(tester, items: [_finished()]);

    expect(find.text('Delete'), findsNothing);
    await tester.tap(find.byTooltip('More for Holiday.⁠zip'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Delete Holiday.zip?'), findsOneWidget);
    expect(
      find.text(
        "The link stops working for everyone. Your own files aren't touched.",
      ),
      findsOneWidget,
    );
  });

  testWidgets('a file over the free limit shows a message and the paywall, '
      'and never opens the upload page', (tester) async {
    await pumpHome(tester, billing: _Billing());
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Builder(
          builder: (c) {
            ctx = c;
            return const Scaffold();
          },
        ),
      ),
    );

    final result = checkSendSize(ctx, [_BigFile(312 * _mib)]);
    await tester.pumpAndSettle();

    expect(
      find.text("That's 312 MB. Free sends up to 100 MB."),
      findsOneWidget,
    );
    expect(find.byType(PaywallSheet), findsOneWidget);
    Navigator.of(ctx).pop(); // Close the paywall without buying.
    await tester.pumpAndSettle();
    expect(await result, isFalse);
    expect(router.pushed, isEmpty);
  });

  testWidgets('Send anyway (plans did not load) lets the files through', (
    tester,
  ) async {
    await pumpHome(tester, billing: _Billing());
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Builder(
          builder: (c) {
            ctx = c;
            return const Scaffold();
          },
        ),
      ),
    );
    final files = <File>[_BigFile(312 * _mib)];

    final result = checkSendSize(ctx, files);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Send anyway'));
    await tester.tap(find.text('Send anyway'));
    await tester.pumpAndSettle();

    expect(await result, isTrue);
    expect(sizeCleared[files], isTrue, reason: 'the upload page skips it');
  });

  testWidgets('a file under the limit goes straight through', (tester) async {
    await pumpHome(tester, billing: _Billing());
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
    expect(await checkSendSize(ctx, [_BigFile(5 * _mib)]), isTrue);
    expect(find.byType(PaywallSheet), findsNothing);
  });
}

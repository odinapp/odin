import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/constants/app.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/pages/home/home_page.dart';
import 'package:odin/pages/pro/paywall_sheet.dart';
import 'package:odin/pages/pro/pro_page.dart';
import 'package:odin/pages/upload/view.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/odin_storage_impl.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';
import 'package:purchases_flutter/purchases_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _id = 'K7QM3XPA';
const _secret = '7XK2QF9MPR4TW8ZDH3NV';
const _mib = 1024 * 1024;

const _weekly = ProPlan(
  tier: SharingPolicy.week,
  priceString: r'$1.99',
  price: 1.99,
);
const _monthly = ProPlan(
  tier: SharingPolicy.month,
  priceString: r'$4.99',
  price: 4.99,
);

class FakeBilling extends BillingService {
  FakeBilling({
    SharingTier initial = SharingPolicy.free,
    this.plans = const [_weekly, _monthly],
  }) {
    tier = initial;
  }

  List<ProPlan> plans;
  bool offeringsFail = false;
  BillingResult purchaseResult = BillingResult.done;
  BillingResult restoreResult = const BillingResult(
    BillingStatus.failed,
    'No Odin Pro subscription found to restore.',
  );
  final purchased = <ProPlan>[];
  var restores = 0;
  var offeringsCalls = 0;

  void setTier(SharingTier value) => tier = value;

  @override
  bool get isAvailable => true;

  @override
  String? get appUserId => r'$RCAnonymousID:test';

  bool confirmed = true;

  @override
  bool get tierConfirmed => confirmed;

  @override
  String? get managementUrl =>
      tier.isPaid ? 'https://apps.apple.com/account/subscriptions' : null;

  @override
  Future<void> configure() => loadPreferences();

  @override
  Future<List<ProPlan>> offerings() async {
    offeringsCalls++;
    if (offeringsFail) throw StateError('offline');
    return plans;
  }

  @override
  Future<BillingResult> purchase(ProPlan plan) async {
    purchased.add(plan);
    if (purchaseResult.status == BillingStatus.done) tier = plan.tier;
    return purchaseResult;
  }

  @override
  Future<BillingResult> restore() async {
    restores++;
    if (restoreResult.status == BillingStatus.done) {
      tier = SharingPolicy.month;
    }
    return restoreResult;
  }
}

class _Repo extends Fake implements core.OdinRepository {
  final prepared = <int>[];
  final customerIds = <String?>[];

  /// The next runUpload fails with this.
  core.OdinFailure? failNext;

  @override
  Future<core.Result<core.UploadJob, core.OdinFailure>> prepareUpload(
    List<String> inputPaths, {
    CancelToken? cancelToken,
    int expiryDays = 1,
    Directory? tempDirectory,
  }) async {
    prepared.add(expiryDays);
    return core.Success(
      core.UploadJob(
        sourcePath: inputPaths.first,
        isTempZip: false,
        sourceSize: 5,
        sourceMtimeMs: 0,
        secret: _secret,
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
    customerIds.add(customerId);
    if (failNext case final f?) {
      failNext = null;
      return core.Failure(f);
    }
    return core.Success(
      core.UploadResult(
        code: core.ShareCode(_id, _secret),
        ownerSecret: 'owner',
        expiresAt: DateTime.now().add(Duration(days: job.expiryDays)),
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

class _RecordingRouter extends AppRouter {
  var pops = 0;

  @override
  void pop<T extends Object?>([T? result]) => pops++;
}

void _registerEnv() {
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
}

Future<void> _pumpPaywall(WidgetTester tester, FakeBilling billing) async {
  tester.view.physicalSize = const Size(1170, 2532);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(body: PaywallSheet(billing: billing)),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() async {
    oApp.currentContext = null;
    await locator.reset();
  });

  group('tiers', () {
    test('entitlements map to tiers, monthly wins', () {
      expect(BillingService.tierFor([]), SharingPolicy.free);
      expect(BillingService.tierFor(['weekly']), SharingPolicy.week);
      expect(BillingService.tierFor(['monthly']), SharingPolicy.month);
      expect(
        BillingService.tierFor(['weekly', 'monthly']),
        SharingPolicy.month,
      );
      expect(BillingService.tierFor(['other']), SharingPolicy.free);
    });

    test('the default link duration is clamped to the tier', () async {
      final billing = FakeBilling();
      expect(billing.defaultExpiryDays, 1);
      billing.setTier(SharingPolicy.month);
      expect(billing.defaultExpiryDays, 1); // No choice yet: 24 hours.
      await billing.setDefaultExpiryDays(7);
      expect(billing.defaultExpiryDays, 7);
      await billing.setDefaultExpiryDays(30);
      billing.setTier(SharingPolicy.week);
      expect(billing.defaultExpiryDays, 7);
      billing.setTier(SharingPolicy.free);
      expect(billing.defaultExpiryDays, 1);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt('default_expiry_days'), 30);
      final reloaded = FakeBilling(initial: SharingPolicy.month);
      await reloaded.configure();
      expect(reloaded.defaultExpiryDays, 30);
    });
  });

  group('paywall', () {
    testWidgets('shows the store prices with monthly preselected as Best '
        'value', (tester) async {
      await _pumpPaywall(tester, FakeBilling());

      expect(find.text('Odin Pro'), findsOneWidget);
      expect(find.text('Send files up to 5 GB'), findsOneWidget);
      expect(find.text('Links that last up to 30 days'), findsOneWidget);
      expect(find.text('End-to-end encrypted, like always'), findsOneWidget);
      expect(find.text(r'$1.99'), findsOneWidget);
      expect(find.text(r'$4.99'), findsOneWidget);
      expect(find.text('per week'), findsOneWidget);
      expect(find.text('per month'), findsOneWidget);
      expect(find.text('Best value'), findsOneWidget);
      expect(
        tester.getSemantics(find.bySemanticsLabel(RegExp('^Monthly'))),
        matchesSemantics(
          label: r'Monthly, $4.99 per month, Best value',
          isSelected: true,
          isButton: true,
          isInMutuallyExclusiveGroup: true,
          hasSelectedState: true,
          hasTapAction: true,
        ),
      );
      // Apple's EULA is only for App Store purchases.
      expect(find.text('Terms of Use'), findsNothing);
      expect(find.text('Privacy'), findsOneWidget);
      expect(find.textContaining('Google Play account'), findsOneWidget);
    });

    testWidgets('names the Apple ID on iOS', (tester) async {
      await _pumpPaywall(tester, FakeBilling());
      expect(find.textContaining('your Apple ID'), findsOneWidget);
      expect(find.text('Terms of Use'), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('no badge when monthly is not cheaper per week', (
      tester,
    ) async {
      await _pumpPaywall(
        tester,
        FakeBilling(
          plans: const [
            _weekly,
            ProPlan(
              tier: SharingPolicy.month,
              priceString: r'$9.99',
              price: 9.99,
            ),
          ],
        ),
      );
      expect(find.text('Best value'), findsNothing);
    });

    testWidgets('subscribe buys the selected plan and shows success', (
      tester,
    ) async {
      final billing = FakeBilling();
      await _pumpPaywall(tester, billing);

      await tester.tap(find.text('Weekly'));
      await tester.pump();
      await tester.tap(find.textContaining('Subscribe'));
      await tester.pumpAndSettle();

      expect(billing.purchased, [_weekly]);
      expect(billing.tier, SharingPolicy.week);
      expect(find.text("You're on Odin Pro."), findsOneWidget);
      expect(find.text('Continue'), findsOneWidget);
    });

    testWidgets('a double tap buys once', (tester) async {
      final billing = FakeBilling();
      await _pumpPaywall(tester, billing);

      final subscribe = tester.widget<ElevatedButton>(
        find.widgetWithText(ElevatedButton, r'Subscribe · $4.99 per month'),
      );
      subscribe.onPressed!();
      subscribe.onPressed!(); // Before the frame that disables the button.
      await tester.pumpAndSettle();

      expect(billing.purchased, hasLength(1));
    });

    testWidgets('a cancelled purchase is quiet', (tester) async {
      final billing = FakeBilling()..purchaseResult = BillingResult.cancelled;
      await _pumpPaywall(tester, billing);

      await tester.tap(find.textContaining('Subscribe'));
      await tester.pumpAndSettle();

      expect(billing.purchased, [_monthly]);
      expect(billing.tier, SharingPolicy.free);
      expect(find.textContaining('Subscribe'), findsOneWidget);
      expect(find.text("You're on Odin Pro."), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('a failed purchase shows its message', (tester) async {
      final billing = FakeBilling()
        ..purchaseResult = const BillingResult(
          BillingStatus.failed,
          'No connection. Try again.',
        );
      await _pumpPaywall(tester, billing);
      await tester.tap(find.textContaining('Subscribe'));
      await tester.pumpAndSettle();
      expect(find.text('No connection. Try again.'), findsOneWidget);
    });

    testWidgets('restore reports nothing found, then succeeds', (tester) async {
      final billing = FakeBilling();
      await _pumpPaywall(tester, billing);

      await tester.tap(find.text('Restore purchases'));
      await tester.pumpAndSettle();
      expect(
        find.text('No Odin Pro subscription found to restore.'),
        findsOneWidget,
      );

      billing.restoreResult = BillingResult.done;
      await tester.tap(find.text('Restore purchases'));
      await tester.pumpAndSettle();
      expect(billing.restores, 2);
      expect(find.text("You're on Odin Pro."), findsOneWidget);
    });

    testWidgets('offerings that fail to load can be retried', (tester) async {
      final billing = FakeBilling()..offeringsFail = true;
      await _pumpPaywall(tester, billing);

      expect(find.textContaining("Couldn't load plans"), findsOneWidget);
      expect(find.textContaining('Subscribe'), findsNothing);

      billing.offeringsFail = false;
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(billing.offeringsCalls, 2);
      expect(find.textContaining('Subscribe'), findsOneWidget);
    });
  });

  group('RevenueCat', () {
    Map<String, Object?> customerInfo(Map<String, String> entitlements) {
      final active = {
        for (final MapEntry(:key, :value) in entitlements.entries)
          key: {
            'identifier': key,
            'isActive': true,
            'willRenew': true,
            'latestPurchaseDate': '2026-12-16T00:00:00Z',
            'originalPurchaseDate': '2026-12-16T00:00:00Z',
            'productIdentifier': value,
            'isSandbox': true,
          },
      };
      return {
        'entitlements': {'all': active, 'active': active},
        'allPurchaseDates': <String, String?>{},
        'activeSubscriptions': <String>[],
        'allPurchasedProductIdentifiers': <String>[],
        'nonSubscriptionTransactions': <Object>[],
        'firstSeen': '2026-12-16T00:00:00Z',
        'originalAppUserId': r'$RCAnonymousID:test',
        'allExpirationDates': <String, String?>{},
        'requestDate': '2026-12-16T00:00:00Z',
      };
    }

    ProPlan plan(SharingTier tier, String productId) => ProPlan(
      tier: tier,
      priceString: r'$4.99',
      price: 4.99,
      package: Package(
        'pkg',
        PackageType.custom,
        StoreProduct(productId, '', '', 4.99, r'$4.99', 'USD'),
        const PresentedOfferingContext('default', null, null),
      ),
    );

    test('an upgrade from weekly names the weekly product, so Google Play '
        'replaces it instead of billing both', () async {
      const channel = MethodChannel('purchases_flutter');
      final purchases = <Map<Object?, Object?>>[];
      var owned = {'weekly': 'odin_pro_weekly'};
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'getAppUserID':
            return r'$RCAnonymousID:test';
          case 'getCustomerInfo':
            return customerInfo(owned);
          case 'purchasePackage':
            purchases.add(call.arguments as Map<Object?, Object?>);
            owned = {'monthly': 'odin_pro_monthly'};
            return {
              'customerInfo': customerInfo(owned),
              'transaction': {
                'productIdentifier': 'odin_pro_monthly',
                'purchaseDate': '2026-12-16T00:00:00Z',
              },
            };
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final billing = RevenueCatBillingService();
      await billing.configure();
      expect(billing.tier, SharingPolicy.week);
      expect(billing.appUserId, r'$RCAnonymousID:test');

      final result = await billing.purchase(
        plan(SharingPolicy.month, 'odin_pro_monthly:p1m'),
      );
      expect(result.status, BillingStatus.done);
      // The tier comes from the purchase's own CustomerInfo, not a listener.
      expect(billing.tier, SharingPolicy.month);
      expect(purchases.single['googleOldProductIdentifier'], 'odin_pro_weekly');

      // Buying the plan they already have is not a product change.
      await billing.purchase(plan(SharingPolicy.month, 'odin_pro_monthly:p1m'));
      expect(purchases.last['googleOldProductIdentifier'], isNull);
    });
  });

  group('Odin Pro screen', () {
    Future<void> pumpPro(WidgetTester tester, FakeBilling billing) async {
      tester.view.physicalSize = const Size(1170, 2532);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: ProPage(billing: billing),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('a free user sees longer durations locked; tapping one opens '
        'the paywall', (tester) async {
      final billing = FakeBilling();
      await pumpPro(tester, billing);

      expect(find.text('Free'), findsOneWidget);
      expect(find.text('See plans'), findsOneWidget);
      expect(find.text('Manage subscription'), findsNothing);
      expect(find.bySemanticsLabel('24 hours'), findsOneWidget);
      expect(find.bySemanticsLabel('7 days, needs Odin Pro'), findsOneWidget);
      expect(find.bySemanticsLabel('30 days, needs Odin Pro'), findsOneWidget);

      await tester.tap(find.text('30 days'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Subscribe'), findsOneWidget);

      // Buying monthly there makes 30 days the default.
      await tester.tap(find.textContaining('Subscribe'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(billing.tier, SharingPolicy.month);
      expect(billing.preferredExpiryDays.value, 30);
      expect(find.text('Odin Pro, monthly'), findsOneWidget);
      expect(find.text('Manage subscription'), findsOneWidget);
      expect(find.bySemanticsLabel('30 days'), findsOneWidget);
    });

    testWidgets('a weekly subscriber picks 24 hours, and 30 days stays '
        'locked', (tester) async {
      final billing = FakeBilling(initial: SharingPolicy.week);
      await billing.setDefaultExpiryDays(7);
      await pumpPro(tester, billing);

      expect(find.text('Odin Pro, weekly'), findsOneWidget);
      expect(find.bySemanticsLabel('7 days'), findsOneWidget);
      expect(find.bySemanticsLabel('30 days, needs Odin Pro'), findsOneWidget);
      expect(
        tester.getSemantics(find.bySemanticsLabel('7 days')),
        matchesSemantics(
          label: '7 days',
          isSelected: true,
          hasSelectedState: true,
          isButton: true,
          isInMutuallyExclusiveGroup: true,
          hasTapAction: true,
        ),
      );

      await tester.tap(find.text('24 hours'));
      await tester.pumpAndSettle();
      expect(billing.defaultExpiryDays, 1);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt('default_expiry_days'), 1);
    });
  });

  group('uploads', () {
    test('a paid upload sends the customer id and the chosen expiry; a free '
        'one sends neither', () async {
      _registerEnv();
      final tmp = Directory.systemTemp.createTempSync('odin_pro_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final file = File('${tmp.path}/a.txt')..writeAsStringSync('hello');

      final repo = _Repo();
      final billing = FakeBilling(initial: SharingPolicy.month);
      final notifier = OdinNotifier(
        repositoryFactory: (_) => repo,
        billing: billing,
      );
      addTearDown(notifier.dispose);

      await notifier.upload([file]);
      await billing.setDefaultExpiryDays(7);
      await notifier.upload([file]);
      billing.setTier(SharingPolicy.week);
      await billing.setDefaultExpiryDays(30);
      await notifier.upload([file]);
      billing.setTier(SharingPolicy.free);
      await notifier.upload([file]);

      expect(repo.prepared, [1, 7, 7, 1]);
      expect(repo.customerIds, [
        r'$RCAnonymousID:test',
        r'$RCAnonymousID:test',
        r'$RCAnonymousID:test',
        null,
      ]);
    });

    test('billing_unavailable has its own message', () {
      expect(
        uploadFailureMessage(
          const core.OdinFailure(core.OdinFailureReason.billingUnavailable),
        ),
        "Couldn't check your Odin Pro subscription. Try again in a moment.",
      );
    });

    Future<(_Repo, _RecordingRouter)> pumpUpload(
      WidgetTester tester,
      FakeBilling billing,
      List<File> files, {
      _Repo? repo,
    }) async {
      tester.view.physicalSize = const Size(1170, 2532);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      _registerEnv();
      final theRepo = repo ?? _Repo();
      final router = _RecordingRouter();
      final notifier = OdinNotifier(
        repositoryFactory: (_) => theRepo,
        billing: billing,
      );
      addTearDown(() {
        router.dispose();
        notifier.dispose();
      });
      locator.registerSingleton<BillingService>(billing);
      locator.registerSingleton<OdinNotifier>(notifier);
      locator.registerSingleton<AppRouter>(router);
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
      return (theRepo, router);
    }

    testWidgets('over 100 MB on free opens the paywall; leaving it goes back '
        'without uploading', (tester) async {
      final (repo, router) = await pumpUpload(tester, FakeBilling(), [
        _FakeFile('/virtual/a.bin', 60 * _mib),
        _FakeFile('/virtual/b.bin', 41 * _mib),
      ]);

      expect(find.textContaining('Subscribe'), findsOneWidget);
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();

      expect(find.textContaining('Subscribe'), findsNothing);
      expect(repo.prepared, isEmpty);
      expect(router.pops, 1);
    });

    testWidgets('buying on the paywall continues the upload with the new '
        'tier', (tester) async {
      final billing = FakeBilling();
      final (repo, router) = await pumpUpload(tester, billing, [
        _FakeFile('/virtual/a.bin', 101 * _mib),
      ]);

      await tester.tap(find.textContaining('Subscribe'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();

      expect(repo.prepared, [1]);
      expect(repo.customerIds, [r'$RCAnonymousID:test']);
      expect(router.pops, 0);
    });

    testWidgets('billing_unavailable offers Try again, which uploads the same '
        'files', (tester) async {
      final repo = _Repo()
        ..failNext = const core.OdinFailure(
          core.OdinFailureReason.billingUnavailable,
          statusCode: 503,
        );
      final (_, _) = await pumpUpload(
        tester,
        FakeBilling(initial: SharingPolicy.month),
        [_FakeFile('/virtual/a.bin', 200 * _mib)],
        repo: repo,
      );

      expect(
        find.text(
          "Couldn't check your Odin Pro subscription. Try again in a moment.",
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();

      expect(repo.prepared, [1, 1]);
      expect(find.text('Upload failed'), findsNothing);
    });

    testWidgets('a free upload within 100 MB skips the paywall', (
      tester,
    ) async {
      final (repo, _) = await pumpUpload(tester, FakeBilling(), [
        _FakeFile('/virtual/a.bin', 100 * _mib),
      ]);
      expect(find.textContaining('Subscribe'), findsNothing);
      expect(repo.prepared, [1]);
      expect(repo.customerIds, [null]);
    });

    testWidgets('an unconfirmed plan sends the app user id so the server '
        'can check it', (tester) async {
      final (repo, _) = await pumpUpload(
        tester,
        FakeBilling()..confirmed = false,
        [_FakeFile('/virtual/a.bin', 100 * _mib)],
      );
      expect(repo.customerIds, [r'$RCAnonymousID:test']);
    });
  });

  group('home', () {
    test('the policy line mentions Pro only where it can be bought', () {
      expect(
        mobilePolicyCopy(FakeBilling()).text,
        'Free: up to 100 MB, links last 24 hours.',
      );
      expect(
        mobilePolicyCopy(FakeBilling(initial: SharingPolicy.week)).text,
        'Odin Pro: up to 5 GB, links last up to 7 days.',
      );
      expect(
        mobilePolicyCopy(NoBillingService()).text,
        'Free: up to 100 MB, links last 24 hours.',
      );
      expect(
        mobilePolicyCopy(null).text,
        'Free: up to 100 MB, links last 24 hours.',
      );
    });

    testWidgets('the mobile header has an Odin Pro button that opens the '
        'Pro screen', (tester) async {
      tester.view.physicalSize = const Size(1170, 2532);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      _registerEnv();
      final notifier = OdinNotifier(repositoryFactory: (_) => _Repo());
      addTearDown(notifier.dispose);
      locator.registerSingleton<BillingService>(FakeBilling());
      locator.registerSingleton<OdinNotifier>(notifier);

      await tester.pumpWidget(
        ChangeNotifierProvider<OdinNotifier>.value(
          value: notifier,
          child: MaterialApp(theme: ThemeData.dark(), home: const HomePage()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byTooltip('Odin Pro'), findsOneWidget);
      expect(
        find.text('Free: up to 100 MB, links last 24 hours.'),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('Odin Pro'));
      await tester.pumpAndSettle();
      expect(find.text('DEFAULT LINK DURATION'), findsOneWidget);
    });

    Future<void> pumpDesktopHome(
      WidgetTester tester,
      BillingService billing,
    ) async {
      tester.view.physicalSize = const Size(1366, 1024); // iPad landscape.
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      _registerEnv();
      final notifier = OdinNotifier(repositoryFactory: (_) => _Repo());
      addTearDown(notifier.dispose);
      locator.registerSingleton<BillingService>(billing);
      locator.registerSingleton<OdinNotifier>(notifier);
      await tester.pumpWidget(
        ChangeNotifierProvider<OdinNotifier>.value(
          value: notifier,
          child: MaterialApp(theme: ThemeData.dark(), home: const HomePage()),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('the desktop layout (iPad landscape) has the same Odin Pro '
        'button and policy line where Pro can be bought', (tester) async {
      final billing = FakeBilling();
      await pumpDesktopHome(tester, billing);

      expect(
        find.text('Free: up to 100 MB, links last 24 hours.'),
        findsOneWidget,
      );
      billing.setTier(SharingPolicy.month);
      await tester.pump();
      expect(
        find.text('Odin Pro: up to 5 GB, links last up to 30 days.'),
        findsOneWidget,
      );

      await tester.tap(find.byTooltip('Odin Pro'));
      await tester.pumpAndSettle();
      expect(find.text('DEFAULT LINK DURATION'), findsOneWidget);
    });

    testWidgets('the desktop layout has no Odin Pro button without billing', (
      tester,
    ) async {
      await pumpDesktopHome(tester, NoBillingService());
      expect(find.byTooltip('Odin Pro'), findsNothing);
      expect(
        find.text('Free: up to 100 MB, links last 24 hours.'),
        findsOneWidget,
      );
    });
  });
}

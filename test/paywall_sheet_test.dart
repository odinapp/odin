import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/pages/pro/paywall_sheet.dart';
import 'package:odin/services/billing_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _mib = 1024 * 1024;

const _yearly = ProPlan(
  tier: SharingPolicy.month,
  isYearly: true,
  priceString: r'$29.99',
  price: 29.99,
  perMonthString: r'$2.50',
  trialDays: 7,
  productId: 'odin_pro_yearly',
);
const _yearlyNoTrial = ProPlan(
  tier: SharingPolicy.month,
  isYearly: true,
  priceString: r'$29.99',
  price: 29.99,
  productId: 'odin_pro_yearly',
);
const _monthly = ProPlan(
  tier: SharingPolicy.month,
  priceString: r'$4.99',
  price: 4.99,
  productId: 'odin_pro_monthly',
);

class _Billing extends BillingService {
  _Billing({SharingTier initial = SharingPolicy.free}) {
    tier = initial;
  }

  bool offeringsFail = false;
  bool trial = true;
  bool includeMonthly = true;
  String? active;

  @override
  String? get activeProductId => active;

  Completer<BillingResult>? purchaseGate;
  Completer<BillingResult>? restoreGate;

  @override
  bool get isAvailable => true;

  @override
  String? get appUserId => r'$RCAnonymousID:abc';

  @override
  String? get managementUrl => null;

  @override
  Future<void> configure() => loadPreferences();

  @override
  Future<List<ProPlan>> offerings() async {
    if (offeringsFail) throw StateError('offline');
    return [trial ? _yearly : _yearlyNoTrial, if (includeMonthly) _monthly];
  }

  @override
  Future<BillingResult> purchase(ProPlan plan) =>
      purchaseGate?.future ?? Future.value(BillingResult.cancelled);

  @override
  Future<BillingResult> restore() =>
      restoreGate?.future ?? Future.value(BillingResult.cancelled);
}

/// Opens the paywall from a button and records what it returned.
Future<List<bool>> _open(
  WidgetTester tester,
  _Billing billing, {
  int? neededBytes,
}) async {
  tester.view.physicalSize = const Size(1170, 2532);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  final results = <bool>[];
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.dark(),
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () async => results.add(
              await showPaywall(
                context,
                billing: billing,
                neededBytes: neededBytes,
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return results;
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('neededBytes explains why Pro is needed', (tester) async {
    await _open(tester, _Billing(), neededBytes: 2000 * _mib);
    expect(
      find.text(
        'You’re sending 2.0 GB. Free sends up to 1 GB. Odin Pro sends up to '
        '5 GB.',
      ),
      findsOneWidget,
    );
    expect(find.text('Try 7 days free'), findsOneWidget);
    expect(find.byTooltip('Close'), findsOneWidget);
    expect(find.text('Restore purchases'), findsOneWidget);
    expect(find.text('Get help'), findsOneWidget);

    // Monthly has no trial: the button and the small print say what it costs.
    await tester.tap(find.text('Monthly'));
    await tester.pumpAndSettle();
    expect(find.text(r'Subscribe · $4.99 per month'), findsOneWidget);
    expect(
      find.textContaining('Only need this once? Cancel after sending.'),
      findsOneWidget,
    );
  });

  testWidgets('someone with one big file is told how to pay only once', (
    tester,
  ) async {
    await _open(tester, _Billing(), neededBytes: 2000 * _mib);
    expect(
      find.text(
        'Only need this once? Cancel after sending. Your link stays up until '
        'it expires.',
      ),
      findsOneWidget,
    );
  });

  testWidgets('without a trial, yearly points to monthly for one file', (
    tester,
  ) async {
    await _open(tester, _Billing()..trial = false, neededBytes: 2000 * _mib);
    expect(find.textContaining('trial'), findsNothing);
    expect(
      find.textContaining('Pick monthly, and cancel after sending.'),
      findsOneWidget,
    );
  });

  testWidgets('without a monthly plan, yearly does not say to pick monthly', (
    tester,
  ) async {
    await _open(
      tester,
      _Billing()
        ..trial = false
        ..includeMonthly = false,
      neededBytes: 2000 * _mib,
    );
    expect(find.textContaining('Pick monthly'), findsNothing);
    expect(
      find.textContaining('Only need this once? Cancel after sending.'),
      findsOneWidget,
    );
  });

  testWidgets(
    'a weekly subscriber or a file over 5 GB does not see one-file advice',
    (tester) async {
      await _open(
        tester,
        _Billing(initial: SharingPolicy.week),
        neededBytes: 2000 * _mib,
      );
      expect(find.textContaining('Only need this once?'), findsNothing);

      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      await _open(tester, _Billing(), neededBytes: 6 * 1024 * _mib);
      expect(find.textContaining('Only need this once?'), findsNothing);
    },
  );

  testWidgets('opened from the Pro page, it says nothing about one file', (
    tester,
  ) async {
    await _open(tester, _Billing());
    expect(find.textContaining('Only need this once?'), findsNothing);
    await tester.tap(find.text('Monthly'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining("Links you've already sent keep working"),
      findsOneWidget,
    );
  });

  testWidgets(
    'says before buying where Pro works, and names no rival on iOS',
    (tester) async {
      await _open(tester, _Billing());
      expect(find.textContaining('the website or a computer'), findsOneWidget);
      final ios = defaultTargetPlatform == TargetPlatform.iOS;
      expect(
        find.textContaining(
          ios
              ? 'Pro works on iPhone and iPad only'
              : 'Pro works on Android only, not on iPhone',
        ),
        findsOneWidget,
      );
      if (ios) {
        expect(find.textContaining('Android'), findsNothing);
        expect(find.textContaining('Google'), findsNothing);
      }
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );

  testWidgets('without neededBytes the top line is plain', (tester) async {
    await _open(tester, _Billing());
    expect(find.textContaining('Your files are'), findsNothing);
    expect(
      find.text('Send bigger files and keep links longer.'),
      findsOneWidget,
    );
  });

  testWidgets('offline: say so, keep Restore and legal, and let the upload '
      'go on', (tester) async {
    final results = await _open(
      tester,
      _Billing()..offeringsFail = true,
      neededBytes: 2000 * _mib,
    );
    expect(find.text('couldn’t load plans'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    expect(find.text('Restore purchases'), findsOneWidget);
    expect(find.text('Privacy'), findsOneWidget);
    expect(find.textContaining('the website or a computer'), findsOneWidget);

    await tester.tap(find.text('Send anyway'));
    await tester.pumpAndSettle();
    expect(results, [true]);
  });

  testWidgets('offline without a size has no Send anyway', (tester) async {
    await _open(tester, _Billing()..offeringsFail = true);
    expect(find.text('Send anyway'), findsNothing);
  });

  testWidgets('closing returns false for a free user', (tester) async {
    final results = await _open(tester, _Billing(), neededBytes: 2000 * _mib);
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(results, [false]);
  });

  testWidgets('a weekly user can switch, and is promised no trial', (
    tester,
  ) async {
    await _open(tester, _Billing(initial: SharingPolicy.week));
    expect(find.text('Your plan'), findsNothing);
    expect(find.text(r'Switch to yearly · $29.99 per year'), findsOneWidget);
    expect(find.textContaining('days free'), findsNothing);
    await tester.tap(find.text('Monthly'));
    await tester.pumpAndSettle();
    expect(find.text(r'Switch to monthly · $4.99 per month'), findsOneWidget);
  });

  testWidgets('a monthly user sees which of the two they have', (tester) async {
    await _open(
      tester,
      _Billing(initial: SharingPolicy.month)..active = 'odin_pro_monthly:p1m',
    );
    expect(find.text('Your plan'), findsOneWidget); // The badge.
    expect(find.text(r'Switch to yearly · $29.99 per year'), findsOneWidget);
    await tester.tap(find.text('Monthly'));
    await tester.pumpAndSettle();
    expect(find.text('Your plan'), findsNWidgets(2)); // And the button.
  });

  testWidgets('the sheet cannot be closed while a purchase is running', (
    tester,
  ) async {
    final billing = _Billing()..purchaseGate = Completer<BillingResult>();
    await _open(tester, billing);

    await tester.ensureVisible(find.text('Try 7 days free'));
    await tester.tap(find.text('Try 7 days free'));
    await tester.pump();
    expect(find.byTooltip('Close'), findsOneWidget);
    expect(
      tester.widget<IconButton>(find.byType(IconButton)).onPressed,
      isNull,
    );
    await tester.binding.handlePopRoute(); // System Back.
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(PaywallSheet), findsOneWidget);

    billing.purchaseGate!.complete(BillingResult.cancelled);
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(PaywallSheet), findsNothing);
  });

  testWidgets('it cannot be closed while a restore runs, plans or not', (
    tester,
  ) async {
    final billing = _Billing()
      ..offeringsFail = true
      ..restoreGate = Completer<BillingResult>();
    await _open(tester, billing, neededBytes: 2000 * _mib);
    await tester.ensureVisible(find.text('Restore purchases'));
    await tester.tap(find.text('Restore purchases'));
    await tester.pump();
    for (final button in [find.text('Send anyway'), find.byTooltip('Close')]) {
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(find.byType(PaywallSheet), findsOneWidget);
    }

    billing.restoreGate!.complete(BillingResult.cancelled);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(PaywallSheet), findsNothing);
  });

  test('a Pro user defaults to 7 days until they pick', () async {
    final billing = _Billing(initial: SharingPolicy.month);
    await billing.configure();
    expect(billing.defaultExpiryDays, 7);
    await billing.setDefaultExpiryDays(1);
    expect(billing.defaultExpiryDays, 1);
  });
}

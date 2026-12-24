import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/design/design.dart';
import 'package:odin/design/stickers.dart';
import 'package:odin/design/transfer_pages.dart';
import 'package:odin/pages/pro/paywall_sheet.dart';
import 'package:odin/pages/pro/pro_page.dart';
import 'package:odin/pages/update/update_required_page.dart';
import 'package:odin/services/billing_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Billing extends BillingService {
  _Billing({this.offline = false});

  final bool offline;

  @override
  bool get isAvailable => true;
  @override
  String? get appUserId => null;
  @override
  String? get managementUrl => null;
  @override
  Future<void> configure() async {}
  @override
  Future<List<ProPlan>> offerings() async => offline
      ? const []
      : const [
          ProPlan(
            tier: SharingPolicy.month,
            isYearly: true,
            priceString: r'$29.99',
            price: 29.99,
            perMonthString: r'$2.50',
            trialDays: 7,
          ),
          ProPlan(
            tier: SharingPolicy.month,
            priceString: r'$4.99',
            price: 4.99,
          ),
        ];
  @override
  Future<BillingResult> purchase(ProPlan plan) async => BillingResult.done;
  @override
  Future<BillingResult> restore() async => BillingResult.done;
}

/// Every kind of phone page scrolls instead of overflowing, on the smallest
/// phone with the largest text and in landscape.
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  final pages = <String, Widget Function()>{
    'paywall': () => PaywallSheet(billing: _Billing(), neededBytes: 2 << 30),
    'paywall offline': () =>
        PaywallSheet(billing: _Billing(offline: true), neededBytes: 2 << 30),
    'pro': () => ProPage(billing: _Billing()),
    'update': () => UpdateRequiredPage(onDismiss: () {}),
    'transfer': () => Scaffold(
      body: TransferPage(
        name: 'A very long holiday video name from the beach.mov',
        kind: ParcelKind.film,
        progress: .45,
        percent: 45,
        headline: 'about 10 s left',
        detail: '190 MB of 414 MB · 27.7 MB/s',
        label: 'Upload progress',
        warning: 'Keep Odin open until it’s done',
        onBack: () {},
        onCancel: () {},
      ),
    ),
    'failure': () => Scaffold(
      body: OopsPage(
        art: const Unplugged(),
        title: 'We got cut off',
        body: 'Lost connection. Your upload is saved at 45%.',
        onBack: () {},
        actions: [
          BigButton('Keep going with Odin Pro', onPressed: () {}),
          BigButton('Back to home', kind: ButtonKind.soft, onPressed: () {}),
        ],
      ),
    ),
  };

  for (final MapEntry(key: name, value: page) in pages.entries) {
    for (final (size, scale) in const [
      (Size(320, 568), 2.0),
      (Size(667, 375), 1.0),
      (Size(390, 844), 1.0),
    ]) {
      testWidgets('$name fits $size at text x$scale', (tester) async {
        tester.view.physicalSize = size * 2;
        tester.view.devicePixelRatio = 2;
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearAllTestValues);
        await tester.pumpWidget(
          MaterialApp(theme: ThemeData.dark(), home: page()),
        );
        await tester.pump(const Duration(seconds: 1));
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('a title breaks into lines of about the same length', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Center(
          child: SizedBox(width: 330, child: BigTitle('aa aa aa aa', size: 40)),
        ),
      ),
    );
    // 8 letters fit in 330, so plain wrapping gives "aa aa aa" and "aa".
    expect(tester.getSize(find.text('aa aa aa aa')).width, lessThan(260));
  });

  testWidgets('a loop repaints itself, not the page around it', (tester) async {
    Look.loops = true;
    addTearDown(() => Look.loops = false);
    var painted = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Column(
          children: [
            CustomPaint(painter: _Counter(() => painted++)),
            const Sticker(StickerArt.star, 60, float: true),
          ],
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    final before = painted;
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    expect(painted, before);
    await tester.pumpWidget(const SizedBox());
  });
}

class _Counter extends CustomPainter {
  _Counter(this.onPaint);

  final VoidCallback onPaint;

  @override
  void paint(Canvas canvas, Size size) => onPaint();

  @override
  bool shouldRepaint(_Counter old) => false;
}

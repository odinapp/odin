import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/pages/download/view.dart';
import 'package:odin/pages/upload/view.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/utilities/networking.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

void main() {
  test('too many files shows the zip advice', () {
    expect(
      uploadFailureMessage(
        const core.OdinFailure(core.OdinFailureReason.tooManyFiles),
      ),
      'Odin can send up to 10,000 files at once. Zip the folder first, then '
      'send the zip.',
    );
  });

  testWidgets('the success screen shows the link, its QR code and the code', (
    tester,
  ) async {
    final result = core.UploadResult(
      code: core.ShareCode('K7QM3XPA', '7XK2QF9MPR4TW8ZDH3NV'),
      ownerSecret: 'owner',
      expiresAt: DateTime.utc(2026, 12, 16, 12),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ShareDetails(
              color: OColor(),
              result: result,
              linkBase: Uri.parse('https://odin.prismwalls.com/'),
            ),
          ),
        ),
      ),
    );

    const link = 'https://odin.prismwalls.com/d/K7QM3XPA#7XK2QF9MPR4TW8ZDH3NV';
    expect(find.text(link), findsOneWidget);
    expect(find.text('K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NV'), findsOneWidget);
    expect(find.byType(QrImageView), findsOneWidget);
    expect(
      find.textContaining('Anyone with the link or code can open'),
      findsOneWidget,
    );
  });

  group('download input', () {
    late OdinNotifier notifier;

    setUp(() {
      notifier = OdinNotifier();
      locator.registerSingleton<OdinNotifier>(notifier);
    });
    tearDown(() => locator.reset());

    Future<void> pumpPage(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1200, 2400);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: notifier,
          // The app only ships a dark theme; OColor has no light variants.
          child: MaterialApp(
            theme: ThemeData.dark(),
            home: const DownloadPage(),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('waits for a whole code before complaining', (tester) async {
      await pumpPage(tester);
      await tester.enterText(find.byType(TextField), 'K7QM3XPA-7XK2');
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.textContaining('28 letters'), findsNothing);
    });

    testWidgets('rejects a malformed code with the reason', (tester) async {
      await pumpPage(tester);
      await tester.enterText(
        find.byType(TextField),
        'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NV-XX',
      );
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('A code has 28 letters and numbers.'), findsOneWidget);
      expect(notifier.miniApiStatus, ApiStatus.failed);
    });
  });

  test('a wrong secret reads as a mismatch, not as missing', () {
    expect(
      lookupFailureMessage(
        const core.OdinFailure(core.OdinFailureReason.wrongCode),
      ),
      "That code doesn't match this file.",
    );
    expect(
      lookupFailureMessage(
        const core.OdinFailure(core.OdinFailureReason.notFound),
      ),
      contains('expired'),
    );
  });
}

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/pages/download/view.dart';
import 'package:odin/pages/upload/view.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/utilities/networking.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';

void main() {
  test('too many files shows the zip advice', () {
    expect(
      uploadFailureMessage(
        const core.OdinFailure(core.OdinFailureReason.tooManyFiles),
      ),
      core.tooManyFilesMessage,
    );
  });

  testWidgets('the success screen shows the link, its QR code and the code', (
    tester,
  ) async {
    final result = core.UploadResult(
      code: core.ShareCode('K7QM3XPA', '7XK2QF9MPR4TW8ZDH3NV'),
      ownerSecret: 'owner',
      expiresAt: DateTime.now().add(const Duration(hours: 24)),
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
    expect(find.text('Share link'), findsOneWidget);
    expect(find.text('K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NV'), findsOneWidget);
    expect(find.text('QR code'), findsOneWidget);
    expect(
      find.textContaining('Anyone with the link or the words can open it'),
      findsOneWidget,
    );

    // The link itself is behind Copy link (and Share link and the QR code).
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.tap(find.text('Copy link'));
    await tester.pump();
    expect(copied, link);
    expect(
      find.textContaining('Link copied. The link expires '),
      findsOneWidget,
    );
    expect(find.textContaining('Tell them soon.'), findsOneWidget);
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

      expect(find.text('That code is not complete.'), findsOneWidget);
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

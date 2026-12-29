import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/design/transfer_pages.dart';
import 'package:odin/widgets/support_link.dart';

void main() {
  test('the help mail has a readable subject and the app user id', () {
    final uri = supportUri(r'$RCAnonymousID:abc');
    expect(uri.scheme, 'mailto');
    expect(uri.path, supportEmail);
    // Mail apps decode %20 but show a "+" as it is.
    expect(uri.query, startsWith('subject=Odin%20help&'));
    expect(uri.queryParameters['body'], contains(r'$RCAnonymousID:abc'));
    expect(supportUri(null).query, 'subject=Odin%20help');
  });

  testWidgets('an error page offers help, and shows the address when no mail '
      'app opens', (tester) async {
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: OopsPage(
            art: const SizedBox(),
            title: 'Can’t reach Odin',
            body: 'Check your connection.',
            onBack: () {},
            actions: const [],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // There is no launcher plugin here. That answer comes from the engine, so
    // it needs real time.
    await tester.runAsync(() async {
      await tester.tap(find.text('Get help'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pumpAndSettle();
    expect(find.text('Write to $supportEmail'), findsOneWidget);
    expect(copied, isNull);
    await tester.tap(find.text('Copy'));
    expect(copied, supportEmail);
  });

  testWidgets(
    'openSupport catches non-Exception errors and skips an unmounted page',
    (tester) async {
      late BuildContext pageContext;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                pageContext = context;
                return const SizedBox();
              },
            ),
          ),
        ),
      );

      // A successful launch shows no fallback.
      await openSupport(pageContext, launch: (_) async => true);
      await tester.pumpAndSettle();
      expect(find.text('Write to $supportEmail'), findsNothing);

      // An Error (not Exception) falls back to showing the address.
      await openSupport(
        pageContext,
        launch: (_) async => throw UnsupportedError('no mail'),
      );
      await tester.pumpAndSettle();
      expect(find.text('Write to $supportEmail'), findsOneWidget);

      // Clear the previous snackbar, then unmount the page while launch waits.
      ScaffoldMessenger.of(pageContext).clearSnackBars();
      await tester.pumpAndSettle();
      final gate = Completer<bool>();
      final pending = openSupport(pageContext, launch: (_) => gate.future);
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox())),
      );
      gate.complete(false);
      await pending;
      await tester.pumpAndSettle();
      expect(find.text('Write to $supportEmail'), findsNothing);
    },
  );

  testWidgets(
    'openSupport shows the address on a pushed page with its own Scaffold',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => Scaffold(
                      body: Builder(
                        builder: (inner) => TextButton(
                          onPressed: () =>
                              openSupport(inner, launch: (_) async => false),
                          child: const Text('Help'),
                        ),
                      ),
                    ),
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
      await tester.tap(find.text('Help'));
      await tester.pumpAndSettle();
      expect(find.text('Write to $supportEmail'), findsOneWidget);
    },
  );
}

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:odin/services/clipboard_pickup.dart';

const _hosts = {'odin.prismwalls.com'};
const _words = 'tiger taco squad bunch latch';
const _link = 'https://odin.prismwalls.com/d/#tiger-taco-squad-bunch-latch';

void main() {
  group('odinShareFromText', () {
    test('accepts an Odin link and five words', () {
      expect(odinShareFromText(' $_link\n', _hosts), _link);
      expect(odinShareFromText(_words, _hosts), _words);
    });

    test('ignores other text and other sites', () {
      expect(odinShareFromText(null, _hosts), isNull);
      expect(odinShareFromText('hello there', _hosts), isNull);
      expect(odinShareFromText('one two three', _hosts), isNull);
      expect(
        odinShareFromText(
          'https://example.com/d/#tiger-taco-squad-bunch-latch',
          _hosts,
        ),
        isNull,
      );
    });
  });

  group('clipboardMayHoldLink', () {
    final messenger =
        TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
    const native = MethodChannel('com.odin.odin/clipboard');

    // The clipboard holds text; only [hasLink] says whether it is a link.
    void clipboard({required bool hasLink}) {
      messenger
        ..setMockMethodCallHandler(native, (_) async => hasLink)
        ..setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async => switch (call.method) {
            'Clipboard.hasStrings' => {'value': true},
            _ => throw StateError('read the clipboard: ${call.method}'),
          },
        );
    }

    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger
        ..setMockMethodCallHandler(native, null)
        ..setMockMethodCallHandler(SystemChannels.platform, null);
    });

    test('on iOS only a web link counts, and nothing is read', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      clipboard(hasLink: false);
      expect(await clipboardMayHoldLink(), isFalse);
      clipboard(hasLink: true);
      expect(await clipboardMayHoldLink(), isTrue);
    });

    test('on Android any text counts', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      clipboard(hasLink: false);
      expect(await clipboardMayHoldLink(), isTrue);
    });

    test('a missing channel or platform error returns false quietly', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      messenger.setMockMethodCallHandler(native, null);
      expect(await clipboardMayHoldLink(), isFalse);

      messenger.setMockMethodCallHandler(
        native,
        (_) async => throw PlatformException(code: 'boom'),
      );
      expect(await clipboardMayHoldLink(), isFalse);

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (_) async => throw PlatformException(code: 'boom'),
      );
      expect(await clipboardMayHoldLink(), isFalse);
    });
  });

  group('ClipboardPickup', () {
    late List<String> log;
    late List<String> opened;

    ClipboardPickup make({
      bool first = true,
      bool hasText = true,
      bool answer = true,
      bool canPrompt = true,
      String? text = _link,
    }) => ClipboardPickup(
      isFirstRun: () async => first,
      markDone: () async => log.add('done'),
      canPrompt: () => canPrompt,
      hosts: _hosts,
      mayHoldLink: () async {
        log.add('mayHoldLink');
        return hasText;
      },
      readText: () async {
        log.add('read');
        return text;
      },
      ask: () async {
        log.add('ask');
        return answer;
      },
      open: opened.add,
      notOdin: () => log.add('notOdin'),
      openEmpty: () => log.add('openEmpty'),
    );

    setUp(() {
      log = [];
      opened = [];
    });

    test(
      'opens the copied link after Open, reading only after the tap',
      () async {
        await make().run();
        expect(opened, [_link]);
        expect(log.indexOf('ask'), lessThan(log.indexOf('read')));
      },
    );

    test('never reads the clipboard on No thanks', () async {
      await make(answer: false).run();
      expect(opened, isEmpty);
      expect(log, isNot(contains('read')));
    });

    test('does nothing after the first launch', () async {
      await make(first: false).run();
      expect(log, isEmpty);
      expect(opened, isEmpty);
    });

    test('marks done, but does not ask, when the clipboard is empty', () async {
      await make(hasText: false).run();
      expect(log, ['done', 'mayHoldLink']);
    });

    test('does not throw or ask when checking the clipboard fails', () async {
      final pickup = ClipboardPickup(
        isFirstRun: () async => true,
        markDone: () async => log.add('done'),
        canPrompt: () => true,
        hosts: _hosts,
        mayHoldLink: () async => throw StateError('no channel'),
        readText: () async => throw StateError('must not read'),
        ask: () async {
          log.add('ask');
          return true;
        },
        open: opened.add,
      );
      await pickup.run();
      expect(log, ['done']);
      expect(opened, isEmpty);
    });

    test('does not ask when the app opened on a deep link', () async {
      await make(canPrompt: false).run();
      expect(log, ['done']);
    });

    test('does not open text that is not an Odin share, and says so', () async {
      await make(text: 'milk, eggs').run();
      expect(opened, isEmpty);
      expect(log.last, 'notOdin');
    });

    test('a refused clipboard read opens the receive screen instead of '
        'saying it is not an Odin link', () async {
      await make(text: null).run();
      expect(opened, isEmpty);
      expect(log.last, 'openEmpty');
      expect(log, isNot(contains('notOdin')));
    });

    test('a fresh install is a first run; an update from an older version '
        'is not', () async {
      SharedPreferences.setMockInitialValues({});
      expect(await ClipboardPickup.storedIsFirstRun(), isTrue);
      SharedPreferences.setMockInitialValues({'flutter.default_expiry': 7});
      expect(await ClipboardPickup.storedIsFirstRun(), isFalse);
    });
  });
}

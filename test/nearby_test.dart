import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/pages/download/view.dart';
import 'package:odin/pages/upload/view.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/transfer_tracker.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';

class _NoHost implements TransferHost {
  @override
  Future<void> start(String text, {required bool upload}) async {}
  @override
  Future<void> update(String text, {required bool upload}) async {}
  @override
  Future<void> stop() async {}
}

const _channel = MethodChannel('com.odin.odin/nearby');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory tmp;
  late OdinNotifier notifier;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('odin_nearby_app');
    notifier = OdinNotifier(
      saveDirProvider: () async => '${tmp.path}/out',
      transferHost: _NoHost(),
      keepScreenOn: (_) async {},
      appVersion: () => '1.0.0',
    );
    locator.registerSingleton<OdinNotifier>(notifier);
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(_channel, null);
    await locator.reset();
    tmp.deleteSync(recursive: true);
  });

  /// What the Swift side would say.
  Future<void> native(String method, Object? arguments) =>
      messenger.handlePlatformMessage(
        _channel.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall(method, arguments),
        ),
        null,
      );

  Future<void> show(WidgetTester tester, Widget page) => tester.pumpWidget(
    ChangeNotifierProvider<OdinNotifier>.value(
      value: notifier,
      child: MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(body: page),
      ),
    ),
  );

  test(
    'a nearby share lands in the downloads and a retry reconnects',
    () async {
      HttpOverrides.global = null; // flutter_test answers 400 to everything.
      final file = File('${tmp.path}/a.bin')
        ..writeAsBytesSync(List.generate(3 << 20, (i) => i % 251));
      final sender = await core.NearbySender.prepare([
        file.path,
      ], name: 'iPhone 17 Pro');
      addTearDown(sender.close);
      final base = Uri.parse('http://127.0.0.1:${await sender.listen()}/');
      sender.onChanged = () {
        if (sender.phase == core.NearbyPhase.confirming) sender.accept();
      };
      final pairing = await core.NearbyPairing.start(base, name: 'iPhone Air');
      final code = await pairing.code;

      var tries = 0;
      Future<Uri> connect() async =>
          ++tries == 1 ? throw PlatformException(code: 'gone') : base;
      await notifier.downloadNearby(code, connect);
      expect(notifier.downloadFailure, isNotNull);
      await notifier.download();
      expect(notifier.downloadFailure, isNull);
      expect(tries, 2);
      expect(
        File(notifier.downloadResult!.path).readAsBytesSync(),
        file.readAsBytesSync(),
      );
      for (var i = 0; sender.phase != core.NearbyPhase.done; i++) {
        if (i > 200) fail('the sender never heard');
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      // The next link goes to Odin's server again, not to the phone.
      notifier.resetDownload();
      await notifier.download();
      expect(tries, 2);
    },
  );

  testWidgets('lists the phones nearby and says when one can’t be reached', (
    tester,
  ) async {
    final calls = <String>[];
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call.method);
      if (call.method == 'connect') throw PlatformException(code: 'listen');
      return null;
    });
    await show(tester, NearbyReceive(onBack: () {}));
    expect(find.text('looking around'), findsOneWidget);
    expect(calls, ['browse']);

    await native('found', ['iPhone 17 Pro', 'iPhone 17 Pro (2)']);
    await tester.pump();
    expect(find.text('who’s sending?'), findsOneWidget);
    await tester.tap(find.text('iPhone 17 Pro (2)'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Couldn’t reach that phone'), findsOneWidget);
    expect(find.text('iPhone 17 Pro'), findsOneWidget);

    await native('failed', 'gone');
    await tester.pump();
    expect(find.textContaining('Something went wrong'), findsOneWidget);

    await native('denied', null);
    await tester.pump();
    expect(find.text('Open Settings'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    expect(calls.last, 'stop');
  });

  test('leaving nearby stops its download and forgets the phone', () async {
    var tries = 0;
    final never = Completer<Uri>();
    unawaited(
      notifier.downloadNearby(core.ShareCode.random(), () {
        tries++;
        return never.future;
      }),
    );
    await Future<void>.delayed(Duration.zero);
    expect(tries, 1);
    expect(notifier.hasForegroundTransfer, isTrue);

    notifier.leaveNearby();
    expect(notifier.hasForegroundTransfer, isFalse);
    expect(notifier.downloadFailure, isNull);
    expect(notifier.reportableCode, isNull);
    await notifier.download();
    expect(tries, 1);
  });

  testWidgets('closing the nearby screen stops the download it started', (
    tester,
  ) async {
    messenger.setMockMethodCallHandler(_channel, (_) async => null);
    await show(tester, NearbyReceive(onBack: () {}));
    final way = Completer<Uri>();
    unawaited(
      notifier.downloadNearby(core.ShareCode.random(), () => way.future),
    );
    await tester.pump();
    expect(notifier.hasForegroundTransfer, isTrue);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(notifier.hasForegroundTransfer, isFalse);
    expect(notifier.reportableCode, isNull);
    // The way to the phone closed with the screen.
    way.completeError(PlatformException(code: 'listen'));
    await tester.pump();
    expect(notifier.downloadFailure, isNull);
  });

  testWidgets('a try that was left can’t end the next one', (tester) async {
    final connects = <Completer<int>>[];
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method != 'connect') return null;
      connects.add(Completer());
      return connects.last.future;
    });
    await show(tester, NearbyReceive(onBack: () {}));
    await native('found', ['iPhone 17 Pro']);
    await tester.pump();

    await tester.tap(find.text('iPhone 17 Pro'));
    await tester.pump();
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.tap(find.text('iPhone 17 Pro'));
    await tester.pump();
    expect(connects, hasLength(2));

    connects.first.completeError(PlatformException(code: 'listen'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Reaching'), findsOneWidget);
    expect(find.textContaining('Couldn’t reach'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a name that would not print is not listed', (tester) async {
    messenger.setMockMethodCallHandler(_channel, (_) async => null);
    await show(tester, NearbyReceive(onBack: () {}));
    await native('found', ['iPhone 17 Pro', 'iPhone\u202e Air', 'a\nb']);
    await tester.pump();
    expect(find.byIcon(Icons.phone_iphone_rounded), findsOneWidget);
    expect(find.text('iPhone 17 Pro'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('both phones’ screens fit a small phone with large text', (
    tester,
  ) async {
    messenger.setMockMethodCallHandler(_channel, (_) async => null);
    tester.view.physicalSize = const Size(640, 1136);
    tester.view.devicePixelRatio = 2;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    await show(tester, NearbyReceive(onBack: () {}));
    await native('found', ['iPhone 17 Pro Max', 'iPhone 17 Pro Max (2)']);
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
    await show(
      tester,
      NearbySend(
        files: [File('${tmp.path}/gone.mov')],
        onBack: () {},
        onDone: () {},
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('only iPhones offer it', (tester) async {
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    for (final (platform, matcher) in [
      (TargetPlatform.android, findsNothing),
      (TargetPlatform.iOS, findsOneWidget),
    ]) {
      debugDefaultTargetPlatformOverride = platform;
      await show(tester, const DownloadPage());
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Paste link'), findsOneWidget);
      expect(find.text('From a nearby iPhone'), matcher);
      await tester.pumpWidget(const SizedBox());
    }
    debugDefaultTargetPlatformOverride = null;
  });
}

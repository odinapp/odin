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
import 'package:odin/utilities/networking.dart';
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

  testWidgets(
    'cancelling on the words screen tells the sender before closing the tunnel',
    (tester) async {
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousOverrides);

      final file = File('${tmp.path}/a.bin')..writeAsBytesSync([1, 2, 3]);
      final (sender, senderPort) = (await tester.runAsync(() async {
        final s = await core.NearbySender.prepare([
          file.path,
        ], name: 'iPhone 17 Pro');
        return (s, await s.listen());
      }))!;
      addTearDown(() => tester.runAsync(sender.close));

      // A loopback proxy that drops immediately on browse/stop, like Swift's
      // NearbyHost.closeListener().
      ServerSocket? proxy;
      final sockets = <Socket>[];
      void closeTunnel() {
        final p = proxy;
        proxy = null;
        unawaited(p?.close());
        for (final s in List.of(sockets)) {
          s.destroy();
        }
        sockets.clear();
      }

      addTearDown(closeTunnel);
      Future<int> openTunnel() async {
        closeTunnel();
        final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        proxy = server;
        server.listen((client) async {
          sockets.add(client);
          try {
            final target = await Socket.connect('127.0.0.1', senderPort);
            sockets.add(target);
            client.listen(
              target.add,
              onDone: target.close,
              onError: (_) => target.destroy(),
            );
            target.listen(
              client.add,
              onDone: client.close,
              onError: (_) => client.destroy(),
            );
          } on Object {
            client.destroy();
          }
        });
        return server.port;
      }

      final calls = <String>[];
      messenger.setMockMethodCallHandler(_channel, (call) async {
        calls.add(call.method);
        switch (call.method) {
          case 'connect':
            return openTunnel();
          case 'browse':
          case 'stop':
            closeTunnel();
            return null;
          default:
            return null;
        }
      });

      Future<void> waitFor(bool Function() check) async {
        for (var i = 0; !check(); i++) {
          if (i > 200) fail('timed out in ${sender.phase}');
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
      }

      await show(tester, NearbyReceive(onBack: () {}));
      await native('found', ['iPhone 17 Pro']);
      await tester.pump();

      // Cancel button on the words screen.
      await tester.tap(find.text('iPhone 17 Pro'));
      await waitFor(() => sender.phase == core.NearbyPhase.confirming);
      await tester.pump();
      expect(find.text('same words there?'), findsOneWidget);

      await tester.tap(find.text('Cancel'));
      await waitFor(() => sender.phase == core.NearbyPhase.waiting);
      await waitFor(() => calls.last == 'browse');

      // Disposing the screen while on the words screen.
      await tester.tap(find.text('iPhone 17 Pro'));
      await waitFor(() => sender.phase == core.NearbyPhase.confirming);
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      await waitFor(() => sender.phase == core.NearbyPhase.waiting);
      await waitFor(() => calls.last == 'stop');
    },
  );

  testWidgets(
    'cancelling a nearby download uses nearby copy and shows Download stopped at 0%',
    (tester) async {
      messenger.setMockMethodCallHandler(_channel, (call) async => null);
      await show(tester, NearbyReceive(onBack: () {}));
      await native('found', ['iPhone 17 Pro']);
      await tester.pump();

      // Pick a phone that never answers connect, then start a nearby download.
      final way = Completer<Uri>();
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == 'connect') return Completer<int>().future;
        return null;
      });
      await tester.tap(find.text('iPhone 17 Pro'));
      await tester.pump();
      unawaited(
        notifier.downloadNearby(core.ShareCode.random(), () => way.future),
      );
      await tester.pump();

      // Tap Cancel -> confirm sheet must not mention a link.
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.textContaining('link'), findsNothing);
      await tester.tap(find.text('Stop'));
      way.completeError(PlatformException(code: 'cancelled'));
      await tester.pumpAndSettle();
      expect(find.text('download stopped'), findsOneWidget);
      expect(find.textContaining('You stopped it'), findsOneWidget);

      // If the download finishes while the Back confirm sheet is open,
      // tapping Stop must keep the Delivered screen instead of resetting it.
      final way2 = Completer<Uri>();
      unawaited(
        notifier.downloadNearby(core.ShareCode.random(), () => way2.future),
      );
      await tester.pump();
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();
      // Finish the download while the sheet is open.
      final saved = File('${tmp.path}/done.txt')..writeAsStringSync('ok');
      notifier
        ..downloadResult = core.DownloadResult(
          path: saved.path,
          extracted: false,
          info: core.FileInfo(
            name: 'done.txt',
            size: 2,
            ctSize: core.ctLen(2),
            zipped: false,
            fileCount: 1,
            files: const [core.FileEntry(path: 'done.txt', size: 2)],
            expiresAt: DateTime.now().add(const Duration(days: 1)),
          ),
        )
        ..apiStatus = ApiStatus.init;
      await tester.pump();
      await tester.tap(find.text('Stop'));
      await tester.pumpAndSettle();
      expect(find.text('delivered!'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      way2.completeError(PlatformException(code: 'done'));
      await tester.pump();
    },
  );

  testWidgets('NearbyReceive clears a browser error after restart', (
    tester,
  ) async {
    messenger.setMockMethodCallHandler(_channel, (_) async => null);
    await show(tester, NearbyReceive(onBack: () {}));
    await native('failed', 'gone');
    await tester.pump();
    expect(find.textContaining('Something went wrong'), findsOneWidget);

    for (final state in const [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pump();
    expect(find.textContaining('Something went wrong'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'NearbySend fails on listener error during confirming, recovers on restart, and stops advertising on done',
    (tester) async {
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousOverrides);

      final file = File('${tmp.path}/a.bin')..writeAsBytesSync([1, 2, 3, 4]);
      final calls = <String>[];
      int? port;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        calls.add(call.method);
        if (call.method == 'advertise') {
          port = (call.arguments as Map)['port'] as int;
        }
        return null;
      });

      await show(
        tester,
        NearbySend(files: [file], onBack: () {}, onDone: () {}),
      );
      for (var i = 0; port == null; i++) {
        if (i > 200) fail('never advertised');
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }

      // Listener fails during waiting, then recovers on app restart.
      await native('failed', 'gone');
      await tester.pump();
      expect(find.text('that didn’t work'), findsOneWidget);
      port = null;
      for (final state in const [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      for (var i = 0; port == null; i++) {
        if (i > 200) fail('never re-advertised after restart');
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(find.text('waiting for the other iphone'), findsOneWidget);

      Future<T> drive<T>(Future<T> future) async {
        T? value;
        Object? error;
        StackTrace? stack;
        var done = false;
        unawaited(
          future.then(
            (v) {
              value = v;
              done = true;
            },
            onError: (Object e, StackTrace s) {
              error = e;
              stack = s;
              done = true;
            },
          ),
        );
        for (var i = 0; !done; i++) {
          if (i > 200) fail('timed out driving future');
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        if (error != null) Error.throwWithStackTrace(error!, stack!);
        return value as T;
      }

      // Listener fails during confirming -> shows error and declines pairing.
      final pairing = await drive(
        core.NearbyPairing.start(
          Uri.parse('http://127.0.0.1:$port/'),
          name: 'iPhone Air',
        ),
      );
      for (var i = 0; find.text('same words there?').evaluate().isEmpty; i++) {
        if (i > 200) fail('never reached confirming');
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      await native('failed', 'gone');
      await tester.pump();
      expect(find.text('that didn’t work'), findsOneWidget);
      await expectLater(
        drive(pairing.code),
        throwsA(isA<core.NearbyException>()),
      );

      // Tap Try again, pair, finish transfer -> stops advertising on done.
      port = null;
      await tester.tap(find.text('Try again'));
      await tester.pump();
      for (var i = 0; port == null; i++) {
        if (i > 200) fail('never re-advertised');
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      final base = Uri.parse('http://127.0.0.1:$port/');
      final second = await drive(
        core.NearbyPairing.start(base, name: 'iPhone Air'),
      );
      for (var i = 0; find.text('same words there?').evaluate().isEmpty; i++) {
        if (i > 200) fail('never reached confirming (2)');
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      await tester.tap(find.text('They match, send'));
      await tester.pump();
      final code = await drive(second.code);
      calls.clear();
      await drive(core.NearbyPairing.finished(base, code));
      await tester.pump();
      expect(find.text('delivered!'), findsOneWidget);
      expect(calls, contains('stop'));

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('a share waits while NearbySend is open', (tester) async {
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    messenger.setMockMethodCallHandler(_channel, (_) async => null);

    final a = File('${tmp.path}/a.txt')..writeAsStringSync('hello');
    final b = File('${tmp.path}/b.txt')..writeAsStringSync('world');
    await show(tester, UploadPage(uploadFiles: [a]));
    await tester.pumpAndSettle();
    expect(isSendingNearby, isFalse);
    await tester.tap(find.text('Send to a nearby iPhone'));
    await tester.pump();
    expect(isSendingNearby, isTrue);
    expect(addToReadySend([b]), isFalse);
    await tester.pumpWidget(const SizedBox());
    expect(isSendingNearby, isFalse);
    debugDefaultTargetPlatformOverride = null;
  });

  test('leaving nearby while connecting skips creating a repository', () async {
    var created = 0;
    final n = OdinNotifier(
      repositoryFactory: (config) {
        created++;
        return core.OdinRepositoryImpl(config: config);
      },
      saveDirProvider: () async => '${tmp.path}/out',
      transferHost: _NoHost(),
      keepScreenOn: (_) async {},
      appVersion: () => '1.0.0',
    );
    addTearDown(n.dispose);
    final way = Completer<Uri>();
    unawaited(n.downloadNearby(core.ShareCode.random(), () => way.future));
    await Future<void>.delayed(Duration.zero);
    n.leaveNearby();
    way.complete(Uri.parse('http://127.0.0.1:1/'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(created, 0);
  });
}

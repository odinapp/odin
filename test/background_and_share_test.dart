import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/widgets/keep_transfer_on_back.dart';
import 'package:odin/services/share_intake.dart';
import 'package:odin/services/transfer_tracker.dart';

/// Records host calls as strings, e.g. `start:Sending · 0%:up`.
class FakeTransferHost implements TransferHost {
  final calls = <String>[];

  @override
  Future<void> start(String text, {required bool upload}) async =>
      calls.add('start:$text:${upload ? 'up' : 'down'}');

  @override
  Future<void> update(String text, {required bool upload}) async =>
      calls.add('update:$text:${upload ? 'up' : 'down'}');

  @override
  Future<void> stop() async => calls.add('stop');
}

/// Each `start` stays pending until its completer in [starts] is finished.
class ScriptedTransferHost extends FakeTransferHost {
  final starts = <Completer<void>>[];

  @override
  Future<void> start(String text, {required bool upload}) {
    calls.add('start:$text:${upload ? 'up' : 'down'}');
    final completer = Completer<void>();
    starts.add(completer);
    return completer.future;
  }
}

void main() {
  testWidgets('sendToBackground invokes transfers background directly', (
    tester,
  ) async {
    final platformCalls = <String>[];
    final transferCalls = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      platformCalls.add(call.method);
      return null;
    });
    const transfers = MethodChannel('com.odin.odin/transfers');
    messenger.setMockMethodCallHandler(transfers, (call) async {
      transferCalls.add(call.method);
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      messenger.setMockMethodCallHandler(transfers, null);
    });

    await AndroidTransferHost.sendToBackground();
    expect(transferCalls, ['background']);
    expect(platformCalls, isEmpty);
  });

  testWidgets('sendToBackground falls back to SystemNavigator.pop', (
    tester,
  ) async {
    final calls = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      calls.add(call.method);
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    // An older native side without 'background'.
    const transfers = MethodChannel('com.odin.odin/transfers');
    messenger.setMockMethodCallHandler(
      transfers,
      (call) async => throw MissingPluginException(),
    );
    addTearDown(() => messenger.setMockMethodCallHandler(transfers, null));
    await AndroidTransferHost.sendToBackground();
    expect(calls, contains('SystemNavigator.pop'));
  });

  TestWidgetsFlutterBinding.ensureInitialized();

  group('KeepTransferOnBack', () {
    testWidgets('Android Back during a transfer backgrounds the app', (
      tester,
    ) async {
      final (backgrounded, popped) = await _pumpTransferRoute(
        tester,
        android: true,
        transferring: true,
      );
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(backgrounded, [1]);
      expect(popped, isEmpty);
      expect(find.text('transfer'), findsOneWidget);
    });

    testWidgets(
      'Android predictive back swipe during a transfer backgrounds instead of popping',
      (tester) async {
        final (backgrounded, popped) = await _pumpTransferRoute(
          tester,
          android: true,
          transferring: true,
        );
        final claimed = await _predictiveBackSwipe(tester, commit: true);
        await tester.pumpAndSettle();

        expect(claimed, isFalse);
        expect(backgrounded, [1]);
        expect(popped, isEmpty);
        expect(find.text('transfer'), findsOneWidget);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'cancelled Android predictive back swipe during a transfer does nothing',
      (tester) async {
        final (backgrounded, popped) = await _pumpTransferRoute(
          tester,
          android: true,
          transferring: true,
        );
        final claimed = await _predictiveBackSwipe(tester, commit: false);
        await tester.pumpAndSettle();

        expect(claimed, isFalse);
        expect(backgrounded, isEmpty);
        expect(popped, isEmpty);
        expect(find.text('transfer'), findsOneWidget);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets('Back and predictive back with no transfer pop as usual', (
      tester,
    ) async {
      final (backgrounded1, popped1) = await _pumpTransferRoute(
        tester,
        android: true,
        transferring: false,
      );
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(backgrounded1, isEmpty);
      expect(popped1, [true]);
      expect(find.text('home'), findsOneWidget);

      final (backgrounded2, popped2) = await _pumpTransferRoute(
        tester,
        android: true,
        transferring: false,
      );
      final claimed = await _predictiveBackSwipe(tester, commit: true);
      await tester.pumpAndSettle();

      expect(claimed, isTrue);
      expect(backgrounded2, isEmpty);
      expect(popped2, [true]);
      expect(find.text('home'), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets(
      'updates pop blocking dynamically when transfer state changes',
      (tester) async {
        final active = ValueNotifier<bool>(false);
        addTearDown(active.dispose);
        final backgrounded = <int>[];
        final navKey = GlobalKey<NavigatorState>();

        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: navKey,
            home: const Scaffold(body: Text('home')),
          ),
        );
        navKey.currentState!.push<void>(
          MaterialPageRoute(
            builder: (_) => KeepTransferOnBack(
              isAndroid: true,
              listenable: active,
              isTransferring: () => active.value,
              sendToBackground: () async => backgrounded.add(1),
              child: const Scaffold(body: Text('transfer')),
            ),
          ),
        );
        await tester.pumpAndSettle();

        active.value = true;
        await tester.pump();
        final claimedWhileActive = await _predictiveBackSwipe(
          tester,
          commit: true,
        );
        await tester.pumpAndSettle();

        expect(claimedWhileActive, isFalse);
        expect(backgrounded, [1]);
        expect(find.text('transfer'), findsOneWidget);

        active.value = false;
        await tester.pump();
        final claimedWhenDone = await _predictiveBackSwipe(
          tester,
          commit: true,
        );
        await tester.pumpAndSettle();

        expect(claimedWhenDone, isTrue);
        expect(backgrounded, [1]);
        expect(find.text('home'), findsOneWidget);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'programmatic Navigator.pop still pops while transferring on Android',
      (tester) async {
        final backgrounded = <int>[];
        final popped = <bool>[];
        final navKey = GlobalKey<NavigatorState>();

        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: navKey,
            home: const Scaffold(body: Text('home')),
          ),
        );
        navKey.currentState!.push<void>(
          MaterialPageRoute(
            builder: (_) => KeepTransferOnBack(
              isAndroid: true,
              isTransferring: () => true,
              sendToBackground: () async => backgrounded.add(1),
              child: PopScope(
                onPopInvokedWithResult: (didPop, _) {
                  if (didPop) popped.add(true);
                },
                child: const Scaffold(body: Text('transfer')),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        navKey.currentState!.pop();
        await tester.pumpAndSettle();

        expect(backgrounded, isEmpty);
        expect(popped, [true]);
        expect(find.text('home'), findsOneWidget);
      },
    );

    testWidgets(
      'Back dismisses a dialog above a transfer page instead of backgrounding',
      (tester) async {
        final backgrounded = <int>[];
        final navKey = GlobalKey<NavigatorState>();
        final delegate = _NavRouterDelegate(navKey);

        await tester.pumpWidget(
          MaterialApp.router(
            routerDelegate: delegate,
            backButtonDispatcher: RootBackButtonDispatcher(),
          ),
        );
        navKey.currentState!.push<void>(
          MaterialPageRoute(
            builder: (_) => KeepTransferOnBack(
              isAndroid: true,
              isTransferring: () => true,
              sendToBackground: () async => backgrounded.add(1),
              child: const Scaffold(body: Text('transfer')),
            ),
          ),
        );
        await tester.pumpAndSettle();

        showDialog<void>(
          context: navKey.currentContext!,
          builder: (_) => const AlertDialog(content: Text('dialog')),
        );
        await tester.pumpAndSettle();
        expect(find.text('dialog'), findsOneWidget);

        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();

        expect(backgrounded, isEmpty);
        expect(find.text('dialog'), findsNothing);
        expect(find.text('transfer'), findsOneWidget);
      },
    );

    testWidgets(
      'iOS and desktop Back and pop gestures are unaffected during a transfer',
      (tester) async {
        final (backgrounded, popped) = await _pumpTransferRoute(
          tester,
          android: false,
          transferring: true,
        );
        final route = ModalRoute.of(tester.element(find.text('transfer')))!;
        expect(route.popGestureEnabled, isTrue);

        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();

        expect(backgrounded, isEmpty);
        expect(popped, [true]);
        expect(find.text('home'), findsOneWidget);
      },
      variant: TargetPlatformVariant(const {
        TargetPlatform.iOS,
        TargetPlatform.macOS,
      }),
    );
  });

  group('TransferTracker', () {
    test('platformHost is Android only and never on the web', () {
      expect(TransferTracker.platformHost(isWeb: true), isNull);
      expect(
        TransferTracker.platformHost(isWeb: true, isAndroid: true),
        isNull,
      );
      expect(
        TransferTracker.platformHost(isWeb: false, isAndroid: true),
        isA<AndroidTransferHost>(),
      );
      expect(
        TransferTracker.platformHost(isWeb: false, isAndroid: false),
        isNull,
      );
    });

    test('a failed start retries start, not update', () async {
      final host = ScriptedTransferHost();
      final tracker = TransferTracker(host);
      final t = tracker.begin(upload: true);
      host.starts.single.completeError(StateError('background'));
      await pumpEventQueue();

      tracker.progress(t, 50, 100);
      expect(host.calls, ['start:Sending · 0%:up', 'start:Sending · 50%:up']);

      host.starts.last.complete();
      await pumpEventQueue();
      tracker.progress(t, 60, 100);
      expect(host.calls.last, 'update:Sending · 60%:up');
    });

    test(
      'a transfer whose start failed still tells the host it ended',
      () async {
        final host = ScriptedTransferHost();
        final tracker = TransferTracker(host);
        final t = tracker.begin(upload: false);
        host.starts.single.completeError(StateError('background'));
        await pumpEventQueue();

        tracker.end(t);
        expect(host.calls, ['start:Receiving · 0%:down', 'stop']);
      },
    );

    test('a stale failed start does not clear a newer transfer', () async {
      final host = ScriptedTransferHost();
      final tracker = TransferTracker(host);
      final a = tracker.begin(upload: true);
      tracker.end(a);
      final b = tracker.begin(upload: true);
      expect(host.calls, [
        'start:Sending · 0%:up',
        'stop',
        'start:Sending · 0%:up',
      ]);

      host.starts.first.completeError(StateError('late'));
      await pumpEventQueue();
      tracker.progress(b, 50, 100);
      expect(host.calls.last, 'update:Sending · 50%:up');
    });

    test('bad progress cannot corrupt the combined total', () {
      final host = FakeTransferHost();
      final tracker = TransferTracker(host);
      final a = tracker.begin(upload: true);
      final b = tracker.begin(upload: true);
      tracker.progress(a, 50, 100);
      expect(host.calls.last, 'update:Sending · 50%:up');

      tracker.progress(b, 0, 0);
      tracker.progress(b, -20, -5);
      expect(host.calls, ['start:Sending · 0%:up', 'update:Sending · 50%:up']);
    });

    test('starts with the first transfer and stops after the last', () {
      final host = FakeTransferHost();
      final tracker = TransferTracker(host);

      final a = tracker.begin(upload: true);
      final b = tracker.begin(upload: true);
      tracker.end(a);
      expect(host.calls, ['start:Sending · 0%:up']);

      tracker.end(b);
      tracker.end(b); // A second end is a no-op.
      expect(host.calls, ['start:Sending · 0%:up', 'stop']);
      expect(tracker.activeCount, 0);

      tracker.begin(upload: false);
      expect(host.calls.last, 'start:Receiving · 0%:down');
    });

    test('sends only a changed percentage', () {
      final host = FakeTransferHost();
      final tracker = TransferTracker(host);
      final t = tracker.begin(upload: false);

      tracker.progress(t, 1, 1000); // 0%
      tracker.progress(t, 105, 1000); // 10%
      tracker.progress(t, 109, 1000); // still 10%
      tracker.progress(t, 1000, 1000);
      expect(host.calls, [
        'start:Receiving · 0%:down',
        'update:Receiving · 10%:down',
        'update:Receiving · 100%:down',
      ]);
    });

    test('combines concurrent transfers', () {
      final host = FakeTransferHost();
      final tracker = TransferTracker(host);
      final up = tracker.begin(upload: true);
      final down = tracker.begin(upload: false);
      tracker.progress(up, 50, 100);
      tracker.progress(down, 0, 100);
      expect(host.calls.last, 'update:Transferring · 25%:up');
      tracker.end(up);
      expect(host.calls.last, 'update:Receiving · 0%:down');
    });

    test('without a host it only counts', () {
      final tracker = TransferTracker(null);
      final t = tracker.begin(upload: true);
      tracker.progress(t, 1, 2);
      expect(tracker.activeCount, 1);
      tracker.end(t);
      expect(tracker.activeCount, 0);
    });

    test('progress text is generic and clamped', () {
      String text(bool? up, int done, int total) =>
          TransferTracker.notificationText(
            upload: up,
            done: done,
            total: total,
          );
      expect(text(true, 42, 100), 'Sending · 42%');
      expect(text(false, 10, 100), 'Receiving · 10%');
      expect(text(null, 1, 3), 'Transferring · 33%');
      expect(text(true, 5, 0), 'Sending · 0%');
      expect(text(true, 200, 100), 'Sending · 100%');
    });
  });

  group('routeSharedItems', () {
    late List<List<String>> opened;
    late List<String> messages;

    void route(List<Map> items) => routeSharedItems(
      items,
      openUpload: (files) => opened.add([for (final f in files) f.path]),
      showMessage: messages.add,
    );

    setUp(() {
      opened = [];
      messages = [];
    });

    test('opens the upload page with every shared file', () {
      route([
        {'path': '/cache/shared/a/photo.jpg'},
        {'path': '/cache/shared/b/notes.pdf'},
      ]);
      expect(opened, [
        ['/cache/shared/a/photo.jpg', '/cache/shared/b/notes.pdf'],
      ]);
      expect(messages, isEmpty);
    });

    test('names an unreadable file and sends the rest', () {
      route([
        {'path': '/cache/shared/a/photo.jpg'},
        {'error': 'secret.mov'},
      ]);
      expect(opened, [
        ['/cache/shared/a/photo.jpg'],
      ]);
      expect(messages, [
        "Couldn't read secret.mov. Try picking it in Odin instead. "
            'Sending the rest.',
      ]);
    });

    test('opens nothing when no file could be read', () {
      route([
        {'error': 'a.mov'},
        {'error': 'b.mov'},
      ]);
      expect(opened, isEmpty);
      expect(messages, ["Couldn't read 2 files."]);
    });

    test('explains shared text', () {
      route([
        {'error': ''},
      ]);
      expect(opened, isEmpty);
      expect(messages, ['Odin sends files, not links or text.']);
    });

    test('ignores an empty take', () {
      route(const []);
      expect(opened, isEmpty);
      expect(messages, isEmpty);
    });

    test('names one file that is too large', () {
      route([
        {'tooLarge': 'big.mov'},
      ]);
      expect(opened, isEmpty);
      expect(messages, ['big.mov is too large to send.']);
    });

    test('counts several files that are too large', () {
      route([
        {'tooLarge': 'a.mov'},
        {'tooLarge': 'b.mov'},
      ]);
      expect(opened, isEmpty);
      expect(messages, ['2 files are too large to send.']);
    });

    test('sends the rest when one file is too large', () {
      route([
        {'path': '/cache/shared/a/photo.jpg'},
        {'tooLarge': 'big.mov'},
      ]);
      expect(opened, [
        ['/cache/shared/a/photo.jpg'],
      ]);
      expect(messages, ['big.mov is too large to send. Sending the rest.']);
    });

    test('combines unreadable and too large files', () {
      route([
        {'error': 'a.mov'},
        {'tooLarge': 'big.mov'},
      ]);
      expect(messages, [
        "Couldn't read a.mov. Try picking it in Odin instead. "
            'big.mov is too large to send.',
      ]);

      messages.clear();
      route([
        {'path': '/cache/shared/a/photo.jpg'},
        {'error': 'a.mov'},
        {'error': 'b.mov'},
        {'tooLarge': 'c.mov'},
        {'tooLarge': 'd.mov'},
      ]);
      expect(messages, [
        "Couldn't read 2 files. 2 files are too large to send. "
            'Sending the rest.',
      ]);
    });
  });

  group('openSharedUpload', () {
    final files = [File('/cache/shared/a/photo.jpg')];
    late List<String> events;

    void open({required bool busy, required bool onUpload}) => openSharedUpload(
      files: files,
      hasForegroundTransfer: busy,
      isOnUploadRoute: onUpload,
      pushUpload: (_) => events.add('push'),
      replaceUpload: (_) => events.add('replace'),
      showMessage: events.add,
    );

    setUp(() => events = []);

    test('blocks while a transfer runs', () {
      open(busy: true, onUpload: true);
      open(busy: true, onUpload: false);
      expect(events, [
        'Finish the current transfer before sharing more files.',
        'Finish the current transfer before sharing more files.',
      ]);
    });

    test('adds to a list the user is still choosing', () {
      var added = <File>[];
      openSharedUpload(
        files: files,
        hasForegroundTransfer: false,
        isOnUploadRoute: true,
        pushUpload: (_) => events.add('push'),
        replaceUpload: (_) => events.add('replace'),
        showMessage: events.add,
        addToOpen: (f) {
          added = f;
          return true;
        },
      );
      expect(added, files);
      expect(events, isEmpty);
    });

    test('replaces an idle upload page', () {
      open(busy: false, onUpload: true);
      expect(events, ['replace']);
    });

    test('pushes the upload page otherwise', () {
      open(busy: false, onUpload: false);
      expect(events, ['push']);
    });
  });

  group('ShareIntake', () {
    const channel = MethodChannel('test/odin_share');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late List<List<String>> opened;
    late List<String> messages;
    late int takes;

    ShareIntake intake() => ShareIntake(
      channel: channel,
      openUpload: (files) => opened.add([for (final f in files) f.path]),
      showMessage: messages.add,
    );

    Future<void> platformShared() => messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(const MethodCall('shared')),
      (_) {},
    );

    setUp(() {
      opened = [];
      messages = [];
      takes = 0;
    });
    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    test('cold start delivers files to openUpload', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        takes++;
        return [
          {'path': '/cache/shared/a/photo.jpg'},
        ];
      });
      final shareIntake = intake()..start();
      addTearDown(shareIntake.dispose);
      await pumpEventQueue();

      expect(takes, 1);
      expect(opened, [
        ['/cache/shared/a/photo.jpg'],
      ]);
    });

    test('a warm start share triggers another take', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        takes++;
        return takes == 1
            ? <Map>[]
            : [
                {'path': '/cache/shared/b/notes.pdf'},
              ];
      });
      final shareIntake = intake()..start();
      addTearDown(shareIntake.dispose);
      await pumpEventQueue();
      expect(opened, isEmpty);

      await platformShared();
      await pumpEventQueue();
      expect(takes, 2);
      expect(opened, [
        ['/cache/shared/b/notes.pdf'],
      ]);
    });

    test('a missing plugin or platform error is caught', () async {
      final shareIntake = intake()..start();
      addTearDown(shareIntake.dispose);
      await pumpEventQueue();

      messenger.setMockMethodCallHandler(channel, (call) async {
        takes++;
        throw PlatformException(code: 'broken');
      });
      await platformShared();
      await pumpEventQueue();

      expect(takes, 1);
      expect(opened, isEmpty);
      expect(messages, isEmpty);
    });

    test('dispose clears the handler', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        takes++;
        return <Map>[];
      });
      intake()
        ..start()
        ..dispose();
      await pumpEventQueue();
      expect(takes, 1);

      await platformShared();
      await pumpEventQueue();
      expect(takes, 1);
    });
  });
}

class _NavRouterDelegate extends RouterDelegate<Object>
    with ChangeNotifier, PopNavigatorRouterDelegateMixin<Object> {
  _NavRouterDelegate(this.navigatorKey);

  @override
  final GlobalKey<NavigatorState> navigatorKey;

  @override
  Widget build(BuildContext context) => Navigator(
    key: navigatorKey,
    onGenerateRoute: (_) => MaterialPageRoute<void>(
      builder: (_) => const Scaffold(body: Text('home')),
    ),
  );

  @override
  Future<void> setNewRoutePath(Object configuration) async {}
}

Future<(List<int>, List<bool>)> _pumpTransferRoute(
  WidgetTester tester, {
  required bool android,
  required bool transferring,
}) async {
  final backgrounded = <int>[];
  final popped = <bool>[];
  final navKey = GlobalKey<NavigatorState>();
  final delegate = _NavRouterDelegate(navKey);

  await tester.pumpWidget(
    MaterialApp.router(
      routerDelegate: delegate,
      backButtonDispatcher: RootBackButtonDispatcher(),
    ),
  );
  navKey.currentState!.push<void>(
    MaterialPageRoute(
      builder: (_) => KeepTransferOnBack(
        isAndroid: android,
        isTransferring: () => transferring,
        sendToBackground: () async => backgrounded.add(1),
        child: PopScope(
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) popped.add(true);
          },
          child: const Scaffold(body: Text('transfer')),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (backgrounded, popped);
}

Future<bool> _predictiveBackSwipe(
  WidgetTester tester, {
  required bool commit,
}) async {
  bool? claimed;
  Future<void> send(String method, [Map<String, Object?>? args]) async {
    final data = const StandardMethodCodec().encodeMethodCall(
      MethodCall(method, args),
    );
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'flutter/backgesture',
      data,
      (reply) {
        if (method == 'startBackGesture' && reply != null) {
          claimed = const StandardMethodCodec().decodeEnvelope(reply) as bool?;
        }
      },
    );
    await tester.pump();
  }

  await send('startBackGesture', <String, Object?>{
    'touchOffset': <double>[5.0, 300.0],
    'progress': 0.0,
    'swipeEdge': 0,
  });
  await send('updateBackGestureProgress', <String, Object?>{
    'touchOffset': <double>[120.0, 300.0],
    'progress': 0.5,
    'swipeEdge': 0,
  });
  await send(commit ? 'commitBackGesture' : 'cancelBackGesture');
  return claimed ?? false;
}

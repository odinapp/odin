import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/services/transfer_tracker.dart';
import 'package:odin/services/upload_activity.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.odin.odin/upload_activity');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<(String, Map<Object?, Object?>)> calls;

  setUp(() {
    calls = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add((call.method, call.arguments as Map<Object?, Object?>));
      return null;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  void run(
    String name,
    Future<void> Function(WidgetTester time, TransferTracker tracker) body,
  ) => testWidgets(name, (time) async {
    // `pump` moves both the timers and this clock.
    final tracker = TransferTracker(
      null,
      activity: UploadActivity(clock: time.binding.clock.now),
    );
    await body(time, tracker);
    tracker.dispose();
  });

  run('one upload: getting ready, sending, finishing, done', (
    time,
    tracker,
  ) async {
    final t = tracker.begin(upload: true, name: 'Goa beach.mov');
    await time.pump();
    expect(calls.single.$1, 'show');
    expect(calls.single.$2['phase'], 'preparing');
    expect(calls.single.$2['kind'], 'film');

    tracker.progress(t, 20, 100);
    await time.pumpFor(const Duration(seconds: 1));
    tracker.progress(t, 40, 100);
    await time.pumpFor(const Duration(seconds: 1));
    expect(calls.last.$2['phase'], 'sending');
    expect(calls.last.$2['done'], 40);
    expect(calls.last.$2['left'], isNotNull);

    tracker.progress(t, 100, 100);
    await time.pumpFor(const Duration(seconds: 1));
    expect(calls.last.$2['phase'], 'finishing');

    tracker.end(t, outcome: TransferOutcome.done);
    await time.pump();
    expect(calls.last.$1, 'end');
    expect(calls.last.$2['phase'], 'done');
    expect(calls.last.$2['name'], 'Goa beach.mov');
    final count = calls.length;
    await time.pumpFor(const Duration(minutes: 1));
    expect(calls.length, count);
  });

  run('no progress shows as waiting, and the card keeps its heartbeat', (
    time,
    tracker,
  ) async {
    final t = tracker.begin(upload: true, name: 'a.zip');
    tracker.progress(t, 10, 100);
    await time.pumpFor(const Duration(seconds: 12));
    expect(calls.last.$2['phase'], 'waiting');
    final count = calls.length;
    await time.pumpFor(const Duration(seconds: 60));
    expect(calls.length, count + 3);
    tracker.progress(t, 11, 100);
    await time.pumpFor(const Duration(seconds: 1));
    expect(calls.last.$2['phase'], 'sending');
  });

  run('a batch keeps one card and ends with the last real outcome', (
    time,
    tracker,
  ) async {
    final batch = tracker.begin(upload: true);
    final a = tracker.begin(upload: true, name: 'a.pdf');
    tracker.progress(a, 50, 100);
    await time.pumpFor(const Duration(seconds: 1));
    expect(calls.last.$2['name'], 'a.pdf');
    tracker.end(a, outcome: TransferOutcome.done);
    await time.pump();
    expect(calls.where((c) => c.$1 == 'end'), isEmpty);
    tracker.end(batch);
    await time.pump();
    expect(calls.last.$1, 'end');
    expect(calls.last.$2['phase'], 'done');
  });

  run('the handle around a batch is not an upload', (time, tracker) async {
    final batch = tracker.begin(upload: true);
    final a = tracker.begin(upload: true, name: 'a.pdf');
    await time.pump();
    expect(calls.map((c) => c.$2['name']), ['a.pdf']);
    tracker.progress(a, 40, 100);
    await time.pumpFor(const Duration(seconds: 1));
    tracker.end(a, outcome: TransferOutcome.paused);
    tracker.end(batch);
    await time.pump();
    final (method, card) = calls.last;
    expect(
      (method, card['phase'], card['name'], card['done'], card['total']),
      ('end', 'paused', 'a.pdf', 40, 100),
    );
  });

  run('a long time getting ready is not a stall', (time, tracker) async {
    final t = tracker.begin(upload: true, name: 'a.zip');
    await time.pumpFor(const Duration(seconds: 15));
    expect(calls.last.$2['phase'], 'preparing');
    tracker.progress(t, 0, 100);
    await time.pumpFor(const Duration(seconds: 1));
    expect(calls.last.$2['phase'], 'sending');
  });

  run('the bytes a resumed upload already had are not speed', (
    time,
    tracker,
  ) async {
    final batch = tracker.begin(upload: true);
    final a = tracker.begin(upload: true, name: 'a.zip');
    for (var i = 1; i <= 3; i++) {
      tracker.progress(a, i, 100);
      await time.pumpFor(const Duration(seconds: 1));
    }
    tracker.end(a, outcome: TransferOutcome.paused);
    final b = tracker.begin(upload: true, name: 'b.zip');
    tracker.progress(b, 500, 1000);
    await time.pumpFor(const Duration(seconds: 1));
    expect(calls.last.$2['left'], isNull);
    tracker.progress(b, 501, 1000);
    await time.pumpFor(const Duration(seconds: 1));
    expect(calls.last.$2['left'], 'about 9 min left');
    tracker.end(b);
    tracker.end(batch);
  });

  test('the Android notification of several files is unchanged', () async {
    final host = _Host();
    final notifier = OdinNotifier(
      transferHost: host,
      keepScreenOn: (_) async {},
    );
    addTearDown(notifier.dispose);
    await notifier.upload([File('/nonexistent/a'), File('/nonexistent/b')]);
    expect(host.started, ['Sending · 0%']);
  });

  run('downloads never show it', (time, tracker) async {
    final d = tracker.begin(upload: false, name: 'a.zip');
    tracker.progress(d, 1, 2);
    await time.pumpFor(const Duration(seconds: 5));
    tracker.end(d, outcome: TransferOutcome.done);
    await time.pump();
    expect(calls, isEmpty);
  });

  run('iOS says when it will keep Odin running, until the upload ends', (
    time,
    tracker,
  ) async {
    final activity = tracker.activity!;
    var changes = 0;
    activity.onChanged = () => changes++;
    void says(bool on) => messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(MethodCall('keepsSending', on)),
      null,
    );
    final t = tracker.begin(upload: true);
    says(true);
    await time.pump();
    expect((activity.keepsSending, changes), (true, 1));
    tracker.end(t, outcome: TransferOutcome.done);
    expect(activity.keepsSending, false);
    says(true); // Late: nothing is uploading any more.
    await time.pump();
    expect(activity.keepsSending, false);
  });
}

class _Host implements TransferHost {
  final started = <String>[];
  @override
  Future<void> start(String text, {required bool upload}) async =>
      started.add(text);
  @override
  Future<void> update(String text, {required bool upload}) async {}
  @override
  Future<void> stop() async {}
}

extension on WidgetTester {
  /// One second at a time, as the card's timer runs.
  Future<void> pumpFor(Duration time) async {
    for (var s = 0; s < time.inSeconds; s++) {
      await pump(const Duration(seconds: 1));
    }
  }
}

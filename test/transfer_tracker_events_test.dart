import 'package:flutter_test/flutter_test.dart';
import 'package:odin/services/transfer_tracker.dart';

class _Host implements TransferHostEvents {
  final calls = <String>[];
  void Function(String event)? listener;

  @override
  set onEvent(void Function(String event)? l) => listener = l;

  @override
  Future<void> start(String text, {required bool upload}) async =>
      calls.add('start:$text');

  @override
  Future<void> update(String text, {required bool upload}) async =>
      calls.add('update:$text');

  @override
  Future<void> stop() async => calls.add('stop');

  @override
  Future<void> finished(
    String text, {
    required bool upload,
    required bool canCopy,
  }) async => calls.add('finished:$text:$canCopy');
}

void main() {
  test('notification names the file and the direction', () {
    expect(
      TransferTracker.notificationText(
        upload: true,
        done: 42,
        total: 100,
        name: 'Holiday.zip',
      ),
      'Sending Holiday.zip · 42%',
    );
    expect(
      TransferTracker.notificationText(upload: false, done: 42, total: 100),
      'Receiving · 42%',
    );
  });

  test('Cancel on the notification runs onCancel', () async {
    final host = _Host();
    final tracker = TransferTracker(host);
    var cancelled = 0;
    late Object t;
    t = tracker.begin(
      upload: true,
      name: 'a.zip',
      onCancel: () {
        cancelled++;
        tracker.end(t);
      },
    );
    host.listener!('cancel');
    expect(cancelled, 1);
    expect(tracker.activeCount, 0);
    expect(host.calls.last, 'stop');
  });

  test('timeout pauses transfers and stays quiet until they end', () async {
    final host = _Host();
    final tracker = TransferTracker(host, isBackground: () => true);
    late Object t;
    t = tracker.begin(
      upload: true,
      onPause: () => tracker.end(t, outcome: TransferOutcome.paused),
    );
    tracker.progress(t, 0, 100);
    host.listener!('timeout');
    // The pause ended the transfer: no stop (the service is already gone),
    // only the paused notification.
    expect(tracker.activeCount, 0);
    expect(host.calls, [
      'start:Sending · 0%',
      'finished:Upload paused. Resume it from Your uploads in Odin.:false',
    ]);

    // Next transfer starts the service again.
    tracker.begin(upload: true);
    expect(host.calls.last, 'start:Sending · 0%');
  });

  test('no calls to the host between a timeout and the end', () {
    final host = _Host();
    final tracker = TransferTracker(host);
    final t = tracker.begin(upload: true);
    host.listener!('timeout');
    tracker.progress(t, 50, 100);
    expect(host.calls, ['start:Sending · 0%']);
  });

  test('done notification only when the app is in the background', () {
    for (final background in [true, false]) {
      final host = _Host();
      final tracker = TransferTracker(host, isBackground: () => background);
      final t = tracker.begin(upload: true);
      var copied = 0;
      tracker.end(t, outcome: TransferOutcome.done, onCopyLink: () => copied++);
      expect(host.calls.any((c) => c.startsWith('finished:')), background);
      if (background) {
        expect(
          host.calls.last,
          'finished:Upload done. Tap Copy link to share it.:true',
        );
        host.listener!('copyLink');
        expect(copied, 1);
      }
    }
  });

  test('download saved notification', () {
    final host = _Host();
    final tracker = TransferTracker(host, isBackground: () => true);
    final t = tracker.begin(upload: false);
    tracker.end(t, outcome: TransferOutcome.done);
    expect(host.calls.last, 'finished:Download saved.:false');
  });

  test('shows waiting after no progress, and recovers', () async {
    final host = _Host();
    final tracker = TransferTracker(
      host,
      stallAfter: const Duration(milliseconds: 50),
    );
    final t = tracker.begin(upload: true, name: 'a.zip');
    tracker.progress(t, 10, 100);
    expect(host.calls.last, 'update:Sending a.zip · 10%');
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(host.calls.last, 'update:Waiting for connection…');

    tracker.progress(t, 11, 100);
    expect(host.calls.last, 'update:Sending a.zip · 11%');
    tracker.end(t);
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(host.calls.last, 'stop');
  });
}

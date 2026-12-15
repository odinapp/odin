import 'package:flutter_test/flutter_test.dart';
import 'package:odin/services/share_intake.dart';
import 'package:odin/services/transfer_tracker.dart';

/// Records host calls as strings, e.g. `start:Uploading 0%:up`.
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

void main() {
  group('TransferTracker', () {
    test('starts with the first transfer and stops after the last', () {
      final host = FakeTransferHost();
      final tracker = TransferTracker(host);

      final a = tracker.begin(upload: true);
      final b = tracker.begin(upload: true);
      tracker.end(a);
      expect(host.calls, ['start:Uploading 0%:up']);

      tracker.end(b);
      tracker.end(b); // A second end is a no-op.
      expect(host.calls, ['start:Uploading 0%:up', 'stop']);
      expect(tracker.activeCount, 0);

      tracker.begin(upload: false);
      expect(host.calls.last, 'start:Downloading 0%:down');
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
        'start:Downloading 0%:down',
        'update:Downloading 10%:down',
        'update:Downloading 100%:down',
      ]);
    });

    test('combines concurrent transfers', () {
      final host = FakeTransferHost();
      final tracker = TransferTracker(host);
      final up = tracker.begin(upload: true);
      final down = tracker.begin(upload: false);
      tracker.progress(up, 50, 100);
      tracker.progress(down, 0, 100);
      expect(host.calls.last, 'update:Transferring 25%:up');
      tracker.end(up);
      expect(host.calls.last, 'update:Downloading 0%:down');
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
      expect(text(true, 42, 100), 'Uploading 42%');
      expect(text(false, 10, 100), 'Downloading 10%');
      expect(text(null, 1, 3), 'Transferring 33%');
      expect(text(true, 5, 0), 'Uploading 0%');
      expect(text(true, 200, 100), 'Uploading 100%');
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
      expect(messages, ['Odin can only send files.']);
    });

    test('ignores an empty take', () {
      route(const []);
      expect(opened, isEmpty);
      expect(messages, isEmpty);
    });
  });
}

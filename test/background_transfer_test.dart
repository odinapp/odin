import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/services/background_transfer.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.odin.odin/bg_transfer_test');
  final calls = <MethodCall>[];
  final persistedCompletions = <Map<String, Object?>>[];

  setUp(() {
    calls.clear();
    persistedCompletions.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          switch (call.method) {
            case 'stagingDirectory':
              return '/var/mobile/Caches/com.hash.odin.bg-transfer/staged';
            case 'enqueueUpload':
              return true;
            case 'cancel':
              return true;
            case 'activeTasks':
              return <Object?>['task-1', 'task-2'];
            case 'drainCompleted':
              return List<Object?>.from(persistedCompletions);
            case 'acknowledgeCompletion':
              final id = (call.arguments as Map)['taskId'];
              persistedCompletions.removeWhere((m) => m['taskId'] == id);
              return true;
            default:
              return null;
          }
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test(
    'enqueues, lists, cancels, buffers pre-listener completions, and drains persisted results',
    () async {
      final svc = BackgroundTransferService(
        channel: channel,
        isSupportedOverride: true,
      );
      addTearDown(svc.dispose);

      expect(
        await svc.stagingDirectory(),
        '/var/mobile/Caches/com.hash.odin.bg-transfer/staged',
      );

      // Rejects invalid/non-opaque taskId carrying filename/path characters.
      await expectLater(
        svc.enqueueUpload(
          taskId: '../secret/file.pdf',
          url: Uri.parse('https://odin.test/api/v3/uploads/ABC12345/parts/1'),
          filePath: '/var/mobile/Caches/com.hash.odin.bg-transfer/staged/p1',
        ),
        throwsArgumentError,
      );

      final ok = await svc.enqueueUpload(
        taskId: 'job1:part1',
        url: Uri.parse('https://odin.test/api/v3/uploads/ABC12345/parts/1'),
        filePath: '/var/mobile/Caches/com.hash.odin.bg-transfer/staged/p1.enc',
        headers: const {'Authorization': 'Bearer tok'},
      );
      expect(ok, isTrue);
      expect(calls.last.method, 'enqueueUpload');
      expect((calls.last.arguments as Map)['taskId'], 'job1:part1');

      expect(await svc.activeTasks(), ['task-1', 'task-2']);
      expect(await svc.cancel('job1:part1'), isTrue);

      // Completion arriving BEFORE any Dart listener subscribes must be buffered, not dropped!
      const codec = StandardMethodCodec();
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            channel.name,
            codec.encodeMethodCall(
              const MethodCall('completed', {
                'taskId': 'job1:part1',
                'statusCode': 200,
                'body': '{"n":1,"etag":"e1"}',
              }),
            ),
            (_) {},
          );

      final completionEvents = <BackgroundTransferCompletion>[];
      svc.completions.listen(completionEvents.add);
      await Future<void>.delayed(Duration.zero);
      expect(completionEvents, hasLength(1));
      expect(completionEvents.single.isSuccess, isTrue);
      expect(completionEvents.single.body, '{"n":1,"etag":"e1"}');

      // Persisted completions surviving app relaunch are returned by drainCompleted().
      persistedCompletions.add({
        'taskId': 'job2:part3',
        'statusCode': 200,
        'body': '{"n":3,"etag":"e3"}',
      });
      final drained = await svc.drainCompleted();
      expect(drained, hasLength(1));
      expect(drained.single.taskId, 'job2:part3');
      expect(await svc.acknowledgeCompletion('job2:part3'), isTrue);
      expect(persistedCompletions, isEmpty);
    },
  );

  test('is a safe no-op when unsupported', () async {
    final svc = BackgroundTransferService(
      channel: channel,
      isSupportedOverride: false,
    );
    addTearDown(svc.dispose);

    expect(await svc.stagingDirectory(), isNull);
    expect(
      await svc.enqueueUpload(
        taskId: 'x',
        url: Uri.parse('https://odin.test/p'),
        filePath: '/tmp/x',
      ),
      isFalse,
    );
    expect(await svc.drainCompleted(), isEmpty);
    expect(await svc.acknowledgeCompletion('x'), isFalse);
    expect(await svc.cancel('x'), isFalse);
    expect(await svc.activeTasks(), isEmpty);
    expect(calls, isEmpty);
  });
}

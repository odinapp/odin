import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/services/background_transfer.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.odin.odin/bg_transfer_test');
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          switch (call.method) {
            case 'enqueueUpload':
              return true;
            case 'cancel':
              return true;
            case 'activeTasks':
              return <Object?>['task-1', 'task-2'];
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
    'enqueues, lists, cancels, and streams progress/completion events',
    () async {
      final svc = BackgroundTransferService(
        channel: channel,
        isSupportedOverride: true,
      );
      addTearDown(svc.dispose);

      final progressEvents = <BackgroundTransferProgress>[];
      final completionEvents = <BackgroundTransferCompletion>[];
      svc.progress.listen(progressEvents.add);
      svc.completions.listen(completionEvents.add);

      final ok = await svc.enqueueUpload(
        taskId: 'job1:part1',
        url: Uri.parse('https://odin.test/api/v3/uploads/ABC12345/parts/1'),
        filePath: '/tmp/part1.enc',
        headers: const {'Authorization': 'Bearer tok'},
      );
      expect(ok, isTrue);
      expect(calls.last.method, 'enqueueUpload');
      expect((calls.last.arguments as Map)['taskId'], 'job1:part1');

      expect(await svc.activeTasks(), ['task-1', 'task-2']);
      expect(await svc.cancel('job1:part1'), isTrue);

      // Simulate native -> Dart progress and completion callbacks.
      const codec = StandardMethodCodec();
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            channel.name,
            codec.encodeMethodCall(
              const MethodCall('progress', {
                'taskId': 'job1:part1',
                'sent': 4096,
                'total': 8192,
              }),
            ),
            (_) {},
          );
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

      await Future<void>.delayed(Duration.zero);
      expect(progressEvents, hasLength(1));
      expect(progressEvents.single.sent, 4096);
      expect(progressEvents.single.total, 8192);
      expect(completionEvents, hasLength(1));
      expect(completionEvents.single.isSuccess, isTrue);
      expect(completionEvents.single.statusCode, 200);
    },
  );

  test('is a safe no-op when unsupported', () async {
    final svc = BackgroundTransferService(
      channel: channel,
      isSupportedOverride: false,
    );
    addTearDown(svc.dispose);

    expect(
      await svc.enqueueUpload(
        taskId: 'x',
        url: Uri.parse('https://odin.test/p'),
        filePath: '/tmp/x',
      ),
      isFalse,
    );
    expect(await svc.cancel('x'), isFalse);
    expect(await svc.activeTasks(), isEmpty);
    expect(calls, isEmpty);
  });
}

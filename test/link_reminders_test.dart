import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/pages/upload/view.dart' show linkExpiryLabel;
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/link_reminders.dart';
import 'package:odin/services/locator.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:shared_preferences/shared_preferences.dart';

class _Storage implements core.OdinStorage {
  _Storage(this.items);
  final List<core.PendingUpload> items;

  @override
  Future<void> init() async {}

  @override
  Future<List<core.PendingUpload>> loadPendingUploads() async => items;

  @override
  Future<void> savePendingUploads(List<core.PendingUpload> list) async {}
}

class _Repo extends Fake implements core.OdinRepository {
  final gate = Completer<core.Result<void, core.OdinFailure>>();

  @override
  Future<core.Result<void, core.OdinFailure>> delete(
    String id,
    String ownerSecret, {
    DateTime? createdAt,
    CancelToken? cancelToken,
  }) => gate.future;

  @override
  void close() {}
}

core.PendingUpload _finished(
  String id, {
  required DateTime expiresAt,
  String fileSummary = 'SecretHoliday.zip',
  bool withCode = true,
}) => core.PendingUpload(
  id: id,
  code: withCode ? core.ShareCode(id, '7XK2QF9MPR4TW8ZDH3NV') : null,
  ownerSecret: 'owner',
  expiresAt: expiresAt,
  createdAt: DateTime.now(),
  fileSummary: fileSummary,
);

core.PendingUpload _unfinished(String id, {required DateTime expiresAt}) =>
    core.PendingUpload(
      id: id,
      code: core.ShareCode(id, '7XK2QF9MPR4TW8ZDH3NV'),
      ownerSecret: 'owner',
      expiresAt: expiresAt,
      createdAt: DateTime.now(),
      fileSummary: 'Trip.mov',
      job: core.UploadJob(
        sourcePath: '/tmp/trip.mov',
        isTempZip: false,
        sourceSize: 8,
        sourceMtimeMs: 0,
        secret: '7XK2QF9MPR4TW8ZDH3NV',
        salt: List.filled(16, 1),
        expiryDays: 1,
        ctSize: 8,
        partCount: 8,
        manifest: const {},
        etags: const {1: 'a'},
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.odin.odin/link_reminders');
  late List<List<Map<String, Object?>>> syncCalls;
  late String statusReply;
  late String requestReply;
  late bool missingPlugin;
  late OdinNotifier notifier;
  late LinkReminders reminders;
  var initialized = false;
  late DateTime now;

  Future<void> setUpApp(
    List<core.PendingUpload> items, {
    core.OdinRepository? repo,
  }) async {
    SharedPreferences.setMockInitialValues({});
    now = DateTime.now();
    locator.registerSingleton<EnvironmentService>(
      EnvironmentService()..setEnvironmentForTesting(
        core.OdinEnvironment(
          apiUrl: 'https://odin.prismwalls.com/',
          apiVersion: 'v3',
          successfulStatusCode: 200,
        ),
      ),
    );
    locator.registerSingleton<core.OdinStorage>(_Storage(items));
    notifier = OdinNotifier(
      repositoryFactory: repo == null ? null : (_) => repo,
      appVersion: () => '2.4.0',
    );
    await notifier.refreshPendingUploads();
    reminders = LinkReminders(clock: () => now, supported: true);
    initialized = true;
  }

  Future<void> flush() async {
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
  }

  setUp(() {
    syncCalls = [];
    statusReply = 'on';
    requestReply = 'on';
    missingPlugin = false;
    initialized = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (missingPlugin) throw MissingPluginException('no handler');
          switch (call.method) {
            case 'status':
              return statusReply;
            case 'request':
              return requestReply;
            case 'sync':
              final list = (call.arguments as List)
                  .map((e) => (e as Map).cast<String, Object?>())
                  .toList();
              syncCalls.add(list);
              return null;
            default:
              return null;
          }
        });
  });

  tearDown(() async {
    if (initialized) {
      reminders.dispose();
      notifier.dispose();
    }
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await locator.reset();
  });

  test('schedules 3 h before expiry and omits file name and code', () async {
    final expires = DateTime.now().add(const Duration(hours: 20));
    final item = _finished('K7QM3XPA', expiresAt: expires);
    await setUpApp([item]);

    reminders.follow(notifier);
    await flush();

    expect(reminders.status.value, ReminderStatus.on);
    expect(syncCalls, hasLength(1));
    expect(syncCalls.single, hasLength(1));
    final entry = syncCalls.single.single;
    expect(entry['id'], 'K7QM3XPA');
    expect(
      entry['at'],
      expires.subtract(const Duration(hours: 3)).millisecondsSinceEpoch,
    );
    expect(entry['title'], 'A link ends soon');
    expect(
      entry['text'],
      'It stops working ${linkExpiryLabel(expires, now)}. '
      'Check that they got your files.',
    );
    final combined = '${entry['title']} ${entry['text']}';
    expect(combined, isNot(contains(item.fileSummary!)));
    expect(combined, isNot(contains(item.id)));
    expect(combined, isNot(contains(item.code!.typed)));
  });

  test(
    'skips links ending within 3 h, unfinished uploads, and missing code',
    () async {
      final base = DateTime.now();
      await setUpApp([
        _finished(
          'S2QM3XPA',
          expiresAt: base.add(const Duration(hours: 2, minutes: 59)),
        ),
        _unfinished('T2QM3XPB', expiresAt: base.add(const Duration(hours: 10))),
        _finished(
          'N2QM3XPC',
          expiresAt: base.add(const Duration(hours: 10)),
          withCode: false,
        ),
        _finished('G2QM3XPD', expiresAt: base.add(const Duration(hours: 10))),
      ]);

      reminders.follow(notifier);
      await flush();

      expect(syncCalls, hasLength(1));
      expect(syncCalls.single.map((e) => e['id']).toList(), ['G2QM3XPD']);
    },
  );

  test('a deleted link leaves the set', () async {
    final repo = _Repo();
    final item = _finished(
      'D2QM3XPE',
      expiresAt: DateTime.now().add(const Duration(hours: 10)),
    );
    await setUpApp([item], repo: repo);

    reminders.follow(notifier);
    await flush();
    expect(syncCalls.single.map((e) => e['id']), ['D2QM3XPE']);

    final deleting = notifier.deletePendingUpload(item);
    await flush();
    expect(syncCalls, hasLength(2));
    expect(syncCalls.last, isEmpty);

    repo.gate.complete(const core.Success(null));
    await deleting;
    await flush();
    expect(syncCalls, hasLength(2));
  });

  test(
    'does not sync again when notifyListeners fires without a change',
    () async {
      await setUpApp([
        _finished(
          'S4QM3XPF',
          expiresAt: DateTime.now().add(const Duration(hours: 10)),
        ),
      ]);

      reminders.follow(notifier);
      await flush();
      expect(syncCalls, hasLength(1));

      notifier.notifyListeners();
      notifier.notifyListeners();
      notifier.notifyListeners();
      await flush();
      expect(syncCalls, hasLength(1));
    },
  );

  test('status turning on after request() syncs again', () async {
    statusReply = 'ask';
    requestReply = 'on';
    await setUpApp([
      _finished(
        'A4QM3XPG',
        expiresAt: DateTime.now().add(const Duration(hours: 10)),
      ),
    ]);

    reminders.follow(notifier);
    await flush();
    expect(reminders.status.value, ReminderStatus.ask);
    expect(syncCalls, hasLength(1));

    await reminders.request();
    await flush();
    expect(reminders.status.value, ReminderStatus.on);
    expect(syncCalls, hasLength(2));
    expect(syncCalls.last.map((e) => e['id']), ['A4QM3XPG']);
  });

  test('missing plugin does not throw', () async {
    missingPlugin = true;
    await setUpApp([
      _finished(
        'M4QM3XPH',
        expiresAt: DateTime.now().add(const Duration(hours: 10)),
      ),
    ]);

    reminders.follow(notifier);
    await reminders.request();
    await flush();
    expect(reminders.status.value, ReminderStatus.off);
  });
}

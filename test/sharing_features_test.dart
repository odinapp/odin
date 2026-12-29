import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/constants/theme.dart';
import 'package:odin/design/design.dart';
import 'package:odin/pages/download/view.dart';
import 'package:odin/pages/links/link_seen.dart';
import 'package:odin/pages/links/links.dart';
import 'package:odin/pages/upload/view.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/widgets/pending_uploads_home_section.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _id1 = 'K7QM3XPA';
const _id2 = 'M8RN4YQB';
const _secret = '7XK2QF9MPR4TW8ZDH3NV';
const _link = 'https://odin.prismwalls.com/d/$_id1#$_secret';

core.UploadJob _job({String? id, bool once = false}) => core.UploadJob(
  id: id,
  sourcePath: '/tmp/a.bin',
  isTempZip: false,
  sourceSize: 100,
  sourceMtimeMs: 0,
  secret: _secret,
  salt: List.filled(16, 1),
  expiryDays: 1,
  ctSize: core.ctLen(100),
  partCount: 1,
  manifest: const {'name': 'a.bin', 'size': 100},
  fileSummary: 'a.bin',
  once: once,
);

core.PendingUpload _pending(
  String id, {
  DateTime? expiresAt,
  core.LinkActivity? activity,
  bool once = false,
  String? ownerSecret = 'owner',
}) => core.PendingUpload(
  id: id,
  code: core.ShareCode(id, _secret),
  ownerSecret: ownerSecret,
  expiresAt: expiresAt ?? DateTime.now().add(const Duration(hours: 23)),
  createdAt: DateTime.now(),
  fileSummary: 'photo.jpg',
  size: 1024,
  once: once,
  activity: activity,
);

class _Storage implements core.OdinStorage {
  _Storage([List<core.PendingUpload>? initial])
    : items = List.of(initial ?? const []);

  List<core.PendingUpload> items;
  int saves = 0;

  @override
  Future<void> init() async {}

  @override
  Future<List<core.PendingUpload>> loadPendingUploads() async => List.of(items);

  @override
  Future<void> savePendingUploads(List<core.PendingUpload> list) async {
    saves++;
    items = List.of(list);
  }
}

class _Repo extends Fake implements core.OdinRepository {
  _Repo({
    this.oneDownload = false,
    this.onRunUpload,
    this.onActivity,
    this.onDelete,
    this.fetchInfoResult,
  });

  final bool oneDownload;
  final Future<core.Result<core.UploadResult, core.OdinFailure>> Function(
    core.UploadJob job,
    FutureOr<void> Function(core.UploadJob job)? onJobUpdate,
  )?
  onRunUpload;
  final Future<core.Result<core.LinkActivity?, core.OdinFailure>> Function(
    String id,
  )?
  onActivity;
  final Future<core.Result<void, core.OdinFailure>> Function(String id)?
  onDelete;
  final core.Result<core.FileInfo, core.OdinFailure>? fetchInfoResult;

  final List<core.UploadJob> jobsSeen = [];
  final List<String> activityCalls = [];
  core.OdinClientConfig? lastConfig;

  @override
  Future<core.Result<core.UploadJob, core.OdinFailure>> prepareUpload(
    List<String> inputPaths, {
    int expiryDays = 1,
    Directory? tempDirectory,
    CancelToken? cancelToken,
  }) async => core.Success(_job());

  @override
  Future<core.Result<core.UploadResult, core.OdinFailure>> runUpload(
    core.UploadJob job, {
    core.OdinProgress? onProgress,
    CancelToken? cancelToken,
    FutureOr<void> Function(core.UploadJob job)? onJobUpdate,
    String? customerId,
  }) async {
    jobsSeen.add(job);
    if (onRunUpload != null) return onRunUpload!(job, onJobUpdate);
    job
      ..id ??= _id1
      ..ownerSecret ??= 'owner';
    await onJobUpdate?.call(job);
    return core.Success(
      core.UploadResult(
        code: core.ShareCode(job.id!, job.secret),
        ownerSecret: job.ownerSecret!,
        expiresAt: DateTime.now().add(const Duration(hours: 24)),
        once: job.once,
      ),
    );
  }

  @override
  Future<core.Result<core.RemoteConfig, core.OdinFailure>> getConfig({
    Duration timeout = const Duration(seconds: 5),
    CancelToken? cancelToken,
  }) async => core.Success(core.RemoteConfig(oneDownload: oneDownload));

  @override
  Future<core.Result<core.LinkActivity?, core.OdinFailure>> linkActivity(
    String id,
    String ownerSecret, {
    CancelToken? cancelToken,
  }) async {
    activityCalls.add(id);
    if (onActivity != null) return onActivity!(id);
    return const core.Success(null);
  }

  @override
  Future<core.Result<core.FileInfo, core.OdinFailure>> fetchInfo(
    core.ShareCode code, {
    CancelToken? cancelToken,
  }) async =>
      fetchInfoResult ??
      core.Success(
        core.FileInfo(
          name: 'doc.pdf',
          size: 2048,
          zipped: false,
          fileCount: 1,
          files: const [core.FileEntry(path: 'doc.pdf', size: 2048)],
          ctSize: core.ctLen(2048),
          expiresAt: DateTime.now().add(const Duration(hours: 5)),
        ),
      );

  @override
  Future<core.Result<void, core.OdinFailure>> abortUpload(
    core.UploadJob job, {
    CancelToken? cancelToken,
  }) async => const core.Success(null);

  @override
  Future<core.Result<void, core.OdinFailure>> delete(
    String id,
    String ownerSecret, {
    DateTime? createdAt,
    CancelToken? cancelToken,
  }) async => onDelete != null ? onDelete!(id) : const core.Success(null);

  @override
  void close() {}
}

class _FakeFile extends Fake implements File {
  _FakeFile(this.path, this._len);
  @override
  final String path;
  final int _len;
  @override
  Future<int> length() async => _len;
  @override
  int lengthSync() => _len;
}

Future<(OdinNotifier, _Repo, _Storage)> _setup({
  _Repo? repo,
  List<core.PendingUpload>? initial,
  DateTime Function()? clock,
  Map<String, Object> prefs = const {},
}) async {
  SharedPreferences.setMockInitialValues(prefs);
  final r = repo ?? _Repo();
  final storage = _Storage(initial);
  final notifier = OdinNotifier(
    repositoryFactory: (config) {
      r.lastConfig = config;
      return r;
    },
    keepScreenOn: (_) async {},
    clock: clock,
    cachedCopyRoots: const [],
    directCopyRoots: const [],
  );
  locator
    ..allowReassignment = true
    ..registerSingleton<EnvironmentService>(
      EnvironmentService()..setEnvironmentForTesting(
        core.OdinEnvironment(
          apiUrl: 'https://odin.prismwalls.com/',
          apiVersion: 'v3',
          successfulStatusCode: 200,
        ),
      ),
    )
    ..registerSingleton<core.OdinStorage>(storage)
    ..registerSingleton<OdinNotifier>(notifier)
    ..registerSingleton<OColor>(OColor())
    ..registerSingleton<OTheme>(OTheme());
  return (notifier, r, storage);
}

Widget _app(OdinNotifier notifier, Widget child, {double textScale = 1}) =>
    ChangeNotifierProvider<OdinNotifier>.value(
      value: notifier,
      child: MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(
            size: const Size(390, 844),
            textScaler: TextScaler.linear(textScale),
          ),
          child: Scaffold(body: child),
        ),
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Look.loops = false;

  group('OdinNotifier sharing details', () {
    test('details reach the job, PendingUpload, and survive a retry', () async {
      var attempt = 0;
      final repo = _Repo(
        onRunUpload: (job, onJobUpdate) async {
          attempt++;
          if (attempt == 1) {
            return const core.Failure(
              core.OdinFailure(core.OdinFailureReason.unknown),
            );
          }
          job
            ..id = _id1
            ..ownerSecret = 'owner';
          await onJobUpdate?.call(job);
          return core.Success(
            core.UploadResult(
              code: core.ShareCode(_id1, job.secret),
              ownerSecret: 'owner',
              expiresAt: DateTime.now().add(const Duration(hours: 24)),
              once: job.once,
            ),
          );
        },
      );
      final (notifier, r, _) = await _setup(repo: repo);
      addTearDown(notifier.dispose);

      await notifier.upload(
        [_FakeFile('/tmp/a.bin', 100)],
        from: 'Ada Lovelace',
        note: 'Enjoy these files',
        once: true,
      );
      expect(r.jobsSeen.first.manifest['from'], 'Ada Lovelace');
      expect(r.jobsSeen.first.manifest['note'], 'Enjoy these files');
      expect(r.jobsSeen.first.once, isTrue);

      await notifier.retryUpload();
      expect(r.jobsSeen.last.manifest['from'], 'Ada Lovelace');
      expect(r.jobsSeen.last.manifest['note'], 'Enjoy these files');
      expect(r.jobsSeen.last.once, isTrue);
      expect(notifier.pendingItems.single.once, isTrue);
    });

    test(
      'resumeUpload keeps desktop sources and once on the finished link',
      () async {
        var attempt = 0;
        final repo = _Repo(
          onRunUpload: (job, onJobUpdate) async {
            attempt++;
            job
              ..id = _id1
              ..ownerSecret = 'owner';
            await onJobUpdate?.call(job);
            if (attempt == 1) {
              return const core.Failure(
                core.OdinFailure(core.OdinFailureReason.unknown),
              );
            }
            return core.Success(
              core.UploadResult(
                code: core.ShareCode(_id1, job.secret),
                ownerSecret: 'owner',
                expiresAt: DateTime.now().add(const Duration(hours: 24)),
                once: job.once,
              ),
            );
          },
        );
        final (notifier, _, _) = await _setup(repo: repo);
        addTearDown(notifier.dispose);

        await notifier.upload([_FakeFile('/tmp/keep-me.bin', 100)], once: true);
        final paused = notifier.pendingItems.single;
        expect(paused.isFinished, isFalse);
        expect(paused.once, isTrue);
        expect(paused.sources, ['/tmp/keep-me.bin']);

        expect(await notifier.resumeUpload(paused), isNull);
        final done = notifier.pendingItems.single;
        expect(done.isFinished, isTrue);
        expect(done.once, isTrue);
        expect(done.sources, ['/tmp/keep-me.bin']);
      },
    );

    test(
      'sender name is remembered and cleared; note and once are not',
      () async {
        final (notifier, _, _) = await _setup();
        addTearDown(notifier.dispose);

        await notifier.upload(
          [_FakeFile('/tmp/a.bin', 100)],
          from: 'Sam',
          note: 'Private note',
          once: true,
        );
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('sender_name_v1'), 'Sam');
        expect(prefs.getKeys(), isNot(contains('note')));
        expect(prefs.getKeys(), isNot(contains('once')));

        // Fresh notifier loads the saved name once.
        final (other, _, _) = await _setup(prefs: {'sender_name_v1': 'Sam'});
        addTearDown(other.dispose);
        expect(await other.loadSenderName(), 'Sam');
        expect(other.savedSenderName, 'Sam');

        // Clearing the name removes sender_name_v1.
        await other.upload([_FakeFile('/tmp/a.bin', 100)], from: '   ');
        final prefsAfter = await SharedPreferences.getInstance();
        expect(prefsAfter.getString('sender_name_v1'), isNull);
      },
    );

    test(
      'deviceKey is created once, 32 bytes base64, passed to config',
      () async {
        final (notifier, repo, _) = await _setup();
        addTearDown(notifier.dispose);
        await notifier.checkMinVersion();
        final prefs = await SharedPreferences.getInstance();
        final encoded = prefs.getString('download_device_key_v1');
        expect(encoded, isNotNull);
        final bytes = base64Decode(encoded!);
        expect(bytes, hasLength(32));
        expect(repo.lastConfig?.deviceKey, bytes);
      },
    );

    test(
      'refreshActivity updates, saves once, throttles, ignores errors and deleted items',
      () async {
        var now = DateTime(2026, 12, 29, 12, 0);
        final deleteGate = Completer<void>();
        final item1 = _pending(
          _id1,
          expiresAt: now.add(const Duration(hours: 2)),
        );
        final item2 = _pending(
          _id2,
          expiresAt: now.add(const Duration(hours: 2)),
        );
        final item3 = _pending(
          'N9SP5ZRC',
          expiresAt: now.add(const Duration(hours: 2)),
        );
        final done = _pending(
          'P2TQ6WSD',
          expiresAt: now.add(const Duration(hours: 2)),
          activity: core.LinkActivity.downloaded,
        );
        final expired = _pending(
          'RSTVWXYZ',
          expiresAt: now.subtract(const Duration(minutes: 1)),
        );
        final repo = _Repo(
          onActivity: (id) async {
            if (id == _id1) return const core.Success(core.LinkActivity.opened);
            if (id == _id2) {
              await deleteGate.future;
              return const core.Success(core.LinkActivity.downloaded);
            }
            if (id == 'N9SP5ZRC') {
              return const core.Failure(
                core.OdinFailure(core.OdinFailureReason.unknown),
              );
            }
            return const core.Success(null);
          },
        );
        final (notifier, r, storage) = await _setup(
          repo: repo,
          initial: [item1, item2, item3, done, expired],
          clock: () => now,
        );
        addTearDown(notifier.dispose);

        // Two concurrent calls share one run.
        final f1 = notifier.refreshActivity();
        final f2 = notifier.refreshActivity();
        await Future<void>.delayed(Duration.zero);
        // Delete item2 mid-flight.
        final deleted = notifier.deletePendingUpload(item2);
        deleteGate.complete();
        await Future.wait([f1, f2]);
        expect(await deleted, isTrue);

        expect(r.activityCalls.where((id) => id == 'P2TQ6WSD'), isEmpty);
        expect(r.activityCalls.where((id) => id == 'RSTVWXYZ'), isEmpty);
        expect(r.activityCalls.where((id) => id == _id1), hasLength(1));
        expect(
          notifier.pendingItems.firstWhere((u) => u.id == _id1).activity,
          core.LinkActivity.opened,
        );
        expect(notifier.pendingItems.any((u) => u.id == _id2), isFalse);
        expect(
          notifier.pendingItems.firstWhere((u) => u.id == 'N9SP5ZRC').activity,
          isNull,
        );
        final savesAfterFirst = storage.saves;
        expect(savesAfterFirst, greaterThanOrEqualTo(1));

        // Within 15 s, throttled.
        now = now.add(const Duration(seconds: 10));
        r.activityCalls.clear();
        await notifier.refreshActivity();
        expect(r.activityCalls, isEmpty);

        // After 15 s, runs again.
        now = now.add(const Duration(seconds: 6));
        await notifier.refreshActivity();
        expect(r.activityCalls, isNotEmpty);
      },
    );

    test(
      'refreshActivity never regresses activity, ignores in-flight deletes, and does not throttle after empty run',
      () async {
        var now = DateTime(2026, 12, 29, 12, 0);
        final slowOpened =
            Completer<core.Result<core.LinkActivity?, core.OdinFailure>>();
        final slowItem2 =
            Completer<core.Result<core.LinkActivity?, core.OdinFailure>>();
        final item2Started = Completer<void>();
        final deleteGate = Completer<core.Result<void, core.OdinFailure>>();
        var callsFor1 = 0;
        final item1 = _pending(
          _id1,
          expiresAt: now.add(const Duration(hours: 2)),
        );
        final item2 = _pending(
          _id2,
          expiresAt: now.add(const Duration(hours: 2)),
        );
        final repo = _Repo(
          onActivity: (id) async {
            if (id == _id1) {
              callsFor1++;
              if (callsFor1 == 1) return slowOpened.future;
              return const core.Success(core.LinkActivity.downloaded);
            }
            if (!item2Started.isCompleted) item2Started.complete();
            return slowItem2.future;
          },
          onDelete: (_) => deleteGate.future,
        );
        // Empty run must not throttle a real refresh right after an upload finishes.
        final (emptyNotifier, emptyRepo, _) = await _setup(
          repo: _Repo(
            onActivity: (_) async =>
                const core.Success(core.LinkActivity.opened),
          ),
          initial: const [],
          clock: () => now,
        );
        addTearDown(emptyNotifier.dispose);
        await emptyNotifier.refreshActivity();
        expect(emptyRepo.activityCalls, isEmpty);
        await emptyNotifier.upload([_FakeFile('/tmp/a.bin', 100)]);
        await emptyNotifier.refreshActivity();
        expect(emptyRepo.activityCalls, contains(_id1));

        // Now test monotonic + in-flight delete on n2.
        final (n2, r2, _) = await _setup(
          repo: repo,
          initial: [item1, item2],
          clock: () => now,
        );
        addTearDown(n2.dispose);

        final first = n2.refreshActivity();
        await item2Started.future;
        // Start deleting item2 while its network DELETE is still in flight.
        final deleting = n2.deletePendingUpload(item2);
        // Now item2's in-flight linkActivity finishes while DELETE is still running.
        slowItem2.complete(const core.Success(core.LinkActivity.downloaded));
        // A newer per-id poll returns downloaded before the older poll finishes.
        await n2.refreshActivity(_id1);
        expect(
          n2.pendingItems.firstWhere((u) => u.id == _id1).activity,
          core.LinkActivity.downloaded,
        );
        // Now the older response arrives with `opened`: must NOT regress downloaded.
        slowOpened.complete(const core.Success(core.LinkActivity.opened));
        await first;
        expect(
          n2.pendingItems.firstWhere((u) => u.id == _id1).activity,
          core.LinkActivity.downloaded,
        );
        // item2 was in _deletedIds while deleteGate was open, so its activity was not updated.
        expect(
          n2.pendingItems.firstWhere((u) => u.id == _id2).activity,
          isNull,
        );
        // Finish the delete.
        deleteGate.complete(const core.Success(null));
        expect(await deleting, isTrue);
        expect(n2.pendingItems.any((u) => u.id == _id2), isFalse);
        expect(r2.activityCalls, isNotEmpty);
      },
    );
  });

  group('UI sharing features', () {
    testWidgets('one-download panel hides when server does not offer it', (
      tester,
    ) async {
      final (notifier, _, _) = await _setup(repo: _Repo(oneDownload: false));
      addTearDown(notifier.dispose);
      await tester.pumpWidget(
        _app(notifier, UploadPage(uploadFiles: [_FakeFile('/tmp/a.bin', 100)])),
      );
      await tester.pumpAndSettle();
      expect(find.text('Name and note'), findsOneWidget);
      expect(find.text('One download'), findsNothing);

      // Turn it on via config.
      final (n2, _, _) = await _setup(repo: _Repo(oneDownload: true));
      addTearDown(n2.dispose);
      await n2.checkMinVersion();
      await tester.pumpWidget(
        _app(
          n2,
          UploadPage(
            key: UniqueKey(),
            uploadFiles: [_FakeFile('/tmp/a.bin', 100)],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('One download'), findsOneWidget);
    });

    testWidgets('swiping the sheet away keeps the name and the note', (
      tester,
    ) async {
      final (notifier, _, _) = await _setup(repo: _Repo());
      addTearDown(notifier.dispose);
      await tester.pumpWidget(
        _app(notifier, UploadPage(uploadFiles: [_FakeFile('/tmp/a.bin', 100)])),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Name and note'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, 'Maya');
      await tester.enterText(find.byType(TextField).last, 'Hi');
      await tester.tapAt(const Offset(20, 20)); // Outside the sheet.
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      expect(find.text('Maya'), findsOneWidget);
      await tester.tap(find.text('Name and note'));
      await tester.pumpAndSettle();
      expect(find.text('Hi'), findsOneWidget);
    });

    test('LinkSeen and card labels match spec', () {
      expect(linkSeenText(null), isNull);
      expect(linkSeenText(core.LinkActivity.notOpened), 'Not opened yet');
      expect(
        linkSeenText(core.LinkActivity.opened),
        'Opened, not downloaded yet',
      );
      expect(linkSeenText(core.LinkActivity.downloaded), 'Downloaded');
      expect(
        linkSeenText(core.LinkActivity.downloaded, once: true),
        'Downloaded. The link has stopped working.',
      );

      final now = DateTime(2026, 12, 29, 12, 0);
      final exp = now.add(const Duration(hours: 23, minutes: 30));
      expect(linkStatusLabel(_pending(_id1, expiresAt: exp), now), '23 h left');
      expect(
        linkStatusLabel(
          _pending(_id1, expiresAt: exp, activity: core.LinkActivity.notOpened),
          now,
        ),
        'Not opened yet · 23 h left',
      );
      expect(
        linkStatusLabel(
          _pending(_id1, expiresAt: exp, activity: core.LinkActivity.opened),
          now,
        ),
        'Opened · 23 h left',
      );
      expect(
        linkStatusLabel(
          _pending(
            _id1,
            expiresAt: exp,
            activity: core.LinkActivity.downloaded,
          ),
          now,
        ),
        'Downloaded · 23 h left',
      );
      expect(
        linkStatusLabel(
          _pending(
            _id1,
            expiresAt: exp,
            once: true,
            activity: core.LinkActivity.downloaded,
          ),
          now,
        ),
        'Downloaded, link closed',
      );
      expect(
        pendingLinkLeftLabel(
          _pending(
            _id1,
            expiresAt: exp,
            once: true,
            activity: core.LinkActivity.downloaded,
          ),
          now,
        ),
        'Downloaded, link closed',
      );
    });

    testWidgets(
      'closed one-download row on desktop neither opens details nor repeats Send again',
      (tester) async {
        final closed = _pending(
          _id1,
          once: true,
          activity: core.LinkActivity.downloaded,
        );
        final (notifier, _, _) = await _setup(initial: [closed]);
        addTearDown(notifier.dispose);
        await notifier.refreshPendingUploads();

        await tester.pumpWidget(
          _app(notifier, PendingUploadsHomeSection(color: OColor())),
        );
        await tester.pumpAndSettle();
        expect(find.text('Downloaded, link closed'), findsOneWidget);
        expect(find.text('Send again'), findsOneWidget);
        expect(find.text('Share'), findsNothing);

        await tester.tap(find.text('Downloaded, link closed'));
        await tester.pumpAndSettle();
        expect(find.text('QR code'), findsNothing);

        await tester.tap(find.byIcon(Icons.more_vert_rounded));
        await tester.pumpAndSettle();
        expect(find.text('Copy link'), findsNothing);
        expect(find.text('Send again'), findsOneWidget); // Only the row button.
      },
    );

    testWidgets('closed one-download card hides Share and Copy link', (
      tester,
    ) async {
      final closed = _pending(
        _id1,
        once: true,
        activity: core.LinkActivity.downloaded,
      );
      final (notifier, _, _) = await _setup(initial: [closed]);
      addTearDown(notifier.dispose);
      await notifier.refreshPendingUploads();

      await tester.pumpWidget(_app(notifier, const LinksFeed()));
      await tester.pumpAndSettle();
      expect(find.text('Downloaded, link closed'), findsOneWidget);
      expect(find.text('Send again'), findsOneWidget);
      expect(find.text('Share'), findsNothing);
      expect(find.byTooltip('Copy link'), findsNothing);
    });

    testWidgets(
      'receive screen handles name, note, 100-char name at 2x scale, and once',
      (tester) async {
        final longName = 'A' * 100;
        final info = core.FileInfo(
          name: 'doc.pdf',
          size: 2048,
          zipped: false,
          fileCount: 1,
          files: const [core.FileEntry(path: 'doc.pdf', size: 2048)],
          ctSize: core.ctLen(2048),
          expiresAt: DateTime.now().add(const Duration(hours: 5)),
          from: longName,
          note: 'Check https://example.com for details',
          once: true,
        );
        final (notifier, _, _) = await _setup(
          repo: _Repo(fetchInfoResult: core.Success(info)),
        );
        addTearDown(notifier.dispose);

        await tester.pumpWidget(
          _app(notifier, const DownloadPage(initialCode: _link), textScale: 2),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('sent you files'), findsOneWidget);
        expect(
          find.text('The sender typed this name and note.'),
          findsOneWidget,
        );
        expect(find.text('This link works for one download.'), findsOneWidget);
        expect(
          find.text('“Check https://example.com for details”'),
          findsOneWidget,
        );
      },
    );

    testWidgets('receive screen shows default title without name/note', (
      tester,
    ) async {
      final (notifier, _, _) = await _setup();
      addTearDown(notifier.dispose);
      await tester.pumpWidget(
        _app(notifier, const DownloadPage(initialCode: _link)),
      );
      await tester.pumpAndSettle();
      expect(find.text('you’ve got files'), findsOneWidget);
      expect(find.textContaining('The sender typed'), findsNothing);
    });

    testWidgets(
      'linkUsed shows used-up screen with no Try again; linkInUse is retryable',
      (tester) async {
        const used = core.OdinFailure(core.OdinFailureReason.linkUsed);
        const inUse = core.OdinFailure(core.OdinFailureReason.linkInUse);
        const unavailable = core.OdinFailure(
          core.OdinFailureReason.oneDownloadUnavailable,
        );

        expect(
          lookupFailureMessage(used),
          'It was for one download, and it has been used. Ask the sender to send '
          'the files again.',
        );
        expect(
          downloadFailureMessage(used),
          'It was for one download, and it has been used. Ask the sender to send '
          'the files again.',
        );
        expect(lookupRetryable(used), isFalse);
        expect(downloadButtonLabel(used), 'Use a different link');

        expect(
          lookupFailureMessage(inUse),
          'Someone is already downloading these files. If they stop, you can try '
          'again in about 2 minutes.',
        );
        expect(
          downloadFailureMessage(inUse),
          'Someone is already downloading these files. If they stop, you can try '
          'again in about 2 minutes.',
        );
        expect(lookupRetryable(inUse), isTrue);
        expect(downloadButtonLabel(inUse), 'Try again');

        expect(
          uploadFailureMessage(unavailable),
          "One-download links don't work right now. Turn that off and send again.",
        );
        expect(uploadCanRetry(unavailable), isFalse);

        final (notifier, _, _) = await _setup(
          repo: _Repo(fetchInfoResult: const core.Failure(used)),
        );
        addTearDown(notifier.dispose);
        await tester.pumpWidget(
          _app(notifier, const DownloadPage(initialCode: _link)),
        );
        await tester.pumpAndSettle();
        expect(find.text('this link is used up'), findsOneWidget);
        expect(find.text('Try again'), findsNothing);
      },
    );

    testWidgets(
      'Ready to send never silently drops once when config flips, and stacks extras at 320px/2x scale',
      (tester) async {
        var linkDownloaded = false;
        final (notifier, repo, _) = await _setup(
          repo: _Repo(
            oneDownload: true,
            onActivity: (_) async => core.Success(
              linkDownloaded
                  ? core.LinkActivity.downloaded
                  : core.LinkActivity.notOpened,
            ),
          ),
        );
        addTearDown(notifier.dispose);
        await notifier.checkMinVersion();
        expect(notifier.oneDownloadAvailable, isTrue);

        tester.view.physicalSize = const Size(320, 568);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          ChangeNotifierProvider<OdinNotifier>.value(
            value: notifier,
            child: MaterialApp(
              home: MediaQuery(
                data: const MediaQueryData(
                  size: Size(320, 568),
                  textScaler: TextScaler.linear(2.0),
                ),
                child: Scaffold(
                  body: UploadPage(uploadFiles: [_FakeFile('/tmp/a.bin', 100)]),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          tester.getTopLeft(find.text('One download')).dy,
          greaterThan(tester.getBottomLeft(find.text('Name and note')).dy),
        );

        await tester.ensureVisible(find.text('One download'));
        await tester.pumpAndSettle();
        final toggle = find.semantics.byLabel('One download');
        expect(
          toggle,
          isSemantics(
            hasToggledState: true,
            isEnabled: true,
            hasTapAction: true,
          ),
        );
        await tester.tap(find.text('One download'));
        await tester.pumpAndSettle();
        expect(find.text('Link stops after it'), findsOneWidget);

        // Server stops supporting one-download: toggle stays visible and Send still requests once: true.
        notifier.oneDownloadAvailable = false;
        notifier.notifyListeners();
        await tester.pumpAndSettle();
        expect(find.text('One download'), findsOneWidget);

        await tester.ensureVisible(find.textContaining('Send '));
        await tester.pumpAndSettle();
        await tester.tap(find.textContaining('Send '));
        await tester.pumpAndSettle();
        expect(repo.jobsSeen.single.once, isTrue);

        // Once the one-download link is marked downloaded, _MobileSent hides Share/Copy buttons.
        expect(find.text('Share link'), findsOneWidget);
        linkDownloaded = true;
        await notifier.refreshActivity(_id1);
        await tester.pumpAndSettle();
        expect(
          find.text('Downloaded. The link has stopped working.'),
          findsOneWidget,
        );
        expect(find.text('Share link'), findsNothing);
      },
    );

    testWidgets('LinkSeen cancels its timer cleanly on dispose', (
      tester,
    ) async {
      final item = _pending(_id1);
      final (notifier, _, _) = await _setup(initial: [item]);
      addTearDown(notifier.dispose);
      await notifier.refreshPendingUploads();

      await tester.pumpWidget(_app(notifier, const LinkSeen(_id1)));
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 20));
      expect(tester.takeException(), isNull);
    });
  });
}

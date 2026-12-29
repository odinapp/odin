import 'dart:async';
import 'dart:io';
import 'dart:ui' show Tristate;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/constants/app.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/design/stickers.dart';
import 'package:odin/pages/pro/paywall_sheet.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/pages/links/links.dart';
import 'package:odin/pages/upload/view.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/file_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/odin_storage_impl.dart';
import 'package:odin/utilities/networking.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _mib = 1024 * 1024;
const _words = 'acid acorn acre acts afar';

class _Billing extends BillingService {
  _Billing(SharingTier initial) {
    tier = initial;
  }

  void setTier(SharingTier value) => tier = value;

  @override
  bool get isAvailable => true;
  @override
  String? get appUserId => null;
  @override
  String? get managementUrl => null;
  @override
  Future<void> configure() async {}
  @override
  Future<List<ProPlan>> offerings() async => const [];
  @override
  Future<BillingResult> purchase(ProPlan plan) async => BillingResult.done;
  @override
  Future<BillingResult> restore() async => BillingResult.done;
}

class _SlowBilling extends _Billing {
  _SlowBilling() : super(SharingPolicy.free);

  final gate = Completer<void>();

  @override
  bool get tierConfirmed => gate.isCompleted;
  @override
  Future<void> configure() => gate.future;
}

class _Repo extends Fake implements core.OdinRepository {
  int prepared = 0;
  final days = <int>[];
  List<String> paths = const [];

  /// The next runUpload fails with this.
  core.OdinFailure? failNext;

  /// Holds prepareUpload / runUpload until completed.
  Completer<void>? prepareGate;
  Completer<void>? runGate;

  /// When set, runUpload returns this instead of succeeding.
  Future<core.Result<core.UploadResult, core.OdinFailure>> Function(
    core.UploadJob job,
    CancelToken? cancelToken,
  )?
  onRun;

  @override
  Future<core.Result<core.UploadJob, core.OdinFailure>> prepareUpload(
    List<String> inputPaths, {
    CancelToken? cancelToken,
    int expiryDays = 1,
    Directory? tempDirectory,
  }) async {
    prepared++;
    days.add(expiryDays);
    paths = inputPaths;
    await prepareGate?.future;
    return core.Success(
      core.UploadJob(
        sourcePath: inputPaths.first,
        isTempZip: false,
        sourceSize: 5,
        sourceMtimeMs: 0,
        secret: '7XK2QF9MPR4TW8ZDH3NV',
        salt: List.filled(16, 7),
        expiryDays: expiryDays,
        ctSize: 37,
        partCount: 1,
        manifest: const {},
      ),
    );
  }

  @override
  Future<core.Result<core.UploadResult, core.OdinFailure>> runUpload(
    core.UploadJob job, {
    core.OdinProgress? onProgress,
    CancelToken? cancelToken,
    FutureOr<void> Function(core.UploadJob job)? onJobUpdate,
    String? customerId,
  }) async {
    if (onRun case final handler?) return handler(job, cancelToken);
    onProgress?.call(5, 10);
    await runGate?.future;
    if (failNext case final f?) {
      failNext = null;
      return core.Failure(f);
    }
    return core.Success(
      core.UploadResult(
        code: core.ShareCode.restore('0123456789ABCDEF', _words),
        ownerSecret: 'owner',
        expiresAt: DateTime.now().add(const Duration(days: 1)),
      ),
    );
  }

  /// What the server's config says the free limit is.
  int? freeMaxBytes;

  @override
  Future<core.Result<core.RemoteConfig, core.OdinFailure>> getConfig({
    Duration timeout = const Duration(seconds: 5),
    CancelToken? cancelToken,
  }) async => core.Success(core.RemoteConfig(freeMaxBytes: freeMaxBytes));

  @override
  Future<core.Result<void, core.OdinFailure>> abortUpload(
    core.UploadJob job, {
    CancelToken? cancelToken,
  }) async => const core.Success(null);

  @override
  void close() {}
}

class _FakeFile extends Fake implements File {
  _FakeFile(this.path, this._len, {this.failSync = false});

  @override
  final String path;
  final int _len;
  final bool failSync;

  @override
  Future<int> length() async => _len;

  @override
  int lengthSync() {
    if (failSync) throw const FileSystemException('unavailable');
    return _len;
  }
}

/// One folder whose listing the test finishes by hand.
final class _SlowFolder extends IOOverrides {
  _SlowFolder(this.path);

  final String path;
  final listing = StreamController<FileSystemEntity>();

  @override
  FileSystemEntityType fseGetTypeSync(String p, bool followLinks) => p == path
      ? FileSystemEntityType.directory
      : super.fseGetTypeSync(p, followLinks);

  @override
  Directory createDirectory(String p) =>
      p == path ? _FakeDir(p, listing.stream) : super.createDirectory(p);
}

class _FakeDir extends Fake implements Directory {
  _FakeDir(this.path, this._entries);

  @override
  final String path;
  final Stream<FileSystemEntity> _entries;

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) => _entries;
}

class _Notifier extends OdinNotifier {
  _Notifier({super.repositoryFactory, super.billing, super.clock});

  final discarded = <String>[];

  @override
  Future<void> discardSharedCopies(List<File> files) async =>
      discarded.addAll([for (final f in files) f.path]);
}

/// Picks [files] every time.
class _Picker extends FileService {
  _Picker(this.files);

  final List<File> files;

  @override
  Future<FilePickResult> pickMultipleFiles() async =>
      FilePickResult(files: files);
}

class _Router extends AppRouter {
  var pops = 0;

  @override
  void pop<T extends Object?>([T? result]) => pops++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() async {
    oApp.currentContext = null;
    await locator.reset();
  });

  Future<(_Repo, _Router, _Notifier)> pump(
    WidgetTester tester, {
    List<File>? files,
    _Repo? repo,
    BillingService? billing,
    bool settle = true,
    bool send = true,
    Size size = const Size(390, 844),
  }) async {
    tester.view.physicalSize = size * 3;
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    locator.registerSingleton<EnvironmentService>(
      EnvironmentService()..setEnvironmentForTesting(
        core.OdinEnvironment(
          apiUrl: 'https://odin.prismwalls.com/',
          apiVersion: 'v3',
          successfulStatusCode: 200,
        ),
      ),
    );
    locator.registerSingleton<core.OdinStorage>(OdinStorageImpl());
    final theRepo = repo ?? _Repo();
    final router = _Router();
    final notifier = _Notifier(
      repositoryFactory: (_) => theRepo,
      billing: billing,
      clock: () => tester.binding.clock.now(),
    );
    addTearDown(() {
      // Let a held upload finish so nothing is left pending.
      for (final g in [theRepo.prepareGate, theRepo.runGate]) {
        if (g != null && !g.isCompleted) g.complete();
      }
      router.dispose();
      notifier.dispose();
    });
    if (billing != null) locator.registerSingleton<BillingService>(billing);
    locator.registerSingleton<OdinNotifier>(notifier);
    locator.registerSingleton<AppRouter>(router);
    await tester.pumpWidget(
      ChangeNotifierProvider<OdinNotifier>.value(
        value: notifier,
        child: MaterialApp(
          theme: ThemeData.dark(),
          home: UploadPage(
            uploadFiles: files ?? [_FakeFile('/virtual/a.bin', 3 * _mib)],
          ),
        ),
      ),
    );
    if (send) {
      await tester.pump(); // Sizes are in.
      await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
    }
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await tester.pump();
      await tester.pump();
    }
    return (theRepo, router, notifier);
  }

  group('failure', () {
    testWidgets('a lost connection offers Try again, which uploads again', (
      tester,
    ) async {
      final repo = _Repo()
        ..failNext = const core.OdinFailure(core.OdinFailureReason.unknown);
      await pump(tester, repo: repo);

      expect(find.text('we got cut off'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();

      expect(repo.prepared, 2);
      expect(find.text('we got cut off'), findsNothing);
      expect(find.text('your link is ready'), findsOneWidget);
    });

    testWidgets('too big on free offers Odin Pro, not Try again', (
      tester,
    ) async {
      final repo = _Repo()
        ..failNext = const core.OdinFailure(core.OdinFailureReason.tooLarge);
      await pump(tester, repo: repo, billing: _Billing(SharingPolicy.free));

      expect(find.text('too big for free'), findsOneWidget);
      expect(find.text('See Odin Pro'), findsOneWidget);
      expect(find.text('Try again'), findsNothing);
    });

    testWidgets('too big names the limit the server has now', (tester) async {
      addTearDown(() => SharingPolicy.useServerFreeLimit(null));
      final repo = _Repo()
        ..freeMaxBytes = 100 * _mib
        ..failNext = const core.OdinFailure(core.OdinFailureReason.tooLarge);
      await pump(
        tester,
        repo: repo,
        billing: _Billing(SharingPolicy.free),
        files: [_FakeFile('/virtual/a.bin', 500 * _mib)],
      );

      expect(SharingPolicy.free.maxBytes, 100 * _mib);
      expect(find.textContaining('Free sends up to 100 MB'), findsOneWidget);
    });

    testWidgets('picking a vanished file again sends the new one and drops the '
        'old shared copy', (tester) async {
      final repo = _Repo()
        ..failNext = const core.OdinFailure(
          core.OdinFailureReason.sourceMissing,
        );
      final (_, _, notifier) = await pump(tester, repo: repo);
      locator.registerSingleton<FileService>(
        _Picker([_FakeFile('/virtual/b.bin', 5 * _mib)]),
      );

      await tester.tap(find.text('Pick it again'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Files'));
      await tester.pumpAndSettle();
      expect(find.text('ready to send'), findsOneWidget);
      expect(find.text('Send 5 MB'), findsOneWidget);
      expect(notifier.discarded, ['/virtual/a.bin']);

      await tester.tap(find.text('Send 5 MB'));
      await tester.pumpAndSettle();
      expect(repo.paths, ['/virtual/b.bin']);
      expect(find.text('your link is ready'), findsOneWidget);
    });

    testWidgets('too big: fewer files goes back to the list with the same ones '
        'and keeps their copies', (tester) async {
      final repo = _Repo()
        ..failNext = const core.OdinFailure(core.OdinFailureReason.tooLarge);
      final (_, _, notifier) = await pump(
        tester,
        repo: repo,
        files: [
          _FakeFile('/virtual/a.bin', 3 * _mib),
          _FakeFile('/virtual/b.bin', 5 * _mib),
        ],
      );
      await tester.tap(find.text('Choose fewer files'));
      await tester.pumpAndSettle();
      expect(notifier.discarded, isEmpty);
      await tester.tap(find.byTooltip('Remove b.bin'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send 3 MB'));
      await tester.pumpAndSettle();
      expect(repo.paths, ['/virtual/a.bin']);
      expect(notifier.discarded, ['/virtual/b.bin']);
    });

    test('each failure says what happened and what to do', () {
      String msg(
        core.OdinFailureReason reason, {
        String? message,
        int? status,
        int percent = 0,
      }) => uploadFailureMessage(
        core.OdinFailure(reason, message: message, statusCode: status),
        percent: percent,
      );

      expect(
        msg(core.OdinFailureReason.unknown, percent: 37),
        'Lost connection. Your upload is saved at 37%.',
      );
      expect(
        msg(core.OdinFailureReason.notFound),
        'This upload expired. Send the files again.',
      );
      expect(
        msg(
          core.OdinFailureReason.invalidRequest,
          message: 'PathNotFoundException: No such file',
        ),
        'The original file is gone. Pick it again.',
      );
      expect(
        msg(core.OdinFailureReason.unknown, message: 'No space left on device'),
        startsWith('Your device is out of space.'),
      );
      expect(
        msg(core.OdinFailureReason.unknown, status: 503, percent: 10),
        'Odin is having trouble right now. Try again in a minute. '
        'Your upload is saved at 10%.',
      );
      expect(uploadCanRetry(null), isTrue);
      expect(
        uploadCanRetry(const core.OdinFailure(core.OdinFailureReason.notFound)),
        isFalse,
      );
    });
  });

  group('progress', () {
    testWidgets('says what it is doing and does not claim to upload early', (
      tester,
    ) async {
      final repo = _Repo()..prepareGate = Completer<void>();
      await pump(
        tester,
        repo: repo,
        files: [
          _FakeFile('/virtual/a.bin', _mib),
          _FakeFile('/virtual/b.bin', _mib),
        ],
        settle: false,
      );

      expect(find.text('packing your files'), findsOneWidget);
      expect(find.text('Uploading…'), findsNothing);
      expect(
        find.textContaining('go as one ZIP, and the link lasts 24 hours.'),
        findsOneWidget,
      );

      repo.prepareGate!.complete();
      repo.runGate = Completer<void>();
      await tester.pump();
      await tester.pump();
      expect(find.text('Uploading…'), findsOneWidget);
      expect(find.textContaining('5 B of 10 B'), findsOneWidget);
    });
  });

  group('review fixes', () {
    test('a missing source file is not offered Try again', () {
      const gone = core.OdinFailure(core.OdinFailureReason.sourceMissing);
      expect(uploadCanRetry(gone), isFalse);
      expect(uploadFailureTitle(gone), 'Upload failed');
    });

    testWidgets('Cancel before sending does not say Still sending', (
      tester,
    ) async {
      final (repo, router, notifier) = await pump(tester, send: false);
      // What an earlier upload the user left behind leaves in apiStatus.
      notifier.apiStatus = ApiStatus.loading;
      await tester.pump();

      await tester.tap(find.byTooltip('Close'));
      await tester.tap(find.byTooltip('Close'));
      await tester.pump();

      expect(router.pops, 1);
      expect(repo.prepared, 0);
      expect(find.textContaining('Still sending'), findsNothing);
    });
  });

  group('ready to send', () {
    testWidgets('sends nothing until Send, and lists what goes', (
      tester,
    ) async {
      final (repo, _, _) = await pump(
        tester,
        send: false,
        files: [
          _FakeFile('/virtual/Holiday.mov', 420 * _mib),
          _FakeFile('/virtual/notes.pdf', 3 * _mib),
        ],
      );
      expect(find.text('ready to send'), findsOneWidget);
      expect(find.text('Holiday.mov'), findsOneWidget);
      expect(find.text('420 MB'), findsOneWidget);
      expect(
        find.text('2 files. Encrypted on this phone first.'),
        findsOneWidget,
      );
      expect(find.text('Send 423 MB'), findsOneWidget);
      expect(repo.prepared, 0);

      await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
      await tester.pumpAndSettle();
      expect(repo.paths, ['/virtual/Holiday.mov', '/virtual/notes.pdf']);
    });

    testWidgets('a removed file is not sent, and the last one stays', (
      tester,
    ) async {
      final (repo, _, _) = await pump(
        tester,
        send: false,
        files: [
          _FakeFile('/virtual/wrong.jpg', _mib),
          _FakeFile('/virtual/right.pdf', 2 * _mib),
        ],
      );
      await tester.tap(find.byTooltip('Remove wrong.jpg'));
      await tester.pumpAndSettle();

      expect(find.text('wrong.jpg'), findsNothing);
      expect(find.byTooltip('Remove right.pdf'), findsNothing);
      expect(find.text('Send 2 MB'), findsOneWidget);
      await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
      await tester.pumpAndSettle();
      expect(repo.paths, ['/virtual/right.pdf']);
    });

    testWidgets('removing a file while a folder is still being measured '
        'does not leave Send off', (tester) async {
      final folder = _SlowFolder('/virtual/Trip');
      IOOverrides.global = folder;
      addTearDown(() => IOOverrides.global = null);
      final (repo, _, _) = await pump(
        tester,
        send: false,
        settle: false,
        files: [File(folder.path), _FakeFile('/virtual/other.pdf', _mib)],
      );
      expect(find.textContaining('Checking the size'), findsOneWidget);

      await tester.tap(find.byTooltip('Remove other.pdf'));
      await tester.pump();
      await folder.listing.close();
      await tester.pumpAndSettle();

      expect(find.textContaining('Checking the size'), findsNothing);
      await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
      await tester.pumpAndSettle();
      expect(repo.paths, ['/virtual/Trip']);
    });

    testWidgets('files shared meanwhile join the list, until it is sent', (
      tester,
    ) async {
      final (repo, _, _) = await pump(tester, send: false);
      final shared = <File>[_FakeFile('/virtual/shared.jpg', _mib)];
      expect(addToReadySend(shared), isTrue);
      expect(addToReadySend(shared), isTrue); // Once is enough.
      await tester.pumpAndSettle();
      expect(find.text('Send 4 MB'), findsOneWidget);

      await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
      await tester.pumpAndSettle();
      expect(repo.paths, ['/virtual/a.bin', '/virtual/shared.jpg']);
      expect(addToReadySend(shared), isFalse);

      await tester.pumpWidget(const SizedBox());
      expect(addToReadySend(shared), isFalse);
    });

    testWidgets('free: longer links open the paywall and are not picked', (
      tester,
    ) async {
      final (repo, _, _) = await pump(
        tester,
        send: false,
        billing: _Billing(SharingPolicy.free),
      );
      await tester.tap(find.bySemanticsLabel('30 days, needs Odin Pro'));
      await tester.pumpAndSettle();
      expect(find.text('Keep this link for 30 days.'), findsOneWidget);
      // Not about size, so there is nothing to send anyway.
      expect(find.text('Send anyway'), findsNothing);
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();

      await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
      await tester.pumpAndSettle();
      expect(repo.days, [1]);
    });

    testWidgets('buying there picks the duration that was tapped', (
      tester,
    ) async {
      final billing = _Billing(SharingPolicy.free);
      final (repo, _, _) = await pump(tester, send: false, billing: billing);
      await tester.tap(find.bySemanticsLabel('30 days, needs Odin Pro'));
      await tester.pumpAndSettle();
      billing.setTier(SharingPolicy.month); // The purchase went through.
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();

      await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
      await tester.pumpAndSettle();
      expect(repo.days, [30]);
    });

    testWidgets('Pro starts at 7 days; one send can differ without changing '
        'the default', (tester) async {
      final billing = _Billing(SharingPolicy.month);
      final (repo, _, _) = await pump(tester, send: false, billing: billing);
      expect(
        tester
            .getSemantics(find.bySemanticsLabel('7 days'))
            .flagsCollection
            .isSelected,
        Tristate.isTrue,
      );
      await tester.tap(find.text('24 hours'));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
      await tester.pumpAndSettle();
      expect(repo.days, [1]);
      expect(billing.preferredExpiryDays.value, isNull);
    });

    testWidgets('a retry keeps the duration that was picked', (tester) async {
      final repo = _Repo()
        ..failNext = const core.OdinFailure(core.OdinFailureReason.unknown);
      await pump(
        tester,
        repo: repo,
        send: false,
        billing: _Billing(SharingPolicy.month),
      );
      await tester.tap(find.text('30 days'));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(repo.days, [30, 30]);
    });

    testWidgets(
      'over the limit with nothing to buy: no Send, says what to do',
      (tester) async {
        final (repo, _, _) = await pump(
          tester,
          send: false,
          files: [
            _FakeFile('/virtual/a.bin', 900 * _mib),
            _FakeFile('/virtual/b.bin', 900 * _mib),
          ],
        );
        expect(
          find.text(
            'Free sends up to 1 GB. Remove some files to send the rest.',
          ),
          findsOneWidget,
        );
        await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
        await tester.pumpAndSettle();
        expect(repo.prepared, 0);

        await tester.tap(find.byTooltip('Remove b.bin'));
        await tester.pumpAndSettle();
        await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
        await tester.pumpAndSettle();
        expect(repo.prepared, 1);
      },
    );

    testWidgets('a subscriber the store has not confirmed yet is asked about '
        'before any paywall', (tester) async {
      final billing = _SlowBilling();
      final (repo, _, _) = await pump(
        tester,
        send: false,
        billing: billing,
        files: [_FakeFile('/virtual/a.bin', 2000 * _mib)],
      );
      await tester.tap(find.text('Send with Odin Pro'));
      await tester.pump();
      expect(find.byType(PaywallSheet), findsNothing);
      billing.setTier(SharingPolicy.month);
      billing.gate.complete();
      await tester.pumpAndSettle();
      expect(find.byType(PaywallSheet), findsNothing);
      expect(repo.prepared, 1);
    });

    for (final (name, size, scale) in [
      ('small phone, largest text', const Size(320, 568), 2.0),
      ('landscape', const Size(568, 320), 1.0),
      ('desktop window', const Size(720, 512), 1.75),
    ]) {
      testWidgets('fits: $name', (tester) async {
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearAllTestValues);
        await pump(
          tester,
          send: false,
          size: size,
          billing: _Billing(SharingPolicy.free),
          files: [
            for (var i = 0; i < 30; i++)
              _FakeFile('/virtual/A long holiday video name $i.mov', _mib),
          ],
        );
        expect(tester.takeException(), isNull);
        await tester.scrollUntilVisible(
          find.textContaining(RegExp(r'^Send( |$)')),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        expect(tester.takeException(), isNull);
      });
    }
  });

  group('leaving', () {
    testWidgets('Back keeps sending, says so, and pops once', (tester) async {
      final repo = _Repo()..runGate = Completer<void>();
      final (_, router, _) = await pump(tester, repo: repo, settle: false);

      await tester.tap(find.byTooltip('Back'));
      await tester.tap(find.byTooltip('Back'));
      await tester.pump();

      expect(router.pops, 1);
      expect(
        find.text('Still sending. You can keep using Odin.'),
        findsOneWidget,
      );
    });

    testWidgets('a screen reader hears that the upload started', (
      tester,
    ) async {
      await pump(
        tester,
        repo: _Repo()..runGate = Completer<void>(),
        settle: false,
      );
      await tester.pump(const Duration(seconds: 1));
      final live = find.semantics
          .byPredicate((n) => n.getSemanticsData().flagsCollection.isLiveRegion)
          .evaluate();
      expect([for (final n in live) n.label], [contains('Uploading…')]);
    });

    testWidgets('Cancel asks first', (tester) async {
      final repo = _Repo()..runGate = Completer<void>();
      final (_, router, _) = await pump(tester, repo: repo, settle: false);

      await tester.tap(find.text('Cancel'));
      await tester.pump();
      expect(find.text('cancel this upload?'), findsOneWidget);
      expect(find.text('You’ll need to send the files again.'), findsOneWidget);

      await tester.pumpAndSettle();
      await tester.tap(find.text('Keep sending'));
      await tester.pumpAndSettle();
      expect(find.text('cancel this upload?'), findsNothing);
      expect(router.pops, 0);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel upload'));
      await tester.pump();
      expect(router.pops, 1);
    });
  });

  group('paywall', () {
    testWidgets('declining stays on the list, so files can be removed', (
      tester,
    ) async {
      final (repo, router, _) = await pump(
        tester,
        billing: _Billing(SharingPolicy.free),
        files: [_FakeFile('/virtual/a.bin', 2000 * _mib)],
        send: false,
      );
      expect(
        find.bySemanticsLabel('Your files are 2.0 GB. Free sends up to 1 GB.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Send with Odin Pro'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();

      expect(repo.prepared, 0);
      expect(router.pops, 0);
      expect(find.text('Send with Odin Pro'), findsOneWidget);
    });

    testWidgets('Pro is not sold for files that Pro cannot send either', (
      tester,
    ) async {
      final (repo, _, _) = await pump(
        tester,
        billing: _Billing(SharingPolicy.free),
        files: [_FakeFile('/virtual/a.bin', 6000 * _mib)],
        send: false,
      );
      expect(find.text('Send with Odin Pro'), findsNothing);
      expect(find.text('Odin can’t send files over 5 GB yet.'), findsOneWidget);
      await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
      await tester.pumpAndSettle();
      expect(find.byType(PaywallSheet), findsNothing);
      expect(repo.prepared, 0);
    });

    testWidgets('too big failure over 5 GB hides See Odin Pro and uses Pick '
        'another file for one entry', (tester) async {
      final repo = _Repo()
        ..failNext = const core.OdinFailure(core.OdinFailureReason.tooLarge);
      await pump(
        tester,
        repo: repo,
        billing: _Billing(SharingPolicy.free),
        files: [_FakeFile('/virtual/huge.bin', 6000 * _mib, failSync: true)],
      );
      expect(find.text('See Odin Pro'), findsNothing);
      expect(find.text('Odin can’t send files over 5 GB yet.'), findsOneWidget);
      expect(find.text('Pick another file'), findsOneWidget);
      expect(find.text('too big'), findsOneWidget);
      expect(find.text('Choose fewer files'), findsNothing);
    });

    testWidgets('desktop too big failure over 5 GB hides See Odin Pro', (
      tester,
    ) async {
      final repo = _Repo()
        ..failNext = const core.OdinFailure(core.OdinFailureReason.tooLarge);
      await pump(
        tester,
        repo: repo,
        size: const Size(1280, 800),
        billing: _Billing(SharingPolicy.free),
        files: [_FakeFile('/virtual/huge.bin', 6000 * _mib, failSync: true)],
      );
      expect(find.text('See Odin Pro'), findsNothing);
      expect(find.text('Odin can’t send files over 5 GB yet.'), findsOneWidget);
    });

    test('tooLarge and dailyLimit failure messages for every case', () {
      const tooLarge = core.OdinFailure(core.OdinFailureReason.tooLarge);
      const daily = core.OdinFailure(core.OdinFailureReason.dailyLimit);
      const sixGb = 6 * (1 << 30);
      const twoGb = 2 * (1 << 30);

      // No billing registered: _canBuyPro() == false, tier == free.
      expect(
        uploadFailureMessage(tooLarge, bytes: sixGb, single: true),
        'Odin can’t send files over 5 GB yet.',
      );
      expect(
        uploadFailureMessage(tooLarge, bytes: twoGb, single: true),
        'That is 2 GB. Free sends up to 1 GB.',
      );
      expect(
        uploadFailureMessage(tooLarge, bytes: 0, single: true),
        'That is over the 1 GB limit.',
      );
      expect(
        uploadFailureMessage(tooLarge, bytes: twoGb, single: false),
        'That is 2 GB. Free sends up to 1 GB. Choose fewer files.',
      );
      expect(
        uploadFailureMessage(daily),
        'Everyone on this network shares one free limit. Switch to another '
        'network, like mobile data, then try again. Or wait until tomorrow.',
      );
      expect(
        uploadFailureMessage(tooLarge, bytes: sixGb),
        'That is 6 GB. Free sends up to 1 GB. Choose fewer files.',
      );
      expect(uploadFailureTitle(daily), "This network's free limit is used up");

      // With Pro available on Free.
      locator.registerSingleton<BillingService>(_Billing(SharingPolicy.free));
      expect(
        uploadFailureMessage(tooLarge, bytes: twoGb),
        'That is 2 GB. Free sends up to 1 GB. Choose fewer files or get Pro.',
      );
      expect(
        uploadFailureMessage(tooLarge, bytes: sixGb),
        'That is 6 GB. Free sends up to 1 GB. Choose fewer files.',
      );
      expect(
        uploadFailureMessage(tooLarge, bytes: twoGb, single: true),
        'That is 2 GB. Free sends up to 1 GB. Get Pro to send it.',
      );
      expect(
        uploadFailureMessage(tooLarge, bytes: sixGb, single: true),
        'Odin can’t send files over 5 GB yet.',
      );
      expect(
        uploadFailureMessage(daily),
        'Everyone on this network shares one free limit. Switch to another '
        'network, like mobile data, then try again. Or wait until tomorrow, '
        'or keep going with Odin Pro.',
      );

      // As Pro.
      locator.unregister<BillingService>();
      locator.registerSingleton<BillingService>(_Billing(SharingPolicy.month));
      expect(
        uploadFailureMessage(tooLarge, bytes: sixGb, single: true),
        'Odin can’t send files over 5 GB yet.',
      );
      expect(
        uploadFailureMessage(tooLarge, bytes: 0, single: true),
        'That is over the 5 GB limit.',
      );
    });

    testWidgets('a free limit the server raised since launch is used before '
        'any paywall', (tester) async {
      addTearDown(() => SharingPolicy.useServerFreeLimit(null));
      final (repo, _, _) = await pump(
        tester,
        repo: _Repo()..freeMaxBytes = 3000 * _mib,
        billing: _Billing(SharingPolicy.free),
        files: [_FakeFile('/virtual/a.bin', 2000 * _mib)],
        send: false,
      );
      await tester.pumpAndSettle();
      expect(find.text('Send with Odin Pro'), findsNothing);
      await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
      await tester.pumpAndSettle();
      expect(find.byType(PaywallSheet), findsNothing);
      expect(repo.prepared, 1);
    });

    testWidgets('Send anyway (plans did not load) lets the server decide', (
      tester,
    ) async {
      final (repo, _, _) = await pump(
        tester,
        billing: _Billing(SharingPolicy.free),
        files: [_FakeFile('/virtual/a.bin', 2000 * _mib)],
        send: false,
      );
      await tester.tap(find.text('Send with Odin Pro'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Send anyway'));
      await tester.tap(find.text('Send anyway'));
      await tester.pumpAndSettle();
      expect(repo.prepared, 1);
    });

    testWidgets('the daily limit offers Pro first, then I switched retry', (
      tester,
    ) async {
      final repo = _Repo()
        ..failNext = const core.OdinFailure(core.OdinFailureReason.dailyLimit);
      await pump(tester, repo: repo, billing: _Billing(SharingPolicy.free));
      expect(find.text('this network is done for today'), findsOneWidget);
      expect(
        find.textContaining('Everyone on this network shares one free limit.'),
        findsOneWidget,
      );
      expect(
        find.textContaining(
          'Switch to another network, like mobile data, then try again.',
        ),
        findsOneWidget,
      );
      expect(find.text('Keep going with Odin Pro'), findsOneWidget);
      expect(find.text('I switched, try again'), findsOneWidget);

      await tester.ensureVisible(find.text('I switched, try again'));
      await tester.tap(find.text('I switched, try again'));
      await tester.pumpAndSettle();
      expect(repo.prepared, 2);
      expect(find.text('your link is ready'), findsOneWidget);
    });
  });

  group('result', () {
    testWidgets('shows the 5 words large and wrapped, with share and copy', (
      tester,
    ) async {
      final (_, router, _) = await pump(tester);

      expect(find.text('your link is ready'), findsOneWidget);
      expect(find.text('Share link'), findsOneWidget);
      expect(find.text('Copy link'), findsOneWidget);
      expect(find.text('or read out these 5 words'), findsOneWidget);
      for (final word in _words.split(' ')) {
        expect(
          tester.widget<Text>(find.text(word)).style!.fontSize,
          greaterThanOrEqualTo(20), // In a very wide face.
        );
      }
      // Read out once, as a whole, not word by word.
      expect(find.bySemanticsLabel('The 5 words: $_words'), findsOneWidget);
      expect(find.textContaining('3 MB · expires'), findsOne);
      expect(find.text('Copy words'), findsOneWidget);

      // The QR code is right there, and opens large.
      expect(find.byType(QrImageView), findsOneWidget);
      await tester.tap(find.byType(QrImageView));
      await tester.pumpAndSettle();
      expect(find.text('point a camera here'), findsOneWidget);
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('Send more files'));
      await tester.tap(find.text('Send more files'));
      expect(router.pops, 1);
    });

    test('the share message says when the link expires and holds it', () {
      final now = DateTime(2026, 12, 16, 15, 45);
      String message(DateTime expires) =>
          shareMessage('https://odin.prismwalls.com/d/#words', expires, now);
      expect(
        message(DateTime(2026, 12, 17, 15, 45)),
        'I sent you files with Odin. Open the link on any phone or computer, '
        'no app needed. The link expires tomorrow:\n'
        'https://odin.prismwalls.com/d/#words',
      );
      expect(message(now), contains('The link has expired:\n'));
      expect(
        copiedMessage('Words', DateTime(2026, 12, 23, 15, 45), now),
        'Words copied. The link expires in 7 days. Tell them soon.',
      );
      expect(
        copiedMessage('Link', now, now),
        'Link copied. This link has expired.',
      );
    });

    testWidgets(
      'LinkPage, QrPage and ShareDetails refresh when a link expires on screen',
      (tester) async {
        final (_, _, notifier) = await pump(tester);
        final expiresAt = DateTime.now().add(const Duration(milliseconds: 250));
        final upload = core.PendingUpload(
          id: 'E3QM3XPF',
          code: core.ShareCode('E3QM3XPF', '7XK2QF9MPR4TW8ZDH3NV'),
          ownerSecret: 'owner',
          expiresAt: expiresAt,
          createdAt: DateTime.now(),
          fileSummary: 'Report.pdf',
          size: 2048,
        );
        final result = core.UploadResult(
          code: upload.code!,
          ownerSecret: 'owner',
          expiresAt: expiresAt,
        );

        await tester.pumpWidget(
          ChangeNotifierProvider<OdinNotifier>.value(
            value: notifier,
            child: MaterialApp(home: LinkPage(upload)),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('expires in 1 minute'), findsOneWidget);
        expect(find.text('Share link'), findsOneWidget);

        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 350)),
        );
        await tester.pump(const Duration(minutes: 1));
        expect(find.textContaining('expires in 1 minute'), findsNothing);
        expect(find.textContaining('expired'), findsOneWidget);
        expect(find.text('Share link'), findsNothing);

        await tester.pumpWidget(
          ChangeNotifierProvider<OdinNotifier>.value(
            value: notifier,
            child: MaterialApp(home: QrPage(result)),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('This link has expired.'), findsOneWidget);
        expect(find.text('Share link'), findsNothing);

        await tester.pumpWidget(
          ChangeNotifierProvider<OdinNotifier>.value(
            value: notifier,
            child: MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: ShareDetails(
                    color: OColor(),
                    result: result,
                    linkBase: notifier.linkBase,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('has expired'), findsOneWidget);
        expect(find.textContaining('in 1 minute'), findsNothing);
      },
    );

    test('when a link expires reads as minutes, hours, tomorrow or days', () {
      final now = DateTime(2026, 12, 29, 14, 47);
      String at(int day, int hour, [int minute = 0]) =>
          linkExpiryLabel(DateTime(2026, 12, day, hour, minute), now);
      expect(at(29, 14, 47), 'in 1 minute');
      expect(at(29, 15, 27), 'in 40 minutes');
      expect(at(29, 15, 47), 'in 1 hour');
      expect(at(29, 19, 47), 'in 5 hours');
      expect(at(30, 1, 47), 'in 11 hours'); // Tonight for most people.
      expect(at(30, 14, 46), 'tomorrow');
      expect(at(31, 0, 5), 'in 2 days');
      expect(at(36, 14, 46), 'in 7 days');
    });
  });

  test('a cancelled upload only promises to resume when it is saved', () {
    const cancelled = core.OdinFailure(core.OdinFailureReason.cancelled);
    expect(uploadFailureMessage(cancelled), contains('resume it from'));
    expect(
      uploadFailureMessage(cancelled, resumable: false),
      'Upload stopped. Try again to start over.',
    );
  });

  testWidgets('stopping an upload the server never got does not say resume', (
    tester,
  ) async {
    final repo = _Repo()..prepareGate = Completer<void>();
    final (_, _, notifier) = await pump(tester, repo: repo, settle: false);
    notifier.cancelCurrentRequest();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(
      find.text('Upload stopped. Try again to start over.'),
      findsOneWidget,
    );
  });

  testWidgets('a folder and a file count as items', (tester) async {
    final folder = _SlowFolder('/virtual/Trip');
    IOOverrides.global = folder;
    addTearDown(() => IOOverrides.global = null);
    await pump(
      tester,
      send: false,
      settle: false,
      files: [File(folder.path), _FakeFile('/virtual/a.bin', 3 * _mib)],
    );
    await folder.listing.close();
    await tester.pumpAndSettle();
    expect(
      find.text('2 items. Encrypted on this phone first.'),
      findsOneWidget,
    );
  });

  testWidgets('leaving a failed upload discards the copies', (tester) async {
    final repo = _Repo()
      ..failNext = const core.OdinFailure(core.OdinFailureReason.dailyLimit);
    final (_, _, notifier) = await pump(tester, repo: repo);
    expect(notifier.discarded, isEmpty);
    await tester.pumpWidget(const SizedBox());
    expect(notifier.discarded, ['/virtual/a.bin']);
  });

  testWidgets('leaving a finished upload discards nothing', (tester) async {
    final (_, _, notifier) = await pump(tester);
    expect(find.text('your link is ready'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    expect(notifier.discarded, isEmpty);
  });

  testWidgets('a folder that is too big offers another folder', (tester) async {
    final folder = _SlowFolder('/virtual/Trip');
    IOOverrides.global = folder;
    addTearDown(() => IOOverrides.global = null);
    final repo = _Repo()
      ..failNext = const core.OdinFailure(core.OdinFailureReason.tooLarge);
    await pump(
      tester,
      repo: repo,
      send: false,
      settle: false,
      files: [File(folder.path)],
    );
    await folder.listing.close();
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
    await tester.pumpAndSettle();
    expect(find.text('Pick another folder'), findsOneWidget);
  });

  group('waiting for a turn', () {
    testWidgets('fits 320x568 at text x2 and Cancel stays reachable', (
      tester,
    ) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      final repo = _Repo()
        ..onRun = (job, cancel) async => const core.Failure(
          core.OdinFailure(
            core.OdinFailureReason.rateLimited,
            statusCode: 429,
            retryAfter: Duration(seconds: 40),
          ),
        );
      final (_, _, notifier) = await pump(
        tester,
        repo: repo,
        size: const Size(320, 568),
        send: false,
      );
      await tester.ensureVisible(find.textContaining(RegExp(r'^Send( |$)')));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.textContaining('your turn in'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.text('Cancel'));
      await tester.pump();
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Cancel upload'), findsOneWidget);
      unawaited(notifier.cancelUpload());
      await tester.pump();
    });

    testWidgets('phone shows countdown and announces only the body', (
      tester,
    ) async {
      var attempts = 0;
      final repo = _Repo()
        ..onRun = (job, cancel) async {
          attempts++;
          if (attempts == 1) {
            return const core.Failure(
              core.OdinFailure(
                core.OdinFailureReason.rateLimited,
                statusCode: 429,
                retryAfter: Duration(seconds: 3),
              ),
            );
          }
          return core.Success(
            core.UploadResult(
              code: core.ShareCode.restore('0123456789ABCDEF', _words),
              ownerSecret: 'owner',
              expiresAt: DateTime.now().add(const Duration(days: 1)),
            ),
          );
        };
      await pump(tester, repo: repo, settle: false);

      expect(find.textContaining('your turn in'), findsOneWidget);
      expect(
        find.textContaining(
          'Several people on this network are sending right now.',
        ),
        findsOneWidget,
      );
      final live = find.semantics
          .byPredicate((n) => n.getSemanticsData().flagsCollection.isLiveRegion)
          .evaluate();
      final liveLabels = [for (final n in live) n.label];
      expect(
        liveLabels.any((l) => l.contains('Several people on this network')),
        isTrue,
      );
      expect(liveLabels.any((l) => l.contains('Your turn in')), isFalse);

      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(find.text('your link is ready'), findsOneWidget);
    });

    testWidgets('desktop shows countdown header and info line', (tester) async {
      var attempts = 0;
      final repo = _Repo()
        ..onRun = (job, cancel) async {
          attempts++;
          if (attempts == 1) {
            return const core.Failure(
              core.OdinFailure(
                core.OdinFailureReason.rateLimited,
                statusCode: 429,
                retryAfter: Duration(seconds: 3),
              ),
            );
          }
          return core.Success(
            core.UploadResult(
              code: core.ShareCode.restore('0123456789ABCDEF', _words),
              ownerSecret: 'owner',
              expiresAt: DateTime.now().add(const Duration(days: 1)),
            ),
          );
        };
      await pump(
        tester,
        repo: repo,
        size: const Size(1280, 800),
        settle: false,
      );

      expect(find.textContaining('Your turn in'), findsOneWidget);
      expect(
        find.text(
          'Several people on this network are sending right now. '
          'Odin sends yours by itself.',
        ),
        findsOneWidget,
      );

      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(find.text('Your files are ready to share'), findsOneWidget);
    });
  });

  group('folders', () {
    testWidgets('shows folder row, card, count, and discards on close', (
      tester,
    ) async {
      final folder = _SlowFolder('/virtual/Release.v1.2');
      IOOverrides.global = folder;
      addTearDown(() => IOOverrides.global = null);

      final (repo, _, notifier) = await pump(
        tester,
        send: false,
        settle: false,
        files: [File(folder.path)],
      );
      await folder.listing.close();
      await tester.pumpAndSettle();
      expect(
        find.text('1 folder. Encrypted on this phone first.'),
        findsOneWidget,
      );
      final card = tester.widget<ParcelCard>(find.byType(ParcelCard));
      expect(card.kind, ParcelKind.many);

      // Leaving Ready to send disposes the page and discards the folder path.
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpWidget(const SizedBox());
      expect(notifier.discarded, [folder.path]);
      expect(repo.prepared, 0);
    });

    testWidgets('single folder packing says It goes as one ZIP', (
      tester,
    ) async {
      final folder = _SlowFolder('/virtual/Trip');
      IOOverrides.global = folder;
      addTearDown(() => IOOverrides.global = null);
      final repo = _Repo()..prepareGate = Completer<void>();
      await pump(
        tester,
        repo: repo,
        send: false,
        settle: false,
        files: [File(folder.path)],
      );
      await folder.listing.close();
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
      await tester.pump();
      await tester.pump();
      expect(
        find.textContaining('It goes as one ZIP, and the link lasts 24 hours.'),
        findsOneWidget,
      );
      repo.prepareGate!.complete();
      await tester.pumpAndSettle();
    });

    testWidgets('single folder over 5 GB says folders, not files', (
      tester,
    ) async {
      final folder = _SlowFolder('/virtual/Trip.2026');
      IOOverrides.global = folder;
      addTearDown(() => IOOverrides.global = null);
      final (repo, _, _) = await pump(
        tester,
        send: false,
        settle: false,
        billing: _Billing(SharingPolicy.free),
        files: [File(folder.path)],
      );
      folder.listing.add(_FakeFile('${folder.path}/big.mov', 6000 * _mib));
      await folder.listing.close();
      await tester.pumpAndSettle();
      expect(
        find.text('Odin can’t send folders over 5 GB yet.'),
        findsOneWidget,
      );
      expect(repo.prepared, 0);
    });
  });
}

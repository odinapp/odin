import 'dart:async';
import 'dart:io';
import 'dart:ui' show Tristate;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/constants/app.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/pages/pro/paywall_sheet.dart';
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
  _FakeFile(this.path, this._len);

  @override
  final String path;
  final int _len;

  @override
  Future<int> length() async => _len;

  @override
  int lengthSync() => _len;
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
  _Notifier({super.repositoryFactory, super.billing});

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
      expect(find.textContaining('Odin Pro sends up to 5 GB'), findsOneWidget);
      await tester.tap(find.textContaining(RegExp(r'^Send( |$)')));
      await tester.pumpAndSettle();
      expect(find.byType(PaywallSheet), findsNothing);
      expect(repo.prepared, 0);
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

    testWidgets('the daily limit offers Pro first, then Try again', (
      tester,
    ) async {
      final repo = _Repo()
        ..failNext = const core.OdinFailure(core.OdinFailureReason.dailyLimit);
      await pump(tester, repo: repo, billing: _Billing(SharingPolicy.free));
      expect(find.text('that’s it for today'), findsOneWidget);
      expect(find.textContaining('starts again tomorrow'), findsOneWidget);
      expect(find.text('Keep going with Odin Pro'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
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
      expect(find.textContaining('3 MB · works until'), findsOne);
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

    test('the share message names the expiry and holds the link', () {
      final expires = DateTime(2026, 12, 17, 15, 45); // A Thursday.
      final label = linkExpiryAbroad(expires, DateTime(2026, 12, 16, 15, 45));
      expect(label, matches(r'^Thu 3:45 PM \(GMT([+-]\d+(:\d\d)?)?\)$'));
      expect(
        shareMessage(
          'https://odin.prismwalls.com/d/#acid-acorn-acre-acts-afar',
          expires,
          DateTime(2026, 12, 16, 15, 45),
        ),
        'I sent you files with Odin. Open the link on any phone or computer, '
        'no app needed. It works for 24 hours, until $label:\n'
        'https://odin.prismwalls.com/d/#acid-acorn-acre-acts-afar',
      );
    });

    test('how long a link works reads as hours, days or minutes', () {
      final now = DateTime(2026, 12, 16, 15, 45);
      String life(Duration d) => linkLifeLabel(now.add(d), now);
      expect(life(const Duration(hours: 23, minutes: 59)), '24 hours');
      expect(life(const Duration(days: 7, seconds: -2)), '7 days');
      expect(life(const Duration(days: 30)), '30 days');
      expect(life(const Duration(minutes: 40)), '40 minutes');
      expect(life(const Duration(seconds: 5)), '1 minute');
    });

    test('GMT offset labels cover zero, negative and fractional zones', () {
      expect(gmtOffsetLabel(Duration.zero), 'GMT');
      expect(gmtOffsetLabel(const Duration(hours: -5)), 'GMT-5');
      expect(
        gmtOffsetLabel(const Duration(hours: -3, minutes: -30)),
        'GMT-3:30',
      );
      expect(gmtOffsetLabel(const Duration(hours: 5, minutes: 30)), 'GMT+5:30');
      expect(gmtOffsetLabel(const Duration(hours: 5, minutes: 45)), 'GMT+5:45');
      expect(gmtOffsetLabel(const Duration(hours: 1, minutes: 5)), 'GMT+1:05');
    });

    test('past dates use past wording in share and copy messages', () {
      final now = DateTime(2026, 12, 17, 15, 45);
      final ended = DateTime(2026, 12, 16, 15, 45); // A Wednesday.
      final abroad = linkExpiryAbroad(ended, now);
      expect(
        shareMessage('https://odin.prismwalls.com/d/#words', ended, now),
        'I sent you files with Odin. Open the link on any phone or computer, '
        'no app needed. It worked until $abroad:\n'
        'https://odin.prismwalls.com/d/#words',
      );
      expect(
        copiedMessage('Link', ended, now),
        'Link copied. This link has ended.',
      );
      // 4 days past uses weekday; 6 days past uses month and day.
      expect(
        linkExpiryLabel(now.subtract(const Duration(days: 4)), now),
        'Sun 3:45 PM',
      );
      expect(
        linkExpiryLabel(now.subtract(const Duration(days: 6)), now),
        'Dec 11, 3:45 PM',
      );
    });
  });
}

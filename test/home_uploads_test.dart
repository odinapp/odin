import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/constants/app.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/design/stickers.dart';
import 'package:odin/pages/home/home_page.dart';
import 'package:odin/pages/links/links.dart' show allLinksMessage, linkEnded;
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/file_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/widgets/pending_uploads_home_section.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Storage implements core.OdinStorage {
  _Storage(this.items);
  List<core.PendingUpload> items;

  @override
  Future<void> init() async {}

  @override
  Future<List<core.PendingUpload>> loadPendingUploads() async => items;

  @override
  Future<void> savePendingUploads(List<core.PendingUpload> list) async =>
      items = [for (final u in list) core.PendingUpload.fromJson(u.toJson())];
}

/// Deletes when [gate] says so, with [result].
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

/// The picker, with one file ready.
class _Files extends FileService {
  var picks = 0;
  Completer<FilePickResult>? gate;

  @override
  Future<FilePickResult> pickMultipleFiles() async {
    picks++;
    if (gate != null) return gate!.future;
    return FilePickResult(files: [File('/picked/Holiday.zip')]);
  }
}

class _Router extends AppRouter {
  final pushed = <Object>[];
  Completer<void>? pushGate;

  @override
  Future<T?> push<T extends Object?>(route, {onFailure}) async {
    pushed.add(route);
    if (pushGate != null) await pushGate!.future;
    return null;
  }
}

core.PendingUpload _finished() => core.PendingUpload(
  id: 'K7QM3XPA',
  code: core.ShareCode('K7QM3XPA', '7XK2QF9MPR4TW8ZDH3NV'),
  ownerSecret: 'owner',
  expiresAt: DateTime.now().add(const Duration(hours: 23, minutes: 30)),
  createdAt: DateTime.now(),
  fileSummary: 'Holiday.zip',
);

core.PendingUpload _over({
  Duration ago = const Duration(hours: 2),
  List<String>? sources,
}) => core.PendingUpload(
  id: 'E2QM3XPC',
  code: core.ShareCode('E2QM3XPC', '7XK2QF9MPR4TW8ZDH3NV'),
  ownerSecret: 'owner',
  expiresAt: DateTime.now().subtract(ago),
  createdAt: DateTime.now().subtract(const Duration(days: 1)),
  fileSummary: 'Old.zip',
  sources: sources,
);

core.PendingUpload _paused() => core.PendingUpload(
  id: 'P2QM3XPB',
  expiresAt: DateTime.now().add(const Duration(hours: 5)),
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
    etags: {1: 'a', 2: 'b', 3: 'c'},
  ),
);

void main() {
  late OdinNotifier notifier;
  late _Router router;
  late _Storage storage;
  late _Files files;

  Future<void> pumpHome(
    WidgetTester tester, {
    List<core.PendingUpload> items = const [],
    BillingService? billing,
    core.OdinRepository? repo,
    double textScale = 1,
    Size size = const Size(1170, 2532),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    router = _Router();
    notifier = OdinNotifier(
      repositoryFactory: repo == null ? null : (_) => repo,
      appVersion: () => '2.4.0',
    );
    locator.registerSingleton<EnvironmentService>(
      EnvironmentService()..setEnvironmentForTesting(
        core.OdinEnvironment(
          apiUrl: 'https://odin.prismwalls.com/',
          apiVersion: 'v3',
          successfulStatusCode: 200,
        ),
      ),
    );
    storage = _Storage(items);
    files = _Files();
    locator.registerSingleton<core.OdinStorage>(storage);
    locator.registerSingleton<FileService>(files);
    locator.registerSingleton<AppRouter>(router);
    locator.registerSingleton<OdinNotifier>(notifier);
    if (billing != null) locator.registerSingleton<BillingService>(billing);
    addTearDown(() {
      router.dispose();
      notifier.dispose();
    });
    await tester.pumpWidget(
      ChangeNotifierProvider<OdinNotifier>.value(
        value: notifier,
        child: MaterialApp(
          theme: ThemeData.dark(),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
          home: const HomePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  tearDown(() async {
    oApp.currentContext = null;
    await locator.reset();
  });

  testWidgets('home has a Help link without any Pro screen', (tester) async {
    await pumpHome(tester);
    expect(find.text('Get Pro'), findsNothing);
    expect(find.text('Help'), findsOneWidget);
  });

  testWidgets('home Help link fits a small phone at large text without '
      'touching the buttons above', (tester) async {
    await pumpHome(tester, size: const Size(960, 1704), textScale: 2.0);
    expect(tester.takeException(), isNull);
    final receiveRect = tester.getRect(
      find.ancestor(
        of: find.text('Receive'),
        matching: find.byType(ElevatedButton),
      ),
    );
    final limitsRect = tester.getRect(find.textContaining('Free: up to'));
    final helpRect = tester.getRect(find.text('Help'));
    expect(limitsRect.top, greaterThan(receiveRect.bottom));
    expect(helpRect.top, greaterThanOrEqualTo(limitsRect.bottom));
  });

  testWidgets('Home shows paused and finished uploads as cards', (
    tester,
  ) async {
    final done = _finished();
    await pumpHome(tester, items: [done, _paused()]);

    expect(find.text('Send files'), findsOneWidget);
    expect(find.text('Receive'), findsOneWidget);
    expect(find.text('See all 2'), findsOneWidget);

    expect(find.text('Holiday.zip'), findsOneWidget);
    expect(find.text('23 h left'), findsOneWidget);
    expect(find.text('Share'), findsOneWidget);
    expect(find.text('Trip.mov'), findsOneWidget);
    expect(find.text('Paused at 37%'), findsOneWidget);
    expect(find.text('Resume'), findsOneWidget);

    // Tapping a finished card reopens the link, QR and the full code.
    await tester.tap(find.text('Holiday.zip'));
    await tester.pumpAndSettle();
    expect(find.text('Share link'), findsOneWidget);
    expect(find.text('Copy link'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^QR code')), findsOneWidget);
    expect(find.text(done.code!.typed), findsOneWidget);
  });

  testWidgets('Home fits a small phone at the largest text size', (
    tester,
  ) async {
    await pumpHome(tester, textScale: 2, size: const Size(1125, 2001));
    expect(tester.takeException(), isNull);
    expect(find.text('Receive'), findsOneWidget);
  });

  testWidgets('delete asks by name and sits in the overflow menu', (
    tester,
  ) async {
    await pumpHome(tester, items: [_finished()]);

    expect(find.text('Delete'), findsNothing);
    await tester.tap(find.byTooltip('More for Holiday.zip'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('delete Holiday.zip?'), findsOneWidget);
    expect(
      find.text(
        "The link stops working for everyone. Your own files aren't touched.",
      ),
      findsOneWidget,
    );
  });

  testWidgets('with nothing sent yet, Home says what Odin is', (tester) async {
    await pumpHome(tester);
    expect(find.text('send big files to anyone'), findsOneWidget);
    expect(find.text('See all'), findsNothing);
  });

  testWidgets('all links lists every card and fits large text', (tester) async {
    await pumpHome(
      tester,
      items: [_finished(), _paused()],
      textScale: 2,
      size: const Size(1125, 2001),
    );
    await tester.ensureVisible(find.text('See all 2'));
    await tester.tap(find.text('See all 2'));
    await tester.pumpAndSettle();
    expect(find.text('your links'), findsOneWidget);
    expect(find.byTooltip('Share Holiday.zip'), findsOneWidget);
    expect(find.byTooltip('Resume Trip.mov'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  // The card drops its menu while it is being deleted, so the answer can't
  // depend on the menu still being there.
  for (final (failure, text) in const [
    (null, 'Deleted. The link no longer works.'),
    (
      core.OdinFailure(core.OdinFailureReason.unknown),
      'Could not delete. Check your connection and try again.',
    ),
  ]) {
    testWidgets('deleting a link says "$text"', (tester) async {
      final repo = _Repo();
      await pumpHome(tester, items: [_finished()], repo: repo);
      await tester.tap(find.byTooltip('More for Holiday.zip'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete the link'));
      await tester.pumpAndSettle();
      expect(find.text('Deleting…'), findsOneWidget);

      repo.gate.complete(
        failure == null ? const core.Success(null) : core.Failure(failure),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(text), findsOneWidget);
      await tester.pumpAndSettle();
    });
  }

  testWidgets('a screen reader can open the large QR code', (tester) async {
    await pumpHome(tester, items: [_finished()]);
    await tester.tap(find.text('Holiday.zip'));
    await tester.pumpAndSettle();
    final node = tester.getSemantics(find.bySemanticsLabel(RegExp('^QR code')));
    expect(
      node.getSemanticsData().hasAction(SemanticsAction.tap),
      isTrue,
      reason: 'it is announced as a button',
    );
  });

  testWidgets('opening all links marks the ones that ended meanwhile', (
    tester,
  ) async {
    final items = [
      _finished(),
      core.PendingUpload(
        id: 'E2QM3XPC',
        code: core.ShareCode('E2QM3XPC', '7XK2QF9MPR4TW8ZDH3NV'),
        ownerSecret: 'owner',
        expiresAt: DateTime.now().add(const Duration(seconds: 1)),
        createdAt: DateTime.now(),
        fileSummary: 'Old.zip',
      ),
    ];
    await pumpHome(tester, items: items);
    expect(find.text('Old.zip'), findsOneWidget);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1100)),
    );
    await tester.tap(find.text('See all 2'));
    await tester.pumpAndSettle();
    expect(find.text('Holiday.zip'), findsOneWidget);
    expect(find.text('Old.zip'), findsOneWidget);
    expect(find.text('Ended'), findsOneWidget);
    expect(find.byTooltip('Send Old.zip again'), findsOneWidget);
    expect(find.byTooltip('Share Old.zip'), findsNothing);
    expect(find.text('Ended links stay here for 2 weeks.'), findsOneWidget);
    expect(find.text('Send myself the links'), findsOneWidget);
  });

  testWidgets('an ended link stays on Home, without its secrets, until it is '
      'removed', (tester) async {
    await pumpHome(tester, items: [_over()]);
    expect(find.text('Ended'), findsOneWidget);
    expect(find.text('Send again'), findsOneWidget);
    expect(find.text('Share'), findsNothing);
    expect(notifier.pendingItems, isEmpty);
    expect(storage.items.single.code, isNull);
    expect(storage.items.single.ownerSecret, isNull);

    await tester.tap(find.byTooltip('More for Old.zip'));
    await tester.pumpAndSettle();
    expect(find.text('Copy link'), findsNothing);
    expect(find.text('Delete'), findsNothing);
    await tester.tap(find.text('Remove from list'));
    await tester.pumpAndSettle();
    expect(find.text('send big files to anyone'), findsOneWidget);
    expect(storage.items, isEmpty);
  });

  testWidgets('an ended link is forgotten after two weeks', (tester) async {
    await pumpHome(tester, items: [_over(ago: const Duration(days: 15))]);
    expect(find.text('Old.zip'), findsNothing);
    expect(storage.items, isEmpty);
  });

  testWidgets('Send again goes straight to Ready to send while the files are '
      'still there', (tester) async {
    final dir = Directory.systemTemp.createTempSync('odin_again');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/Old.zip')..writeAsStringSync('x');
    await pumpHome(
      tester,
      items: [
        _over(sources: [file.path]),
      ],
    );
    expect(storage.items.single.sources, [file.path]);
    await tester.tap(find.text('Send again'));
    await tester.pumpAndSettle();
    final route = router.pushed.single as UploadRoute;
    expect(route.args!.uploadFiles.single.path, file.path);
    expect(files.picks, 0);
  });

  testWidgets('Send again asks for the files when Odin no longer has them', (
    tester,
  ) async {
    await pumpHome(
      tester,
      items: [
        _over(sources: ['/gone/Old.zip']),
      ],
    );
    await tester.tap(find.text('Send again'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Odin doesn’t keep your files'), findsOneWidget);
    await tester.tap(find.text('Pick the files'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Files'));
    await tester.pumpAndSettle();
    expect(files.picks, 1);
    final route = router.pushed.single as UploadRoute;
    expect(route.args!.uploadFiles.single.path, '/picked/Holiday.zip');
  });

  testWidgets('copying a link says when it ends', (tester) async {
    await pumpHome(tester, items: [_finished()]);
    await tester.tap(find.byTooltip('Copy link'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('Link copied. Works until '), findsOneWidget);
    await tester.pumpAndSettle();
  });

  test('the list for a new phone holds every link and when it ends', () {
    final text = allLinksMessage([
      _finished(),
    ], Uri.parse('https://odin.prismwalls.com/'));
    expect(text, contains('Holiday.zip, works until '));
    expect(text, contains('(GMT'));
    expect(
      text,
      contains('https://odin.prismwalls.com/d/K7QM3XPA#7XK2QF9MPR4TW8ZDH3NV'),
    );
    expect(text, isNot(contains('owner')));
  });

  testWidgets('Home does not rebuild its cards when a transfer that is not '
      'theirs moves', (tester) async {
    await pumpHome(tester, items: [_finished(), _paused()]);
    final before = tester.widgetList(find.byType(ParcelCard)).toList();
    notifier.notifyListeners(); // About 16 times a second during a transfer.
    await tester.pump();
    final after = tester.widgetList(find.byType(ParcelCard)).toList();
    expect(after, hasLength(2));
    for (final (i, card) in after.indexed) {
      expect(identical(card, before[i]), isTrue);
    }
  });

  testWidgets('the first card sits in the middle of the screen', (
    tester,
  ) async {
    await pumpHome(tester, items: [_finished(), _paused()]);
    expect(
      tester.getCenter(find.byType(ParcelCard).first).dx,
      closeTo(1170 / 3 / 2, .5),
    );
  });

  testWidgets('a stripped ended link stays ended if the device clock moves '
      'backwards', (tester) async {
    final ended = core.PendingUpload(
      id: 'E3QM3XPD',
      expiresAt: DateTime.now().add(const Duration(hours: 12)),
      createdAt: DateTime.now().subtract(const Duration(days: 1)),
      fileSummary: 'ClockBack.zip',
    );
    expect(linkEnded(ended), isTrue);
    await pumpHome(tester, items: [ended]);
    expect(find.text('Ended'), findsOneWidget);
    expect(find.text('Send again'), findsOneWidget);
    expect(find.text('Share'), findsNothing);

    await tester.tap(find.byTooltip('More for ClockBack.zip'));
    await tester.pumpAndSettle();
    expect(find.text('Remove from list'), findsOneWidget);
    expect(find.text('Delete'), findsNothing);
  });

  testWidgets('an unfinished upload with a code has no Copy link and is not '
      'in Send myself the links', (tester) async {
    final uploading = core.PendingUpload(
      id: 'P3QM3XPE',
      code: core.ShareCode('P3QM3XPE', '7XK2QF9MPR4TW8ZDH3NV'),
      ownerSecret: 'owner',
      expiresAt: DateTime.now().add(const Duration(hours: 5)),
      createdAt: DateTime.now(),
      fileSummary: 'Halfway.mov',
      job: _paused().job,
    );
    await pumpHome(tester, items: [uploading]);

    await tester.tap(find.byTooltip('More for Halfway.mov'));
    await tester.pumpAndSettle();
    expect(find.text('Copy link'), findsNothing);
    expect(find.text('Delete'), findsOneWidget);
    await tester.tapAt(Offset.zero);
    await tester.pumpAndSettle();

    await tester.tap(find.text('See all'));
    await tester.pumpAndSettle();
    expect(find.text('Send myself the links'), findsNothing);
  });

  testWidgets('Send again reuses a folder path and ignores a double tap', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('odin_again_dir');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/one.txt').writeAsStringSync('x');

    await pumpHome(
      tester,
      items: [
        _over(sources: [dir.path]),
      ],
    );
    router.pushGate = Completer<void>();
    await tester.tap(find.text('Send again'));
    await tester.tap(find.text('Send again'));
    await tester.pump();
    expect(router.pushed, hasLength(1));
    final route = router.pushed.single as UploadRoute;
    expect(route.args!.uploadFiles.single.path, dir.path);

    // It works again even when that page never reports back.
    await tester.pump();
    await tester.tap(find.text('Send again'));
    await tester.pump();
    expect(router.pushed, hasLength(2));
    router.pushGate!.complete();
    await tester.pumpAndSettle();
  });

  testWidgets(
    'Send again keeps the picked files when its card is gone by then',
    (tester) async {
      await pumpHome(
        tester,
        items: [
          _over(sources: ['/gone/Old.zip']),
        ],
      );
      files.gate = Completer<FilePickResult>();
      await tester.tap(find.text('Send again'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pick the files'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Files'));
      await tester.pump();
      expect(files.picks, 1);

      await tester.pumpWidget(const SizedBox.shrink());
      files.gate!.complete(FilePickResult(files: [File('/picked/Late.zip')]));
      await tester.pumpAndSettle();
      final route = router.pushed.single as UploadRoute;
      expect(route.args!.uploadFiles.single.path, '/picked/Late.zip');
    },
  );

  testWidgets('ended link overflow menu fits a 320 px phone at 200% text', (
    tester,
  ) async {
    await pumpHome(
      tester,
      items: [_over()],
      textScale: 2,
      size: const Size(960, 1704),
    );
    await tester.tap(find.byTooltip('More for Old.zip'));
    await tester.pumpAndSettle();
    expect(find.text('Remove from list'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('deleting from an already-open LinkPage after expiry removes '
      'the ended link too', (tester) async {
    final repo = _Repo();
    final u = core.PendingUpload(
      id: 'S3QM3XPF',
      code: core.ShareCode('S3QM3XPF', '7XK2QF9MPR4TW8ZDH3NV'),
      ownerSecret: 'owner',
      expiresAt: DateTime.now().add(const Duration(milliseconds: 500)),
      createdAt: DateTime.now(),
      fileSummary: 'Stale.zip',
    );
    await pumpHome(tester, items: [u], repo: repo);
    await tester.tap(find.text('Stale.zip'));
    await tester.pumpAndSettle();

    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 600)),
    );
    await notifier.refreshPendingUploads();
    expect(notifier.pendingItems, isEmpty);
    expect(notifier.yourLinks.single.id, 'S3QM3XPF');

    await tester.tap(find.byTooltip('Delete this link'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete the link'));
    await tester.pump();
    repo.gate.complete(const core.Success(null));
    await tester.pumpAndSettle();
    expect(notifier.yourLinks, isEmpty);
    expect(storage.items, isEmpty);
  });

  testWidgets('desktop home section hides dead code on ended links and hides '
      'Send again while deleting', (tester) async {
    final repo = _Repo();
    final expiring = core.PendingUpload(
      id: 'W3QM3XPG',
      code: core.ShareCode('W3QM3XPG', '7XK2QF9MPR4TW8ZDH3NV'),
      ownerSecret: 'owner',
      expiresAt: DateTime.now().add(const Duration(milliseconds: 400)),
      createdAt: DateTime.now(),
      fileSummary: 'Desk.zip',
    );
    SharedPreferences.setMockInitialValues({});
    router = _Router();
    notifier = OdinNotifier(
      repositoryFactory: (_) => repo,
      appVersion: () => '2.4.0',
    );
    locator.registerSingleton<EnvironmentService>(
      EnvironmentService()..setEnvironmentForTesting(
        core.OdinEnvironment(
          apiUrl: 'https://odin.prismwalls.com/',
          apiVersion: 'v3',
          successfulStatusCode: 200,
        ),
      ),
    );
    storage = _Storage([expiring]);
    files = _Files();
    locator.registerSingleton<core.OdinStorage>(storage);
    locator.registerSingleton<FileService>(files);
    locator.registerSingleton<AppRouter>(router);
    locator.registerSingleton<OdinNotifier>(notifier);
    addTearDown(() {
      router.dispose();
      notifier.dispose();
    });

    await tester.pumpWidget(
      ChangeNotifierProvider<OdinNotifier>.value(
        value: notifier,
        child: MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(body: PendingUploadsHomeSection(color: OColor())),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(expiring.code!.typed), findsOneWidget);

    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 500)),
    );
    notifier.notifyListeners();
    await tester.pump();
    expect(find.text('Ended'), findsOneWidget);
    expect(find.text('Send again'), findsOneWidget);
    expect(find.text(expiring.code!.typed), findsNothing);

    final deleting = notifier.deletePendingUpload(expiring);
    await tester.pump();
    expect(find.text('Deleting…'), findsOneWidget);
    expect(find.text('Send again'), findsNothing);
    repo.gate.complete(const core.Success(null));
    await deleting;
    await tester.pumpAndSettle();
  });
}

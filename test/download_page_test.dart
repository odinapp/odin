import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/constants/theme.dart';
import 'package:odin/design/design.dart';
import 'package:odin/pages/download/view.dart';
import 'package:odin/pages/download/widgets/report_sheet.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/file_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/odin_storage_impl.dart';
import 'package:odin/services/photo_library.dart';
import 'package:odin/services/rating_prompt.dart';
import 'package:odin/utilities/networking.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _link = 'https://odin.prismwalls.com/d/K7QM3XPA#7XK2QF9MPR4TW8ZDH3NV';

class _Repo extends Fake implements core.OdinRepository {
  _Repo({this.reportResult, this.zipSize, this.lookupFailure});

  /// Finds a zip of this size instead of a photo.
  final int? zipSize;
  final core.OdinFailureReason? lookupFailure;
  final looked = <String>[];

  /// The download runs until this completes.
  Completer<void>? hold;

  final core.Result<void, core.OdinFailure>? reportResult;
  int reports = 0;
  int downloads = 0;
  int lookups = 0;

  /// The first lookup waits for this, then finds no connection.
  Completer<void>? offlineGate;

  /// If set, every fetchInfo waits for this before answering.
  Completer<void>? lookupGate;

  @override
  Future<core.Result<core.DownloadResult, core.OdinFailure>> download(
    core.ShareCode code,
    String saveDir, {
    core.OdinProgress? onProgress,
    CancelToken? cancelToken,
    bool autoExtract = true,
  }) async {
    downloads++;
    await hold?.future;
    return const core.Failure(core.OdinFailure(core.OdinFailureReason.unknown));
  }

  @override
  Future<core.Result<core.FileInfo, core.OdinFailure>> fetchInfo(
    core.ShareCode code, {
    CancelToken? cancelToken,
  }) async {
    lookups++;
    looked.add(code.typed);
    if (lookupGate case final gate?) {
      await gate.future;
    }
    if (lookupFailure case final reason?) {
      return core.Failure(core.OdinFailure(reason));
    }
    if (zipSize case final size?) {
      return core.Success(
        core.FileInfo(
          name: 'Trip',
          size: size,
          zipped: true,
          fileCount: 3,
          files: const [],
          ctSize: size,
          expiresAt: DateTime.now().add(const Duration(hours: 5)),
        ),
      );
    }
    if (offlineGate case final gate?) {
      offlineGate = null;
      await gate.future;
      return const core.Failure(
        core.OdinFailure(core.OdinFailureReason.unknown),
      );
    }
    return core.Success(
      core.FileInfo(
        name: 'photo.jpg',
        size: 2048,
        zipped: false,
        fileCount: 1,
        files: [core.FileEntry(path: 'photo.jpg', size: 2048)],
        ctSize: 2080,
        expiresAt: DateTime.now().add(const Duration(hours: 5, minutes: 30)),
      ),
    );
  }

  @override
  Future<core.Result<void, core.OdinFailure>> reportFile({
    required String id,
    required core.ReportReason reason,
    String? details,
    String? contact,
    String? link,
    CancelToken? cancelToken,
  }) async {
    reports++;
    return reportResult ?? const core.Success(null);
  }

  @override
  void close() {}
}

Future<OdinNotifier> _setup(_Repo repo, {int? freeSpace}) async {
  SharedPreferences.setMockInitialValues({});
  final env = EnvironmentService()
    ..setEnvironmentForTesting(
      core.OdinEnvironment(
        apiUrl: 'https://odin.prismwalls.com/',
        apiVersion: 'v3',
        successfulStatusCode: 200,
      ),
    );
  final notifier = OdinNotifier(
    repositoryFactory: (_) => repo,
    saveDirProvider: () async => Directory.systemTemp.path,
    appVersion: () => '2.1.0',
    freeSpace: (_) async => freeSpace,
    keepScreenOn: (_) async {},
  );
  locator.registerSingleton<EnvironmentService>(env);
  locator.registerSingleton<core.OdinStorage>(OdinStorageImpl());
  locator.registerSingleton<OdinNotifier>(notifier);
  locator.registerSingleton<AppRouter>(AppRouter());
  locator.registerSingleton<OColor>(OColor());
  locator.registerSingleton<OTheme>(OTheme());
  return notifier;
}

Widget _app(OdinNotifier n, Widget home) =>
    ChangeNotifierProvider<OdinNotifier>.value(
      value: n,
      child: MaterialApp(theme: ThemeData.dark(), home: home),
    );

/// Labels of everything a screen reader announces by itself.
List<String> _live(WidgetTester tester) => [
  for (final node
      in find.semantics
          .byPredicate((n) => n.getSemanticsData().flagsCollection.isLiveRegion)
          .evaluate())
    node.label,
];

class _FakeFileService extends Fake implements FileService {
  _FakeFileService({required this.gate});

  final Completer<FilePickResult> gate;
  int calls = 0;

  @override
  Future<FilePickResult> pickMultipleFiles() {
    calls++;
    return gate.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async => locator.reset());
  tearDown(() async => locator.reset());

  group('copy', () {
    const notFound = core.OdinFailure(core.OdinFailureReason.notFound);

    test('dead link and dead words read differently', () {
      expect(
        lookupFailureMessage(notFound, isLink: true),
        contains("doesn't work any more"),
      );
      final words = lookupFailureMessage(notFound);
      expect(words, contains('Read it back to the sender first'));
      expect(words, isNot(contains('link')));
    });

    test('disk full says how much space is needed', () {
      const full = core.OdinFailure(
        core.OdinFailureReason.unknown,
        message: 'No space left on device',
      );
      // Never less than it needs: "2.0 GB" for 2.02 GB would fail again.
      expect(
        downloadFailureMessage(full, neededBytes: (2 << 30) + (20 << 20)),
        contains('about 2.1 GB free'),
      );
      expect(
        downloadFailureMessage(full, neededBytes: (300 << 20) + 1),
        contains('about 301 MB free'),
      );
      final text = downloadFailureMessage(full, neededBytes: 2 << 30);
      expect(text, contains('about 2.0 GB free'));
      // The part that was downloaded makes room for other apps.
      expect(text, isNot(contains('progress is saved')));
    });

    test('button says Resume after a failure that keeps progress', () {
      expect(downloadButtonLabel(null), 'Download');
      expect(
        downloadButtonLabel(
          const core.OdinFailure(core.OdinFailureReason.cancelled),
        ),
        'Resume download',
      );
      expect(
        downloadButtonLabel(
          const core.OdinFailure(core.OdinFailureReason.unknown),
        ),
        'Resume download',
      );
      expect(downloadButtonLabel(notFound), 'Try again');
    });

    test('words helper counts words, then shows nothing', () {
      expect(
        receiveHelper('tiger taco squad', ApiStatus.init, null)?.text,
        '3 of 5 words',
      );
      expect(receiveHelper('', ApiStatus.init, null), isNull);
      expect(receiveHelper(_link, ApiStatus.init, null), isNull);
      expect(
        receiveHelper(
          'tiger taco squad bunch latch',
          ApiStatus.loading,
          null,
        )?.text,
        'Unlocking…',
      );
    });

    test('expiry, progress and saved-where text', () {
      final now = DateTime(2026, 12, 17, 9);
      expect(
        expiryText(now.add(const Duration(hours: 5, minutes: 10)), now),
        'expires in 5 h',
      );
      expect(
        downloadProgressText(180 << 20, 480 << 20),
        '180.0 MB of 480.0 MB',
      );
      expect(downloadProgressText(480, 480), 'Saving…');
    });
  });

  testWidgets('typing words shows the counter under the field', (tester) async {
    tester.view.physicalSize = const Size(1170, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final notifier = await _setup(_Repo());
    addTearDown(notifier.dispose);

    await tester.pumpWidget(_app(notifier, const DownloadPage()));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'tiger taco squad');
    await tester.pump();
    expect(find.text('3 of 5 words'), findsOneWidget);
    expect(find.text('tiger'), findsOneWidget); // Landed as a sticker.
    // Let the debounce timer finish.
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('a wrong fifth word is named, and a half-typed one is not', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1170, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final notifier = await _setup(_Repo());
    addTearDown(notifier.dispose);
    await tester.pumpWidget(_app(notifier, const DownloadPage()));
    await tester.pumpAndSettle();

    Future<void> type(String text) async {
      await tester.enterText(find.byType(TextField), text);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
    }

    // No code word starts like this, so there is no need to wait.
    await type('tiger taco squad bunch xylophone');
    expect(
      find.text('"xylophone" is not one of the code words.'),
      findsOneWidget,
    );

    // "la" can still become "latch"...
    await type('tiger taco squad bunch la');
    expect(find.textContaining('not one of the code words'), findsNothing);
    // ...until the user presses Done.
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.textContaining('"la"'), findsOneWidget);
  });

  testWidgets('the words field has a label and a value for screen readers, and '
      'the caret nobody can see stays at the end', (tester) async {
    tester.view.physicalSize = const Size(1170, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final notifier = await _setup(_Repo());
    addTearDown(notifier.dispose);
    await tester.pumpWidget(_app(notifier, const DownloadPage()));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'tiger taco');
    await tester.pump(const Duration(seconds: 1));
    expect(
      tester.getSemantics(
        find.bySemanticsLabel('Paste the link or type the 5 words'),
      ),
      isSemantics(isTextField: true, value: 'tiger taco'),
    );

    // Beside the words: typing on must still add the next one.
    await tester.tapAt(
      tester.getBottomLeft(find.byType(TextField)) + const Offset(6, -6),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.selection,
      const TextSelection.collapsed(offset: 10),
    );
  });

  testWidgets('the entry screen announces each change once', (tester) async {
    tester.view.physicalSize = const Size(1170, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final notifier = await _setup(_Repo());
    addTearDown(notifier.dispose);
    await tester.pumpWidget(_app(notifier, const DownloadPage()));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'tiger taco');
    await tester.pump(const Duration(seconds: 1));
    expect(_live(tester), ['2 of 5 words']);
  });

  testWidgets('why a download stopped is announced', (tester) async {
    tester.view.physicalSize = const Size(1170, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final notifier = await _setup(_Repo());
    addTearDown(notifier.dispose);
    await tester.pumpWidget(_app(notifier, const DownloadPage()));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), _link);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    notifier.downloadFailure = const core.OdinFailure(
      core.OdinFailureReason.diskFull,
    );
    notifier.notifyListeners();
    await tester.pumpAndSettle();
    expect(_live(tester), contains(contains('Not enough space')));
  });

  testWidgets('after a failed download the button reads Resume download', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1170, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final notifier = await _setup(_Repo());
    addTearDown(notifier.dispose);

    await tester.pumpWidget(_app(notifier, const DownloadPage()));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), _link);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(find.text('Download'), findsOneWidget);
    expect(find.textContaining('expires in 5 h'), findsOneWidget);

    notifier.downloadFailure = const core.OdinFailure(
      core.OdinFailureReason.unknown,
    );
    notifier.notifyListeners();
    await tester.pump();
    expect(find.text('Resume download'), findsOneWidget);
    expect(find.textContaining('progress is saved'), findsOneWidget);
    expect(find.text('Report'), findsOneWidget);
  });

  testWidgets('leaving a finished download counts toward the rating request, '
      'an unfinished one does not', (tester) async {
    tester.view.physicalSize = const Size(1170, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final notifier = await _setup(_Repo());
    addTearDown(notifier.dispose);
    final prefs = await SharedPreferences.getInstance();

    Future<void> receive({required bool finished}) async {
      await tester.pumpWidget(_app(notifier, const SizedBox()));
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      unawaited(
        navigator.push(
          MaterialPageRoute<void>(builder: (_) => const DownloadPage()),
        ),
      );
      await tester.pumpAndSettle();
      if (finished) {
        notifier.downloadResult = core.DownloadResult(
          path: '/tmp/photo.jpg',
          extracted: false,
          info: core.FileInfo(
            name: 'photo.jpg',
            size: 2048,
            zipped: false,
            fileCount: 1,
            files: [core.FileEntry(path: 'photo.jpg', size: 2048)],
            ctSize: 2080,
            expiresAt: DateTime.now().add(const Duration(hours: 5)),
          ),
        );
        notifier.notifyListeners();
        await tester.pumpAndSettle();
      }
      navigator.pop();
      await tester.pumpAndSettle();
    }

    await receive(finished: false);
    expect(prefs.getInt(RatingPrompt.sendsKey), isNull);
    await receive(finished: true);
    expect(prefs.getInt(RatingPrompt.sendsKey), 1);
  });

  testWidgets('a failed report keeps the sheet open with the error', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1170, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final repo = _Repo(
      reportResult: const core.Failure(
        core.OdinFailure(core.OdinFailureReason.unknown),
      ),
    );
    final notifier = await _setup(repo);
    addTearDown(notifier.dispose);
    await notifier.lookUp(_link);

    await tester.pumpWidget(
      _app(
        notifier,
        Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showReportSheet(context),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('Include the link'), findsOneWidget);
    expect(
      find.textContaining("Lets Odin open the file to check it"),
      findsOneWidget,
    );
    await tester.tap(find.text('Harassment'));
    await tester.pump();
    await tester.enterText(
      find.widgetWithText(TextField, 'Details (optional)'),
      'typed text',
    );
    await tester.tap(find.text('Send report'));
    await tester.pumpAndSettle();

    expect(repo.reports, 1);
    expect(find.text('what’s wrong?'), findsOneWidget);
    expect(find.textContaining('Could not send the report'), findsOneWidget);
    expect(find.text('typed text'), findsOneWidget);
    // Sending again is possible.
    expect(
      tester
          .widget<ElevatedButton>(
            find.widgetWithText(ElevatedButton, 'Send report'),
          )
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('a changed link cannot download the old one before the new '
      'lookup lands', (tester) async {
    tester.view.physicalSize = const Size(1170, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final repo = _Repo();
    final notifier = await _setup(repo);
    addTearDown(notifier.dispose);

    await tester.pumpWidget(_app(notifier, const DownloadPage()));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), _link);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();

    // Another share typed instead; the lookup waits on the debounce.
    await tester.tap(find.text('Use a different link'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(TextField),
      'https://odin.prismwalls.com/d/M8RN4YQB#8YM3RG0NQS5VX9AEJ4PW',
    );
    await tester.pump();
    expect(find.text('Download'), findsNothing);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(repo.downloads, 0);

    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Download'));
    await tester.pumpAndSettle();
    expect(repo.downloads, 1);
  });

  testWidgets('Start over also drops a lookup that was still waiting', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1170, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final gate = Completer<void>();
    final repo = _Repo()..offlineGate = gate;
    final notifier = await _setup(repo);
    addTearDown(notifier.dispose);
    await tester.pumpWidget(_app(notifier, const DownloadPage()));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), _link);
    await tester.pump(const Duration(milliseconds: 500));
    expect(repo.lookups, 1);

    // Changed while it runs; then the first lookup fails.
    await tester.enterText(
      find.byType(TextField),
      'https://odin.prismwalls.com/d/M8RN4YQB#8YM3RG0NQS5VX9AEJ4PW',
    );
    gate.complete();
    await tester.pump();
    await tester.pump();
    tester
        .widget<BigButton>(
          find.widgetWithText(BigButton, 'Use a different link'),
        )
        .onPressed!();
    await tester.pump(const Duration(seconds: 1));
    expect(repo.lookups, 1);
    expect(find.text('got a link?'), findsOneWidget);
    await tester.pumpAndSettle();
  });

  testWidgets('a screen reader can press Download', (tester) async {
    tester.view.physicalSize = const Size(1170, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final handle = tester.ensureSemantics();
    final notifier = await _setup(_Repo());
    addTearDown(notifier.dispose);

    await tester.pumpWidget(_app(notifier, const DownloadPage()));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), _link);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(
      tester.getSemantics(find.bySemanticsLabel('Download')),
      isSemantics(isButton: true, isEnabled: true, hasTapAction: true),
    );
    handle.dispose();
  });

  testWidgets('Download complete fits a phone in landscape', (tester) async {
    tester.view.physicalSize = const Size(667, 375);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final notifier = await _setup(_Repo());
    addTearDown(notifier.dispose);

    await tester.pumpWidget(_app(notifier, const DownloadPage()));
    await tester.pumpAndSettle();
    notifier.downloadResult = core.DownloadResult(
      path: '${Directory.systemTemp.path}/photo.jpg',
      extracted: false,
      info: core.FileInfo(
        name: 'photo.jpg',
        size: 2048,
        zipped: false,
        fileCount: 1,
        files: const [core.FileEntry(path: 'photo.jpg', size: 2048)],
        ctSize: 2080,
        expiresAt: DateTime.utc(2026, 12, 20),
      ),
    );
    notifier.notifyListeners();
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.text('Send something back'));
    expect(find.text('Send something back').hitTestable(), findsOneWidget);
  });

  group('phone', () {
    // Waiting in real time also lets the page's plugin calls through.
    setUp(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel(
              'dev.fluttercommunity.plus/connectivity_status',
            ),
            (_) async => null,
          ),
    );

    // Slow, and remembered: done here once, outside the tests' fake clock.
    setUpAll(() => core.ShareCode.wordsIdFor('tiger-taco-squad-bunch-latch'));

    Future<OdinNotifier> open(
      WidgetTester tester,
      _Repo repo, {
      int? freeSpace,
    }) async {
      tester.view.physicalSize = const Size(1170, 2532);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final notifier = await _setup(repo, freeSpace: freeSpace);
      addTearDown(notifier.dispose);
      await tester.pumpWidget(_app(notifier, const DownloadPage()));
      await tester.pumpAndSettle();
      return notifier;
    }

    TextEditingController field(WidgetTester tester) =>
        tester.widget<TextField>(find.byType(TextField)).controller!;

    /// The key step answers in real time, not the test's fake time.
    Future<void> lookUp(WidgetTester tester, OdinNotifier n) async {
      await tester.pump(const Duration(milliseconds: 500));
      for (var i = 0; i < 500 && n.miniApiStatus == ApiStatus.loading; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(n.miniApiStatus, isNot(ApiStatus.loading));
      await tester.pumpAndSettle();
    }

    /// Types like the keyboard does: over the selection.
    Future<void> key(WidgetTester tester, String text) async {
      final v = field(tester).value;
      final at = v.selection.start;
      tester.testTextInput.updateEditingValue(
        TextEditingValue(
          text: v.text.replaceRange(at, v.selection.end, text),
          selection: TextSelection.collapsed(offset: at + text.length),
        ),
      );
      await tester.pump();
    }

    testWidgets('words nobody uses are shown back, slips corrected', (
      tester,
    ) async {
      final n = await open(
        tester,
        _Repo(lookupFailure: core.OdinFailureReason.notFound),
      );
      await tester.enterText(
        find.byType(TextField),
        'tigerr taco squad bunch latch',
      );
      await lookUp(tester, n);
      expect(
        find.textContaining('“tiger taco squad bunch latch”'),
        findsOneWidget,
      );
      expect(find.text('Tap a word to change it.'), findsOneWidget);
    });

    testWidgets('a pasted list or message leaves only the 5 words', (
      tester,
    ) async {
      final repo = _Repo();
      for (final text in [
        '1 tiger 2 taco 3 squad 4 bunch 5 latch',
        'Hey, the code is Tiger taco squad bunch latch. Enjoy!',
      ]) {
        await locator.reset();
        final n = await open(tester, repo);
        await tester.enterText(find.byType(TextField), text);
        await tester.pump();
        expect(field(tester).text, 'tiger taco squad bunch latch');
        await lookUp(tester, n);
        expect(find.text('Download'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      }
      expect(repo.looked, List.filled(2, 'tiger taco squad bunch latch'));
    });

    testWidgets('a numbered list typed by hand is not called wrong halfway', (
      tester,
    ) async {
      await open(tester, _Repo());
      await tester.enterText(find.byType(TextField), '1 tiger 2 taco 3 squad');
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('3 of 5 words'), findsOneWidget);
      expect(find.textContaining('letter U'), findsNothing);
    });

    testWidgets('a tapped word can be changed without losing the rest', (
      tester,
    ) async {
      final repo = _Repo();
      final n = await open(tester, repo);
      await tester.enterText(
        find.byType(TextField),
        'tiger xylophone squad bunch latch',
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(find.textContaining('not one of the code words'), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('Change word 2, xylophone'));
      await tester.pumpAndSettle();
      await key(tester, 't');
      await key(tester, 'a');
      // Half a word is not an error, however long it takes.
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Type the new word'), findsOneWidget);
      expect(find.textContaining('did you mean'), findsNothing);
      expect(repo.lookups, 0);

      await key(tester, 'co');
      expect(field(tester).text, 'tiger taco squad bunch latch');
      await lookUp(tester, n);
      expect(repo.looked, ['tiger taco squad bunch latch']);
    });

    testWidgets('a word deleted while changing it keeps its place, and a space '
        'goes back to the end', (tester) async {
      await open(tester, _Repo());
      await tester.enterText(find.byType(TextField), 'tiger taco squad');
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Change word 2, taco'));
      await tester.pumpAndSettle();
      await key(tester, '');
      await tester.pumpAndSettle();
      expect(find.text('2'), findsOneWidget);
      expect(find.text('squad'), findsOneWidget);

      // Another word can be picked while one is empty.
      await tester.tap(find.bySemanticsLabel('Change word 3, squad'));
      await tester.pumpAndSettle();
      expect(field(tester).selection.textInside(field(tester).text), 'squad');

      await tester.tap(find.bySemanticsLabel('Change word 1, tiger'));
      await tester.pumpAndSettle();
      await key(tester, 'acid');
      await key(tester, ' ');
      expect(
        field(tester).selection,
        TextSelection.collapsed(offset: field(tester).text.length),
      );
      await key(tester, 'bunch');
      expect(field(tester).text, 'acid squad bunch');
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('a full phone asks for the room a zip really needs', (
      tester,
    ) async {
      final repo = _Repo(zipSize: 300 << 20);
      await open(tester, repo, freeSpace: 400 << 20);
      await tester.enterText(find.byType(TextField), _link);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Download'));
      await tester.pumpAndSettle();
      expect(repo.downloads, 0);
      expect(find.textContaining('about 600 MB free'), findsOneWidget);
    });

    testWidgets('a running download says to keep Odin open, on iPhone only', (
      tester,
    ) async {
      for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
        debugDefaultTargetPlatformOverride = platform;
        await locator.reset();
        final repo = _Repo()..hold = Completer<void>();
        await open(tester, repo);
        await tester.enterText(find.byType(TextField), _link);
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Download'));
        await tester.pump(const Duration(milliseconds: 500));
        expect(
          find.text('Keep Odin open until it’s done'),
          platform == TargetPlatform.iOS ? findsOneWidget : findsNothing,
        );
        repo.hold!.complete();
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox());
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('received photos can be saved to Photos', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      const channel = MethodChannel('com.odin.odin/photos');
      final calls = <Object?>[];
      int? answer;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        calls.add(call.arguments);
        return answer;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      final notifier = await open(tester, _Repo());
      final path = '${Directory.systemTemp.path}/photo.jpg';
      notifier.downloadResult = core.DownloadResult(
        path: path,
        extracted: false,
        info: core.FileInfo(
          name: 'photo.jpg',
          size: 2048,
          zipped: false,
          fileCount: 1,
          files: const [core.FileEntry(path: 'photo.jpg', size: 2048)],
          ctSize: 2080,
          expiresAt: DateTime.utc(2027),
        ),
      );
      notifier.notifyListeners();
      await tester.pumpAndSettle();

      await tester.tap(find.text('Save to Photos'));
      await tester.pumpAndSettle();
      expect(find.textContaining('isn’t allowed'), findsOneWidget);

      answer = 1;
      await tester.tap(find.text('Save to Photos'));
      await tester.pumpAndSettle();
      expect(find.text('Saved to Photos'), findsWidgets);
      expect(find.text('Save to Photos'), findsNothing);
      expect(calls, List.filled(2, [path]));
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets(
      'editing a word survives non-letter selection without throwing',
      (tester) async {
        await open(tester, _Repo());
        await tester.enterText(find.byType(TextField), 'tiger  taco squad');
        await tester.pumpAndSettle();
        await tester.tap(find.bySemanticsLabel('Change word 2, taco'));
        await tester.pumpAndSettle();
        await key(tester, '');
        await tester.pumpAndSettle();
        // Non-collapsed selection over the middle space (zero letter runs).
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: 'tiger   squad',
            selection: TextSelection(baseOffset: 6, extentOffset: 7),
          ),
        );
        await tester.pump();
        await tester.tap(find.bySemanticsLabel('Change word 3, squad'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(field(tester).selection.textInside(field(tester).text), 'squad');
      },
    );

    testWidgets('pasting a link while editing a word keeps the link intact', (
      tester,
    ) async {
      final repo = _Repo();
      await open(tester, repo);
      await tester.enterText(find.byType(TextField), 'tiger taco squad');
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Change word 2, taco'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), _link);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(find.text('Download'), findsOneWidget);
      expect(repo.lookups, 1);
    });

    testWidgets('tapping a word cancels a pending or in-flight lookup', (
      tester,
    ) async {
      final gate = Completer<void>();
      final repo = _Repo()..lookupGate = gate;
      final n = await open(tester, repo);

      // 1) Pending debounce: tapping a word cancels it.
      await tester.enterText(
        find.byType(TextField),
        'tiger taco squad bunch latch',
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.bySemanticsLabel('Change word 2, taco'));
      await tester.pump(const Duration(milliseconds: 500));
      expect(repo.lookups, 0);

      // 2) In-flight lookup: tapping a word cancels it so no stale result lands.
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      for (var i = 0; i < 500 && repo.lookups == 0; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(n.miniApiStatus, ApiStatus.loading);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.bySemanticsLabel('Change word 2, taco'));
      await tester.pump();
      gate.complete();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pumpAndSettle();
      expect(find.text('Download'), findsNothing);
      expect(n.miniApiStatus, ApiStatus.init);
    });

    testWidgets('fixing a word in a numbered list ends edit cleanly on space', (
      tester,
    ) async {
      final repo = _Repo(lookupFailure: core.OdinFailureReason.notFound);
      final n = await open(tester, repo);
      await tester.enterText(
        find.byType(TextField),
        '1 tiger 2 xylophone 3 squad 4 bunch 5 latch',
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();

      await tester.tap(find.bySemanticsLabel('Change word 2, xylophone'));
      await tester.pumpAndSettle();
      await key(tester, 'taco');
      expect(field(tester).text, 'tiger taco squad bunch latch');
      await key(tester, ' ');
      await lookUp(tester, n);
      expect(find.text('Type the new word'), findsNothing);
      expect(repo.looked, ['tiger taco squad bunch latch']);
    });

    testWidgets('clearing all text while editing leaves edit mode', (
      tester,
    ) async {
      await open(tester, _Repo());
      await tester.enterText(find.byType(TextField), 'tiger taco');
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Change word 2, taco'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '');
      await tester.pumpAndSettle();
      expect(find.text('Type the new word'), findsNothing);
    });

    testWidgets('disk-full fallback still asks for twice the zip size', (
      tester,
    ) async {
      final repo = _Repo(zipSize: 300 << 20);
      final n = await open(tester, repo);
      await tester.enterText(find.byType(TextField), _link);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      // Simulates disk-full without downloadSpaceNeeded populated.
      n.downloadFailure = const core.OdinFailure(
        core.OdinFailureReason.diskFull,
      );
      n.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.textContaining('about 600 MB free'), findsOneWidget);
    });

    testWidgets('word stickers have at least 48x48 touch targets', (
      tester,
    ) async {
      await open(tester, _Repo());
      await tester.enterText(find.byType(TextField), 'tiger taco');
      await tester.pumpAndSettle();
      final size = tester.getSize(
        find.bySemanticsLabel('Change word 1, tiger'),
      );
      expect(size.width, greaterThanOrEqualTo(48));
      expect(size.height, greaterThanOrEqualTo(48));
    });

    testWidgets('a long typed word fits small screen at 2x text scale', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 568) * 2;
      tester.view.devicePixelRatio = 2;
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      final n = await _setup(_Repo());
      addTearDown(n.dispose);
      await tester.pumpWidget(_app(n, const DownloadPage()));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byType(TextField),
        'supercalifragilisticexpialidocious',
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('Save to Photos handles partial save and unmounted widget', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        const channel = MethodChannel('com.odin.odin/photos');
        final pending = Completer<int?>();
        var callCount = 0;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            callCount++;
            if (callCount == 1) return 1;
            return pending.future;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          ),
        );
        final dir = Directory.systemTemp.createTempSync('odin_photos_test_');
        addTearDown(() => dir.deleteSync(recursive: true));
        File('${dir.path}/a.jpg').writeAsBytesSync([1]);
        File('${dir.path}/b.jpg').writeAsBytesSync([2]);

        final n = await open(tester, _Repo());
        n.downloadResult = core.DownloadResult(
          path: dir.path,
          extracted: true,
          info: core.FileInfo(
            name: 'Trip',
            size: 4096,
            zipped: true,
            fileCount: 2,
            files: const [
              core.FileEntry(path: 'a.jpg', size: 2048),
              core.FileEntry(path: 'b.jpg', size: 2048),
            ],
            ctSize: 4128,
            expiresAt: DateTime.utc(2027),
          ),
        );
        n.notifyListeners();
        await tester.pumpAndSettle();

        await tester.tap(find.text('Save to Photos'));
        await tester.pumpAndSettle();
        expect(
          find.text('Saved 1 of 2 to Photos. All of them are in Files.'),
          findsOneWidget,
        );

        // Start another save, then leave the page before it answers.
        await tester.tap(find.text('Save to Photos'));
        await tester.pump();
        await tester.pumpWidget(const SizedBox());
        pending.complete(2);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('Delivered stacks Open and Share at 2x text scale', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        tester.view.physicalSize = const Size(320, 568) * 2;
        tester.view.devicePixelRatio = 2;
        tester.platformDispatcher.textScaleFactorTestValue = 2.0;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearAllTestValues);
        final n = await _setup(_Repo());
        addTearDown(n.dispose);
        await tester.pumpWidget(_app(n, const DownloadPage()));
        await tester.pumpAndSettle();

        n.downloadResult = core.DownloadResult(
          path: '${Directory.systemTemp.path}/photo.jpg',
          extracted: false,
          info: core.FileInfo(
            name: 'photo.jpg',
            size: 2048,
            zipped: false,
            fileCount: 1,
            files: const [core.FileEntry(path: 'photo.jpg', size: 2048)],
            ctSize: 2080,
            expiresAt: DateTime.utc(2027),
          ),
        );
        n.notifyListeners();
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final openRect = tester.getRect(find.text('Open file'));
        final shareRect = tester.getRect(find.text('Share'));
        expect(openRect.bottom, lessThanOrEqualTo(shareRect.top));
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('Send something back ignores double tap, cancel, and leave', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        final gate = Completer<FilePickResult>();
        final files = _FakeFileService(gate: gate);
        final n = await open(tester, _Repo());
        locator.registerSingleton<FileService>(files);
        n.downloadResult = core.DownloadResult(
          path: '${Directory.systemTemp.path}/doc.pdf',
          extracted: false,
          info: core.FileInfo(
            name: 'doc.pdf',
            size: 2048,
            zipped: false,
            fileCount: 1,
            files: const [core.FileEntry(path: 'doc.pdf', size: 2048)],
            ctSize: 2080,
            expiresAt: DateTime.utc(2027),
          ),
        );
        n.notifyListeners();
        await tester.pumpAndSettle();

        await tester.tap(find.text('Send something back'));
        await tester.tap(find.text('Send something back'));
        await tester.pump();
        expect(files.calls, 1);

        // Cancel: stays on Delivered.
        gate.complete(const FilePickResult());
        await tester.pumpAndSettle();
        expect(find.text('delivered!'), findsOneWidget);

        // Leave page while picker is open: no crash when it answers.
        final gate2 = Completer<FilePickResult>();
        locator.unregister<FileService>();
        locator.registerSingleton<FileService>(_FakeFileService(gate: gate2));
        await tester.tap(find.text('Send something back'));
        await tester.pump();
        await tester.pumpWidget(const SizedBox());
        gate2.complete(FilePickResult(files: [File('/tmp/a.txt')]));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  testWidgets('iPad download progress exposes Keep Odin open to semantics', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final handle = tester.ensureSemantics();
    try {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final repo = _Repo()..hold = Completer<void>();
      final n = await _setup(repo);
      addTearDown(n.dispose);
      await tester.pumpWidget(_app(n, const DownloadPage()));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), _link);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Download'));
      await tester.pump(const Duration(milliseconds: 200));

      expect(
        find.bySemanticsLabel('Keep Odin open until this finishes.'),
        findsOneWidget,
      );
      repo.hold!.complete();
      await tester.pumpAndSettle();
    } finally {
      handle.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('Photos gets only what it can read, on iPhone only', () {
    const paths = [
      '/a/x.JPG',
      '/a/y.mov',
      '/a/z.pdf',
      '/a/._x.jpg',
      '/a/v.mkv',
    ];
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    expect(PhotoLibrary.supported(paths), ['/a/x.JPG', '/a/y.mov']);
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(PhotoLibrary.supported(paths), isEmpty);
    debugDefaultTargetPlatformOverride = null;
  });
}

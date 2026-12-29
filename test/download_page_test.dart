import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/constants/theme.dart';
import 'package:odin/design/design.dart';
import 'package:odin/pages/download/view.dart';
import 'package:odin/pages/download/widgets/report_sheet.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/odin_storage_impl.dart';
import 'package:odin/services/rating_prompt.dart';
import 'package:odin/utilities/networking.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _link = 'https://odin.prismwalls.com/d/K7QM3XPA#7XK2QF9MPR4TW8ZDH3NV';

class _Repo extends Fake implements core.OdinRepository {
  _Repo({this.reportResult});

  final core.Result<void, core.OdinFailure>? reportResult;
  int reports = 0;
  int downloads = 0;
  int lookups = 0;

  /// The first lookup waits for this, then finds no connection.
  Completer<void>? offlineGate;

  @override
  Future<core.Result<core.DownloadResult, core.OdinFailure>> download(
    core.ShareCode code,
    String saveDir, {
    core.OdinProgress? onProgress,
    CancelToken? cancelToken,
    bool autoExtract = true,
  }) async {
    downloads++;
    return const core.Failure(core.OdinFailure(core.OdinFailureReason.unknown));
  }

  @override
  Future<core.Result<core.FileInfo, core.OdinFailure>> fetchInfo(
    core.ShareCode code, {
    CancelToken? cancelToken,
  }) async {
    lookups++;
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

Future<OdinNotifier> _setup(_Repo repo) async {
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
      expect(words, contains('typo'));
      expect(words, isNot(contains('link')));
    });

    test('disk full says how much space is needed', () {
      const full = core.OdinFailure(
        core.OdinFailureReason.unknown,
        message: 'No space left on device',
      );
      final text = downloadFailureMessage(full, neededBytes: 2 << 30);
      expect(text, contains('about 2.0 GB free'));
      expect(text, contains('progress is saved'));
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

    // On the first word: typing on must still add the next one.
    await tester.tapAt(
      tester.getTopLeft(find.byType(TextField)) + const Offset(12, 14),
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

  testWidgets(
    'replacing a finished download page counts it once, and popping two pages '
    'does not double count',
    (tester) async {
      tester.view.physicalSize = const Size(1170, 2400);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final notifier = await _setup(_Repo());
      addTearDown(notifier.dispose);
      final prefs = await SharedPreferences.getInstance();

      core.DownloadResult makeResult(String name) => core.DownloadResult(
        path: '/tmp/$name',
        extracted: false,
        info: core.FileInfo(
          name: name,
          size: 2048,
          zipped: false,
          fileCount: 1,
          files: [core.FileEntry(path: name, size: 2048)],
          ctSize: 2080,
          expiresAt: DateTime.now().add(const Duration(hours: 5)),
        ),
      );

      // Replacing the route (as a deep link does) resets downloadResult on the
      // new page before the old page disposes, yet still counts the download.
      await tester.pumpWidget(_app(notifier, const SizedBox()));
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      unawaited(
        navigator.push(
          MaterialPageRoute<void>(builder: (_) => const DownloadPage()),
        ),
      );
      await tester.pumpAndSettle();
      notifier.downloadResult = makeResult('one.jpg');
      notifier.notifyListeners();
      await tester.pumpAndSettle();

      unawaited(
        navigator.pushReplacement(
          MaterialPageRoute<void>(builder: (_) => const DownloadPage()),
        ),
      );
      await tester.pumpAndSettle();
      expect(prefs.getInt(RatingPrompt.sendsKey), 1);

      // A second DownloadPage pushed on top and popped together with the first
      // via popUntil counts a finished download only once.
      unawaited(
        navigator.push(
          MaterialPageRoute<void>(builder: (_) => const DownloadPage()),
        ),
      );
      await tester.pumpAndSettle();
      notifier.downloadResult = makeResult('two.jpg');
      notifier.notifyListeners();
      await tester.pumpAndSettle();

      navigator.popUntil((route) => route.isFirst);
      await tester.pumpAndSettle();
      expect(prefs.getInt(RatingPrompt.sendsKey), 2);
    },
  );

  testWidgets('a deep link updating DownloadPage in place counts the finished '
      'download once', (tester) async {
    tester.view.physicalSize = const Size(1170, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final notifier = await _setup(_Repo());
    addTearDown(notifier.dispose);
    final prefs = await SharedPreferences.getInstance();
    final code = ValueNotifier<String>(_link);
    addTearDown(code.dispose);

    await tester.pumpWidget(
      _app(
        notifier,
        ValueListenableBuilder<String>(
          valueListenable: code,
          builder: (_, value, _) => DownloadPage(initialCode: value),
        ),
      ),
    );
    await tester.pumpAndSettle();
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

    // Reusing the same DownloadPage state with a new initialCode (deep link).
    code.value = 'https://odin.prismwalls.com/d/NEW';
    await tester.pumpAndSettle();
    expect(prefs.getInt(RatingPrompt.sendsKey), 1);

    // Leaving without completing the second download does not recount.
    await tester.pumpWidget(_app(notifier, const SizedBox()));
    await tester.pumpAndSettle();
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
    await tester.ensureVisible(find.text('Home'));
    expect(find.text('Home').hitTestable(), findsOneWidget);
  });
}

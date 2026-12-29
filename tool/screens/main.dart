// Walks the real Odin app through every phone screen and state, against a fake
// server and store, and saves a PNG of each. Run it with tool/screens/run.sh.
//
// It taps the real buttons, so a changed label stops the run: fix the text here.
// PNGs hold what Flutter draws: no status bar and no system keyboard.
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show OffsetLayer;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/constants/theme.dart';
import 'package:odin/main.dart' show MyApp, useBundledFonts;
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/file_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/received_files.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A folder on the Mac. Simulator apps can write there directly.
const _out = String.fromEnvironment('OUT');

const _mb = 1024 * 1024;
const _secret = '7XK2QF9MPR4TW8ZDH3NV';
const _words = 'tiger taco squad bunch latch';
const _link = 'https://odin.prismwalls.com/d/K7QM3XPA#$_secret';
const _lostConnection = core.OdinFailure(core.OdinFailureReason.unknown);

Object? _firstError;

void _recordError(Object error, StackTrace? stack) {
  _firstError ??= stack == null ? error : '$error\n$stack';
}

void _checkErrors(String where) {
  if (_firstError case final error?) {
    throw StateError('Unhandled error during $where: $error');
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final previousFlutterError = FlutterError.onError;
  FlutterError.onError = (details) {
    _recordError(details.exception, details.stack);
    previousFlutterError?.call(details);
  };
  final previousPlatformError = ui.PlatformDispatcher.instance.onError;
  ui.PlatformDispatcher.instance.onError = (error, stack) {
    _recordError(error, stack);
    return previousPlatformError?.call(error, stack) ?? false;
  };
  try {
    if (_out.isEmpty) {
      throw StateError(
        'Pass --dart-define=OUT=<dir> (or run tool/screens/run.sh).',
      );
    }
    useBundledFonts();
    // A tap that misses stops the run instead of saving the wrong screen.
    WidgetController.hitTestWarningShouldBeFatal = true;
    await _capture();
    _checkErrors('capture');
    // Atomic swap so a partial write never looks like a finished run.
    final tmp = File('$_out/index.html.tmp');
    await tmp.writeAsString(_html());
    await tmp.rename('$_out/index.html');
    // ignore: avoid_print
    print('Saved ${_shots.length} screens.');
    exit(0);
  } on Object catch (e, s) {
    // ignore: avoid_print
    print('SCREENS FAILED after "${_shots.lastOrNull}": $e\n$s');
    exit(1);
  }
}

// ── The walk ─────────────────────────────────────────────────────────────────

Future<void> _capture() async {
  final photo = await _photo('IMG_2041.jpg', 4 * _mb);
  final video = await _file('Goa beach.mov', 412 * _mb);
  final contract = await _file('Signed contract.pdf', 2 * _mb + 400000);
  final film = await _file('Wedding film.mov', 1700 * _mb);
  final three = [photo, video, contract];

  // Home
  await Clipboard.setData(const ClipboardData(text: _link));
  await _start(firstRun: true);
  await _shot('Home', 'First launch, link on the clipboard');
  await _tap('No thanks');
  await _shot('Home', 'Nothing sent yet');
  await _tap('Send files');
  await _shot('Home', 'Choose what to send');
  await _tap('Cancel');

  await _start(
    links: _links(),
    server: _Server(activities: _activities()),
  );
  await _shot('Home', 'With links');
  await _tapFinder(find.byIcon(Icons.more_horiz_rounded).first);
  await _shot('Home', 'Link menu');
  await _tap('Delete');
  await _shot('Home', 'Delete a link');
  await _tap('Keep it');
  await _tap('See all 5');
  await _shot('Home', 'All links');
  await _tapFinder(find.byTooltip('Share Goa beach.mov'));
  await _shot('Home', 'One link, opened');
  await _tapFinder(find.byTooltip('Close'));
  await _tap('Downloaded, link closed');
  await _shot('Home', 'One link, downloaded');

  // Send
  await _openUpload([contract]);
  await _shot('Send', 'Ready, one file');
  final withExtras = await _openUpload(three);
  await withExtras.checkMinVersion();
  await _settle();
  await _tap('Name and note');
  await _shot('Send', 'Name and note sheet');
  await _typeInField('Your name', 'Ada');
  await _typeInField('Note', 'See you on Friday.');
  await _tap('Done');
  await _tap('One download');
  await _shot('Send', 'Ready, name and one download');
  await _openUpload(three);
  await _shot('Send', 'Ready, several files');
  await _tap('7 days');
  await _shot('Send', 'Longer link opens the paywall');
  await _openUpload([film]);
  await _shot('Send', 'Over the free limit');
  await _tap('Send with Odin Pro');
  await _shot('Send', 'Over the limit paywall');

  await _openUpload(three, server: _Server(holdPrepare: true));
  await _tapStarting('Send ');
  await _shot('Send', 'Preparing');
  await _openUpload(three, server: _Server(holdUpload: true));
  await _tapStarting('Send ', wait: 1700);
  await _shot('Send', 'Uploading');
  await _tap('Cancel');
  await _shot('Send', 'Cancel the upload');
  await _tap('Keep sending');
  await _tapFinder(find.byTooltip('Back'));
  await _shot('Send', 'Left while uploading');

  await _openUpload(three);
  // Long enough for the confetti to clear the QR code.
  await _tapStarting('Send ', wait: 4500);
  await _shot('Send', 'Link is ready');
  await _tapFinder(find.byType(QrImageView));
  await _shot('Send', 'QR code');

  for (final (name, failure) in const [
    ('Lost connection', _lostConnection),
    ('Too big', core.OdinFailure(core.OdinFailureReason.tooLarge)),
    ('Daily limit', core.OdinFailure(core.OdinFailureReason.dailyLimit)),
    ('File is gone', core.OdinFailure(core.OdinFailureReason.sourceMissing)),
  ]) {
    await _openUpload(
      three,
      server: _Server(uploadFailure: failure, freeMaxBytes: 250 * _mb),
    );
    await _tapStarting('Send ', wait: 1700);
    await _shot('Send', name);
  }
  final old = await _openUpload(three);
  old.requireUpdate();
  await _settle();
  await _shot('Send', 'App too old to send');

  // Receive
  await _openReceive();
  await _shot('Receive', 'Empty');
  await _type('tiger taco squad');
  await _shot('Receive', 'Typing the words');
  await _type('tiger taco xylophone bunch latch');
  await _shot('Receive', 'A word is wrong');
  await _type('tiger taco squad bunch xylophone');
  await _shot('Receive', 'The last word is wrong');
  await _openReceive(server: _Server(holdLookUp: true));
  await _type(_words);
  await _shot('Receive', 'Unlocking');
  await _openReceive(
    server: _Server(
      lookUpFailure: const core.OdinFailure(core.OdinFailureReason.notFound),
    ),
  );
  await _type(_link);
  await _shot('Receive', 'Link expired');
  await _openReceive(
    server: _Server(
      lookUpFailure: const core.OdinFailure(core.OdinFailureReason.linkUsed),
    ),
  );
  await _type(_link);
  await _shot('Receive', 'Used-up link');
  await _openReceive(
    server: _Server(
      lookUpFailure: const core.OdinFailure(core.OdinFailureReason.notFound),
    ),
  );
  await _type(_words);
  await _settle(4000); // The slow key step.
  await _shot('Receive', 'No file for these words');
  await _tap('taco');
  await _shot('Receive', 'Changing a word');
  await _openReceive(server: _Server(lookUpFailure: _lostConnection));
  await _type(_link);
  await _shot('Receive', 'No connection');
  await _openReceive();
  await _type(_link);
  await _shot('Receive', 'Ready, pasted link');

  await _openReceive(
    link: _link,
    server: _Server(info: _Server._senderInfo),
  );
  await _shot('Receive', 'Ready, with name and note');

  await _openReceive(link: _link);
  await _shot('Receive', 'Ready, opened from a link');
  await _tap('Report');
  await _shot('Receive', 'Report a file');
  await _openReceive(link: _link, server: _Server(holdDownload: true));
  await _tap('Download', wait: 1700);
  await _shot('Receive', 'Downloading');
  await _tap('Cancel');
  await _shot('Receive', 'Stop the download');
  await _openReceive(
    link: _link,
    server: _Server(downloadFailure: _lostConnection),
  );
  await _tap('Download', wait: 1700);
  await _shot('Receive', 'Download stopped');
  await _openReceive(link: _link);
  await _tap('Download', wait: 2200);
  await _shot('Receive', 'Download complete');
  await _tap('Done');
  await _tap('Received files');
  await _shot('Receive', 'Received files');
  await ReceivedFiles.instance.clear();

  // Nearby. The other phone's side needs a second phone.
  await _openUpload(three);
  await _tap('Send to a nearby iPhone', wait: 1700);
  await _shot('Nearby', 'Waiting for the other iPhone');
  await _openReceive();
  await _tap('From a nearby iPhone', wait: 1700);
  await _shot('Nearby', 'Looking for a sender');

  // Pro
  await _start();
  await _tap('Get Pro');
  await _shot('Pro', 'Odin Pro, free plan');
  await _tap('See plans');
  await _shot('Pro', 'Paywall');
  await _tap('Monthly');
  await _shot('Pro', 'Paywall, monthly');
  await _tapContaining('Subscribe');
  await _shot('Pro', 'Purchase done');
  await _start(billing: _Store(offline: true));
  await _tap('Get Pro');
  await _tap('See plans');
  await _shot('Pro', 'Plans did not load');
  await _start(billing: _Store(paid: true), links: _links());
  await _shot('Pro', 'Home for a subscriber');
  await _tap('Pro');
  await _shot('Pro', 'Odin Pro, yearly plan');
}

// ── Steps ────────────────────────────────────────────────────────────────────

final _screen = LiveWidgetController(WidgetsBinding.instance);
final _shots = <(String group, String name, String file)>[];

OdinNotifier? _activeNotifier;

/// A fresh app with nothing left over from the scene before it.
Future<OdinNotifier> _start({
  _Server? server,
  _Store? billing,
  List<core.PendingUpload> links = const [],
  bool firstRun = false,
}) async {
  final previousNotifier = _activeNotifier;
  // In memory, so a real Odin on this simulator keeps its data.
  // ignore: invalid_use_of_visible_for_testing_member
  SharedPreferences.setMockInitialValues(firstRun ? {} : {'used': true});
  SharingPolicy.useServerFreeLimit(null);
  final store = billing ?? _Store();
  final notifier = OdinNotifier(
    repositoryFactory: (_) => server ?? _Server(),
    billing: store,
    appVersion: () => '99.0.0',
    keepScreenOn: (_) async {},
    saveDirProvider: () async => Directory.systemTemp.path,
    // Leaving the send page deletes copies in these: keep the sample files.
    cachedCopyRoots: const [],
    directCopyRoots: const [],
  );
  _activeNotifier = notifier;
  locator
    ..allowReassignment = true
    ..registerSingleton<AppRouter>(AppRouter())
    ..registerSingleton<EnvironmentService>(
      // ignore: invalid_use_of_visible_for_testing_member
      EnvironmentService()..setEnvironmentForTesting(
        core.OdinEnvironment(
          apiUrl: 'https://odin.prismwalls.com/',
          apiVersion: 'v3',
          successfulStatusCode: 200,
        ),
      ),
    )
    ..registerSingleton<FileService>(FileService())
    ..registerSingleton<core.OdinStorage>(_Storage(links))
    ..registerSingleton<BillingService>(store)
    ..registerSingleton<OdinNotifier>(notifier)
    ..registerSingleton<OColor>(OColor())
    ..registerSingleton<OTheme>(OTheme());
  runApp(
    ChangeNotifierProvider<OdinNotifier>.value(
      key: UniqueKey(),
      value: notifier,
      child: const MyApp(),
    ),
  );
  WidgetsBinding.instance.scheduleFrame();
  await WidgetsBinding.instance.endOfFrame;
  previousNotifier?.dispose();
  await _settle(700);
  return notifier;
}

Future<OdinNotifier> _openUpload(List<File> files, {_Server? server}) async {
  final notifier = await _start(server: server);
  unawaited(locator<AppRouter>().push(UploadRoute(uploadFiles: files)));
  await _settle(700);
  return notifier;
}

Future<void> _openReceive({String? link, _Server? server}) async {
  await _start(server: server);
  unawaited(locator<AppRouter>().push(DownloadRoute(initialCode: link)));
  await _settle(900);
}

/// Waits a fixed time: spinners and progress bars never settle.
Future<void> _settle([int ms = 500]) async {
  await Future<void>.delayed(Duration(milliseconds: ms));
  WidgetsBinding.instance.scheduleFrame();
  await WidgetsBinding.instance.endOfFrame;
}

Future<void> _tap(String text, {int wait = 700}) =>
    _tapFinder(find.text(text).hitTestable().first, wait: wait);

Future<void> _tapStarting(String text, {int wait = 700}) => _tapFinder(
  find.textContaining(RegExp('^$text')).hitTestable().first,
  wait: wait,
);

Future<void> _tapContaining(String text) =>
    _tapFinder(find.textContaining(text).hitTestable().first);

/// The default wait outlasts the 500 ms iOS page transition.
Future<void> _tapFinder(Finder finder, {int wait = 700}) async {
  await _screen.tap(finder);
  await _settle(wait);
}

Future<void> _type(String text) async {
  _screen
      .state<EditableTextState>(find.byType(EditableText))
      .userUpdateTextEditingValue(
        TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        ),
        SelectionChangedCause.keyboard,
      );
  await _settle(1000);
}

Future<void> _typeInField(String label, String text) async {
  final field = find.descendant(
    of: find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.labelText == label,
    ),
    matching: find.byType(EditableText),
  );
  _screen
      .state<EditableTextState>(field)
      .userUpdateTextEditingValue(
        TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        ),
        SelectionChangedCause.keyboard,
      );
  await _settle(200);
}

Future<void> _shot(String group, String name) async {
  _checkErrors('"$group, $name"');
  if (find.byType(ErrorWidget).evaluate().isNotEmpty) {
    throw StateError('"$group, $name" did not build: see the error above.');
  }
  final view = WidgetsBinding.instance.renderViews.single;
  // The layer tree is only readable in a debug build.
  final image = await (view.debugLayer! as OffsetLayer).toImage(
    view.paintBounds,
  );
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  if (png == null) {
    throw StateError('"$group, $name" produced no PNG bytes.');
  }
  final number = '${_shots.length + 1}'.padLeft(2, '0');
  final slug = '$group $name'.toLowerCase().replaceAll(RegExp('[^a-z]+'), '-');
  final file = '$number-$slug.png';
  await File('$_out/$file').writeAsBytes(png.buffer.asUint8List());
  _shots.add((group, name, file));
}

String _html() {
  final body = StringBuffer();
  for (final group in {for (final s in _shots) s.$1}) {
    body.write('<h2>$group</h2><section>');
    for (final (g, name, file) in _shots) {
      if (g != group) continue;
      body.write(
        '<figure><a href="$file"><img src="$file" alt="$name" loading="lazy">'
        '</a><figcaption>$name</figcaption></figure>',
      );
    }
    body.write('</section>');
  }
  return '''
<!doctype html><meta charset="utf-8"><title>Odin screens</title>
<meta name="viewport" content="width=device-width">
<style>
body{margin:32px;background:#111;color:#eee;font:14px system-ui}
section{display:grid;grid-template-columns:repeat(auto-fill,minmax(220px,1fr));gap:24px}
figure{margin:0}img{width:100%;border-radius:20px;outline:1px solid #333}
figcaption{padding:8px 0;color:#aaa}
</style><h1>Odin screens</h1>$body''';
}

// ── Sample files and links ───────────────────────────────────────────────────

Future<File> _file(String name, int bytes) async {
  final file = File('${Directory.systemTemp.path}/$name');
  final raf = await file.open(mode: FileMode.write);
  await raf.truncate(bytes); // Sparse: takes no room on disk.
  await raf.close();
  return file;
}

Future<File> _photo(String name, int bytes) async {
  final recorder = ui.PictureRecorder();
  const box = Rect.fromLTWH(0, 0, 400, 400);
  Canvas(recorder).drawRect(
    box,
    Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0xFFFFB56B), Color(0xFFE8577E), Color(0xFF27456B)],
      ).createShader(box),
  );
  final image = await recorder.endRecording().toImage(400, 400);
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  final file = await _file(name, bytes); // Decoders ignore the zeros after it.
  final raf = await file.open(mode: FileMode.append);
  await raf.setPosition(0);
  await raf.writeFrom(png!.buffer.asUint8List());
  await raf.close();
  return file;
}

/// The encrypted size of the three sample files.
final _jobSize = core.ctLen(418 * _mb + 400000);

core.UploadJob _job({String? id, int parts = 0, int expiryDays = 1}) =>
    core.UploadJob(
      id: id,
      sourcePath: '',
      isTempZip: false,
      sourceSize: 418 * _mb + 400000,
      sourceMtimeMs: 0,
      secret: _words.replaceAll(' ', '-'),
      salt: List.filled(16, 1),
      expiryDays: expiryDays,
      ctSize: _jobSize,
      partCount: core.partCountFor(_jobSize),
      manifest: const {},
      fileSummary: '3 files',
      etags: {for (var i = 1; i <= parts; i++) i: 'etag'},
    );

Map<String, core.LinkActivity> _activities() => const {
  'A123456789ABCDEF': core.LinkActivity.opened,
  'C123456789ABCDEF': core.LinkActivity.downloaded,
  'D123456789ABCDEF': core.LinkActivity.notOpened,
};

List<core.PendingUpload> _links() {
  final now = DateTime.now();
  core.PendingUpload link(
    String id,
    String name,
    Duration left, {
    String words = _words,
    core.UploadJob? job,
    bool once = false,
    core.LinkActivity? activity,
  }) => core.PendingUpload(
    id: id,
    code: job == null ? core.ShareCode.restore(id, words) : null,
    ownerSecret: 'owner',
    expiresAt: now.add(left),
    createdAt: now,
    fileSummary: name,
    size: job == null ? 412 * _mb : null,
    job: job,
    once: once,
    activity: activity,
  );
  return [
    link(
      'A123456789ABCDEF',
      'Goa beach.mov',
      const Duration(hours: 23, minutes: 30),
      activity: core.LinkActivity.opened,
    ),
    link(
      'B123456789ABCDEF',
      '3 files',
      const Duration(hours: 20),
      job: _job(id: 'B123456789ABCDEF', parts: 19),
    ),
    link(
      'C123456789ABCDEF',
      'Signed contract.pdf',
      const Duration(hours: 5),
      words: 'bonus diner habit perch shun',
      once: true,
      activity: core.LinkActivity.downloaded,
    ),
    link(
      'D123456789ABCDEF',
      '12 files',
      const Duration(minutes: 42),
      words: 'carry ebay juicy pulp rogue',
      activity: core.LinkActivity.notOpened,
    ),
    link('E123456789ABCDEF', 'Birthday.jpg', const Duration(hours: -3)),
  ];
}

// ── Fakes ────────────────────────────────────────────────────────────────────

/// Stays pending until cancelled, so a screen stays where it is and cleans up
/// when the next scene disposes the previous notifier.
Future<void> _hold(CancelToken? cancelToken) =>
    cancelToken?.whenCancel.then<void>((_) {}) ?? Completer<void>().future;

const _cancelled = core.OdinFailure(core.OdinFailureReason.cancelled);

class _Server extends Fake implements core.OdinRepository {
  _Server({
    this.holdPrepare = false,
    this.holdUpload = false,
    this.holdLookUp = false,
    this.holdDownload = false,
    this.freeMaxBytes,
    this.uploadFailure,
    this.lookUpFailure,
    this.downloadFailure,
    this.activities = const {},
    this.info,
  });

  final bool holdPrepare, holdUpload, holdLookUp, holdDownload;

  /// The free limit the server reports. Null: the app's own.
  final int? freeMaxBytes;
  final core.OdinFailure? uploadFailure, lookUpFailure, downloadFailure;
  final Map<String, core.LinkActivity> activities;
  final core.FileInfo? info;

  static bool _isInitFailure(core.OdinFailureReason reason) => switch (reason) {
    core.OdinFailureReason.tooLarge ||
    core.OdinFailureReason.dailyLimit ||
    core.OdinFailureReason.updateRequired ||
    core.OdinFailureReason.billingUnavailable ||
    core.OdinFailureReason.invalidRequest ||
    core.OdinFailureReason.tooManyFiles ||
    core.OdinFailureReason.oneDownloadUnavailable => true,
    _ => false,
  };

  /// Up to 46%, slowly enough for the app to work out a speed.
  Future<void> _progress(
    core.OdinProgress? report,
    int total,
    CancelToken? cancelToken,
  ) async {
    for (var percent = 40; percent <= 46; percent += 2) {
      if (cancelToken?.isCancelled ?? false) return;
      report?.call(total * percent ~/ 100, total);
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  }

  @override
  Future<core.Result<core.UploadJob, core.OdinFailure>> prepareUpload(
    List<String> inputPaths, {
    CancelToken? cancelToken,
    int expiryDays = 1,
    Directory? tempDirectory,
  }) async {
    if (holdPrepare) {
      await _hold(cancelToken);
      return const core.Failure(_cancelled);
    }
    return core.Success(_job(expiryDays: expiryDays));
  }

  @override
  Future<core.Result<core.UploadResult, core.OdinFailure>> runUpload(
    core.UploadJob job, {
    core.OdinProgress? onProgress,
    CancelToken? cancelToken,
    FutureOr<void> Function(core.UploadJob job)? onJobUpdate,
    String? customerId,
  }) async {
    // The worker rejects these on init, before an upload id or bytes exist.
    if (uploadFailure case final failure? when _isInitFailure(failure.reason)) {
      return core.Failure(failure);
    }
    job
      ..id = 'E123456789ABCDEF'
      ..ownerSecret = 'owner'
      ..createdAt = DateTime.now();
    await onJobUpdate?.call(job);
    await _progress(onProgress, job.ctSize, cancelToken);
    if (holdUpload) {
      await _hold(cancelToken);
      return const core.Failure(_cancelled);
    }
    if (cancelToken?.isCancelled ?? false) {
      return const core.Failure(_cancelled);
    }
    if (uploadFailure case final failure?) return core.Failure(failure);
    return core.Success(
      core.UploadResult(
        code: core.ShareCode.restore(job.id!, _words),
        ownerSecret: job.ownerSecret!,
        expiresAt: DateTime.now().add(Duration(days: job.expiryDays)),
      ),
    );
  }

  static core.FileInfo get _info => core.FileInfo(
    name: 'Goa trip.zip',
    size: 414 * _mb,
    zipped: true,
    fileCount: 5,
    files: const [
      core.FileEntry(path: 'Goa beach.mov', size: 398 * _mb),
      core.FileEntry(path: 'IMG_2041.jpg', size: 4 * _mb),
      core.FileEntry(path: 'IMG_2042.jpg', size: 4 * _mb),
      core.FileEntry(path: 'IMG_2043.jpg', size: 4 * _mb),
      core.FileEntry(path: 'IMG_2044.jpg', size: 4 * _mb),
    ],
    ctSize: core.ctLen(414 * _mb),
    expiresAt: DateTime.now().add(const Duration(hours: 5, minutes: 30)),
  );

  static core.FileInfo get _senderInfo => core.FileInfo(
    name: 'Goa trip.zip',
    size: 414 * _mb,
    zipped: true,
    fileCount: 5,
    files: _info.files,
    ctSize: core.ctLen(414 * _mb),
    expiresAt: DateTime.now().add(const Duration(hours: 5, minutes: 30)),
    from: 'Ada',
    note: 'Here are the photos from Goa. Have a great weekend!',
    once: true,
  );

  @override
  Future<core.Result<core.FileInfo, core.OdinFailure>> fetchInfo(
    core.ShareCode code, {
    CancelToken? cancelToken,
  }) async {
    if (holdLookUp) {
      await _hold(cancelToken);
      return const core.Failure(_cancelled);
    }
    if (lookUpFailure case final failure?) return core.Failure(failure);
    return core.Success(info ?? _info);
  }

  @override
  Future<core.Result<core.DownloadResult, core.OdinFailure>> download(
    core.ShareCode code,
    String saveDir, {
    core.OdinProgress? onProgress,
    CancelToken? cancelToken,
    bool autoExtract = true,
  }) async {
    await _progress(onProgress, _info.ctSize, cancelToken);
    if (holdDownload) {
      await _hold(cancelToken);
      return const core.Failure(_cancelled);
    }
    if (cancelToken?.isCancelled ?? false) {
      return const core.Failure(_cancelled);
    }
    if (downloadFailure case final failure?) return core.Failure(failure);
    return core.Success(
      core.DownloadResult(
        path: '$saveDir/Goa trip',
        extracted: true,
        info: _info,
      ),
    );
  }

  @override
  Future<core.Result<core.RemoteConfig, core.OdinFailure>> getConfig({
    Duration timeout = const Duration(seconds: 5),
    CancelToken? cancelToken,
  }) async => core.Success(
    core.RemoteConfig(freeMaxBytes: freeMaxBytes, oneDownload: true),
  );

  @override
  Future<core.Result<core.LinkActivity?, core.OdinFailure>> linkActivity(
    String id,
    String ownerSecret, {
    CancelToken? cancelToken,
  }) async => core.Success(activities[id]);

  @override
  Future<core.Result<void, core.OdinFailure>> abortUpload(
    core.UploadJob job, {
    CancelToken? cancelToken,
  }) async => const core.Success(null);

  @override
  void close() {}
}

class _Storage implements core.OdinStorage {
  _Storage(this._items);

  final List<core.PendingUpload> _items;

  @override
  Future<void> init() async {}

  @override
  Future<List<core.PendingUpload>> loadPendingUploads() async => _items;

  @override
  Future<void> savePendingUploads(List<core.PendingUpload> list) async {}
}

class _Store extends BillingService {
  _Store({bool paid = false, this.offline = false}) {
    if (paid) _own('odin_pro_yearly');
  }

  final bool offline;
  String? _productId;

  void _own(String? productId) {
    _productId = productId;
    tier = SharingPolicy.month;
  }

  @override
  bool get isAvailable => true;

  @override
  String? get appUserId => null;

  @override
  String? get activeProductId => _productId;

  @override
  String? get managementUrl =>
      tier.isPaid ? 'https://apps.apple.com/account/subscriptions' : null;

  @override
  Future<void> configure() async {}

  @override
  Future<List<ProPlan>> offerings() async => offline
      ? const []
      : const [
          ProPlan(
            tier: SharingPolicy.month,
            isYearly: true,
            priceString: r'$29.99',
            price: 29.99,
            perMonthString: r'$2.50',
            trialDays: 7,
            productId: 'odin_pro_yearly',
          ),
          ProPlan(
            tier: SharingPolicy.month,
            priceString: r'$4.99',
            price: 4.99,
            productId: 'odin_pro_monthly',
          ),
        ];

  @override
  Future<BillingResult> purchase(ProPlan plan) async {
    _own(plan.productId); // The real one also has Pro on before it returns.
    return BillingResult.done;
  }

  @override
  Future<BillingResult> restore() async => BillingResult.done;
}

import 'dart:async';
import 'dart:io';

import 'package:auto_route/auto_route.dart'
    show OnNavigationFailure, PageRouteInfo;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show
        MethodCall,
        MethodChannel,
        MissingPluginException,
        PlatformException,
        StandardMethodCodec;
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:odin/constants/app.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/pages/home/home_page.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/cache_sweeper.dart';
import 'package:odin/services/file_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/share_intake.dart' show sharedUploadRoute;
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';

const _pickerChannel = MethodChannel('com.odin.odin/picker');

class _FakeFileService extends FileService {
  final calls = <String>[];
  int cancelCalls = 0;
  Future<FilePickResult> Function()? onPickMedia;
  Future<FilePickResult> Function()? onPickFiles;
  Future<FilePickResult> Function()? onPickDirectory;
  Future<FilePickResult> Function()? onTakePhoto;
  Future<FilePickResult> Function()? onTakeVideo;

  @override
  Future<FilePickResult> pickMedia() {
    calls.add('media');
    final handler = onPickMedia;
    if (handler != null) return handler();
    return Future.value(FilePickResult(files: [File('/tmp/photo.jpg')]));
  }

  @override
  Future<FilePickResult> pickMultipleFiles() {
    calls.add('files');
    final handler = onPickFiles;
    if (handler != null) return handler();
    return Future.value(FilePickResult(files: [File('/tmp/a.bin')]));
  }

  @override
  Future<FilePickResult> pickDirectory() {
    calls.add('folder');
    final handler = onPickDirectory;
    if (handler != null) return handler();
    return Future.value(FilePickResult(files: [File('/tmp/folder')]));
  }

  @override
  Future<FilePickResult> takePhoto() {
    calls.add('camera');
    final handler = onTakePhoto;
    if (handler != null) return handler();
    return Future.value(FilePickResult(files: [File('/tmp/camera.jpg')]));
  }

  @override
  Future<FilePickResult> takeVideo() {
    calls.add('video');
    final handler = onTakeVideo;
    if (handler != null) return handler();
    return Future.value(FilePickResult(files: [File('/tmp/video.mov')]));
  }

  @override
  void cancelPick() {
    cancelCalls++;
  }
}

class _RecordingOdinNotifier extends OdinNotifier {
  final discarded = <String>[];

  @override
  Future<void> discardSharedCopies(List<File> files) async {
    discarded.addAll(files.map((f) => f.path));
  }
}

class _RecordingAppRouter extends AppRouter {
  final pushed = <PageRouteInfo>[];

  @override
  Future<T?> push<T extends Object?>(
    PageRouteInfo route, {
    OnNavigationFailure? onFailure,
  }) async {
    pushed.add(route);
    return null;
  }
}

class _EmptyOdinStorage implements core.OdinStorage {
  @override
  Future<void> init() async {}

  @override
  Future<List<core.PendingUpload>> loadPendingUploads() async => const [];

  @override
  Future<void> savePendingUploads(List<core.PendingUpload> list) async {}
}

class _FakeImagePicker extends ImagePicker {
  bool? lastMediaRequestFullMetadata;
  ImageSource? lastImageSource;
  bool? lastImageRequestFullMetadata;
  ImageSource? lastVideoSource;
  Duration? lastVideoMaxDuration;
  Future<List<XFile>> Function()? onPickMultipleMedia;
  Future<XFile?> Function()? onPickImage;
  Future<XFile?> Function()? onPickVideo;

  @override
  Future<List<XFile>> pickMultipleMedia({
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    int? limit,
    bool requestFullMetadata = true,
  }) async {
    lastMediaRequestFullMetadata = requestFullMetadata;
    final handler = onPickMultipleMedia;
    if (handler != null) return handler();
    return const <XFile>[];
  }

  @override
  Future<XFile?> pickImage({
    required ImageSource source,
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    CameraDevice preferredCameraDevice = CameraDevice.rear,
    bool requestFullMetadata = true,
  }) async {
    lastImageSource = source;
    lastImageRequestFullMetadata = requestFullMetadata;
    final handler = onPickImage;
    if (handler != null) return handler();
    return null;
  }

  @override
  Future<XFile?> pickVideo({
    required ImageSource source,
    CameraDevice preferredCameraDevice = CameraDevice.rear,
    Duration? maxDuration,
  }) async {
    lastVideoSource = source;
    lastVideoMaxDuration = maxDuration;
    final handler = onPickVideo;
    if (handler != null) return handler();
    return null;
  }
}

class _FakeFilePicker extends FilePicker {
  FileType? lastType;
  bool? lastAllowMultiple;
  Future<FilePickerResult?> Function()? onPickFiles;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    dynamic Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    lastType = type;
    lastAllowMultiple = allowMultiple;
    final handler = onPickFiles;
    if (handler != null) return handler();
    return null;
  }
}

void main() {
  group('pickFilesToSend', () {
    late _FakeFileService fake;
    late _RecordingOdinNotifier notifier;

    setUp(() {
      fake = _FakeFileService();
      notifier = _RecordingOdinNotifier();
      locator.registerSingleton<FileService>(fake);
      locator.registerSingleton<OdinNotifier>(notifier);
      addTearDown(notifier.dispose);
    });
    tearDown(() => locator.reset());

    Future<Future<FilePickResult?> Function({bool? isWeb})> harness(
      WidgetTester tester, {
      Size? size,
      double textScale = 1.0,
    }) async {
      if (size != null) {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
      }
      if (textScale != 1.0) {
        tester.platformDispatcher.textScaleFactorTestValue = textScale;
        addTearDown(tester.platformDispatcher.clearAllTestValues);
      }
      late BuildContext ctx;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) {
              ctx = c;
              return const SizedBox();
            },
          ),
        ),
      );
      return ({bool? isWeb}) => pickFilesToSend(ctx, isWeb: isWeb);
    }

    testWidgets('iOS offers all five sources and cancel', (tester) async {
      final open = await harness(tester);

      for (final (label, call) in [
        ('Photos and videos', 'media'),
        ('Files', 'files'),
        ('Folder', 'folder'),
        ('Take a photo', 'camera'),
        ('Record a video', 'video'),
      ]) {
        final result = open();
        await tester.pumpAndSettle();
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
        expect((await result)?.files, isNotEmpty);
        expect(fake.calls.last, call);
      }

      final cancelled = open();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(await cancelled, isNull);
      expect(fake.calls, ['media', 'files', 'folder', 'camera', 'video']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('shows getting page with copy and progress while pick runs', (
      tester,
    ) async {
      final open = await harness(tester);
      final pending = Completer<FilePickResult>();
      addTearDown(() {
        if (!pending.isCompleted) pending.complete(const FilePickResult());
      });
      fake.onPickDirectory = () => pending.future;

      final result = open();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Folder'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('getting your folder'), findsOneWidget);
      expect(
        find.text(
          'Big folders take a while, and files in the cloud download first.',
        ),
        findsOneWidget,
      );
      expect(find.text('Cancel'), findsOneWidget);
      final initialBar = tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator),
      );
      expect(initialBar.value, isNull);
      expect(initialBar.semanticsLabel, 'Getting your files');

      fake.progress.value = 0.43;
      await tester.pump();

      final bar = tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator),
      );
      expect(bar.value, closeTo(0.43, 0.001));
      expect(bar.semanticsValue, '43%');
      expect(find.text('43%'), findsOneWidget);

      pending.complete(FilePickResult(files: [File('/tmp/folder')]));
      await tester.pumpAndSettle();
      expect((await result)?.files?.single.path, '/tmp/folder');
      expect(find.text('getting your folder'), findsNothing);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('Cancel returns null, calls cancelPick, allows another source, '
        'blocks same still-running source, and discards late files', (
      tester,
    ) async {
      final open = await harness(tester);
      final pendingFolder = Completer<FilePickResult>();
      addTearDown(() {
        if (!pendingFolder.isCompleted) {
          pendingFolder.complete(const FilePickResult());
        }
      });
      fake.onPickDirectory = () => pendingFolder.future;

      final first = open();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Folder'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      expect(await first, isNull);
      expect(fake.cancelCalls, 1);

      // Picking another source works immediately.
      final other = open();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Files'));
      await tester.pumpAndSettle();
      expect((await other)?.files?.single.path, '/tmp/a.bin');
      expect(fake.calls, ['folder', 'files']);

      // Picking the same still-running source returns stillFinishingMessage
      // without calling the plugin a second time.
      final same = open();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Folder'));
      await tester.pumpAndSettle();
      expect((await same)?.errorMessage, stillFinishingMessage);
      expect(fake.calls, ['folder', 'files']);

      // Late files from the abandoned pick are discarded.
      pendingFolder.complete(FilePickResult(files: [File('/tmp/late_dir')]));
      await tester.pumpAndSettle();
      expect(notifier.discarded, ['/tmp/late_dir']);

      // After the abandoned pick finishes, that source works again.
      fake.onPickDirectory = null;
      final retry = open();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Folder'));
      await tester.pumpAndSettle();
      expect((await retry)?.files?.single.path, '/tmp/folder');
      expect(fake.calls, ['folder', 'files', 'folder']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('a page opened over the picker can pick for itself', (
      tester,
    ) async {
      final open = await harness(tester);
      final nav = tester.state<NavigatorState>(find.byType(Navigator));
      final pending = Completer<FilePickResult>();
      fake.onPickDirectory = () => pending.future;

      // Over "What are we sending?", then over the copying page.
      for (final copying in [false, true]) {
        final first = open();
        await tester.pumpAndSettle();
        if (copying) {
          await tester.tap(find.text('Folder'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
        }
        unawaited(
          nav.push<void>(MaterialPageRoute(builder: (_) => const Text('on'))),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        final second = open();
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('what are we sending?'), findsOneWidget);
        expect(await first, isNull);
        // The replaced pick is over; this one still guards against a double tap.
        expect(await open(), isNull);
        await tester.tap(find.text('Files'));
        await tester.pumpAndSettle();
        expect((await second)?.files?.single.path, '/tmp/a.bin');
        expect(find.text('on'), findsOneWidget);
        nav.pop();
        await tester.pumpAndSettle();
        expect(find.text('getting your folder'), findsNothing);
      }
      expect(fake.cancelCalls, 1);
      pending.complete(FilePickResult(files: [File('/tmp/late')]));
      await tester.pumpAndSettle();
      expect(notifier.discarded, ['/tmp/late']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('replacing the pages under a running pick cancels it', (
      tester,
    ) async {
      final pages = ValueNotifier<int>(0);
      addTearDown(pages.dispose);
      late BuildContext ctx;
      await tester.pumpWidget(
        MaterialApp(
          home: ValueListenableBuilder<int>(
            valueListenable: pages,
            builder: (_, page, _) => const SizedBox(),
          ),
          builder: (_, _) => ValueListenableBuilder<int>(
            valueListenable: pages,
            builder: (_, page, _) => Navigator(
              pages: [
                MaterialPage<void>(
                  key: ValueKey(page),
                  child: Builder(
                    builder: (c) {
                      ctx = c;
                      return Text('page $page');
                    },
                  ),
                ),
              ],
              onDidRemovePage: (_) {},
            ),
          ),
        ),
      );
      final pending = Completer<FilePickResult>();
      fake.onPickFiles = () => pending.future;
      final first = pickFilesToSend(ctx);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Files'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('getting your files'), findsOneWidget);

      pages.value = 1;
      await tester.pumpAndSettle();
      expect(await first, isNull);
      expect(fake.cancelCalls, 1);
      expect(find.text('page 1'), findsOneWidget);
      expect(find.text('getting your files'), findsNothing);
      pending.complete(FilePickResult(files: [File('/tmp/late')]));
      await tester.pumpAndSettle();
      expect(notifier.discarded, ['/tmp/late']);
      expect(find.text('page 1'), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('the copying page fits 320x568 at text x2', (tester) async {
      final open = await harness(
        tester,
        size: const Size(320, 568),
        textScale: 2,
      );
      final pending = Completer<FilePickResult>();
      fake.onPickDirectory = () => pending.future;
      final result = open();
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Folder'));
      await tester.tap(find.text('Folder'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      fake.progress.value = .43;
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.text('Cancel'));
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(await result, isNull);
      pending.complete(const FilePickResult());
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets(
      'Android back button cancels like Cancel and discards late files',
      (tester) async {
        final open = await harness(tester);
        final pending = Completer<FilePickResult>();
        addTearDown(() {
          if (!pending.isCompleted) pending.complete(const FilePickResult());
        });
        fake.onPickDirectory = () => pending.future;

        final first = open();
        await tester.pumpAndSettle();
        await tester.tap(find.text('Folder'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();

        expect(await first, isNull);
        expect(fake.cancelCalls, 1);
        expect(find.text('getting your folder'), findsNothing);

        pending.complete(FilePickResult(files: [File('/tmp/late_android')]));
        await tester.pumpAndSettle();
        expect(notifier.discarded, ['/tmp/late_android']);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets('picker fits 390x844 without scrolling', (tester) async {
      final open = await harness(tester, size: const Size(390, 844));

      final result = open();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final scrollable = tester.state<ScrollableState>(find.byType(Scrollable));
      expect(scrollable.position.maxScrollExtent, 0);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(await result, isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('picker does not overflow at 320x568 with text scale 2', (
      tester,
    ) async {
      final open = await harness(
        tester,
        size: const Size(320, 568),
        textScale: 2.0,
      );

      final result = open();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.ensureVisible(find.text('Cancel'));
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(await result, isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets(
      'iOS tap beside the options dismisses without calling FileService',
      (tester) async {
        final open = await harness(tester);

        final dismissed = open();
        await tester.pumpAndSettle();
        expect(find.text('what are we sending?'), findsOneWidget);

        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();

        expect(await dismissed, isNull);
        expect(find.text('what are we sending?'), findsNothing);
        expect(fake.calls, isEmpty);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets('iOS ignores a second call while the action sheet is open', (
      tester,
    ) async {
      final open = await harness(tester);

      final first = open();
      await tester.pumpAndSettle();
      expect(find.text('what are we sending?'), findsOneWidget);

      expect(await open(), isNull);
      await tester.pumpAndSettle();
      expect(find.text('what are we sending?'), findsOneWidget);
      expect(fake.calls, isEmpty);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(await first, isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets(
      'iOS ignores re-entrant calls while pick is pending and resets on error',
      (tester) async {
        final open = await harness(tester);
        final pending = Completer<FilePickResult>();
        addTearDown(() {
          if (!pending.isCompleted) pending.complete(const FilePickResult());
        });
        fake.onPickMedia = () => pending.future;

        final first = open();
        await tester.pumpAndSettle();
        await tester.tap(find.text('Photos and videos'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(fake.calls, ['media']);
        expect(find.text('getting it from photos'), findsOneWidget);

        expect(await open(), isNull);
        await tester.pump();
        expect(find.text('what are we sending?'), findsNothing);
        expect(fake.calls, ['media']);

        pending.complete(FilePickResult(files: [File('/tmp/one.jpg')]));
        await tester.pumpAndSettle();
        expect((await first)?.files?.single.path, '/tmp/one.jpg');

        fake.onPickMedia = () async => throw StateError('boom');
        final failing = open();
        await tester.pumpAndSettle();
        final failingResult = expectLater(failing, throwsStateError);
        await tester.tap(find.text('Photos and videos'));
        await tester.pump();
        await failingResult;
        await tester.pumpAndSettle();

        fake.onPickMedia = null;
        final afterError = open();
        await tester.pumpAndSettle();
        expect(find.text('what are we sending?'), findsOneWidget);
        await tester.tap(find.text('Photos and videos'));
        await tester.pumpAndSettle();
        expect((await afterError)?.files?.single.path, '/tmp/photo.jpg');
        expect(fake.calls, ['media', 'media', 'media']);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets(
      'iOS web bypasses the action sheet and calls pickMultipleFiles',
      (tester) async {
        final open = await harness(tester);

        final result = await open(isWeb: true);
        await tester.pumpAndSettle();

        expect(result?.files?.single.path, '/tmp/a.bin');
        expect(fake.calls, ['files']);
        expect(find.text('Photos and videos'), findsNothing);
        expect(find.text('what are we sending?'), findsNothing);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets('Android shows the same page as iOS', (tester) async {
      final open = await harness(tester);

      final result = open();
      await tester.pumpAndSettle();
      expect(find.text('what are we sending?'), findsOneWidget);
      await tester.tap(find.text('Files'));
      await tester.pumpAndSettle();
      expect((await result)?.files, isNotEmpty);
      expect(fake.calls, ['files']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  });

  group('HomePage iOS send layout and rotation', () {
    late _FakeFileService fake;
    late _RecordingAppRouter router;
    late OdinNotifier notifier;

    setUp(() {
      fake = _FakeFileService();
      router = _RecordingAppRouter();
      notifier = OdinNotifier();
      locator.registerSingleton<core.OdinStorage>(_EmptyOdinStorage());
      locator.registerSingleton<FileService>(fake);
      locator.registerSingleton<AppRouter>(router);
      locator.registerSingleton<OdinNotifier>(notifier);
      addTearDown(() {
        router.dispose();
        notifier.dispose();
      });
    });

    tearDown(() async {
      oApp.currentContext = null;
      await locator.reset();
    });

    Future<void> pumpHome(WidgetTester tester, Size size) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        ChangeNotifierProvider<OdinNotifier>.value(
          value: notifier,
          child: MaterialApp(theme: ThemeData.dark(), home: const HomePage()),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('rotation during pick still pushes UploadRoute', (
      tester,
    ) async {
      final pending = Completer<FilePickResult>();
      fake.onTakePhoto = () => pending.future;

      await pumpHome(tester, const Size(390, 844));
      expect(find.byType(MainContainer), findsNothing);

      await tester.tap(find.text('Send files'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Take a photo'));
      // The getting page runs an indeterminate bar while the camera is open,
      // so settle by hand.
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      tester.view.physicalSize = const Size(1024, 768);
      await tester.pump();
      expect(find.byType(MainContainer), findsOneWidget);

      pending.complete(
        FilePickResult(files: [File('/tmp/image_picker_1.jpg')]),
      );
      await tester.pumpAndSettle();

      expect(router.pushed, hasLength(1));
      final route = router.pushed.single as UploadRoute;
      expect(route.args!.uploadFiles.single.path, '/tmp/image_picker_1.jpg');
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('rotation during pick still displays error snackbar', (
      tester,
    ) async {
      final pending = Completer<FilePickResult>();
      fake.onTakePhoto = () => pending.future;

      await pumpHome(tester, const Size(390, 844));
      expect(find.byType(MainContainer), findsNothing);

      await tester.tap(find.text('Send files'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Take a photo'));
      // The getting page runs an indeterminate bar while the camera is open,
      // so settle by hand.
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      tester.view.physicalSize = const Size(1024, 768);
      await tester.pump();
      expect(find.byType(MainContainer), findsOneWidget);

      const error = 'Camera access is restricted on this device.';
      pending.complete(const FilePickResult(errorMessage: error));
      await tester.pumpAndSettle();

      expect(find.text(error), findsOneWidget);
      expect(router.pushed, isEmpty);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets(
      'iPad landscape PrimaryButton opens action sheet and pushes UploadRoute',
      (tester) async {
        await pumpHome(tester, const Size(1024, 768));
        expect(find.byType(MainContainer), findsOneWidget);
        expect(find.byType(PrimaryButton), findsOneWidget);

        await tester.tap(find.text('Send files'));
        await tester.pumpAndSettle();
        expect(find.text('what are we sending?'), findsOneWidget);

        await tester.tap(find.text('Photos and videos'));
        await tester.pumpAndSettle();

        expect(fake.calls, ['media']);
        expect(router.pushed, hasLength(1));
        final route = router.pushed.single as UploadRoute;
        expect(route.args!.uploadFiles.single.path, '/tmp/photo.jpg');
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  });

  group('a share opens the upload page while files are copied', () {
    testWidgets('the copied files join its list, not a second page', (
      tester,
    ) async {
      final fake = _FakeFileService();
      final pending = Completer<FilePickResult>();
      fake.onPickDirectory = () => pending.future;
      final router = AppRouter();
      final notifier = _RecordingOdinNotifier();
      locator
        ..registerSingleton<core.OdinStorage>(_EmptyOdinStorage())
        ..registerSingleton<FileService>(fake)
        ..registerSingleton<AppRouter>(router)
        ..registerSingleton<OdinNotifier>(notifier);
      addTearDown(() async {
        oApp.currentContext = null;
        router.dispose();
        notifier.dispose();
        await locator.reset();
      });
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ChangeNotifierProvider<OdinNotifier>.value(
          value: notifier,
          child: MaterialApp.router(
            theme: ThemeData.dark(),
            routerConfig: router.config(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send files'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Folder'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      unawaited(router.push(sharedUploadRoute([File('/tmp/shared.pdf')])));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      pending.complete(FilePickResult(files: [File('/tmp/Trip')]));
      await tester.pumpAndSettle();

      expect(router.stack.map((r) => r.name), [
        HomeRoute.name,
        UploadRoute.name,
      ]);
      expect(find.text('shared.pdf'), findsOneWidget);
      expect(find.text('Trip', skipOffstage: false), findsOneWidget);
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      expect(router.current.name, HomeRoute.name);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  });

  group('FileService', () {
    late _FakeImagePicker imagePicker;
    late _FakeFilePicker filePicker;
    late FileService service;
    FilePicker? previousFilePicker;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      imagePicker = _FakeImagePicker();
      filePicker = _FakeFilePicker();
      try {
        previousFilePicker = FilePicker.platform;
      } on Error {
        previousFilePicker = null;
      }
      FilePicker.platform = filePicker;
      service = FileService(imagePicker: imagePicker);
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_pickerChannel, null);
      debugDefaultTargetPlatformOverride = null;
      if (previousFilePicker != null) {
        FilePicker.platform = previousFilePicker!;
      }
    });

    Future<void> emitProgress(Object? value) =>
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(
              _pickerChannel.name,
              const StandardMethodCodec().encodeMethodCall(
                MethodCall('progress', value),
              ),
              (_) {},
            );

    test(
      'pickMedia requests minimal metadata, returns photo and video, and drops empty paths',
      () async {
        imagePicker.onPickMultipleMedia = () async => [
          XFile('/tmp/image_picker_1.jpg'),
          XFile(''),
          XFile('/tmp/image_picker_2.MOV'),
        ];

        final result = await service.pickMedia();

        expect(imagePicker.lastMediaRequestFullMetadata, isFalse);
        expect(result.errorMessage, isNull);
        expect(result.files?.map((f) => f.path).toList(), [
          '/tmp/image_picker_1.jpg',
          '/tmp/image_picker_2.MOV',
        ]);
      },
    );

    test('pickMedia returns empty result on cancel or multiple_request, '
        'and stillFinishingMessage on already_active', () async {
      for (final handler in <Future<List<XFile>> Function()>[
        () async => const <XFile>[],
        () async => throw PlatformException(code: 'multiple_request'),
      ]) {
        imagePicker.onPickMultipleMedia = handler;
        final result = await service.pickMedia();
        expect(result.files, isNull);
        expect(result.errorMessage, isNull);
      }

      imagePicker.onPickMultipleMedia = () async =>
          throw PlatformException(code: 'already_active');
      final active = await service.pickMedia();
      expect(active.files, isNull);
      expect(active.errorMessage, stillFinishingMessage);
    });

    test('pickMedia on iOS uses native channel and reports progress', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final calls = <MethodCall>[];
      final pending = Completer<List<String>?>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_pickerChannel, (call) {
            calls.add(call);
            if (call.method == 'photos') return pending.future;
            return null;
          });

      final future = service.pickMedia();
      await Future<void>.delayed(Duration.zero);
      expect(calls.single.method, 'photos');

      await emitProgress(0.43);
      expect(service.progress.value, closeTo(0.43, 0.001));

      pending.complete(['/tmp/a.jpg', '', '/tmp/b.mov']);
      final result = await future;
      expect(result.files?.map((f) => f.path).toList(), [
        '/tmp/a.jpg',
        '/tmp/b.mov',
      ]);
      expect(result.errorMessage, isNull);
      expect(service.progress.value, isNull);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_pickerChannel, (_) async => null);
      final cancelled = await service.pickMedia();
      expect(cancelled.files, isNull);
      expect(cancelled.errorMessage, isNull);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            _pickerChannel,
            (_) async => throw PlatformException(code: 'invalid_image'),
          );
      final failed = await service.pickMedia();
      expect(failed.files, isNull);
      expect(failed.errorMessage, contains('iCloud'));
    });

    test('pickDirectory on iOS and Android uses native channel', () async {
      for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
        debugDefaultTargetPlatformOverride = platform;
        MethodCall? captured;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_pickerChannel, (call) async {
              captured = call;
              return '/tmp/copied_folder';
            });

        final ok = await service.pickDirectory();
        expect(captured?.method, 'folder');
        expect(captured?.arguments, {
          'maxFiles': core.maxShareEntries,
          'maxBytes': SharingPolicy.month.maxBytes,
        });
        expect(ok.files?.single.path, '/tmp/copied_folder');
        expect(ok.errorMessage, isNull);

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_pickerChannel, (_) async => null);
        final cancelled = await service.pickDirectory();
        expect(cancelled.files, isNull);
        expect(cancelled.errorMessage, isNull);

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              _pickerChannel,
              (_) async => throw PlatformException(code: 'too_many'),
            );
        expect(
          (await service.pickDirectory()).errorMessage,
          core.tooManyFilesMessage,
        );

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              _pickerChannel,
              (_) async => throw PlatformException(code: 'too_large'),
            );
        expect(
          (await service.pickDirectory()).errorMessage,
          'Odin can’t send folders over ${SharingPolicy.month.maxLabel} yet.',
        );

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              _pickerChannel,
              (_) async => throw PlatformException(code: 'unreadable'),
            );
        expect(
          (await service.pickDirectory()).errorMessage,
          contains('Couldn’t open that folder.'),
        );

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              _pickerChannel,
              (_) async => throw PlatformException(code: 'already_active'),
            );
        expect(
          (await service.pickDirectory()).errorMessage,
          stillFinishingMessage,
        );
      }
    });

    test(
      'cancelPick invokes cancel and ignores MissingPluginException',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        final calls = <MethodCall>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_pickerChannel, (call) async {
              calls.add(call);
              throw MissingPluginException('missing');
            });

        service.cancelPick();
        await Future<void>.delayed(Duration.zero);
        expect(calls.single.method, 'cancel');
      },
    );

    test('pickMedia says so when nothing it returned is usable', () async {
      imagePicker.onPickMultipleMedia = () async => [XFile('')];
      final result = await service.pickMedia();
      expect(result.files, isNull);
      expect(result.errorMessage, contains('iCloud'));
    });

    test('pickMedia returns distinct error messages by failure kind', () async {
      Future<String> messageFor(Object error) async {
        imagePicker.onPickMultipleMedia = () async => throw error;
        final result = await service.pickMedia();
        expect(result.files, isNull);
        expect(result.errorMessage, isNotNull);
        return result.errorMessage!;
      }

      final denied = await messageFor(
        PlatformException(code: 'photo_access_denied'),
      );
      final restricted = await messageFor(
        PlatformException(code: 'photo_access_restricted'),
      );
      final invalidImage = await messageFor(
        PlatformException(code: 'invalid_image'),
      );
      final copyVideoError = await messageFor(
        PlatformException(code: 'flutter_image_picker_copy_video_error'),
      );
      final generic = await messageFor(Exception('unexpected'));

      expect(denied, contains('Settings'));
      expect(restricted, contains('restricted'));
      expect(restricted, isNot(contains('Settings')));
      expect(invalidImage, contains('iCloud'));
      expect(invalidImage, isNot(contains('Settings')));
      expect(copyVideoError, contains('iCloud'));
      expect(copyVideoError, isNot(contains('Settings')));
      expect(generic, isNotEmpty);
      expect(generic, isNot(contains('Settings')));
      expect({denied, restricted, invalidImage, generic}, hasLength(4));
      expect({denied, restricted, copyVideoError, generic}, hasLength(4));
    });

    test(
      'takePhoto requests camera source with minimal metadata and returns file',
      () async {
        imagePicker.onPickImage = () async =>
            XFile('/tmp/image_picker_cam.jpg');

        final result = await service.takePhoto();

        expect(imagePicker.lastImageSource, ImageSource.camera);
        expect(imagePicker.lastImageRequestFullMetadata, isFalse);
        expect(result.errorMessage, isNull);
        expect(result.files?.map((f) => f.path).toList(), [
          '/tmp/image_picker_cam.jpg',
        ]);
      },
    );

    test(
      'takePhoto returns empty result on cancel, empty path, or multiple_request, '
      'and stillFinishingMessage on already_active',
      () async {
        for (final handler in <Future<XFile?> Function()>[
          () async => null,
          () async => XFile(''),
          () async => throw PlatformException(code: 'multiple_request'),
        ]) {
          imagePicker.onPickImage = handler;
          final result = await service.takePhoto();
          expect(result.files, isNull);
          expect(result.errorMessage, isNull);
        }

        imagePicker.onPickImage = () async =>
            throw PlatformException(code: 'already_active');
        final active = await service.takePhoto();
        expect(active.files, isNull);
        expect(active.errorMessage, stillFinishingMessage);
      },
    );

    test(
      'takeVideo uses camera with 4-hour limit on iOS only and maps errors',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        imagePicker.onPickVideo = () async => XFile('/tmp/video.mov');
        final iosResult = await service.takeVideo();
        expect(imagePicker.lastVideoSource, ImageSource.camera);
        expect(imagePicker.lastVideoMaxDuration, const Duration(hours: 4));
        expect(iosResult.files?.single.path, '/tmp/video.mov');

        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        final androidResult = await service.takeVideo();
        expect(imagePicker.lastVideoSource, ImageSource.camera);
        expect(imagePicker.lastVideoMaxDuration, isNull);
        expect(androidResult.files?.single.path, '/tmp/video.mov');

        imagePicker.onPickVideo = () async => throw PlatformException(
          code: 'flutter_image_picker_copy_video_error',
        );
        expect(
          (await service.takeVideo()).errorMessage,
          'Could not save the video. Try again.',
        );

        imagePicker.onPickVideo = () async =>
            throw PlatformException(code: 'already_active');
        expect((await service.takeVideo()).errorMessage, stillFinishingMessage);
      },
    );

    test('takePhoto returns distinct error messages by failure kind', () async {
      Future<String> messageFor(Object error) async {
        imagePicker.onPickImage = () async => throw error;
        final result = await service.takePhoto();
        expect(result.files, isNull);
        expect(result.errorMessage, isNotNull);
        return result.errorMessage!;
      }

      final denied = await messageFor(
        PlatformException(code: 'camera_access_denied'),
      );
      final restricted = await messageFor(
        PlatformException(code: 'camera_access_restricted'),
      );
      final invalidImage = await messageFor(
        PlatformException(code: 'invalid_image'),
      );
      final generic = await messageFor(Exception('unexpected'));

      expect(denied, contains('Settings'));
      expect(restricted, contains('restricted'));
      expect(restricted, isNot(contains('Settings')));
      expect(invalidImage, contains('save'));
      expect(invalidImage, isNot(contains('Settings')));
      expect(generic, isNotEmpty);
      expect(generic, isNot(contains('Settings')));
      expect({denied, restricted, invalidImage, generic}, hasLength(4));
    });

    test(
      'pickMultipleFiles calls FilePicker with any type and allowMultiple',
      () async {
        filePicker.onPickFiles = () async => FilePickerResult([
          PlatformFile(name: 'doc.pdf', size: 12, path: '/tmp/doc.pdf'),
          PlatformFile(name: 'empty', size: 0, path: ''),
          PlatformFile(name: 'missing', size: 0),
        ]);

        final result = await service.pickMultipleFiles();

        expect(filePicker.lastType, FileType.any);
        expect(filePicker.lastAllowMultiple, isTrue);
        expect(result.errorMessage, isNull);
        expect(result.files?.map((f) => f.path).toList(), ['/tmp/doc.pdf']);
      },
    );

    test('pickMultipleFiles ignores multiple_request, reports already_active, '
        'and surfaces other PlatformExceptions', () async {
      filePicker.onPickFiles = () async =>
          throw PlatformException(code: 'multiple_request');
      final duplicate = await service.pickMultipleFiles();
      expect(duplicate.files, isNull);
      expect(duplicate.errorMessage, isNull);

      filePicker.onPickFiles = () async =>
          throw PlatformException(code: 'already_active');
      final active = await service.pickMultipleFiles();
      expect(active.files, isNull);
      expect(active.errorMessage, stillFinishingMessage);

      filePicker.onPickFiles = () async =>
          throw PlatformException(code: 'unknown_path');
      final failed = await service.pickMultipleFiles();
      expect(failed.files, isNull);
      expect(failed.errorMessage, isNotNull);
      expect(failed.errorMessage, isNotEmpty);
    });
  });

  test(
    'iOS cache roots match image_picker temp files without matching Documents or subdirs',
    () async {
      final roots = await defaultCopyRoots(
        isIOS: true,
        isWeb: false,
        isAndroid: false,
        temporaryDir: () async => '/private/var/mobile/Library/Caches',
        systemTempPath: () => '/private/var/mobile/tmp',
      );

      expect(
        isCachedCopy(
          '/private/var/mobile/tmp/image_picker_123.jpg',
          roots.recursive,
          directRoots: roots.direct,
        ),
        isTrue,
      );
      expect(
        isCachedCopy(
          '/private/var/mobile/tmp/image_picker_456IMG_0001.MOV',
          roots.recursive,
          directRoots: roots.direct,
        ),
        isTrue,
      );
      expect(
        isCachedCopy(
          '/private/var/mobile/Documents/picked_images/image_1.jpg',
          roots.recursive,
          directRoots: roots.direct,
        ),
        isFalse,
      );
      expect(
        isCachedCopy(
          '/private/var/mobile/tmp/sub/file.dat',
          roots.recursive,
          directRoots: roots.direct,
        ),
        isFalse,
      );
      expect(
        isCachedCopy(
          '/private/var/mobile/tmp/shared/box-uuid/0/IMG.jpg',
          roots.recursive,
          directRoots: roots.direct,
        ),
        isTrue,
      );
    },
  );
}

import 'dart:async';
import 'dart:io';

import 'package:auto_route/auto_route.dart'
    show OnNavigationFailure, PageRouteInfo;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:odin/constants/app.dart';
import 'package:odin/pages/home/home_page.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/cache_sweeper.dart';
import 'package:odin/services/file_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';

class _FakeFileService extends FileService {
  final calls = <String>[];
  Future<FilePickResult> Function()? onPickMedia;
  Future<FilePickResult> Function()? onTakePhoto;

  @override
  Future<FilePickResult> pickMedia() {
    calls.add('media');
    final handler = onPickMedia;
    if (handler != null) return handler();
    return Future.value(FilePickResult(files: [File('/tmp/photo.jpg')]));
  }

  @override
  Future<FilePickResult> takePhoto() {
    calls.add('camera');
    final handler = onTakePhoto;
    if (handler != null) return handler();
    return Future.value(FilePickResult(files: [File('/tmp/camera.jpg')]));
  }

  @override
  Future<FilePickResult> pickMultipleFiles() async {
    calls.add('files');
    return FilePickResult(files: [File('/tmp/a.bin')]);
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
  Future<List<XFile>> Function()? onPickMultipleMedia;
  Future<XFile?> Function()? onPickImage;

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

    setUp(() {
      fake = _FakeFileService();
      locator.registerSingleton<FileService>(fake);
    });
    tearDown(() => locator.reset());

    Future<Future<FilePickResult?> Function({bool? isWeb})> harness(
      WidgetTester tester,
    ) async {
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

    testWidgets('iOS offers photo library, camera, files and cancel', (
      tester,
    ) async {
      final open = await harness(tester);

      for (final (label, call) in [
        ('Photos and videos', 'media'),
        ('Take a photo', 'camera'),
        ('Files', 'files'),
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
      expect(fake.calls, ['media', 'camera', 'files']);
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
        fake.onPickMedia = () => pending.future;

        final first = open();
        await tester.pumpAndSettle();
        await tester.tap(find.text('Photos and videos'));
        await tester.pumpAndSettle();
        expect(fake.calls, ['media']);

        expect(await open(), isNull);
        await tester.pump();
        expect(find.text('what are we sending?'), findsNothing);
        expect(fake.calls, ['media']);

        pending.complete(FilePickResult(files: [File('/tmp/one.jpg')]));
        expect((await first)?.files?.single.path, '/tmp/one.jpg');

        fake.onPickMedia = () async => throw StateError('boom');
        final failing = open();
        await tester.pumpAndSettle();
        final failingResult = expectLater(failing, throwsStateError);
        await tester.tap(find.text('Photos and videos'));
        await tester.pumpAndSettle();
        await failingResult;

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
      // The spinner runs while the camera is open, so settle by hand.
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
      // The spinner runs while the camera is open, so settle by hand.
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

  group('FileService', () {
    late _FakeImagePicker imagePicker;
    late _FakeFilePicker filePicker;
    late FileService service;
    FilePicker? previousFilePicker;

    setUp(() {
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
      if (previousFilePicker != null) {
        FilePicker.platform = previousFilePicker!;
      }
    });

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

    test(
      'pickMedia returns empty result on cancel or duplicate-request errors',
      () async {
        for (final handler in <Future<List<XFile>> Function()>[
          () async => const <XFile>[],
          () async => throw PlatformException(code: 'multiple_request'),
          () async => throw PlatformException(code: 'already_active'),
        ]) {
          imagePicker.onPickMultipleMedia = handler;
          final result = await service.pickMedia();
          expect(result.files, isNull);
          expect(result.errorMessage, isNull);
        }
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
      'takePhoto returns empty result on cancel, empty path, or duplicate-request errors',
      () async {
        for (final handler in <Future<XFile?> Function()>[
          () async => null,
          () async => XFile(''),
          () async => throw PlatformException(code: 'multiple_request'),
          () async => throw PlatformException(code: 'already_active'),
        ]) {
          imagePicker.onPickImage = handler;
          final result = await service.takePhoto();
          expect(result.files, isNull);
          expect(result.errorMessage, isNull);
        }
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

    test(
      'pickMultipleFiles ignores multiple_request and surfaces other PlatformExceptions',
      () async {
        filePicker.onPickFiles = () async =>
            throw PlatformException(code: 'multiple_request');
        final duplicate = await service.pickMultipleFiles();
        expect(duplicate.files, isNull);
        expect(duplicate.errorMessage, isNull);

        filePicker.onPickFiles = () async =>
            throw PlatformException(code: 'unknown_path');
        final failed = await service.pickMultipleFiles();
        expect(failed.files, isNull);
        expect(failed.errorMessage, isNotNull);
        expect(failed.errorMessage, isNotEmpty);
      },
    );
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

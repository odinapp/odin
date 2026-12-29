import 'dart:async' show unawaited;
import 'dart:io';

// import 'package:cross_file/cross_file.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, ValueNotifier, defaultTargetPlatform, kIsWeb;
import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:image_picker/image_picker.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin_core/odin_core.dart' as core;
// import 'package:odin/services/download_service.dart';
// import 'package:odin/services/encryption_service.dart';
// import 'package:odin/services/github_service.dart';
// import 'package:odin/services/locator.dart';
import 'package:odin/services/logger.dart';

// import 'package:odin/services/shortener_service.dart';
// import 'package:odin/services/zip_service.dart';
// import 'package:path/path.dart';
// import 'package:path_provider/path_provider.dart';

/// Result of a [FileService] pick or capture operation.
///
/// [files] is set on success. Both [files] and [errorMessage] are null when the
/// user dismissed the picker. [errorMessage] is set when the picker could not
/// run or failed to load the selection.
class FilePickResult {
  const FilePickResult({this.files, this.errorMessage});

  final List<File>? files;
  final String? errorMessage;
}

Future<bool> _linuxFilePickerAvailable() async {
  const candidates = ['qarma', 'kdialog', 'zenity'];
  for (final name in candidates) {
    try {
      final result = await Process.run('which', [name]);
      if (result.exitCode != 0) continue;
      if (result.stdout.toString().trim().isEmpty) continue;
      return true;
    } on Object {
      continue;
    }
  }
  return false;
}

const _iCloudMessage =
    "Couldn't load that photo or video. If it's in iCloud, open Photos, let it "
    'download to this phone, then try again.';

const _noneUsableMessage =
    "Couldn't open what you picked. If it's in iCloud or another cloud app, "
    'download it to this device first, then try again.';

const _diskFullMessage =
    'Your phone is out of space. Free up some room, then try again.';

const _folderUnreadableMessage =
    'Couldn’t open that folder. If it’s in iCloud or another cloud app, '
    'download it to this phone first, then try again.';

/// Shown when the user starts another pick while a cancelled one is still
/// being copied by the OS.
const stillFinishingMessage =
    'Still finishing the last one. Try again in a moment.';

String _mediaErrorMessage(String code) => switch (code) {
  'photo_access_denied' =>
    'Photo library access is turned off. Allow access for Odin in Settings.',
  'photo_access_restricted' =>
    'Photo library access is restricted on this device.',
  'invalid_image' || 'flutter_image_picker_copy_video_error' => _iCloudMessage,
  'disk_full' => _diskFullMessage,
  _ => 'Could not open the photo library. Try again, or restart the app.',
};

String _cameraErrorMessage(String code) => switch (code) {
  'camera_access_denied' =>
    'Could not open the camera. Check camera access for Odin in Settings.',
  'camera_access_restricted' => 'Camera access is restricted on this device.',
  'invalid_image' => 'Could not save the photo. Try again.',
  'flutter_image_picker_copy_video_error' =>
    'Could not save the video. Try again.',
  _ => 'Could not open the camera. Try again.',
};

String _folderErrorMessage(String code) => switch (code) {
  'too_many' => core.tooManyFilesMessage,
  'too_large' =>
    'Odin can’t send folders over ${SharingPolicy.month.maxLabel} yet.',
  'disk_full' => _diskFullMessage,
  _ => _folderUnreadableMessage,
};

class FileService {
  FileService({ImagePicker? imagePicker})
    : _imagePicker = imagePicker ?? ImagePicker();

  static const _pickerChannel = MethodChannel('com.odin.odin/picker');

  final ImagePicker _imagePicker;
  bool _handlerSet = false;

  /// Copy progress from the native picker (0..1), or null when unknown.
  final progress = ValueNotifier<double?>(null);

  void _ensureHandler() {
    if (_handlerSet) return;
    _handlerSet = true;
    _pickerChannel.setMethodCallHandler((call) async {
      if (call.method == 'progress') {
        final v = call.arguments;
        progress.value = v is num ? v.toDouble().clamp(0.0, 1.0) : null;
      }
    });
  }

  /// Stops a running native photo or folder pick on phones.
  void cancelPick() {
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.iOS &&
            defaultTargetPlatform != TargetPlatform.android)) {
      return;
    }
    _ensureHandler();
    unawaited(
      _pickerChannel.invokeMethod<void>('cancel').catchError((Object _) {}),
    );
  }

  // final _shortenerService = locator<ShortenerService>();
  // final _githubService = locator<GithubService>();
  // final _zipService = locator<ZipService>();
  // final _encrytionService = locator<EncryptionService>();
  // final _downloadService = locator<DownloadService>();
  bool uploading = false;
  bool downloading = false;
  bool processing = false;
  String? fileLink;
  String zipfileName = '';

  Future<File?> pickSingleFile() async {
    if (!kIsWeb && Platform.isLinux) {
      final ok = await _linuxFilePickerAvailable();
      if (!ok) {
        logger.w(
          'Linux file picker: install zenity, kdialog, or qarma '
          '(e.g. sudo apt install zenity).',
        );
        return null;
      }
    }
    try {
      final FilePickerResult? result = await FilePicker.platform.pickFiles(
        type: FileType.any,
        allowMultiple: false,
      );
      if (result == null || result.files.isEmpty) {
        return null;
      }
      final path = result.files.single.path;
      if (path == null || path.isEmpty) {
        return null;
      }
      return File(path);
    } catch (e, st) {
      logger.e('$e', error: e, stackTrace: st);
      return null;
    }
  }

  /// Picks one or more photos or videos from the photo library.
  Future<FilePickResult> pickMedia() async {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
      return _pickPhotosNative();
    }
    try {
      final picked = await _imagePicker.pickMultipleMedia(
        requestFullMetadata: false,
      );
      final files = picked
          .where((e) => e.path.isNotEmpty)
          .map((e) => File(e.path))
          .toList();
      if (files.isEmpty) {
        return picked.isEmpty
            ? const FilePickResult()
            : const FilePickResult(errorMessage: _noneUsableMessage);
      }
      return FilePickResult(files: files);
    } on PlatformException catch (e, st) {
      if (e.code == 'multiple_request') {
        return const FilePickResult();
      }
      if (e.code == 'already_active') {
        return const FilePickResult(errorMessage: stillFinishingMessage);
      }
      logger.e('$e', error: e, stackTrace: st);
      return FilePickResult(errorMessage: _mediaErrorMessage(e.code));
    } catch (e, st) {
      logger.e('$e', error: e, stackTrace: st);
      return const FilePickResult(
        errorMessage:
            'Could not open the photo library. Try again, or restart the app.',
      );
    }
  }

  Future<FilePickResult> _pickPhotosNative() async {
    _ensureHandler();
    progress.value = null;
    try {
      final picked = await _pickerChannel.invokeListMethod<String>('photos');
      if (picked == null) return const FilePickResult();
      final files = picked.where((p) => p.isNotEmpty).map(File.new).toList();
      if (files.isEmpty) {
        return picked.isEmpty
            ? const FilePickResult()
            : const FilePickResult(errorMessage: _noneUsableMessage);
      }
      return FilePickResult(files: files);
    } on PlatformException catch (e, st) {
      if (e.code == 'multiple_request') {
        return const FilePickResult();
      }
      if (e.code == 'already_active') {
        return const FilePickResult(errorMessage: stillFinishingMessage);
      }
      logger.e('$e', error: e, stackTrace: st);
      return FilePickResult(errorMessage: _mediaErrorMessage(e.code));
    } catch (e, st) {
      logger.e('$e', error: e, stackTrace: st);
      return const FilePickResult(
        errorMessage:
            'Could not open the photo library. Try again, or restart the app.',
      );
    } finally {
      progress.value = null;
    }
  }

  /// Takes one photo with the camera.
  Future<FilePickResult> takePhoto() => _capture(
    () => _imagePicker.pickImage(
      source: ImageSource.camera,
      requestFullMetadata: false,
    ),
  );

  /// Records one video with the camera.
  Future<FilePickResult> takeVideo() => _capture(
    () => _imagePicker.pickVideo(
      source: ImageSource.camera,
      // Without a limit iOS stops recording after 10 minutes.
      maxDuration: !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS
          ? const Duration(hours: 4)
          : null,
    ),
  );

  Future<FilePickResult> _capture(Future<XFile?> Function() action) async {
    try {
      final item = await action();
      if (item == null || item.path.isEmpty) {
        return const FilePickResult();
      }
      return FilePickResult(files: [File(item.path)]);
    } on PlatformException catch (e, st) {
      if (e.code == 'multiple_request') {
        return const FilePickResult();
      }
      if (e.code == 'already_active') {
        return const FilePickResult(errorMessage: stillFinishingMessage);
      }
      logger.e('$e', error: e, stackTrace: st);
      return FilePickResult(errorMessage: _cameraErrorMessage(e.code));
    } catch (e, st) {
      logger.e('$e', error: e, stackTrace: st);
      return const FilePickResult(
        errorMessage: 'Could not open the camera. Try again.',
      );
    }
  }

  Future<FilePickResult> pickMultipleFiles() async {
    if (!kIsWeb && Platform.isLinux) {
      final ok = await _linuxFilePickerAvailable();
      if (!ok) {
        logger.w(
          'Linux file picker: no qarma, kdialog, or zenity in PATH. '
          'Install one (e.g. sudo apt install zenity).',
        );
        return const FilePickResult(
          errorMessage:
              'Odin needs a file picker on Linux. Install zenity (or kdialog): '
              'sudo apt install zenity',
        );
      }
    }
    try {
      final FilePickerResult? result = await FilePicker.platform.pickFiles(
        type: FileType.any,
        allowMultiple: true,
      );
      if (result == null) {
        return const FilePickResult();
      }
      final files = result.files
          .where((e) => e.path != null && e.path!.isNotEmpty)
          .map((e) => File(e.path!))
          .toList();
      if (files.isEmpty) {
        return result.files.isEmpty
            ? const FilePickResult()
            : const FilePickResult(errorMessage: _noneUsableMessage);
      }
      return FilePickResult(files: files);
    } on PlatformException catch (e, st) {
      if (e.code == 'multiple_request') {
        return const FilePickResult();
      }
      if (e.code == 'already_active') {
        return const FilePickResult(errorMessage: stillFinishingMessage);
      }
      logger.e('$e', error: e, stackTrace: st);
      return const FilePickResult(
        errorMessage:
            'Could not open the file picker. Try again, or restart the app.',
      );
    } catch (e, st) {
      logger.e('$e', error: e, stackTrace: st);
      return const FilePickResult(
        errorMessage:
            'Could not open the file picker. Try again, or restart the app.',
      );
    }
  }

  /// Picks one folder. On phones Odin copies it into app storage via the
  /// native picker; on desktop it passes the folder path directly. Odin zips
  /// it before sending.
  Future<FilePickResult> pickDirectory() async {
    if (!kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.iOS ||
            defaultTargetPlatform == TargetPlatform.android)) {
      _ensureHandler();
      progress.value = null;
      try {
        final path = await _pickerChannel.invokeMethod<String>('folder', {
          'maxFiles': core.maxShareEntries,
          'maxBytes': SharingPolicy.month.maxBytes,
        });
        if (path == null) return const FilePickResult();
        if (path.isEmpty) {
          return const FilePickResult(errorMessage: _noneUsableMessage);
        }
        return FilePickResult(files: [File(path)]);
      } on PlatformException catch (e, st) {
        if (e.code == 'multiple_request') {
          return const FilePickResult();
        }
        if (e.code == 'already_active') {
          return const FilePickResult(errorMessage: stillFinishingMessage);
        }
        logger.e('$e', error: e, stackTrace: st);
        return FilePickResult(errorMessage: _folderErrorMessage(e.code));
      } catch (e, st) {
        logger.e('$e', error: e, stackTrace: st);
        return const FilePickResult(errorMessage: _folderUnreadableMessage);
      } finally {
        progress.value = null;
      }
    }
    try {
      final path = await FilePicker.platform.getDirectoryPath();
      if (path == null) return const FilePickResult();
      if (path.isEmpty) {
        return const FilePickResult(errorMessage: _noneUsableMessage);
      }
      return FilePickResult(files: [File(path)]);
    } catch (e, st) {
      logger.e('$e', error: e, stackTrace: st);
      return const FilePickResult(
        errorMessage: 'Could not open the folder picker. Try again.',
      );
    }
  }

  // Future<void> getLinkFromFilePicker() async {
  //   fileLink = null;
  //   FilePickerResult? result = await FilePicker.platform.pickFiles(allowMultiple: true);
  //   final String? path;
  //   if (result != null) {
  //     zipfileName = '';
  //     uploading = true;
  //     processing = true;
  //     List<File> files = result.paths.map((path) => File(path!)).toList();
  //     File zippedFile;
  //     if (files.length > 1) {
  //       zippedFile = await _zipService.zipFile(fileToZips: files);
  //     } else {
  //       final Directory cacheDir = await getTemporaryDirectory();
  //       zippedFile = files[0];
  //       zippedFile = zippedFile.copySync(join(cacheDir.path, basename(files[0].path)));
  //     }
  //     final encryptedFileDetails = await _encrytionService.encryptFile(zippedFile);
  //     zipfileName = basename(zippedFile.path);
  //     processing = false;
  //     path = await _githubService.uploadFileAnonymous(encryptedFileDetails.file, encryptedFileDetails.password);
  //     uploading = false;
  //   } else {
  //     // User canceled the picker
  //     path = null;
  //   }
  //   fileLink = path;
  // }

  // Future<void> getLinkFromDroppedFiles(List<XFile> xfiles) async {
  //   fileLink = null;
  //   final String? path;
  //   if (xfiles.isNotEmpty) {
  //     zipfileName = '';
  //     uploading = true;
  //     processing = true;
  //     final List<File> files = xfiles.map((e) => File(e.path)).toList();
  //     File zippedFile;
  //     if (files.length > 1) {
  //       zippedFile = await _zipService.zipFile(fileToZips: files);
  //     } else {
  //       final Directory cacheDir = await getTemporaryDirectory();
  //       zippedFile = files[0];
  //       zippedFile = zippedFile.copySync(join(cacheDir.path, basename(files[0].path)));
  //     }
  //     final encryptedFileDetails = await _encrytionService.encryptFile(zippedFile);
  //     zipfileName = basename(zippedFile.path);
  //     processing = false;
  //     path = await _githubService.uploadFileAnonymous(encryptedFileDetails['file'], encryptedFileDetails['password']);
  //     uploading = false;
  //   } else {
  //     path = null;
  //   }
  //   fileLink = path;
  // }

  // Future<String> getFileFromToken(String token) async {
  //   downloading = true;
  //   processing = true;
  //   final password = token.substring(token.length - 16);
  //   final fileCode = token.replaceAll(password, "");
  //   final fileLink = _shortenerService.getShortUrlFromFileCode(fileCode);
  //   processing = false;
  //   final file = await _downloadService.downloadFile(fileLink);
  //   processing = true;
  //   final decryptedFile = await _encrytionService.decryptFile(file, password);
  //   logger.d("decryptedFile path : ${decryptedFile.path}");
  //   if (decryptedFile.path.endsWith('.zip')) {
  //     final unzippedFilePath = await _zipService.unzipFile(decryptedFile);
  //     logger.d("unzippedFile path : $unzippedFilePath");
  //     processing = false;
  //     downloading = false;
  //     return unzippedFilePath;
  //   } else {
  //     processing = false;
  //     downloading = false;
  //     return decryptedFile.parent.path;
  //   }
  // }
}

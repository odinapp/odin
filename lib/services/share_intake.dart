import 'dart:io';

import 'package:flutter/foundation.dart' show UniqueKey;
import 'package:flutter/services.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/logger.dart';

/// "Share -> Odin" on phones. `OdinActivity` (Android) copies each shared file
/// into the cache; `ios/ShareExtension` copies it into an inbox that
/// `ShareIntakeHost` empties. Both hold the results until Dart takes them, so a
/// share that lands before Flutter is ready (cold start) waits instead of
/// getting lost.
class ShareIntake {
  ShareIntake({
    required this.openUpload,
    required this.showMessage,
    MethodChannel? channel,
  }) : _channel = channel ?? _defaultChannel;

  final void Function(List<File> files) openUpload;
  final void Function(String message) showMessage;
  final MethodChannel _channel;

  static const _defaultChannel = MethodChannel('com.odin.odin/share');

  /// Call once the router is up. Takes anything shared so far, then every
  /// share that arrives later (warm start).
  void start() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'shared') await _take();
    });
    _take();
  }

  void dispose() => _channel.setMethodCallHandler(null);

  Future<void> _take() async {
    try {
      final items = await _channel.invokeListMethod<Map>('take') ?? const [];
      if (items.isNotEmpty) logger.i('[share] took ${items.length} item(s)');
      routeSharedItems(items, openUpload: openUpload, showMessage: showMessage);
    } on Object catch (e) {
      logger.w('[share] take failed: $e');
    }
  }
}

/// Each item is `{path}` for a copied file, `{error: name}` for one that
/// couldn't be read (an empty name: shared text, not a file), or
/// `{tooLarge: name}` for one over the size limit.
void routeSharedItems(
  List<Map> items, {
  required void Function(List<File> files) openUpload,
  required void Function(String message) showMessage,
}) {
  if (items.isEmpty) return;
  final files = [
    for (final item in items)
      if (item['path'] case final String path) File(path),
  ];
  final failed = [
    for (final item in items)
      if (item['error'] case final String name) name,
  ];
  final tooLarge = [
    for (final item in items)
      if (item['tooLarge'] case final String name) name,
  ];
  if (failed.isNotEmpty || tooLarge.isNotEmpty) {
    showMessage(_failureMessage(failed, tooLarge, sentRest: files.isNotEmpty));
  }
  if (files.isNotEmpty) openUpload(files);
}

String _failureMessage(
  List<String> failed,
  List<String> tooLarge, {
  required bool sentRest,
}) {
  final rest = sentRest ? ' Sending the rest.' : '';
  final parts = [
    if (failed.length == 1)
      failed.single.isEmpty
          ? 'Odin sends files, not links or text.'
          : "Couldn't read ${failed.single}. Try picking it in Odin instead."
    else if (failed.length > 1)
      "Couldn't read ${failed.length} files.",
    if (tooLarge.length == 1)
      '${tooLarge.single} is too large to send.'
    else if (tooLarge.length > 1)
      '${tooLarge.length} files are too large to send.',
  ];
  return '${parts.join(' ')}$rest';
}

/// Routes shared files to the upload page: never over a running transfer.
/// While the user is still choosing files there, [addToOpen] takes them (true);
/// any other open upload page is replaced instead of stacked. During a transfer
/// the files go to [queue] (`OdinNotifier.queueShare`) when it is given.
void openSharedUpload({
  required List<File> files,
  required bool hasForegroundTransfer,
  required bool isOnUploadRoute,
  required void Function(List<File> files) pushUpload,
  required void Function(List<File> files) replaceUpload,
  required void Function(String message) showMessage,
  void Function(List<File> files)? queue,
  bool Function(List<File> files)? addToOpen,
}) {
  if (hasForegroundTransfer && queue != null) {
    queue(files);
    showMessage('Got it. Odin opens these when the current transfer is done.');
  } else if (hasForegroundTransfer) {
    showMessage('Finish the current transfer before sharing more files.');
  } else if (isOnUploadRoute) {
    if (addToOpen?.call(files) ?? false) return;
    replaceUpload(files);
  } else {
    pushUpload(files);
  }
}

/// The route a share opens. A fresh key, so replacing an `UploadPage` already
/// on screen (say, showing the last upload's result) builds a new page that
/// starts the new upload; auto_route reuses the page otherwise, and
/// `UploadPage` only starts uploading in `initState`.
UploadRoute sharedUploadRoute(List<File> files) =>
    UploadRoute(key: UniqueKey(), uploadFiles: files);

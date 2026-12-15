import 'dart:io';

import 'package:flutter/services.dart';
import 'package:odin/services/logger.dart';

/// Android "Share -> Odin". `MainActivity` copies each shared file into the
/// cache and holds the results until Dart takes them, so a share that lands
/// before Flutter is ready (cold start) waits instead of getting lost.
class ShareIntake {
  ShareIntake({required this.openUpload, required this.showMessage});

  final void Function(List<File> files) openUpload;
  final void Function(String message) showMessage;

  static const _channel = MethodChannel('com.odin.odin/share');

  /// Call once the router is up. Takes anything shared so far, then every
  /// share that arrives later (warm start).
  void start() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'shared') await _take();
    });
    _take();
  }

  Future<void> _take() async {
    try {
      final items = await _channel.invokeListMethod<Map>('take') ?? const [];
      routeSharedItems(items, openUpload: openUpload, showMessage: showMessage);
    } on Object catch (e) {
      logger.w('[share] take failed: $e');
    }
  }
}

/// Each item is `{path}` for a copied file or `{error: name}` for one that
/// couldn't be read (an empty name: shared text, not a file).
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
  if (failed.isNotEmpty) {
    showMessage(_failureMessage(failed, sentRest: files.isNotEmpty));
  }
  if (files.isNotEmpty) openUpload(files);
}

String _failureMessage(List<String> failed, {required bool sentRest}) {
  final rest = sentRest ? ' Sending the rest.' : '';
  if (failed.length == 1) {
    final name = failed.single;
    if (name.isEmpty) return 'Odin can only send files.$rest';
    return "Couldn't read $name. Try picking it in Odin instead.$rest";
  }
  return "Couldn't read ${failed.length} files.$rest";
}

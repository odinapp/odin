import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Adds received pictures and videos to Photos on iPhone and iPad
/// (`handlePhotos` in AppDelegate.swift).
abstract final class PhotoLibrary {
  static const _channel = MethodChannel('com.odin.odin/photos');

  /// What Photos can read. Names starting with a dot are Mac leftovers in a
  /// zip, like `._IMG_1.jpg`.
  static final _readable = RegExp(
    r'(^|/)[^./][^/]*\.(jpe?g|png|gif|webp|bmp|tiff?|heic|heif|dng|mov|mp4|m4v)$',
    caseSensitive: false,
  );

  static List<String> supported(Iterable<String> paths) =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS
      ? paths.where(_readable.hasMatch).toList()
      : const [];

  /// How many of [paths] were added. Null when the user doesn't allow it.
  static Future<int?> save(List<String> paths) async {
    try {
      return await _channel.invokeMethod<int>('save', paths);
    } on Exception {
      return 0;
    }
  }
}

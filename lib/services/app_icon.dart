import 'package:flutter/services.dart';

/// The launcher icons a user can pick, all free. [name] is what the native
/// side knows: `AppDelegate.swift` and `AppIcon.kt`. The art is in `tool/icons`.
enum AppIcon {
  black('Black'),
  violet('Violet'),
  stickers('Stickers');

  const AppIcon(this.label);

  final String label;

  String get asset => 'assets/png/icon_$name.png';

  static const _channel = MethodChannel('com.odin.odin/app_icon');

  /// Null where the icon can't change, such as on desktop.
  static Future<AppIcon?> current() async {
    try {
      return values.asNameMap()[await _channel.invokeMethod<String>('get')];
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// iOS switches at once and shows its own alert. Android switches when the
  /// user leaves Odin. Returns whether it worked.
  Future<bool> use() async {
    try {
      await _channel.invokeMethod<void>('set', name);
      return true;
    } on PlatformException {
      return false;
    }
  }
}

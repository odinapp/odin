import 'dart:async';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:odin/services/logger.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:wakelock_plus/wakelock_plus.dart';

/// Finds the other iPhone and leads to it (`ios/Runner/NearbyHost.swift`).
/// [core.NearbySender] and [core.NearbyPairing] do the talking. One at a time:
/// [advertise] and [browse] end what ran before.
class NearbyHost {
  NearbyHost() {
    _owner = this;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'found':
          onFound?.call([
            // Anyone nearby can pick this name, and it goes on screen.
            for (final name in (call.arguments as List).cast<String>())
              if (!_unprintable.hasMatch(name)) name,
          ]);
        case 'advertised':
          onAdvertised?.call(call.arguments as String);
        case 'denied':
          onDenied?.call();
        case 'failed':
          logger.w('[nearby] failed: ${call.arguments}');
          onFailed?.call();
        default: // "waiting": iOS goes on by itself.
          logger.w('[nearby] ${call.method}: ${call.arguments}');
      }
    });
  }

  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

  static const _channel = MethodChannel('com.odin.odin/nearby');
  static final _unprintable = RegExp(r'\p{C}', unicode: true);
  static NearbyHost? _owner;

  bool _disposed = false;

  /// The phones offering files right now.
  ValueChanged<List<String>>? onFound;

  /// The name the other phone sees.
  ValueChanged<String>? onAdvertised;

  /// Local Network is off for Odin in Settings.
  VoidCallback? onDenied;

  /// iOS gave up looking or offering.
  VoidCallback? onFailed;

  /// "iPhone 17 Pro". iOS keeps the name the user gave it to itself.
  static Future<String> deviceName() async {
    try {
      final model = (await DeviceInfoPlugin().iosInfo).modelName;
      // The plugin's list ends before the newest models ("Unknown device").
      return model.startsWith('iP') ? model : 'iPhone';
    } on Object {
      return 'iPhone';
    }
  }

  /// Offers the server on [port] of this phone to phones nearby.
  Future<void> advertise(String name, int port) async {
    _keepAwake(true);
    await _channel.invokeMethod<void>('advertise', {
      'name': name,
      'port': port,
    });
  }

  Future<void> browse() async {
    _keepAwake(true);
    await _channel.invokeMethod<void>('browse');
  }

  /// Where the phone called [name] answers.
  Future<Uri> connect(String name) async {
    final port = await _channel.invokeMethod<int>('connect', {'name': name});
    if (port == null || port <= 0) {
      throw PlatformException(code: 'listen', message: 'No port returned');
    }
    return Uri.parse('http://127.0.0.1:$port/');
  }

  /// Stops advertising or browsing without clearing callbacks, so the same
  /// screen can start again.
  void stop() {
    if (_disposed || !identical(_owner, this)) return;
    _keepAwake(false);
    unawaited(_channel.invokeMethod<void>('stop').catchError((Object _) {}));
  }

  /// Stops delivering callbacks to a closing screen while a final cancel
  /// request still uses the tunnel; follow with [dispose].
  void detach() {
    onFound = onAdvertised = null;
    onDenied = onFailed = null;
    if (identical(_owner, this)) _channel.setMethodCallHandler(null);
  }

  void dispose() {
    onFound = onAdvertised = null;
    onDenied = onFailed = null;
    if (_disposed) return;
    _disposed = true;
    if (!identical(_owner, this)) return;
    _owner = null;
    _channel.setMethodCallHandler(null);
    _keepAwake(false);
    unawaited(_channel.invokeMethod<void>('stop').catchError((Object _) {}));
  }

  /// iOS stops both ends of a transfer when the screen locks.
  static void _keepAwake(bool on) =>
      unawaited(WakelockPlus.toggle(enable: on).catchError((Object _) {}));
}

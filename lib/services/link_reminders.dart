import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:odin/pages/upload/view.dart' show linkExpiryLabel;
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/services/logger.dart';

enum ReminderStatus { ask, on, off }

/// Schedules one local notification [lead] before each finished link expires.
class LinkReminders {
  LinkReminders({DateTime Function()? clock, bool? supported})
    : _now = clock ?? DateTime.now,
      _supported =
          supported ?? (!kIsWeb && (Platform.isIOS || Platform.isAndroid));

  static const _channel = MethodChannel('com.odin.odin/link_reminders');
  static const lead = Duration(hours: 3);
  static const _maxReminders = 60; // iOS keeps 64 pending local notifications.

  static DateTime remindAt(DateTime expiresAt) => expiresAt.subtract(lead);

  final DateTime Function() _now;
  final bool _supported;
  final ValueNotifier<ReminderStatus> status = ValueNotifier(
    ReminderStatus.off,
  );

  OdinNotifier? _notifier;
  AppLifecycleListener? _lifecycle;
  Map<String, DateTime>? _sent;
  Future<void> _sending = Future.value();
  bool _statusLoaded = false;
  bool _disposed = false;

  /// Call after [notifier] has loaded its pending list, so an empty first sync
  /// clears stale reminders.
  void follow(OdinNotifier notifier) {
    if (_disposed) return;
    _notifier?.removeListener(_onNotifierChanged);
    _notifier = notifier..addListener(_onNotifierChanged);
    if (!_supported) return;
    _lifecycle ??= AppLifecycleListener(
      onResume: () => unawaited(_refreshStatus()),
    );
    unawaited(_refreshStatus());
    _sync();
  }

  Future<void> request() async {
    if (!_supported || _disposed) return;
    final next = await _callStatus('request');
    if (_disposed) return;
    if (next != null) {
      status.value = next;
      _statusLoaded = true;
    }
    _sync(force: true);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _notifier?.removeListener(_onNotifierChanged);
    _notifier = null;
    _lifecycle?.dispose();
    _lifecycle = null;
    status.dispose();
  }

  void _onNotifierChanged() => _sync();

  Future<void> _refreshStatus() async {
    final next = await _callStatus('status');
    if (_disposed || next == null) return;
    final turnedOn =
        _statusLoaded &&
        status.value != ReminderStatus.on &&
        next == ReminderStatus.on;
    status.value = next;
    _statusLoaded = true;
    // iOS refuses to schedule before permission is granted.
    if (turnedOn) _sync(force: true);
  }

  Future<ReminderStatus?> _callStatus(String method) async {
    if (!_supported || _disposed) return null;
    try {
      final value = await _channel.invokeMethod<String>(method);
      return switch (value) {
        'ask' => ReminderStatus.ask,
        'on' => ReminderStatus.on,
        'off' => ReminderStatus.off,
        _ => null,
      };
    } on MissingPluginException catch (e) {
      logger.d('[reminders] $method unavailable: $e');
      return null;
    } on PlatformException catch (e) {
      logger.d('[reminders] $method failed: $e');
      return null;
    }
  }

  Map<String, DateTime> _wanted(OdinNotifier notifier, DateTime now) {
    final items = notifier.pendingItems;
    final out = <String, DateTime>{};
    for (final u in items) {
      if (!u.isFinished || u.code == null || notifier.isDeleting(u)) continue;
      if (!remindAt(u.expiresAt).isAfter(now)) continue;
      out[u.id] = u.expiresAt;
    }
    if (out.length <= _maxReminders) return out;
    final sorted = out.entries.toList()
      ..sort((a, b) => a.value.compareTo(b.value));
    return {for (final e in sorted.take(_maxReminders)) e.key: e.value};
  }

  bool _sameSet(Map<String, DateTime> a, Map<String, DateTime>? b) {
    if (b == null || a.length != b.length) return false;
    for (final entry in a.entries) {
      final other = b[entry.key];
      if (other == null ||
          other.millisecondsSinceEpoch != entry.value.millisecondsSinceEpoch) {
        return false;
      }
    }
    return true;
  }

  void _sync({bool force = false}) {
    final notifier = _notifier;
    if (!_supported || _disposed || notifier == null) return;
    final now = _now();
    final wanted = _wanted(notifier, now);
    if (!force && _sameSet(wanted, _sent)) return;
    _sent = wanted;
    final payload = [
      for (final entry in wanted.entries)
        <String, Object>{
          'id': entry.key,
          'at': remindAt(entry.value).millisecondsSinceEpoch,
          'title': 'A link ends soon',
          'text':
              'It stops working ${linkExpiryLabel(entry.value, now)}. '
              'Check that they got your files.',
        },
    ];
    // One at a time: a slow older set must not bring back a deleted link.
    _sending = _sending.then((_) => _send(payload));
  }

  Future<void> _send(List<Map<String, Object>> payload) async {
    try {
      await _channel.invokeMethod<void>('sync', payload);
    } on MissingPluginException catch (e) {
      logger.d('[reminders] sync unavailable: $e');
    } on PlatformException catch (e) {
      logger.d('[reminders] sync failed: $e');
    }
  }
}

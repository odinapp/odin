import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:odin/pages/links/link_seen.dart' show isLinkClosed;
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
  Future<void>? _requesting;
  bool _inFlight = false;
  bool _syncPending = false;
  bool _forcePending = false;
  bool _statusLoaded = false;
  bool _disposed = false;

  /// Call after [notifier] has loaded its pending list, so an empty first sync
  /// clears stale reminders.
  void follow(OdinNotifier notifier) {
    if (_disposed) return;
    if (!identical(_notifier, notifier)) _sent = null;
    _notifier?.removeListener(_onNotifierChanged);
    _notifier = notifier..addListener(_onNotifierChanged);
    if (!_supported) return;
    _lifecycle ??= AppLifecycleListener(
      onResume: () => unawaited(_refreshStatus()),
    );
    unawaited(_refreshStatus());
    _sync();
  }

  Future<void> request() {
    if (!_supported || _disposed) return Future.value();
    return _requesting ??= _doRequest();
  }

  Future<void> _doRequest() async {
    try {
      final next = await _callStatus('request');
      if (_disposed) return;
      if (next != null) {
        status.value = next;
        _statusLoaded = true;
      }
      _sync(force: status.value == ReminderStatus.on);
    } finally {
      _requesting = null;
    }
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
    // iOS refuses to schedule before permission is granted; when permission is
    // removed or time passed while backgrounded, sync clears stale reminders.
    _sync(force: turnedOn);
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
    if (_statusLoaded && status.value == ReminderStatus.off) {
      return const {};
    }
    final items = notifier.pendingItems;
    final out = <String, DateTime>{};
    for (final u in items) {
      if (!u.isFinished || u.code == null || notifier.isDeleting(u)) continue;
      if (isLinkClosed(u)) continue; // Its one download is done.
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
    if (!_supported || _disposed || _notifier == null) return;
    if (_inFlight) {
      _syncPending = true;
      if (force) _forcePending = true;
      return;
    }
    unawaited(_drain(force: force));
  }

  // One at a time, coalescing intermediate changes: a slow older set must not
  // bring back a deleted link.
  Future<void> _drain({required bool force}) async {
    _inFlight = true;
    var forceNow = force;
    try {
      while (!_disposed) {
        _syncPending = false;
        _forcePending = false;
        final notifier = _notifier;
        if (notifier == null) break;
        final now = _now();
        final wanted = _wanted(notifier, now);
        if (forceNow || !_sameSet(wanted, _sent)) {
          final payload = [
            for (final entry in wanted.entries)
              <String, Object>{
                'id': entry.key,
                'at': remindAt(entry.value).millisecondsSinceEpoch,
                'title': 'A link ends soon',
                'text':
                    'It expires '
                    '${linkExpiryLabel(entry.value, remindAt(entry.value))}. '
                    'Check that they got your files.',
              },
          ];
          if (await _send(payload)) {
            _sent = wanted;
          }
        }
        if (!_syncPending) break;
        forceNow = _forcePending;
      }
    } finally {
      _inFlight = false;
    }
  }

  Future<bool> _send(List<Map<String, Object>> payload) async {
    try {
      await _channel.invokeMethod<void>('sync', payload);
      return true;
    } on MissingPluginException catch (e) {
      logger.d('[reminders] sync unavailable: $e');
      return false;
    } on PlatformException catch (e) {
      logger.d('[reminders] sync failed: $e');
      return false;
    }
  }
}

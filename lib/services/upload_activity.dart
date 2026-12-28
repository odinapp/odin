import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:odin/design/stickers.dart' show ParcelKind;
import 'package:odin/services/logger.dart';
import 'package:odin_core/odin_core.dart' show TransferRate;
import 'package:odin_core/odin_core.dart' as core;

/// One running upload, as the card needs it.
typedef UploadSnapshot = ({String? name, int done, int total});

/// The iOS Live Activity for uploads. `ios/Runner/UploadActivityHost.swift`
/// draws nothing itself: it keeps Odin running after the user leaves and hands
/// these values to the card in `ios/UploadActivity`.
///
/// While anything uploads it sends a snapshot every [tick]. The beat matters:
/// when it stops (Odin was closed), the card turns to "Paused" by itself, and
/// iOS ends background work that seems stuck.
class UploadActivity {
  UploadActivity({
    this.tick = const Duration(seconds: 1),
    DateTime Function()? clock,
  }) : _now = clock ?? DateTime.now {
    _handlerOwner = this;
    _channel.setMethodCallHandler((call) async {
      if (_disposed || call.method != 'keepsSending' || _timer == null) return;
      keepsSending = call.arguments == true;
      onChanged?.call();
    });
  }

  static UploadActivity? platform() =>
      !kIsWeb && Platform.isIOS ? UploadActivity() : null;

  static const _channel = MethodChannel('com.odin.odin/upload_activity');
  static UploadActivity? _handlerOwner;

  /// No progress for this long shows as waiting for the network.
  static const _stallAfter = Duration(seconds: 10);

  /// An unchanged card is sent again this often, well before Swift's
  /// `staleAfter`.
  static const _heartbeat = Duration(seconds: 20);

  final Duration tick;
  final DateTime Function() _now;

  /// iOS agreed to run Odin until the upload is done, even in the background
  /// (iOS 26 and later). Without it, iOS stops Odin about 30 s after the user
  /// leaves.
  bool keepsSending = false;
  VoidCallback? onChanged;

  bool _disposed = false;
  Timer? _timer;
  Iterable<UploadSnapshot> Function()? _read;
  Map<String, Object?> _shown = const {};
  DateTime? _shownAt;
  late DateTime _movedAt;
  int _lastDone = 0;
  int _lastTotal = 0;
  String? _outcome;
  late TransferRate _rate;

  /// An upload began or ended. [read] returns the ones running now; [ending]
  /// is the upload that just left [read], if any; [outcome] is `done`,
  /// `paused` or `failed` when one ended.
  void changed(
    Iterable<UploadSnapshot> Function() read, {
    UploadSnapshot? ending,
    String? outcome,
  }) {
    if (_disposed) return;
    _read = read;
    if (outcome != null) _outcome = outcome;
    final current = read().toList();
    if (current.isEmpty) {
      if (_timer == null) return;
      final hadCard = _shown.isNotEmpty;
      final last = hadCard ? _finalCard(ending) : null;
      _stop();
      if (last != null) {
        _call('end', {...last, 'phase': _outcome ?? 'paused', 'left': null});
      }
      return;
    }
    if (_timer == null) {
      _outcome = outcome;
      _shown = const {};
      _lastTotal = 0;
      _timer = Timer.periodic(tick, (_) => _show());
    } else if (_shown.isNotEmpty &&
        ending != null &&
        _isReal(ending) &&
        !current.any(_isReal)) {
      // The last real upload in a batch just ended; keep its final bytes for
      // when the batch wrapper itself closes.
      _shown = _finalCard(ending);
    }
    _show();
  }

  void _stop() {
    _timer?.cancel();
    _timer = null;
    keepsSending = false;
  }

  void dispose() {
    _disposed = true;
    _stop();
    onChanged = null;
    if (identical(_handlerOwner, this)) {
      _handlerOwner = null;
      _channel.setMethodCallHandler(null);
    }
  }

  static bool _isReal(UploadSnapshot u) => u.name != null || u.total > 0;

  Map<String, Object?> _finalCard(UploadSnapshot? ending) {
    if (ending == null || !_isReal(ending)) return _shown;
    final name = ending.name ?? 'Your files';
    return {
      ..._shown,
      'name': name,
      'kind': ParcelKind.of(name).name,
      'done': ending.done,
      'total': ending.total,
      'detail': ending.total == 0
          ? null
          : '${core.formatBytes(ending.done, 0)} of '
                '${core.formatBytes(ending.total, 0)}',
    };
  }

  void _show() {
    if (_disposed) return;
    final now = _now();
    final all = _read!().where(_isReal).toList();
    // Only the handle that holds a batch together, before its next upload.
    if (all.isEmpty) return;
    // One that is still getting ready adds nothing to a running one.
    final sized = all.where((u) => u.total > 0).toList();
    final uploads = sized.isEmpty ? all : sized;
    final done = uploads.fold(0, (sum, u) => sum + u.done);
    final total = uploads.fold(0, (sum, u) => sum + u.total);
    if (total != _lastTotal) {
      // Not the same uploads as before, so start over: a resumed one brings
      // its old bytes along, and getting ready is no stall.
      _lastTotal = total;
      _lastDone = done;
      _movedAt = now;
      _rate = TransferRate(clock: _now);
    } else if (done != _lastDone) {
      _lastDone = done;
      _movedAt = now;
    }
    final phase = total == 0
        ? 'preparing'
        : done >= total
        ? 'finishing'
        : now.difference(_movedAt) >= _stallAfter
        ? 'waiting'
        : 'sending';
    if (total > 0) _rate.add(done);
    final left = phase == 'sending' ? _rate.timeLeft(total) : null;
    final name = uploads.length > 1
        ? '${uploads.length} uploads'
        : uploads.single.name ?? 'Your files';
    final card = <String, Object?>{
      'phase': phase,
      'name': name,
      'kind': (uploads.length > 1 ? ParcelKind.many : ParcelKind.of(name)).name,
      'done': done,
      'total': total,
      'left': left == null ? null : core.formatTimeLeft(left),
      'detail': total == 0
          ? null
          : '${core.formatBytes(done, 0)} of ${core.formatBytes(total, 0)}',
    };
    if (mapEquals(card, _shown) && now.difference(_shownAt!) < _heartbeat) {
      return;
    }
    _shown = card;
    _shownAt = now;
    _call('show', card);
  }

  void _call(String method, Map<String, Object?> card) => unawaited(
    _channel
        .invokeMethod<void>(method, card)
        .catchError((Object e) => logger.w('[activity] $method failed: $e')),
  );
}

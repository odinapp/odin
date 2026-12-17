import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:odin/services/logger.dart';

/// The platform side of [TransferTracker]: Android's `TransferService`, a
/// foreground service that keeps the app alive with one notification.
abstract interface class TransferHost {
  Future<void> start(String text, {required bool upload});
  Future<void> update(String text, {required bool upload});
  Future<void> stop();
}

/// How a transfer ended, for the notification after the app was left.
enum TransferOutcome { none, done, paused, failed }

/// A host that can also say things back: the user tapped Cancel or Copy link
/// on the notification, or Android 15 ran out of foreground-service time
/// (`cancel`, `copyLink`, `timeout`), and it can post a finished notification.
abstract interface class TransferHostEvents implements TransferHost {
  set onEvent(void Function(String event)? listener);
  Future<void> finished(
    String text, {
    required bool upload,
    required bool canCopy,
  });
}

class AndroidTransferHost implements TransferHostEvents {
  static const _channel = MethodChannel('com.odin.odin/transfers');
  static const _events = MethodChannel('com.odin.odin/transfer_events');

  @override
  set onEvent(void Function(String event)? listener) =>
      _events.setMethodCallHandler(
        listener == null ? null : (call) async => listener(call.method),
      );

  @override
  Future<void> finished(
    String text, {
    required bool upload,
    required bool canCopy,
  }) => _events.invokeMethod('finished', {
    'text': text,
    'upload': upload,
    'canCopy': canCopy,
  });

  @override
  Future<void> start(String text, {required bool upload}) =>
      _channel.invokeMethod('start', {'text': text, 'upload': upload});

  @override
  Future<void> update(String text, {required bool upload}) =>
      _channel.invokeMethod('update', {'text': text, 'upload': upload});

  @override
  Future<void> stop() => _channel.invokeMethod('stop');

  /// Moves Odin to the background without finishing it, so a running
  /// transfer survives Back even if the foreground service was refused.
  static Future<void> sendToBackground() async {
    try {
      await _channel.invokeMethod('background');
    } on Object {
      await SystemNavigator.pop(); // Older native side: the root handler.
    }
  }
}

class _Transfer {
  _Transfer(this.upload, this.name, this.onCancel, this.onPause);
  final bool upload;
  final String? name;
  final VoidCallback? onCancel;
  final VoidCallback? onPause;
  int done = 0;
  int total = 0;
}

/// Counts running uploads and downloads. The host starts with the first and
/// stops after the last. Without a host (iOS, desktop, tests) it does nothing.
class TransferTracker {
  TransferTracker(
    this._host, {
    bool Function()? isBackground,
    this.stallAfter = const Duration(seconds: 20),
  }) : _isBackground = isBackground ?? _appInBackground {
    final host = _host;
    if (host is TransferHostEvents) host.onEvent = _onEvent;
  }

  final TransferHost? _host;
  final bool Function() _isBackground;

  /// No progress for this long shows "Waiting for connection…".
  final Duration stallAfter;
  final _active = <Object, _Transfer>{};
  String? _shown;
  var _epoch = 0;
  Timer? _stall;
  // Android 15 ended the service. Stay quiet until the transfers are over.
  var _timedOut = false;
  VoidCallback? _copyLink;

  static bool _appInBackground() {
    final state = WidgetsBinding.instance.lifecycleState;
    return state != null && state != AppLifecycleState.resumed;
  }

  /// The Android foreground service host; null on web and other platforms.
  static TransferHost? platformHost({bool isWeb = kIsWeb, bool? isAndroid}) =>
      (!isWeb && (isAndroid ?? Platform.isAndroid))
      ? AndroidTransferHost()
      : null;

  int get activeCount => _active.length;

  /// Registers a transfer; pass the returned handle to [progress] and [end].
  /// [name] shows in the notification. [onCancel] runs when the user taps
  /// Cancel there; [onPause] when Android ends the service for time. Both
  /// should end the transfer.
  Object begin({
    required bool upload,
    String? name,
    VoidCallback? onCancel,
    VoidCallback? onPause,
  }) {
    final handle = Object();
    _active[handle] = _Transfer(upload, name, onCancel, onPause);
    _sync();
    _armStall();
    return handle;
  }

  void progress(Object handle, int done, int total) {
    final t = _active[handle];
    if (t == null) return;
    final moved = done != t.done;
    t
      ..done = done < 0 ? 0 : done
      ..total = total < 0 ? 0 : total;
    _sync();
    if (moved) _armStall();
  }

  /// [outcome] posts a normal notification when the app is in the background.
  /// [onCopyLink] backs its Copy link button (uploads that finished).
  void end(
    Object handle, {
    TransferOutcome outcome = TransferOutcome.none,
    VoidCallback? onCopyLink,
  }) {
    final t = _active.remove(handle);
    if (t == null) return;
    _sync();
    final host = _host;
    if (outcome == TransferOutcome.none ||
        host is! TransferHostEvents ||
        !_isBackground()) {
      return;
    }
    final canCopy = t.upload && outcome == TransferOutcome.done;
    _copyLink = canCopy ? onCopyLink : null;
    _call(
      host.finished(
        finishedText(
          upload: t.upload,
          outcome: outcome,
          canCopy: _copyLink != null,
        ),
        upload: t.upload,
        canCopy: _copyLink != null,
      ),
    );
  }

  static String finishedText({
    required bool upload,
    required TransferOutcome outcome,
    bool canCopy = false,
  }) => switch ((upload, outcome)) {
    (true, TransferOutcome.done) =>
      canCopy
          ? 'Upload done. Tap Copy link to share it.'
          : 'Upload done. Tap to open Odin.',
    (true, TransferOutcome.failed) => 'Upload failed. Tap to open Odin.',
    (true, _) => 'Upload paused. Resume it from Your uploads in Odin.',
    (false, TransferOutcome.done) => 'Download saved.',
    (false, _) => 'Download paused. Open Odin and download it again.',
  };

  void _onEvent(String event) {
    switch (event) {
      case 'cancel':
        for (final t in _active.values.toList()) {
          t.onCancel?.call();
        }
      case 'copyLink':
        _copyLink?.call();
      case 'timeout':
        _timedOut = true;
        _stall?.cancel();
        _shown = null;
        for (final t in _active.values.toList()) {
          t.onPause?.call();
        }
    }
  }

  void _armStall() {
    _stall?.cancel();
    final host = _host;
    if (host == null || _timedOut || _active.isEmpty) return;
    _stall = Timer(stallAfter, () {
      if (_timedOut || _active.isEmpty) return;
      _shown = waitingText;
      _call(
        host.update(waitingText, upload: _active.values.any((t) => t.upload)),
      );
    });
  }

  static const waitingText = 'Waiting for connection…';

  /// Never a share code or secret. [name] is the file name, for one transfer.
  /// [upload] is null when uploads and downloads run together.
  static String notificationText({
    required bool? upload,
    required int done,
    required int total,
    String? name,
  }) {
    final percent = total <= 0 ? 0 : (done * 100 ~/ total).clamp(0, 100);
    final verb = switch (upload) {
      true => 'Sending',
      false => 'Receiving',
      null => 'Transferring',
    };
    final subject = (name == null || name.isEmpty) ? verb : '$verb $name';
    return '$subject · $percent%';
  }

  void _sync() {
    final host = _host;
    if (host == null) return;
    if (_active.isEmpty) {
      _stall?.cancel();
      if (_timedOut) {
        _timedOut = false;
        return;
      }
      if (_shown == null) return;
      ++_epoch;
      _shown = null;
      _call(host.stop());
      return;
    }
    if (_timedOut) return;
    final all = _active.values;
    final upload = all.any((t) => t.upload);
    final text = notificationText(
      upload: upload == all.every((t) => t.upload) ? upload : null,
      done: all.fold(0, (sum, t) => sum + t.done),
      total: all.fold(0, (sum, t) => sum + t.total),
      name: all.length == 1 ? all.first.name : null,
    );
    // Progress arrives per chunk; only a new percentage reaches the host.
    if (text == _shown) return;
    final first = _shown == null;
    _shown = text;
    if (first) {
      final epoch = ++_epoch;
      _call(
        host.start(text, upload: upload),
        onError: () {
          if (_epoch == epoch && _active.isNotEmpty) _shown = null;
        },
      );
    } else {
      _call(host.update(text, upload: upload));
    }
  }

  // Calls go out in order over one channel. A failed start (Android won't
  // start a foreground service from the background) only loses the
  // notification; the next progress tick retries it.
  void _call(Future<void> call, {VoidCallback? onError}) => unawaited(
    call.catchError((Object e) {
      logger.w('[transfers] host call failed: $e');
      onError?.call();
    }),
  );
}

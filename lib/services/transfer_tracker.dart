import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:odin/services/logger.dart';

/// The platform side of [TransferTracker]: Android's `TransferService`, a
/// foreground service that keeps the app alive with one notification.
abstract interface class TransferHost {
  Future<void> start(String text, {required bool upload});
  Future<void> update(String text, {required bool upload});
  Future<void> stop();
}

class AndroidTransferHost implements TransferHost {
  static const _channel = MethodChannel('com.odin.odin/transfers');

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
  _Transfer(this.upload);
  final bool upload;
  int done = 0;
  int total = 0;
}

/// Counts running uploads and downloads. The host starts with the first and
/// stops after the last. Without a host (iOS, desktop, tests) it does nothing.
class TransferTracker {
  TransferTracker(this._host);

  final TransferHost? _host;
  final _active = <Object, _Transfer>{};
  String? _shown;
  var _epoch = 0;

  /// The Android foreground service host; null on web and other platforms.
  static TransferHost? platformHost({bool isWeb = kIsWeb, bool? isAndroid}) =>
      (!isWeb && (isAndroid ?? Platform.isAndroid))
      ? AndroidTransferHost()
      : null;

  int get activeCount => _active.length;

  /// Registers a transfer; pass the returned handle to [progress] and [end].
  Object begin({required bool upload}) {
    final handle = Object();
    _active[handle] = _Transfer(upload);
    _sync();
    return handle;
  }

  void progress(Object handle, int done, int total) {
    final t = _active[handle];
    if (t == null) return;
    t
      ..done = done < 0 ? 0 : done
      ..total = total < 0 ? 0 : total;
    _sync();
  }

  void end(Object handle) {
    if (_active.remove(handle) != null) _sync();
  }

  /// Generic text only: never a share code, secret or filename. [upload] is
  /// null when uploads and downloads run together.
  static String notificationText({
    required bool? upload,
    required int done,
    required int total,
  }) {
    final percent = total <= 0 ? 0 : (done * 100 ~/ total).clamp(0, 100);
    final verb = switch (upload) {
      true => 'Uploading',
      false => 'Downloading',
      null => 'Transferring',
    };
    return '$verb $percent%';
  }

  void _sync() {
    final host = _host;
    if (host == null) return;
    if (_active.isEmpty) {
      if (_shown == null) return;
      ++_epoch;
      _shown = null;
      _call(host.stop());
      return;
    }
    final all = _active.values;
    final upload = all.any((t) => t.upload);
    final text = notificationText(
      upload: upload == all.every((t) => t.upload) ? upload : null,
      done: all.fold(0, (sum, t) => sum + t.done),
      total: all.fold(0, (sum, t) => sum + t.total),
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

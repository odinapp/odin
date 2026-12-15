import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/transfer_tracker.dart';

/// Android system Back on a transfer page: while a transfer runs, block the
/// route pop (including predictive back gestures) and send Odin to the
/// background instead of cancelling the transfer. In-app back buttons and
/// Cancel call `AppRouter.pop()` directly; iOS and desktop are unaffected.
class KeepTransferOnBack extends StatelessWidget {
  const KeepTransferOnBack({
    super.key,
    required this.child,
    this.isAndroid,
    this.isTransferring,
    this.listenable,
    this.sendToBackground,
  });

  final Widget child;
  final bool? isAndroid;
  final bool Function()? isTransferring;
  final Listenable? listenable;
  final Future<void> Function()? sendToBackground;

  @override
  Widget build(BuildContext context) {
    final android =
        isAndroid ??
        (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);
    if (!android) return child;

    final source =
        listenable ?? (isTransferring == null ? locator<OdinNotifier>() : null);
    if (source == null) return _buildScope(child);
    return ListenableBuilder(
      listenable: source,
      builder: (_, child) => _buildScope(child!),
      child: child,
    );
  }

  Widget _buildScope(Widget child) {
    final transferring =
        isTransferring?.call() ?? locator<OdinNotifier>().hasForegroundTransfer;
    return PopScope(
      canPop: !transferring,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        final active =
            isTransferring?.call() ??
            locator<OdinNotifier>().hasForegroundTransfer;
        if (!active) return;
        unawaited((sendToBackground ?? AndroidTransferHost.sendToBackground)());
      },
      child: child,
    );
  }
}

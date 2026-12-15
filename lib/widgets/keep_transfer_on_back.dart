import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/services/locator.dart';

/// Android system Back on a transfer page: while a transfer runs, send the
/// app to the background (MainActivity.popSystemNavigator) instead of leaving
/// the page, which would cancel the transfer. In-app back buttons and Cancel
/// are not system Back and keep their behaviour; iOS is unaffected.
class KeepTransferOnBack extends StatelessWidget {
  const KeepTransferOnBack({
    super.key,
    required this.child,
    this.isAndroid,
    this.isTransferring,
    this.sendToBackground,
  });

  final Widget child;
  final bool? isAndroid;
  final bool Function()? isTransferring;
  final Future<void> Function()? sendToBackground;

  @override
  Widget build(BuildContext context) {
    // Pages pumped without a router (widget tests) have no system Back to hook.
    if (Router.maybeOf(context)?.backButtonDispatcher == null) return child;
    return BackButtonListener(
      onBackButtonPressed: () async {
        final android = isAndroid ?? (!kIsWeb && Platform.isAndroid);
        final transferring =
            isTransferring?.call() ??
            locator<OdinNotifier>().hasForegroundTransfer;
        if (!android || !transferring) return false;
        await (sendToBackground ?? SystemNavigator.pop)();
        return true;
      },
      child: child,
    );
  }
}

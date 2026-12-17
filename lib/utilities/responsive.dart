import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Phones (any rotation) get the mobile layout; tablets do not. Desktop and
/// web windows keep going by width, so a narrow window still gets the
/// mobile layout and the 720x512 minimum window keeps the desktop one.
bool isMobileLayout(BuildContext context) {
  final size = MediaQuery.of(context).size;
  final windowed =
      kIsWeb ||
      const {
        TargetPlatform.macOS,
        TargetPlatform.windows,
        TargetPlatform.linux,
      }.contains(defaultTargetPlatform);
  return (windowed ? size.width : size.shortestSide) < 600;
}

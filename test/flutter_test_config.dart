import 'dart:async';

import 'package:odin/design/design.dart';

/// Stickers bob forever, so pumpAndSettle would never return.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  Look.loops = false;
  await testMain();
}

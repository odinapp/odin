import 'dart:async';

import 'package:odin/booters/booter.dart';
import 'package:odin/constants/app.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/logger.dart';
import 'package:odin_core/odin_core.dart' as core;

class ConfigBooter implements Booter<void> {
  static ConfigBooter instance = ConfigBooter._();

  ConfigBooter._();

  @override
  Future<void> bootUp() async {
    logger.d('ConfigBooter.bootUp');

    await locator<EnvironmentService>().init();
    await locator<core.OdinStorage>().init();
    final notifier = locator<OdinNotifier>();
    await notifier.refreshPendingUploads();
    // Uploads the app was killed in the middle of carry on in the background.
    unawaited(notifier.resumePendingUploads());

    await notifier.fetchConfig();
    oApp.currentConfig = notifier.fetchedConfig;
  }

  @override
  void bootDown() async {
    logger.d('ConfigBooter.bootDown');
  }
}

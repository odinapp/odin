import 'dart:async';

import 'package:odin/amenities/connectivity/amenity.dart';
import 'package:odin/booters/booter.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/link_reminders.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/logger.dart';
import 'package:odin_core/odin_core.dart' as core;

class ConfigBooter implements Booter<void> {
  static ConfigBooter instance = ConfigBooter._();

  ConfigBooter._();

  @override
  Future<void> bootUp() async {
    logger.d('ConfigBooter.bootUp');

    await Future.wait([
      locator<EnvironmentService>().init(),
      locator<core.OdinStorage>().init(),
    ]);
    // Odin Pro: never blocks boot; uploads read the tier when they start.
    unawaited(locator<BillingService>().configure());
    final notifier = locator<OdinNotifier>();
    // Forced-update check: short timeout, never blocks boot.
    unawaited(notifier.checkMinVersion());
    await notifier.refreshPendingUploads();
    locator<LinkReminders>().follow(notifier);
    // Uploads the app was killed in the middle of carry on in the background,
    // and again whenever the app comes back or the network returns.
    unawaited(notifier.resumePendingUploads());
    notifier.autoResume(
      ConnectivityAmenity.instance.onConnectivityStatusChanged.where(
        (s) => s == ConnectivityStatus.connected,
      ),
    );
    // Copies of picked and shared files, temp zips and abandoned partial
    // downloads expire after two days.
    unawaited(notifier.sweepCaches());
  }

  @override
  void bootDown() async {
    logger.d('ConfigBooter.bootDown');
  }
}

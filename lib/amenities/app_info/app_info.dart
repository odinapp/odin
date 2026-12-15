import 'package:odin/amenities/app_info/amenity.dart';
import 'package:odin/services/logger.dart';
import 'package:package_info_plus/package_info_plus.dart';

class AppInfoAmenityImpl implements AppInfoAmenity {
  OAppInfo _info = OAppInfo(name: 'Odin', version: '0.0.0', buildNumber: '0');

  @override
  OAppInfo get info => _info;

  @override
  Future<void> bootUp() async {
    logger.d('[AppInfo.bootUp]');

    final packageInfo = await PackageInfo.fromPlatform();

    _info = OAppInfo(
      name: packageInfo.appName,
      version: packageInfo.version,
      buildNumber: packageInfo.buildNumber,
    );

    logger.d('AppInfo $_info');
  }

  @override
  void onBootUp(void data) {
    // Do nothing
    logger.d('[AppInfo.onBootUp]');
  }

  @override
  void bootDown() {
    // Do nothing
    logger.d('[AppInfo.bootDown]');
  }
}

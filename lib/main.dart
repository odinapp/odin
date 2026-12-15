import 'dart:async';
import 'dart:io';

// import 'package:better_open_file/better_open_file.dart';
import 'package:bitsdojo_window/bitsdojo_window.dart';
import 'package:cryptography_flutter/cryptography_flutter.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:odin/constants/theme.dart';
import 'package:odin/providers/booter_notifier.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/router/route_observer.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/logger.dart';
import 'package:odin/services/share_intake.dart';
// import 'package:odin/services/toast_service.dart';
import 'package:provider/provider.dart';

// import 'package:url_launcher/url_launcher_string.dart';

void main() {
  runZonedGuarded(
    () async {
      WidgetsFlutterBinding.ensureInitialized();
      // Platform AES-GCM (hardware on most devices) instead of pure Dart. The
      // plugin also registers itself; this pins it so nothing swaps it out.
      // ignore: deprecated_member_use
      FlutterCryptography.enable();
      // Initialize the app
      setupLocator();
      await locator<EnvironmentService>().init();

      runApp(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<OdinNotifier>.value(
              value: locator<OdinNotifier>(),
            ),
            ChangeNotifierProvider<BooterNotifier>.value(
              value: locator<BooterNotifier>(),
            ),
          ],
          child: const MyApp(),
        ),
      );

      if (!kIsWeb && (Platform.isWindows || Platform.isMacOS)) {
        doWhenWindowReady(() {
          final win = appWindow;
          const initialSize = Size(720, 512);
          win.minSize = initialSize;
          win.size = initialSize;
          win.alignment = Alignment.center;
          win.title = "Odin";
          win.show();
        });
      }
    },
    (obj, stacktrace) {
      logger.e('$obj', error: obj, stackTrace: stacktrace);
    },
  );
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  final _messenger = GlobalKey<ScaffoldMessengerState>();

  @override
  void initState() {
    super.initState();
    if (!kIsWeb && Platform.isAndroid) {
      // After the first frame the router is up and can take the upload page.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        ShareIntake(
          openUpload: (files) =>
              locator<AppRouter>().push(UploadRoute(uploadFiles: files)),
          showMessage: (message) => _messenger.currentState?.showSnackBar(
            SnackBar(content: Text(message)),
          ),
        ).start();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final OTheme theme = locator<OTheme>();
    final AppRouter appRouter = locator<AppRouter>();

    return MaterialApp.router(
      debugShowCheckedModeBanner: false,
      scaffoldMessengerKey: _messenger,
      title: 'Odin - Open-source easy file sharing for everyone.',
      theme: theme.lightTheme,
      darkTheme: theme.darkTheme,
      themeMode: ThemeMode.dark,
      routerConfig: appRouter.config(
        navigatorObservers: () => [AppRouteObserver()],
        deepLinkBuilder: shareLinkDeepLink,
      ),
    );
  }
}

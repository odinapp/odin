import 'dart:async';
import 'dart:io';

// import 'package:better_open_file/better_open_file.dart';
import 'package:bitsdojo_window/bitsdojo_window.dart';
import 'package:cryptography_flutter/cryptography_flutter.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:odin/constants/theme.dart';
import 'package:odin/pages/update/update_required_page.dart';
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

/// Entry point for a duplicate Android MainActivity that is about to close
/// (see `MainActivity.getDartEntrypointFunctionName`). It must do nothing.
@pragma('vm:entry-point')
void odinDuplicateNoop() {}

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
  ShareIntake? _shareIntake;
  bool _waitingForRoute = false;

  @override
  void initState() {
    super.initState();
    if (!kIsWeb && Platform.isAndroid) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _startShareIntake());
    }
  }

  // Wait for the first route so HomeRoute sits under a shared UploadRoute.
  void _startShareIntake() {
    if (!mounted || _shareIntake != null) return;
    final router = locator<AppRouter>();
    if (router.stack.isEmpty) {
      if (!_waitingForRoute) {
        _waitingForRoute = true;
        router.addListener(_startShareIntake);
      }
      return;
    }
    if (_waitingForRoute) {
      _waitingForRoute = false;
      router.removeListener(_startShareIntake);
    }
    void showMessage(String message) {
      if (locator<OdinNotifier>().updateRequired) return;
      _messenger.currentState?.showSnackBar(SnackBar(content: Text(message)));
    }

    _shareIntake = ShareIntake(
      openUpload: (files) {
        if (locator<OdinNotifier>().updateRequired) return;
        openSharedUpload(
          files: files,
          hasForegroundTransfer: locator<OdinNotifier>().hasForegroundTransfer,
          isOnUploadRoute: router.current.name == UploadRoute.name,
          pushUpload: (f) => router.push(sharedUploadRoute(f)),
          replaceUpload: (f) => router.replace(sharedUploadRoute(f)),
          showMessage: showMessage,
        );
      },
      showMessage: showMessage,
    )..start();
  }

  @override
  void dispose() {
    if (_waitingForRoute) {
      _waitingForRoute = false;
      locator<AppRouter>().removeListener(_startShareIntake);
    }
    _shareIntake?.dispose();
    super.dispose();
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
      // Covers every route, so a too-old app cannot get past it.
      builder: (context, child) =>
          context.select<OdinNotifier, bool>((n) => n.updateRequired)
          ? const UpdateRequiredPage()
          : (child ?? const SizedBox.shrink()),
      routerConfig: appRouter.config(
        navigatorObservers: () => [AppRouteObserver()],
        deepLinkBuilder: shareLinkDeepLink,
      ),
    );
  }
}

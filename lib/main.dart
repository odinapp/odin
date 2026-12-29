import 'dart:async';
import 'dart:io';

// import 'package:better_open_file/better_open_file.dart';
import 'package:bitsdojo_window/bitsdojo_window.dart';
import 'package:cryptography_flutter/cryptography_flutter.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:google_fonts/google_fonts.dart';
import 'package:odin/constants/theme.dart';
import 'package:odin/design/design.dart';
import 'package:odin/design/stickers.dart';
import 'package:odin/pages/upload/view.dart'
    show addToReadySend, isSendingNearby;
import 'package:odin/pages/update/update_required_page.dart';
import 'package:odin/providers/booter_notifier.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/router/route_observer.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/clipboard_pickup.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/logger.dart';
import 'package:odin/services/share_intake.dart';
// import 'package:odin/services/toast_service.dart';
import 'package:odin/utilities/responsive.dart';
import 'package:provider/provider.dart';

// import 'package:url_launcher/url_launcher_string.dart';

/// Entry point for a duplicate Android OdinActivity that is about to close
/// (see `OdinActivity.getDartEntrypointFunctionName`). It must do nothing.
@pragma('vm:entry-point')
void odinDuplicateNoop() {}

/// Every font ships in `assets/google_fonts/`, so the app never asks Google
/// for one. A new weight or family needs its file there first.
void useBundledFonts() {
  GoogleFonts.config.allowRuntimeFetching = false;
  LicenseRegistry.addLicense(() async* {
    for (final family in ['Inter', 'JetBrainsMono']) {
      yield LicenseEntryWithLineBreaks([
        family,
      ], await rootBundle.loadString('assets/google_fonts/$family-OFL.txt'));
    }
    for (final family in ['Archivo', 'Onest']) {
      yield LicenseEntryWithLineBreaks([
        family,
      ], await rootBundle.loadString('assets/fonts/$family-OFL.txt'));
    }
  });
}

void main() {
  runZonedGuarded(
    () async {
      WidgetsFlutterBinding.ensureInitialized();
      // Platform AES-GCM (hardware on most devices) instead of pure Dart. The
      // plugin also registers itself; this pins it so nothing swaps it out.
      // ignore: deprecated_member_use
      FlutterCryptography.enable();
      useBundledFonts();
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
  bool _started = false;
  bool _waitingForRoute = false;

  @override
  void initState() {
    super.initState();
    if (!kIsWeb) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _startShareIntake());
    }
  }

  Future<bool> _askOpenCopied() async {
    final context = locator<AppRouter>().navigatorKey.currentContext;
    if (context == null) return false;
    return confirmSheet(
      context,
      hero: const Sticker(StickerArt.link, 112, angle: -4, float: true),
      heroHeight: 100,
      title: 'Open the link you copied?',
      body: 'Odin only reads what you copied if you say yes.',
      yes: 'Open it',
      no: 'No thanks',
      yesFirst: true,
      danger: false,
    );
  }

  // Wait for the first route so HomeRoute sits under a shared UploadRoute.
  void _startShareIntake() {
    if (!mounted || _started) return;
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
    _started = true;
    ClipboardPickup(
      isFirstRun: ClipboardPickup.storedIsFirstRun,
      markDone: ClipboardPickup.storedMarkDone,
      canPrompt: () => router.current.name == HomeRoute.name,
      hosts: {
        'odin.prismwalls.com',
        ?Uri.tryParse(locator<EnvironmentService>().environment.apiUrl)?.host,
      },
      ask: _askOpenCopied,
      open: (text) => router.push(DownloadRoute(initialCode: text)),
      openEmpty: () => router.push(DownloadRoute()),
      notOdin: () => _messenger.currentState?.showSnackBar(
        const SnackBar(content: Text("That isn't an Odin link.")),
      ),
    ).run().catchError((Object e) => logger.d('clipboard pickup: $e'));
    // Only phones queue shares; listening everywhere keeps this testable.
    locator<OdinNotifier>().addListener(_openQueuedShares);
    // The router doesn't notify on pop; its history does.
    router.navigationHistory.addListener(_openQueuedShares);
    if (!Platform.isAndroid && !Platform.isIOS) return;
    void showMessage(String message) {
      _messenger.currentState?.showSnackBar(SnackBar(content: Text(message)));
    }

    _shareIntake = ShareIntake(
      openUpload: (files) {
        openSharedUpload(
          files: files,
          hasForegroundTransfer:
              isSendingNearby || locator<OdinNotifier>().hasForegroundTransfer,
          isOnUploadRoute: router.current.name == UploadRoute.name,
          pushUpload: (f) => router.push(sharedUploadRoute(f)),
          replaceUpload: (f) => router.replace(sharedUploadRoute(f)),
          showMessage: showMessage,
          queue: locator<OdinNotifier>().queueShare,
          addToOpen: addToReadySend,
        );
      },
      showMessage: showMessage,
    )..start();
  }

  /// Opens files shared during a transfer once it is over and the user has
  /// left the upload screen (which may be showing the finished link).
  void _openQueuedShares() {
    final notifier = locator<OdinNotifier>();
    final router = locator<AppRouter>();
    if (notifier.hasForegroundTransfer ||
        notifier.queuedShares.isEmpty ||
        router.current.name == UploadRoute.name) {
      return;
    }
    router.push(sharedUploadRoute(notifier.takeQueuedShares()));
  }

  /// Closes the send screen and everything opened from it (dialogs, the
  /// paywall, the QR code), so one tap always leaves the update gate.
  void _leaveSend(AppRouter router) {
    var left = false;
    router.popUntil((r) {
      if (r.settings.name == UploadRoute.name) {
        left = true;
        return false;
      }
      // Never past Home: a second tap finds the send screen already leaving.
      return r.isFirst || (left && r is PageRoute);
    });
  }

  @override
  void dispose() {
    if (_waitingForRoute) {
      _waitingForRoute = false;
      locator<AppRouter>().removeListener(_startShareIntake);
    }
    _shareIntake?.dispose();
    if (_started) {
      locator<OdinNotifier>().removeListener(_openQueuedShares);
      locator<AppRouter>().navigationHistory.removeListener(_openQueuedShares);
    }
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
      // A too-old app cannot send, but it can still receive.
      builder: (context, child) {
        final app = Theme(
          data: isMobileLayout(context)
              ? Theme.of(context).copyWith(snackBarTheme: phoneSnackBars)
              : Theme.of(context),
          child: child ?? const SizedBox.shrink(),
        );
        if (!context.select<OdinNotifier, bool>((n) => n.updateRequired)) {
          return app;
        }
        // Sending is blocked; receiving is not.
        return ListenableBuilder(
          // The router itself does not notify when a page is popped; its
          // history does.
          listenable: Listenable.merge([
            appRouter,
            appRouter.navigationHistory,
          ]),
          builder: (context, _) => Stack(
            children: [
              app,
              if (appRouter.stack.isNotEmpty &&
                  appRouter.current.name == UploadRoute.name)
                Positioned.fill(
                  child: UpdateRequiredPage(
                    onDismiss: () => _leaveSend(appRouter),
                  ),
                ),
            ],
          ),
        );
      },
      routerConfig: appRouter.config(
        navigatorObservers: () => [AppRouteObserver()],
        deepLinkBuilder: shareLinkDeepLink,
      ),
    );
  }
}

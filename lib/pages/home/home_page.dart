import 'dart:async';

import 'package:auto_route/auto_route.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/svg.dart';
import 'package:odin/constants/app.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/constants/images.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/design/design.dart';
import 'package:odin/design/stickers.dart';
import 'package:odin/pages/download/received_page.dart';
import 'package:odin/pages/links/links.dart';
import 'package:odin/pages/pro/pro_page.dart';
import 'package:odin/pages/upload/view.dart' show addToReadySend;
import 'package:odin/router/router.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/file_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/share_intake.dart';
import 'package:odin/constants/size.dart';
import 'package:odin/utilities/mobile_a11y.dart';
import 'package:odin/utilities/responsive.dart';
import 'package:odin/widgets/pending_uploads_home_section.dart';
import 'package:odin/widgets/support_link.dart';
import 'package:provider/provider.dart';
import 'package:odin/providers/odin_notifier.dart';

part 'widgets/main_container.dart';
part 'widgets/mobile_home.dart';
part 'widgets/bg_illustration.dart';
part 'widgets/primary_button.dart';
part 'widgets/header_title.dart';
part 'widgets/divider.dart';
part 'widgets/secondary_button.dart';

/// The running pick and the page it shows, if any.
Object? _pickInFlight;
Route<Object?>? _pickRoute;
final _abandoned = <_Source>{};

/// Opens the Send picker. On phones a page asks what to send first
/// (the document picker can't reach the photo library or the camera), then
/// shows progress with Cancel while the phone copies the selection. Returns
/// null when the user cancels.
Future<FilePickResult?> pickFilesToSend(
  BuildContext context, {
  bool? isWeb,
}) async {
  if (_pickInFlight != null) {
    final open = _pickRoute;
    if (open == null || !open.isActive || open.isCurrent) return null;
    // A share or link opened a page over that pick: this one replaces it.
    open.navigator?.removeRoute(open);
  }
  final pick = _pickInFlight = Object();
  _pickRoute = null;
  try {
    final picker = locator<FileService>();
    final phone =
        defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.android;
    if ((isWeb ?? kIsWeb) || !phone) {
      return await picker.pickMultipleFiles();
    }
    final rootNav = Navigator.of(context, rootNavigator: true);
    var chosen = false;
    final chooser = RawDialogRoute<_Source>(
      barrierDismissible: false,
      pageBuilder: (_, _, _) => _SourcePicker(
        onPick: (page, source) {
          if (chosen) return; // A double tap must not pop twice.
          chosen = true;
          Navigator.pop(page, source);
        },
      ),
    );
    _pickRoute = chooser;
    final source = await rootNav.push(chooser);
    if (source == null) return null;
    if (_abandoned.contains(source)) {
      return const FilePickResult(errorMessage: stillFinishingMessage);
    }
    return await _runWithGetting(rootNav, picker, source);
  } finally {
    if (identical(_pickInFlight, pick)) {
      _pickInFlight = null;
      _pickRoute = null;
    }
  }
}

Future<FilePickResult?> _runWithGetting(
  NavigatorState rootNav,
  FileService picker,
  _Source source,
) async {
  late final RawDialogRoute<void> route;
  route = RawDialogRoute<void>(
    transitionDuration: Duration.zero,
    barrierDismissible: false,
    barrierColor: Colors.black,
    pageBuilder: (_, _, _) => _Getting(
      source: source,
      progress: picker.progress,
      onCancel: () {
        if (route.isCurrent) rootNav.pop();
      },
    ),
  );
  _pickRoute = route;
  rootNav.push(route);
  final Future<FilePickResult> picking;
  try {
    picking = switch (source) {
      _Source.media => picker.pickMedia(),
      _Source.files => picker.pickMultipleFiles(),
      _Source.folder => picker.pickDirectory(),
      _Source.camera => picker.takePhoto(),
      _Source.video => picker.takeVideo(),
    };
  } catch (_) {
    if (route.isActive) rootNav.removeRoute(route);
    rethrow;
  }
  var givenUp = false;
  final outcome = Completer<FilePickResult?>();
  picking.then(
    (result) {
      _abandoned.remove(source);
      if (givenUp) {
        final files = result.files;
        if (files != null &&
            files.isNotEmpty &&
            locator.isRegistered<OdinNotifier>()) {
          unawaited(
            locator<OdinNotifier>()
                .discardSharedCopies(files)
                .catchError((Object _) {}),
          );
        }
        return;
      }
      if (!outcome.isCompleted) outcome.complete(result);
    },
    onError: (Object error, StackTrace st) {
      _abandoned.remove(source);
      if (givenUp) return;
      if (!outcome.isCompleted) outcome.completeError(error, st);
    },
  );
  route.popped.whenComplete(() {
    if (outcome.isCompleted) return;
    givenUp = true;
    _abandoned.add(source);
    picker.cancelPick();
    outcome.complete(null);
  });
  try {
    final result = await outcome.future;
    if (!givenUp && route.isActive) rootNav.removeRoute(route);
    return result;
  } catch (_) {
    if (route.isActive) rootNav.removeRoute(route);
    rethrow;
  }
}

void showOdinHomeSnackBar(BuildContext context, String message) {
  if (!context.mounted) return;
  final messenger = ScaffoldMessenger.of(context)..hideCurrentSnackBar();
  if (isMobileLayout(context)) {
    messenger.showSnackBar(SnackBar(content: Text(message)));
    return;
  }
  final color = OColor.withContext(context);
  final isDark = Theme.of(context).brightness == Brightness.dark;
  messenger.showSnackBar(
    SnackBar(
      behavior: SnackBarBehavior.floating,
      margin: const EdgeInsets.all(16),
      backgroundColor: isDark
          ? color.cardOnBackground
          : color.lBackgroundContainer,
      content: Text(
        message,
        style: color.textStyle(
          color: isDark ? color.secondary : color.lSecondary,
          fontSize: 14,
          fontWeight: FontWeight.w500,
          height: 1.45,
        ),
      ),
    ),
  );
}

@RoutePage()
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  Future<void> _onSend() => _handle(pickFilesToSend(context));

  Future<void> _onSendFolder() =>
      _handle(locator<FileService>().pickDirectory());

  Future<void> _handle(Future<FilePickResult?> picking) async {
    final pick = await picking;
    if (pick == null || !mounted) return;
    if (pick.errorMessage != null) {
      showOdinHomeSnackBar(context, pick.errorMessage!);
      return;
    }
    final files = pick.files;
    if (files == null || files.isEmpty) return;
    // A share may have opened the upload page while the files were copied.
    final router = locator<AppRouter>();
    final notifier = locator<OdinNotifier>();
    final onUpload =
        router.stack.isNotEmpty && router.current.name == UploadRoute.name;
    openSharedUpload(
      files: files,
      hasForegroundTransfer: onUpload && notifier.hasForegroundTransfer,
      isOnUploadRoute: onUpload,
      pushUpload: (f) => router.push(UploadRoute(uploadFiles: f)),
      replaceUpload: (f) => router.replace(sharedUploadRoute(f)),
      showMessage: (message) => showOdinHomeSnackBar(context, message),
      queue: notifier.queueShare,
      addToOpen: addToReadySend,
    );
  }

  @override
  Widget build(BuildContext context) {
    oApp.currentContext = context;
    final OColor color = OColor.withContext(context);

    return Scaffold(
      backgroundColor: color.background,
      body: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [color.background, color.backgroundContainer],
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
          ),
        ),
        child: isMobileLayout(context)
            ? _MobileBody(onSend: _onSend)
            : _Body(onSend: _onSend, onSendFolder: _onSendFolder),
      ),
    );
  }
}

// ── Desktop layout ──────────────────────────────────────────────────────────

class _Body extends StatelessWidget {
  const _Body({required this.onSend, required this.onSendFolder});

  final VoidCallback onSend;
  final VoidCallback onSendFolder;

  bool get _hasFolderPicker =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux);

  @override
  Widget build(BuildContext context) {
    final OColor color = OColor.withContext(context);

    return desktopClampedTextScale(
      context,
      child: LayoutBuilder(
        builder: (context, box) => SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: box.maxHeight),
            child: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    MainContainer(color: color, onSend: onSend),
                    if (_hasFolderPicker) ...[
                      12.toVerticalSizedBox,
                      TextButton.icon(
                        onPressed: onSendFolder,
                        style: TextButton.styleFrom(
                          minimumSize: const Size(44, 44),
                          foregroundColor: color.secondary,
                        ),
                        icon: const Icon(Icons.folder_open_rounded),
                        label: const Text('Choose a folder'),
                      ),
                    ],
                    32.toVerticalSizedBox,
                    const OrDivider(),
                    SecondaryButton(color: color),
                    16.toVerticalSizedBox,
                    _DesktopPolicyStrip(color: color),
                    32.toVerticalSizedBox,
                    SizedBox(
                      width: 1040.toAutoScaledWidth,
                      child: PendingUploadsHomeSection(
                        color: color,
                        maxListHeight: 220,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Policy line aligned with mobile home; visible copy + semantics for desktop.
class _DesktopPolicyStrip extends StatelessWidget {
  const _DesktopPolicyStrip({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    final billing = _billing;
    // Rebuilds when the server moves the free limit.
    context.select<OdinNotifier, int>((_) => SharingPolicy.free.maxBytes);
    if (billing == null) return _strip(mobilePolicyCopy(null));
    return ValueListenableBuilder(
      valueListenable: billing.currentTier,
      builder: (_, _, _) => _strip(mobilePolicyCopy(billing)),
    );
  }

  Widget _strip(({String text, String label}) copy) {
    final more =
        !(_billing?.isAvailable ?? false) &&
        defaultTargetPlatform != TargetPlatform.iOS;
    return Semantics(
      label: copy.label,
      child: ExcludeSemantics(
        child: Column(
          children: [
            Text(
              copy.text,
              textAlign: TextAlign.center,
              style: color.textStyle(
                color: color.secondaryOnBackground,
                fontSize: 14.toAutoScaledFont,
                fontWeight: FontWeight.w500,
                height: 1.35,
                letterSpacing: 0.12,
              ),
            ),
            if (more)
              Text(
                'Need more? Pro is in the iOS and Android apps.',
                textAlign: TextAlign.center,
                style: color.textStyle(
                  color: color.secondaryOnBackground,
                  fontSize: 14.toAutoScaledFont,
                  fontWeight: FontWeight.w500,
                  height: 1.35,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

BillingService? get _billing =>
    locator.isRegistered<BillingService>() ? locator<BillingService>() : null;

/// The home policy line: this user's limits.
({String text, String label}) mobilePolicyCopy(BillingService? billing) {
  final tier = billing?.tier ?? SharingPolicy.free;
  final longest = SharingPolicy.expiryLabel(tier.expiryDays.last);
  if (tier.isPaid) {
    return (
      text: 'Odin Pro: up to ${tier.maxLabel}, links last up to $longest.',
      label:
          'Odin Pro. Upload up to ${tier.maxLabel}. Links last up to $longest.',
    );
  }
  return (
    text:
        'Free: up to ${tier.maxLabel}, links last '
        '${SharingPolicy.expiryLabel(1)}.',
    label:
        'Free uploads: up to ${tier.maxLabel}. Links last '
        '${SharingPolicy.expiryLabel(1)}.',
  );
}

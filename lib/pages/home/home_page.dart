import 'package:auto_route/auto_route.dart';
import 'package:flutter/cupertino.dart'
    show
        CupertinoActionSheet,
        CupertinoActionSheetAction,
        showCupertinoModalPopup;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/svg.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:odin/constants/app.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/constants/images.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/pages/pro/pro_page.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/file_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/constants/size.dart';
import 'package:odin/utilities/mobile_a11y.dart';
import 'package:odin/utilities/responsive.dart';
import 'package:odin/widgets/pending_uploads_home_section.dart';
import 'package:provider/provider.dart';
import 'package:odin/providers/odin_notifier.dart';

part 'widgets/main_container.dart';
part 'widgets/bg_illustration.dart';
part 'widgets/primary_button.dart';
part 'widgets/header_title.dart';
part 'widgets/divider.dart';
part 'widgets/secondary_button.dart';

bool _pickFilesInFlight = false;

/// Opens the Send picker. On iOS, the document picker can't reach the photo
/// library or the camera, so an action sheet offers them first. Returns null
/// when the user cancels the sheet.
Future<FilePickResult?> pickFilesToSend(
  BuildContext context, {
  bool? isWeb,
}) async {
  if (_pickFilesInFlight) return null;
  _pickFilesInFlight = true;
  try {
    final picker = locator<FileService>();
    if ((isWeb ?? kIsWeb) || defaultTargetPlatform != TargetPlatform.iOS) {
      return await picker.pickMultipleFiles();
    }
    var chosen = false;
    void choose(
      BuildContext sheet, [
      Future<FilePickResult> Function()? action,
    ]) {
      if (chosen) return;
      chosen = true;
      Navigator.pop(sheet, action);
    }

    final source =
        await showCupertinoModalPopup<Future<FilePickResult> Function()>(
          context: context,
          builder: (sheet) => CupertinoActionSheet(
            actions: [
              CupertinoActionSheetAction(
                onPressed: () => choose(sheet, picker.pickMedia),
                child: const Text('Photo Library'),
              ),
              CupertinoActionSheetAction(
                onPressed: () => choose(sheet, picker.takePhoto),
                child: const Text('Take Photo'),
              ),
              CupertinoActionSheetAction(
                onPressed: () => choose(sheet, picker.pickMultipleFiles),
                child: const Text('Choose Files'),
              ),
            ],
            cancelButton: CupertinoActionSheetAction(
              isDefaultAction: true,
              onPressed: () => choose(sheet),
              child: const Text('Cancel'),
            ),
          ),
        );
    if (source == null) return null;
    return await source();
  } finally {
    _pickFilesInFlight = false;
  }
}

void showOdinHomeSnackBar(BuildContext context, String message) {
  if (!context.mounted) return;
  final color = OColor.withContext(context);
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final snackBg = isDark ? color.cardOnBackground : color.lBackgroundContainer;
  final snackFg = isDark ? color.secondary : color.lSecondary;
  ScaffoldMessenger.of(context).hideCurrentSnackBar();
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      behavior: SnackBarBehavior.floating,
      margin: const EdgeInsets.all(16),
      backgroundColor: snackBg,
      content: Text(
        message,
        style: color.textStyle(
          color: snackFg,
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
  Future<void> _onSend() async {
    final pick = await pickFilesToSend(context);
    if (pick == null || !mounted) return;
    if (pick.errorMessage != null) {
      showOdinHomeSnackBar(context, pick.errorMessage!);
      return;
    }
    final files = pick.files;
    if (files != null && files.isNotEmpty) {
      locator<AppRouter>().push(UploadRoute(uploadFiles: files));
    }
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
            ? _MobileBody(color: color, onSend: _onSend)
            : _Body(onSend: _onSend),
      ),
    );
  }
}

// ── Desktop layout (unchanged) ──────────────────────────────────────────────

class _Body extends StatelessWidget {
  const _Body({required this.onSend});

  final VoidCallback onSend;

  @override
  Widget build(BuildContext context) {
    final OColor color = OColor.withContext(context);

    return desktopClampedTextScale(
      context,
      child: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            MainContainer(color: color, onSend: onSend),
            54.toVerticalSizedBox,
            const OrDivider(),
            SecondaryButton(color: color),
            16.toVerticalSizedBox,
            _DesktopPolicyStrip(color: color),
            32.toVerticalSizedBox,
            SizedBox(
              width: 1040.toAutoScaledWidth,
              child: PendingUploadsHomeSection(
                color: color,
                compact: false,
                maxListHeight: 220,
              ),
            ),
          ],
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
    if (billing == null) return _strip(mobilePolicyCopy(null));
    return ValueListenableBuilder(
      valueListenable: billing.currentTier,
      builder: (_, _, _) => _strip(mobilePolicyCopy(billing)),
    );
  }

  Widget _strip(({String text, String label}) copy) {
    return Semantics(
      label: copy.label,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          ExcludeSemantics(
            child: Text(
              copy.text,
              textAlign: TextAlign.center,
              style: color.textStyle(
                color: color.secondaryOnBackground,
                fontSize: 13.toAutoScaledFont,
                fontWeight: FontWeight.w500,
                height: 1.35,
                letterSpacing: 0.12,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ── Mobile layout ────────────────────────────────────────────────────────────

class _MobileBody extends StatelessWidget {
  const _MobileBody({required this.color, required this.onSend});

  final OColor color;
  final VoidCallback onSend;

  void _onReceive() {
    locator<AppRouter>().push(DownloadRoute());
  }

  @override
  Widget build(BuildContext context) {
    return mobileClampedTextScale(
      context,
      child: Stack(
        fit: StackFit.expand,
        clipBehavior: Clip.none,
        children: [
          Positioned(
            bottom: 40,
            right: 0,
            child: IgnorePointer(
              child: Opacity(
                opacity: 0.36,
                child: Image.asset(
                  oImage.odinBG,
                  width: MediaQuery.sizeOf(context).width * 0.85,
                  fit: BoxFit.contain,
                  excludeFromSemantics: true,
                ),
              ),
            ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const SizedBox(height: 12),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(
                        child: Text(
                          'odin',
                          style: GoogleFonts.inter(
                            color: color.primary,
                            fontSize: 18,
                            fontWeight: FontWeight.w900,
                            letterSpacing: 0.5,
                          ),
                        ),
                      ),
                      if (_billing?.isAvailable ?? false)
                        mobileToolbarIconButton(
                          context: context,
                          tooltip: 'Odin Pro',
                          onPressed: () => ProPage.open(context),
                          icon: Icon(
                            Icons.workspace_premium_outlined,
                            size: 24,
                            color: color.secondaryOnBackground,
                          ),
                        ),
                      _MobilePendingUploadsAction(color: color),
                    ],
                  ),
                  const Spacer(),
                  Text(
                    'Open-source\neasy file\nsharing for\neveryone.',
                    style: GoogleFonts.inter(
                      color: color.secondary,
                      fontSize: 40,
                      fontWeight: FontWeight.w900,
                      height: 1.1,
                      letterSpacing: -0.5,
                    ),
                  ),
                  const Spacer(flex: 2),
                  _MobilePrimaryButton(color: color, onPressed: onSend),
                  const SizedBox(height: 12),
                  _MobileSecondaryButton(color: color, onPressed: _onReceive),
                  const SizedBox(height: 10),
                  _MobilePolicyStrip(color: color),
                  const SizedBox(height: 16),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

Future<void> showMobilePendingUploadsSheet(
  BuildContext context, {
  required OColor color,
}) async {
  if (!MediaQuery.disableAnimationsOf(context)) {
    HapticFeedback.lightImpact();
  }
  if (!context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: color.background,
    barrierColor: Colors.black.withValues(alpha: 0.5),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    clipBehavior: Clip.antiAlias,
    builder: (ctx) {
      final mq = MediaQuery.of(ctx);
      final listMaxH = (mq.size.height * 0.55).clamp(240.0, 480.0);
      final bottomInset = mq.padding.bottom;
      return Padding(
        padding: EdgeInsets.fromLTRB(20, 10, 12, 20 + bottomInset),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: color.secondaryOnBackground.withValues(alpha: 0.25),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 16),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Your uploads',
                        style: GoogleFonts.inter(
                          color: color.secondary,
                          fontSize: 20,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.35,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'Delete early or copy a share link.',
                        style: GoogleFonts.inter(
                          color: color.secondaryOnBackground,
                          fontSize: 13,
                          height: 1.35,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  tooltip: 'Close',
                  style: IconButton.styleFrom(
                    foregroundColor: color.secondaryOnBackground,
                    minimumSize: const Size(48, 48),
                  ),
                  icon: const Icon(Icons.close_rounded, size: 24),
                ),
              ],
            ),
            const SizedBox(height: 12),
            PendingUploadsHomeSection(
              color: color,
              showHeader: false,
              maxListHeight: listMaxH,
            ),
          ],
        ),
      );
    },
  );
}

class _MobilePendingUploadsAction extends StatelessWidget {
  const _MobilePendingUploadsAction({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    return Consumer<OdinNotifier>(
      builder: (context, pending, _) {
        final n = pending.pendingItems.length;
        final icon = Icon(
          Icons.upload_outlined,
          size: 24,
          color: n > 0 ? color.primary : color.secondaryOnBackground,
        );
        return mobileToolbarIconButton(
          context: context,
          tooltip: n == 0 ? 'Your uploads' : 'Your uploads, $n active',
          onPressed: () {
            showMobilePendingUploadsSheet(context, color: color);
          },
          icon: icon,
        );
      },
    );
  }
}

BillingService? get _billing =>
    locator.isRegistered<BillingService>() ? locator<BillingService>() : null;

/// The home policy line: limits, and that Pro exists where it can be bought.
({String text, String label}) mobilePolicyCopy(BillingService? billing) {
  final tier = billing?.tier ?? SharingPolicy.free;
  final longest = SharingPolicy.expiryLabel(tier.expiryDays.last);
  if (tier.isPaid) {
    return (
      text: 'Odin Pro: ${tier.maxLabel}, up to $longest',
      label:
          'Odin Pro. Upload up to ${tier.maxLabel}. Links last up to $longest.',
    );
  }
  if (billing?.isAvailable ?? false) {
    return (
      text: 'Free: 100 MB, 24 hours · Pro: 5 GB, up to 30 days',
      label:
          'Free uploads: up to 100 MB, links last 24 hours. '
          'Odin Pro: up to 5 GB, links last up to 30 days.',
    );
  }
  return (
    text:
        '${SharingPolicy.fileLifetimeHours}h expiry · ${SharingPolicy.maxUploadShortLabel} max',
    label:
        'Files expire after ${SharingPolicy.fileLifetimeHours} hours. '
        'Maximum upload size ${SharingPolicy.maxUploadShortLabel}.',
  );
}

/// Single muted line; full wording in [Semantics] for screen readers.
class _MobilePolicyStrip extends StatelessWidget {
  const _MobilePolicyStrip({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    final billing = _billing;
    if (billing == null) return _strip(mobilePolicyCopy(null));
    return ValueListenableBuilder(
      valueListenable: billing.currentTier,
      builder: (_, _, _) => _strip(mobilePolicyCopy(billing)),
    );
  }

  Widget _strip(({String text, String label}) copy) {
    return Semantics(
      label: copy.label,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Flexible(
            child: ExcludeSemantics(
              child: Text(
                copy.text,
                textAlign: TextAlign.center,
                style: GoogleFonts.inter(
                  color: color.secondaryOnBackground,
                  fontSize: 12,
                  fontWeight: FontWeight.w400,
                  height: 1.25,
                  letterSpacing: 0.15,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MobilePrimaryButton extends StatelessWidget {
  const _MobilePrimaryButton({required this.color, required this.onPressed});

  final OColor color;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      height: 56,
      child: ElevatedButton(
        onPressed: () {
          HapticFeedback.lightImpact();
          onPressed();
        },
        style: ElevatedButton.styleFrom(
          backgroundColor: color.primary,
          foregroundColor: Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          elevation: 0,
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              'Send files',
              style: GoogleFonts.inter(
                color: Colors.white,
                fontSize: 17,
                fontWeight: FontWeight.w700,
              ),
            ),
            SvgPicture.asset(
              oImage.arrowRight,
              width: 20,
              height: 20,
              colorFilter: const ColorFilter.mode(
                Colors.white,
                BlendMode.srcIn,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MobileSecondaryButton extends StatelessWidget {
  const _MobileSecondaryButton({required this.color, required this.onPressed});

  final OColor color;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      height: 56,
      child: ElevatedButton(
        onPressed: () {
          HapticFeedback.selectionClick();
          onPressed();
        },
        style: ElevatedButton.styleFrom(
          backgroundColor: color.cardOnBackground,
          foregroundColor: color.secondary,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          elevation: 0,
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              'Receive files',
              style: GoogleFonts.inter(
                color: color.secondary,
                fontSize: 17,
                fontWeight: FontWeight.w700,
              ),
            ),
            SvgPicture.asset(
              oImage.cloudDownload,
              width: 20,
              height: 20,
              colorFilter: ColorFilter.mode(color.secondary, BlendMode.srcIn),
            ),
          ],
        ),
      ),
    );
  }
}

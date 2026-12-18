import 'dart:io';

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
import 'package:odin/pages/pro/paywall_sheet.dart';
import 'package:odin/pages/pro/pro_page.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/file_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/constants/size.dart';
import 'package:odin/utilities/byte_formatter.dart';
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

/// Opens the Send picker. On phones an action sheet asks what to send first
/// (the document picker can't reach the photo library or the camera). Returns
/// null when the user cancels. [onBusy] is true while the chosen picker works.
Future<FilePickResult?> pickFilesToSend(
  BuildContext context, {
  bool? isWeb,
  ValueChanged<bool>? onBusy,
}) async {
  if (_pickFilesInFlight) return null;
  _pickFilesInFlight = true;
  try {
    final picker = locator<FileService>();
    final phone =
        defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.android;
    if ((isWeb ?? kIsWeb) || !phone) {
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
            title: const Text('What do you want to send?'),
            actions: [
              CupertinoActionSheetAction(
                onPressed: () => choose(sheet, picker.pickMedia),
                child: const Text('Photos and videos'),
              ),
              CupertinoActionSheetAction(
                onPressed: () => choose(sheet, picker.takePhoto),
                child: const Text('Take a photo'),
              ),
              CupertinoActionSheetAction(
                onPressed: () => choose(sheet, picker.pickMultipleFiles),
                child: const Text('Files'),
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
    onBusy?.call(true);
    try {
      return await source();
    } finally {
      onBusy?.call(false);
    }
  } finally {
    _pickFilesInFlight = false;
  }
}

/// Bytes in [files]; folders are walked. Unreadable paths count as 0 (the
/// upload reports them itself). Plain files use a sync stat, which is cheap.
Future<({int total, bool complete})> _totalBytes(List<File> files) async {
  var total = 0;
  var complete = true;
  for (final f in files) {
    try {
      if (FileSystemEntity.typeSync(f.path) == FileSystemEntityType.directory) {
        await for (final e in Directory(
          f.path,
        ).list(recursive: true, followLinks: false)) {
          if (e is File) total += await e.length();
        }
      } else {
        total += f.lengthSync();
      }
    } on Object {
      complete = false;
      continue;
    }
  }
  return (total: total, complete: complete);
}

/// Checks [files] against the user's plan before the Upload page opens. Over
/// the limit: says so, offers the paywall to free users, and returns false
/// unless they end up with a plan that fits.
Future<bool> checkSendSize(BuildContext context, List<File> files) async {
  final cached = knownUploadBytes[files];
  final int total;
  if (cached != null) {
    total = cached;
  } else {
    final measured = await _totalBytes(files);
    total = measured.total;
    if (measured.complete) knownUploadBytes[files] = total;
  }
  // Free-sized shares never wait on RevenueCat.
  if (total <= SharingPolicy.free.maxBytes) return true;
  final billing = _billing;
  final canBuy = billing?.isAvailable ?? false;
  if (canBuy && !billing!.tierConfirmed) await billing.configure();
  final tier = billing?.tier ?? SharingPolicy.free;
  if (total <= tier.maxBytes) return true;
  if (!context.mounted) return false;
  final plan = tier.isPaid ? 'Odin Pro' : 'Free';
  showOdinHomeSnackBar(
    context,
    "That's ${formatBytes(total, 0)}. $plan sends up to ${tier.maxLabel}."
    '${canBuy && !tier.isPaid ? '' : ' Choose fewer files.'}',
  );
  if (!canBuy || tier.isPaid) return false;
  // True also for "Send anyway" when plans can't load: the server decides.
  final ok = await showPaywall(context, billing: billing, neededBytes: total);
  if (ok) sizeCleared[files] = true;
  return ok;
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
  bool _busy = false;

  Future<void> _onSend() => _handle(
    pickFilesToSend(
      context,
      onBusy: (b) {
        if (mounted) setState(() => _busy = b);
      },
    ),
  );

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
    if (!await checkSendSize(context, files) || !mounted) return;
    locator<AppRouter>().push(UploadRoute(uploadFiles: files));
  }

  @override
  Widget build(BuildContext context) {
    oApp.currentContext = context;
    final OColor color = OColor.withContext(context);

    return Scaffold(
      backgroundColor: color.background,
      body: Stack(
        children: [
          Positioned.fill(
            child: Container(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [color.background, color.backgroundContainer],
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                ),
              ),
              child: isMobileLayout(context)
                  ? _MobileBody(color: color, onSend: _onSend)
                  : _Body(onSend: _onSend, onSendFolder: _onSendFolder),
            ),
          ),
          if (_busy)
            Positioned.fill(
              child: ColoredBox(
                color: Colors.black.withValues(alpha: 0.35),
                child: Center(
                  child: Semantics(
                    label: 'Getting your files',
                    child: const CircularProgressIndicator(),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

// ── Desktop layout (unchanged) ──────────────────────────────────────────────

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
                        compact: false,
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
            child: LayoutBuilder(
              builder: (context, box) => SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: box.maxHeight),
                  child: IntrinsicHeight(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const SizedBox(height: 12),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Text(
                              'odin',
                              maxLines: 1,
                              softWrap: false,
                              style: GoogleFonts.inter(
                                color: color.primary,
                                fontSize: 18,
                                fontWeight: FontWeight.w900,
                                letterSpacing: 0.5,
                              ),
                            ),
                            const SizedBox(width: 8),
                            // Wraps under itself with large system text.
                            Expanded(
                              child: Wrap(
                                alignment: WrapAlignment.end,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  if (_billing?.isAvailable ?? false)
                                    _HeaderTextButton(
                                      color: color,
                                      label: 'Pro',
                                      tooltip: 'Odin Pro',
                                      onPressed: () => ProPage.open(context),
                                    ),
                                  _MobilePendingUploadsAction(color: color),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const Spacer(),
                        Text(
                          'Send big files to anyone',
                          style: GoogleFonts.inter(
                            color: color.secondary,
                            fontSize: 38,
                            fontWeight: FontWeight.w900,
                            height: 1.1,
                            letterSpacing: -0.5,
                          ),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          'Photos, videos and folders. Encrypted, no account. '
                          'They open it in a browser.',
                          style: GoogleFonts.inter(
                            color: color.secondaryOnBackground,
                            fontSize: 16,
                            height: 1.4,
                          ),
                        ),
                        const Spacer(flex: 2),
                        PendingUploadsHomeSection(
                          color: color,
                          showHeader: false,
                          hideWhenEmpty: true,
                          limit: 2,
                          maxListHeight: 220,
                        ),
                        const SizedBox(height: 12),
                        _MobilePrimaryButton(color: color, onPressed: onSend),
                        const SizedBox(height: 12),
                        _MobileSecondaryButton(
                          color: color,
                          onPressed: _onReceive,
                        ),
                        const SizedBox(height: 10),
                        _MobilePolicyStrip(color: color),
                        const SizedBox(height: 16),
                      ],
                    ),
                  ),
                ),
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
                        'Share a link again, or delete it before it expires.',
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
        return _HeaderTextButton(
          color: color,
          label: n == 0 ? 'Your uploads' : 'Your uploads ($n)',
          highlight: n > 0,
          onPressed: () => showMobilePendingUploadsSheet(context, color: color),
        );
      },
    );
  }
}

class _HeaderTextButton extends StatelessWidget {
  const _HeaderTextButton({
    required this.color,
    required this.label,
    required this.onPressed,
    this.tooltip,
    this.highlight = false,
  });

  final OColor color;
  final String label;
  final String? tooltip;
  final bool highlight;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final button = TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        minimumSize: const Size(44, 44),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        foregroundColor: highlight
            ? color.primary
            : color.secondaryOnBackground,
      ),
      child: Text(
        label,
        style: GoogleFonts.inter(fontSize: 14, fontWeight: FontWeight.w700),
      ),
    );
    return tooltip == null ? button : Tooltip(message: tooltip!, child: button);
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
                  fontSize: 14,
                  fontWeight: FontWeight.w400,
                  height: 1.3,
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
    // A minimum, not a fixed height: large system text must grow it.
    return ConstrainedBox(
      constraints: const BoxConstraints(
        minWidth: double.infinity,
        minHeight: 56,
      ),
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
            Expanded(
              child: Text(
                'Send files',
                style: GoogleFonts.inter(
                  color: Colors.white,
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                ),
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
    // A minimum, not a fixed height: large system text must grow it.
    return ConstrainedBox(
      constraints: const BoxConstraints(
        minWidth: double.infinity,
        minHeight: 68,
      ),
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
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Receive files',
                    style: GoogleFonts.inter(
                      color: color.secondary,
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Text(
                    'I have a link or 5 words',
                    style: GoogleFonts.inter(
                      color: color.secondaryOnBackground,
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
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

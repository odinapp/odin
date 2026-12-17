import 'dart:async';
import 'dart:io';

import 'package:auto_route/auto_route.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/svg.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:intl/intl.dart';
import 'package:odin/constants/app.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/constants/images.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/pages/pro/paywall_sheet.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:odin/router/router.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/widgets/keep_transfer_on_back.dart';
import 'package:odin/constants/size.dart';
import 'package:odin/utilities/byte_formatter.dart';
import 'package:odin/utilities/networking.dart';
import 'package:odin/utilities/mobile_a11y.dart';
import 'package:odin/utilities/responsive.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart' as share_plus;
import 'package:wakelock_plus/wakelock_plus.dart';

part 'widgets/main_container.dart';
part 'widgets/back_button.dart';
part 'widgets/cross_button.dart';
part 'widgets/header_text.dart';
part 'widgets/info_text.dart';
part 'widgets/progress_bar.dart';
part 'widgets/success_body.dart';
part 'widgets/failure_body.dart';
part 'widgets/share_details.dart';

String _fileBaseName(String path) => path.split(RegExp(r'[/\\]')).last;

/// Set once the page starts leaving, so a double tap pops only once.
bool _leaving = false;

void _snack(ScaffoldMessengerState messenger, OColor color, String text) {
  messenger.showSnackBar(
    SnackBar(
      content: Text(
        text,
        style: GoogleFonts.inter(
          color: color.secondary,
          fontSize: 14,
          fontWeight: FontWeight.w500,
        ),
      ),
      backgroundColor: color.cardOnBackground,
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      duration: const Duration(seconds: 4),
    ),
  );
}

/// Back (arrow or system): a running upload keeps going in the background.
void _leaveRunning(ScaffoldMessengerState? messenger, OColor color) {
  if (_leaving) return;
  _leaving = true;
  final notifier = locator<OdinNotifier>();
  if (notifier.apiStatus != ApiStatus.loading) return;
  notifier.leaveUpload();
  if (messenger != null) {
    _snack(messenger, color, 'Still sending. Find it under Your uploads.');
  }
}

void _leave(BuildContext context) {
  if (_leaving) return;
  _leaveRunning(
    ScaffoldMessenger.maybeOf(context),
    OColor.withContext(context),
  );
  locator<AppRouter>().pop();
}

/// Cancel is the one destructive action, so it asks first.
Future<void> _confirmCancel(BuildContext context) async {
  if (_leaving) return;
  final color = OColor.withContext(context);
  final sure = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: color.cardOnBackground,
      title: Text(
        'Cancel this upload?',
        style: GoogleFonts.inter(
          color: color.secondary,
          fontWeight: FontWeight.w700,
        ),
      ),
      content: Text(
        "You'll need to send the files again.",
        style: GoogleFonts.inter(color: color.secondaryOnBackground),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('Keep sending'),
        ),
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('Cancel upload'),
        ),
      ],
    ),
  );
  if (sure != true || _leaving) return;
  _leaving = true;
  unawaited(locator<OdinNotifier>().cancelUpload());
  locator<AppRouter>().pop();
}

/// Scrolls when the screen is short (landscape), fills it when it is tall.
class _ScrollFill extends StatelessWidget {
  const _ScrollFill({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraints.maxHeight),
          child: IntrinsicHeight(child: child),
        ),
      ),
    );
  }
}

@RoutePage()
class UploadPage extends StatefulWidget {
  const UploadPage({super.key, required this.uploadFiles});

  final List<File> uploadFiles;

  @override
  State<UploadPage> createState() => _UploadPageState();
}

class _UploadPageState extends State<UploadPage> {
  bool _started = false;
  bool _declined = false;
  bool _awake = false;
  ScaffoldMessengerState? _messenger;
  late final OdinNotifier _notifier = locator<OdinNotifier>();

  @override
  void initState() {
    super.initState();
    _leaving = false;
    _notifier.resetUpload(widget.uploadFiles);
    _notifier.addListener(_syncWakelock);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _uploadFiles();
    });
  }

  @override
  void dispose() {
    _notifier.removeListener(_syncWakelock);
    _setAwake(false);
    super.dispose();
  }

  /// Keeps the screen on while the upload runs on a phone.
  void _syncWakelock() =>
      _setAwake(_started && _notifier.apiStatus == ApiStatus.loading);

  void _setAwake(bool on) {
    if (on == _awake || kIsWeb) return;
    if (defaultTargetPlatform != TargetPlatform.iOS &&
        defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    _awake = on;
    unawaited(
      (on ? WakelockPlus.enable() : WakelockPlus.disable()).catchError((_) {}),
    );
  }

  Future<void> _uploadFiles() async {
    final needed = await _blockedBytes(widget.uploadFiles);
    if (!mounted) return;
    if (needed != null) {
      // Like cancelling the picker: back home, nothing uploaded.
      setState(() => _declined = true);
      final messenger = ScaffoldMessenger.maybeOf(context);
      if (messenger != null) {
        _snack(
          messenger,
          OColor.withContext(context),
          'That is ${formatBytes(needed, 0)}. Free sends up to '
          '${SharingPolicy.free.maxLabel}. Choose fewer files or get Pro.',
        );
      }
      _leaving = true;
      locator<AppRouter>().pop();
      return;
    }
    setState(() => _started = true);
    _syncWakelock();
    await _notifier.upload(widget.uploadFiles);
  }

  /// A free user over the free limit sees the paywall first. Null when the
  /// upload may start; otherwise the size they could not send.
  Future<int?> _blockedBytes(List<File> files) async {
    if (!locator.isRegistered<BillingService>()) return null;
    final billing = locator<BillingService>();
    if (!billing.isAvailable) return null;
    await billing.configure();
    if (billing.tier.isPaid) return null;
    var total = 0;
    try {
      for (final f in files) {
        total += await f.length();
      }
    } on Object {
      return null; // The upload reports unreadable files itself.
    }
    if (total <= SharingPolicy.free.maxBytes || !mounted) return null;
    final ok = await showPaywall(context, billing: billing, neededBytes: total);
    return ok ? null : total;
  }

  @override
  Widget build(BuildContext context) {
    oApp.currentContext = context;
    final OColor color = OColor.withContext(context);
    final mobile = isMobileLayout(context);
    _messenger = ScaffoldMessenger.maybeOf(context);

    return KeepTransferOnBack(
      child: PopScope(
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) _leaveRunning(_messenger, color);
        },
        child: Scaffold(
          backgroundColor: color.background,
          body: Container(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [color.background, color.backgroundContainer],
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
              ),
            ),
            child: () {
              // Nothing moves while the page leaves after a declined paywall.
              if (_declined) return const SizedBox.expand();
              final notifier = Provider.of<OdinNotifier>(context);
              if (!_started) {
                return mobile
                    ? _MobileLoadingBody(color: color, waiting: true)
                    : const _Body();
              }
              switch (notifier.apiStatus) {
                case ApiStatus.init:
                case ApiStatus.loading:
                  return mobile
                      ? _MobileLoadingBody(color: color)
                      : const _Body();
                case ApiStatus.failed:
                  return mobile
                      ? _MobileFailedBody(color: color)
                      : const _FailedBody();
                case ApiStatus.success:
                  if (notifier.uploadResult == null) {
                    return mobile
                        ? _MobileLoadingBody(color: color)
                        : const _Body();
                  }
                  return mobile
                      ? _MobileSuccessBody(color: color)
                      : const _SuccessBody();
                default:
                  return mobile
                      ? _MobileLoadingBody(color: color)
                      : const _Body();
              }
            }(),
          ),
        ),
      ),
    );
  }
}

// ── Desktop bodies ───────────────────────────────────────────────────────────

class _Body extends StatelessWidget {
  const _Body();

  @override
  Widget build(BuildContext context) {
    final OColor color = OColor.withContext(context);
    return Center(child: MainContainer(color: color));
  }
}

class _FailedBody extends StatelessWidget {
  const _FailedBody();

  @override
  Widget build(BuildContext context) {
    final OColor color = OColor.withContext(context);
    return Center(child: FailedBody(color: color));
  }
}

class _SuccessBody extends StatelessWidget {
  const _SuccessBody();

  @override
  Widget build(BuildContext context) {
    final OColor color = OColor.withContext(context);
    return Center(child: SuccessBody(color: color));
  }
}

// ── Mobile: Loading ──────────────────────────────────────────────────────────

class _MobileLoadingBody extends StatelessWidget {
  const _MobileLoadingBody({required this.color, this.waiting = false});

  final OColor color;

  /// The upload has not started yet.
  final bool waiting;

  @override
  Widget build(BuildContext context) {
    final notifier = Provider.of<OdinNotifier>(context);
    final fileName = notifier.selectedFiles.isNotEmpty
        ? (notifier.selectedFiles.length == 1
              ? _fileBaseName(notifier.selectedFiles.first.path)
              : '${_fileBaseName(notifier.selectedFiles.first.path)} + ${notifier.selectedFiles.length - 1} more')
        : '';
    final fileSize = notifier.selectedFiles.isNotEmpty
        ? formatBytes(notifier.selectedFilesSize, 0)
        : '';

    return mobileClampedTextScale(
      context,
      child: SafeArea(
        child: _ScrollFill(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: 16),
                mobileToolbarIconButton(
                  context: context,
                  onPressed: () => _leave(context),
                  tooltip: 'Back',
                  icon: SvgPicture.asset(
                    oImage.arrowLeft,
                    width: 20,
                    height: 20,
                    colorFilter: ColorFilter.mode(
                      color.secondaryOnBackground,
                      BlendMode.srcIn,
                    ),
                  ),
                ),
                const Spacer(),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    uploadPhaseText(notifier.uploadPhase),
                    style: GoogleFonts.inter(
                      color: color.secondary,
                      fontSize: 30,
                      fontWeight: FontWeight.w900,
                      height: 1.15,
                      letterSpacing: -0.5,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                if (fileName.isNotEmpty)
                  Text(
                    fileName,
                    style: GoogleFonts.inter(
                      color: color.secondaryOnBackground,
                      fontSize: 15,
                      fontWeight: FontWeight.w400,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                if (fileSize.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    fileSize,
                    style: GoogleFonts.inter(
                      color: color.secondaryOnBackground,
                      fontSize: 13,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ],
                const Spacer(),
                Text(
                  'Encrypted on this device before it leaves. Only people '
                  'with the link or code can open it.',
                  style: GoogleFonts.inter(
                    color: color.secondaryOnBackground,
                    fontSize: 14,
                    fontWeight: FontWeight.w400,
                    height: 1.5,
                  ),
                ),
                const SizedBox(height: 24),
                _UploadBar(color: color, waiting: waiting),
                const SizedBox(height: 12),
                _TransferInfo(color: color),
                const SizedBox(height: 32),
                SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: OutlinedButton(
                    onPressed: () => _confirmCancel(context),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: color.secondaryOnBackground,
                      side: BorderSide(
                        color: color.secondaryOnBackground.withValues(
                          alpha: 0.2,
                        ),
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    child: Text(
                      'Cancel',
                      style: GoogleFonts.inter(
                        color: color.secondaryOnBackground,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 24),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ── Mobile: Success ──────────────────────────────────────────────────────────

class _MobileSuccessBody extends StatelessWidget {
  const _MobileSuccessBody({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    final notifier = Provider.of<OdinNotifier>(context);
    final result = notifier.uploadResult!;

    return mobileClampedTextScale(
      context,
      child: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(height: 16),
              mobileToolbarIconButton(
                context: context,
                onPressed: () => _leave(context),
                tooltip: 'Back',
                icon: SvgPicture.asset(
                  oImage.arrowLeft,
                  width: 20,
                  height: 20,
                  colorFilter: ColorFilter.mode(
                    color.secondaryOnBackground,
                    BlendMode.srcIn,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Text(
                'Your link is ready',
                style: GoogleFonts.inter(
                  color: color.secondary,
                  fontSize: 28,
                  fontWeight: FontWeight.w900,
                  letterSpacing: -0.3,
                ),
              ),
              const SizedBox(height: 20),
              ShareDetails(
                color: color,
                result: result,
                linkBase: notifier.linkBase,
                fileCount: notifier.selectedFiles.length,
                totalBytes: notifier.selectedFilesSize,
                onSendMore: () => locator<AppRouter>().pop(),
              ),
              const SizedBox(height: 24),
            ],
          ),
        ),
      ),
    );
  }
}

// ── Mobile: Failed ───────────────────────────────────────────────────────────

class _MobileFailedBody extends StatelessWidget {
  const _MobileFailedBody({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    final notifier = Provider.of<OdinNotifier>(context);
    final failure = notifier.uploadFailure;

    return mobileClampedTextScale(
      context,
      child: SafeArea(
        child: _ScrollFill(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: 16),
                mobileToolbarIconButton(
                  context: context,
                  onPressed: () => _leave(context),
                  tooltip: 'Back',
                  icon: SvgPicture.asset(
                    oImage.arrowLeft,
                    width: 20,
                    height: 20,
                    colorFilter: ColorFilter.mode(
                      color.secondaryOnBackground,
                      BlendMode.srcIn,
                    ),
                  ),
                ),
                const Spacer(),
                Center(
                  child: Image.asset(
                    oImage.faliure,
                    width: 120,
                    height: 120,
                    excludeFromSemantics: true,
                  ),
                ),
                const SizedBox(height: 24),
                Center(
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      uploadFailureTitle(failure),
                      textAlign: TextAlign.center,
                      style: GoogleFonts.inter(
                        color: color.secondary,
                        fontSize: 28,
                        fontWeight: FontWeight.w900,
                        letterSpacing: -0.3,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Center(
                  child: Text(
                    uploadFailureMessage(
                      failure,
                      percent: notifier.progressPercentage,
                      bytes: notifier.selectedFilesSize,
                    ),
                    textAlign: TextAlign.center,
                    style: GoogleFonts.inter(
                      color: color.secondaryOnBackground,
                      fontSize: 14,
                      height: 1.5,
                    ),
                  ),
                ),
                const Spacer(),
                _FailureActions(color: color),
                const SizedBox(height: 24),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

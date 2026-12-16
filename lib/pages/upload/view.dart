import 'dart:async';
import 'dart:io';

import 'package:auto_route/auto_route.dart';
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

@RoutePage()
class UploadPage extends StatefulWidget {
  const UploadPage({super.key, required this.uploadFiles});

  final List<File> uploadFiles;

  @override
  State<UploadPage> createState() => _UploadPageState();
}

class _UploadPageState extends State<UploadPage> {
  bool _started = false;

  @override
  void initState() {
    super.initState();
    locator<OdinNotifier>().resetUpload(widget.uploadFiles);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() => _started = true);
      _uploadFiles();
    });
  }

  Future<void> _uploadFiles() async {
    if (!await _hasTierFor(widget.uploadFiles)) {
      // Like cancelling the picker: back home, nothing uploaded.
      if (mounted) locator<AppRouter>().pop();
      return;
    }
    await locator<OdinNotifier>().upload(widget.uploadFiles);
  }

  /// A free user over the free limit sees the paywall first. False when they
  /// leave it without Pro.
  Future<bool> _hasTierFor(List<File> files) async {
    if (!locator.isRegistered<BillingService>()) return true;
    final billing = locator<BillingService>();
    if (!billing.isAvailable) return true;
    await billing.configure();
    if (billing.tier.isPaid) return true;
    var total = 0;
    try {
      for (final f in files) {
        total += await f.length();
      }
    } on Object {
      return true; // The upload reports unreadable files itself.
    }
    if (total <= SharingPolicy.free.maxBytes || !mounted) return mounted;
    return showPaywall(context, billing: billing);
  }

  @override
  Widget build(BuildContext context) {
    oApp.currentContext = context;
    final OColor color = OColor.withContext(context);
    final mobile = isMobileLayout(context);

    return KeepTransferOnBack(
      child: PopScope(
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) return;
          final notifier = locator<OdinNotifier>();
          if (notifier.apiStatus == ApiStatus.loading) {
            notifier.cancelCurrentRequest();
          }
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
              final notifier = Provider.of<OdinNotifier>(context);
              if (!_started) {
                return mobile
                    ? _MobileLoadingBody(color: color)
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

// ── Desktop bodies (unchanged) ───────────────────────────────────────────────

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
  const _MobileLoadingBody({required this.color});

  final OColor color;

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
    final progress = notifier.progress;
    final percent = notifier.progressPercentage;

    return mobileClampedTextScale(
      context,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(height: 16),
              // Back / cancel row
              mobileToolbarIconButton(
                context: context,
                onPressed: () {
                  locator<OdinNotifier>().cancelCurrentRequest();
                  locator<AppRouter>().pop();
                },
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
              // Heading
              Text(
                'Uploading...',
                style: GoogleFonts.inter(
                  color: color.secondary,
                  fontSize: 36,
                  fontWeight: FontWeight.w900,
                  height: 1.1,
                  letterSpacing: -0.5,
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
              // Description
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
              // Progress bar
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Stack(
                  children: [
                    Container(
                      height: 6,
                      width: double.infinity,
                      color: const Color(0xFF2A2A2A),
                    ),
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 100),
                      height: 6,
                      width:
                          (MediaQuery.of(context).size.width - 48) * progress,
                      decoration: BoxDecoration(
                        color: color.primary,
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Text(
                '$percent%',
                style: GoogleFonts.inter(
                  color: color.secondaryOnBackground,
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const SizedBox(height: 32),
              SizedBox(
                width: double.infinity,
                height: 52,
                child: OutlinedButton(
                  onPressed: () {
                    unawaited(locator<OdinNotifier>().cancelUpload());
                    locator<AppRouter>().pop();
                  },
                  style: OutlinedButton.styleFrom(
                    foregroundColor: color.secondaryOnBackground,
                    side: BorderSide(
                      color: color.secondaryOnBackground.withOpacity(0.2),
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
                onPressed: () => locator<AppRouter>().pop(),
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
                'Files uploaded!',
                style: GoogleFonts.inter(
                  color: color.secondary,
                  fontSize: 28,
                  fontWeight: FontWeight.w900,
                  letterSpacing: -0.3,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'Send the link, show the QR code, or read out the code.',
                style: GoogleFonts.inter(
                  color: color.secondaryOnBackground,
                  fontSize: 14,
                  height: 1.45,
                ),
              ),
              const SizedBox(height: 24),
              ShareDetails(
                color: color,
                result: result,
                linkBase: notifier.linkBase,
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
    final message = uploadFailureMessage(notifier.uploadFailure);
    // Nothing reached the server, so the same files go again.
    final canRetry =
        notifier.uploadFailure?.reason ==
            core.OdinFailureReason.billingUnavailable &&
        notifier.selectedFiles.isNotEmpty;

    return mobileClampedTextScale(
      context,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(height: 16),
              mobileToolbarIconButton(
                context: context,
                onPressed: () => locator<AppRouter>().pop(),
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
                child: Text(
                  'Upload failed',
                  style: GoogleFonts.inter(
                    color: color.secondary,
                    fontSize: 28,
                    fontWeight: FontWeight.w900,
                    letterSpacing: -0.3,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Center(
                child: Text(
                  message,
                  textAlign: TextAlign.center,
                  style: GoogleFonts.inter(
                    color: color.secondaryOnBackground,
                    fontSize: 14,
                    height: 1.5,
                  ),
                ),
              ),
              const Spacer(),
              if (canRetry) ...[
                SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: ElevatedButton(
                    onPressed: () => unawaited(
                      locator<OdinNotifier>().upload(
                        List.of(notifier.selectedFiles),
                      ),
                    ),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: color.primary,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      elevation: 0,
                    ),
                    child: Text(
                      'Try again',
                      style: GoogleFonts.inter(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
              ],
              SizedBox(
                width: double.infinity,
                height: 52,
                child: ElevatedButton(
                  onPressed: () => locator<AppRouter>().pop(),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: canRetry
                        ? color.cardOnBackground
                        : color.primary,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    elevation: 0,
                  ),
                  child: Text(
                    'Back to home',
                    style: GoogleFonts.inter(
                      color: canRetry ? color.secondary : Colors.white,
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 24),
            ],
          ),
        ),
      ),
    );
  }
}

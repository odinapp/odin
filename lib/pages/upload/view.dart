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
import 'package:odin/pages/home/home_page.dart'
    show pickFilesToSend, showOdinHomeSnackBar;
import 'package:odin/pages/pro/paywall_sheet.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:odin/router/router.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/rating_prompt.dart';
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
part 'widgets/ready_body.dart';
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
  // Not apiStatus: it still says loading after an earlier upload was left.
  if (!notifier.hasForegroundTransfer) return;
  notifier.leaveUpload();
  if (messenger != null) {
    _snack(messenger, color, "Still sending. It's on Odin's home screen.");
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

_UploadPageState? _readyPage;

/// Adds files shared from another app to the open "Ready to send" list. False
/// when there is none, or its upload already started.
bool addToReadySend(List<File> files) {
  final page = _readyPage;
  if (page == null || page._started) return false;
  unawaited(page._addFiles(files));
  return true;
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
  bool _busy = false;
  bool _measuring = true;

  /// The link duration picked on this screen. Null: the user's default.
  int? _days;
  late List<File> _files = List.of(widget.uploadFiles);
  final _sizes = <String, int>{};
  ScaffoldMessengerState? _messenger;
  late final OdinNotifier _notifier = locator<OdinNotifier>();

  BillingService? get _billing =>
      locator.isRegistered<BillingService>() ? locator<BillingService>() : null;

  SharingTier get _tier => _billing?.tier ?? SharingPolicy.free;

  int get _total => _files.fold(0, (sum, f) => sum + (_sizes[f.path] ?? 0));

  @override
  void initState() {
    super.initState();
    _leaving = false;
    _readyPage = this;
    _notifier.resetUpload(_files);
    unawaited(_measure());
  }

  @override
  void dispose() {
    if (identical(_readyPage, this)) _readyPage = null;
    // Left without sending: the shared copies in Odin's cache can go.
    if (!_started) unawaited(_discard(_files));
    super.dispose();
  }

  Future<void> _discard(List<File> files) =>
      _notifier.discardSharedCopies(files).catchError((Object _) {});

  Future<void> _measure() async {
    if (!_measuring) setState(() => _measuring = true);
    final files = _files;
    for (final f in files) {
      if (_sizes.containsKey(f.path)) continue;
      final size = await _sizeOf(f);
      if (!mounted) return;
      if (size != null) _sizes[f.path] = size;
    }
    // The selection changed meanwhile (a file removed or added): measure what
    // is there now. Sizes already known are not read again.
    if (!identical(files, _files)) return _measure();
    setState(() => _measuring = false);
    // Over the free limit: find out early whether this is a subscriber whose
    // plan the store hasn't confirmed yet. Free-sized shares never wait on it.
    final billing = _billing;
    if (_total > _tier.maxBytes &&
        billing != null &&
        billing.isAvailable &&
        !billing.tierConfirmed) {
      unawaited(billing.configure());
    }
    // The free limit may have moved since launch: ask before any paywall.
    if (_total > _tier.maxBytes && !_tier.isPaid) {
      await _notifier.checkMinVersion();
      if (mounted) setState(() {});
    }
  }

  void _remove(File file) {
    setState(() {
      _files = [..._files]..remove(file);
      _sizes.remove(file.path);
    });
    unawaited(_discard([file]));
  }

  Future<void> _add() async {
    final pick = await pickFilesToSend(context);
    if (!mounted || pick == null) return;
    if (pick.errorMessage case final message?) {
      showOdinHomeSnackBar(context, message);
      return;
    }
    await _addFiles(pick.files ?? const []);
  }

  Future<void> _addFiles(List<File> files) async {
    final have = {for (final f in _files) f.path};
    final added = [
      for (final f in files)
        if (have.add(f.path)) f,
    ];
    if (added.isEmpty) return;
    _files = [..._files, ...added];
    _measuring = false; // [_measure] turns it on and rebuilds.
    await _measure();
  }

  Future<void> _pickDays(int days) async {
    if (!_tier.expiryDays.contains(days)) {
      await showPaywall(context, billing: _billing, days: days);
      if (!mounted || !_tier.expiryDays.contains(days)) return;
    }
    setState(() => _days = days);
  }

  Future<void> _send() async {
    if (_busy || _started) return;
    final billing = _billing;
    if (_total > _tier.maxBytes && billing != null) {
      setState(() => _busy = true);
      if (!billing.tierConfirmed) await billing.configure();
      if (!mounted) return;
      setState(() => _busy = false);
      if (_total > _tier.maxBytes) {
        // True also for "Send anyway" when plans can't load: the server
        // decides.
        final ok = await showPaywall(
          context,
          billing: billing,
          neededBytes: _total,
        );
        if (!ok || !mounted) return;
      }
    }
    if (_started) return;
    setState(() => _started = true);
    if (_files.every((f) => _sizes.containsKey(f.path))) {
      knownUploadBytes[_files] = _total;
    }
    await _notifier.upload(_files, expiryDays: _effectiveDays);
  }

  int get _effectiveDays => SharingPolicy.clampExpiry(
    _days ?? _billing?.defaultExpiryDays ?? 1,
    _tier,
  );

  void _cancel() {
    if (_leaving) return;
    _leaving = true;
    locator<AppRouter>().pop();
  }

  Widget _ready(BuildContext context, OColor color, bool mobile) {
    Widget body(BuildContext context) {
      final clamp = mobile ? mobileClampedTextScale : desktopClampedTextScale;
      return clamp(
        context,
        child: _ReadyBody(
          color: color,
          files: _files,
          sizes: _sizes,
          measuring: _measuring,
          days: _effectiveDays,
          tier: _tier,
          canBuy: (_billing?.isAvailable ?? false) && !_tier.isPaid,
          busy: _busy,
          onRemove: _remove,
          onAdd: _add,
          onPickDays: _pickDays,
          onSend: _send,
          onCancel: _cancel,
        ),
      );
    }

    final billing = _billing;
    if (billing == null) return body(context);
    return ListenableBuilder(
      listenable: Listenable.merge([
        billing.currentTier,
        billing.preferredExpiryDays,
      ]),
      builder: (context, _) => body(context),
    );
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
          if (!didPop || !_started) return;
          if (_notifier.uploadResult != null) {
            unawaited(RatingPrompt.sendFinished());
          }
          _leaveRunning(_messenger, color);
        },
        child: Scaffold(
          backgroundColor: color.background,
          body: Container(
            // The colours reach the bottom under short content too.
            constraints: const BoxConstraints.expand(),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [color.background, color.backgroundContainer],
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
              ),
            ),
            child: () {
              if (!_started) return _ready(context, color, mobile);
              final notifier = Provider.of<OdinNotifier>(context);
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
                  'with the link or the 5 words can open it.',
                  style: GoogleFonts.inter(
                    color: color.secondaryOnBackground,
                    fontSize: 14,
                    fontWeight: FontWeight.w400,
                    height: 1.5,
                  ),
                ),
                const SizedBox(height: 24),
                _UploadBar(color: color),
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

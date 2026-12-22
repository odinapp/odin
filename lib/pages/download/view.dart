import 'dart:async';
import 'dart:io';

import 'package:auto_route/auto_route.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/svg.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:odin/constants/app.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/constants/images.dart';
import 'package:odin/pages/download/widgets/report_sheet.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/widgets/keep_transfer_on_back.dart';
import 'package:odin/constants/size.dart';
import 'package:odin/utilities/byte_formatter.dart';
import 'package:odin/utilities/debounce.dart';
import 'package:odin/utilities/networking.dart';
import 'package:odin/utilities/mobile_a11y.dart';
import 'package:odin/utilities/responsive.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart' as share_plus;

part 'widgets/desktop_download_flow.dart';
part 'widgets/receive_logic.dart';
part 'widgets/receive_parts.dart';

/// True when [input] is a link (it has `/d/`) rather than typed words or code.
bool inputIsLink(String input) =>
    RegExp('/d/', caseSensitive: false).hasMatch(input);

/// True when a failure means the disk ran out of room.
bool isDiskFull(core.OdinFailure? failure) =>
    failure != null &&
    (failure.reason == core.OdinFailureReason.diskFull ||
        (failure.message ?? '').contains('No space left'));

/// Plain-language reason a download stopped (mobile + desktop). [neededBytes]
/// is the size of the share, for the disk-full text.
String downloadFailureMessage(core.OdinFailure? failure, {int? neededBytes}) {
  if (failure == null) return '';
  if (isDiskFull(failure)) {
    final need = neededBytes == null
        ? 'more space'
        : 'about ${formatBytes(neededBytes, neededBytes < 1 << 30 ? 0 : 1)} free';
    return 'Not enough space on this device. You need $need. '
        'Free up some space, then resume. Your progress is saved.';
  }
  return switch (failure.reason) {
    core.OdinFailureReason.cancelled =>
      'Download paused. Your progress is saved.',
    core.OdinFailureReason.corrupted =>
      'The file failed its integrity check, so nothing was saved.',
    core.OdinFailureReason.notFound =>
      'This file is no longer available. It may have expired, or the sender '
          'deleted it.',
    core.OdinFailureReason.rateLimited =>
      'Too many requests from this network. Wait a minute, then resume. '
          'Your progress is saved.',
    _ =>
      'The download stopped. Check your connection, then resume. '
          'Your progress is saved.',
  };
}

/// "Resume download" when a failure left progress to pick up, "Try again"
/// when it did not, else "Download".
String downloadButtonLabel(core.OdinFailure? failure) {
  if (failure == null) return 'Download';
  return switch (failure.reason) {
    core.OdinFailureReason.notFound ||
    core.OdinFailureReason.corrupted => 'Try again',
    _ => 'Resume download',
  };
}

/// Plain-language reason a link or code could not be opened. [isLink] picks
/// the wording for a pasted link over typed words.
String lookupFailureMessage(core.OdinFailure? failure, {bool isLink = false}) {
  return switch (failure?.reason) {
    null => '',
    core.OdinFailureReason.invalidRequest =>
      failure?.message ?? 'That is not a valid link or set of 5 words.',
    core.OdinFailureReason.wrongCode =>
      isLink
          ? "This link doesn't match the file. Ask the sender to send it again."
          : "That code doesn't match this file.",
    core.OdinFailureReason.notFound =>
      isLink
          ? "This link doesn't work any more. It may have expired or the "
                'sender deleted it. Ask them to send it again.'
          : 'No file uses these words. It may have expired, or a word has '
                'a typo.',
    core.OdinFailureReason.rateLimited =>
      'Too many tries from this network. Wait a minute and try again.',
    core.OdinFailureReason.corrupted =>
      'This file looks damaged. Ask the sender to share it again.',
    _ => 'Could not reach Odin. Check your connection and try again.',
  };
}

/// Whether "Try again" can help with a lookup failure.
bool lookupRetryable(core.OdinFailure? failure) =>
    failure != null &&
    (failure.reason == core.OdinFailureReason.unknown ||
        failure.reason == core.OdinFailureReason.rateLimited);

/// The helper line under the input: a word counter while typing words,
/// "Unlocking…" during the slow key step, or the lookup error. Null for none.
({String text, bool error})? receiveHelper(
  String input,
  ApiStatus? status,
  core.OdinFailure? failure,
) {
  if (input.trim().isEmpty) return null;
  switch (status) {
    case ApiStatus.loading:
      return (text: 'Unlocking…', error: false);
    case ApiStatus.failed:
      return (
        text: lookupFailureMessage(failure, isLink: inputIsLink(input)),
        error: true,
      );
    case ApiStatus.success:
      return null;
    default:
  }
  if (inputIsLink(input) || input.contains(RegExp('[0-9]'))) return null;
  final n = input.split(RegExp('[^A-Za-z]+')).where((w) => w.isNotEmpty).length;
  return n >= 1 && n < core.shareWordCount
      ? (text: '$n of ${core.shareWordCount} words', error: false)
      : null;
}

/// "expires in 5 h".
String expiryText(DateTime expiresAt, [DateTime? now]) {
  final d = expiresAt.difference(now ?? DateTime.now());
  if (d.inMinutes <= 0) return 'expires soon';
  if (d.inMinutes < 60) return 'expires in ${d.inMinutes} min';
  if (d.inHours < 48) return 'expires in ${d.inHours} h';
  return 'expires in ${d.inDays} days';
}

/// "180 MB of 480 MB", or "Saving…" / "Unpacking…" once all bytes arrived.
String downloadProgressText(int done, int total, {bool zipped = false}) {
  if (total <= 0) return 'Starting…';
  if (done >= total) return zipped ? 'Unpacking…' : 'Saving…';
  String f(int n) => formatBytes(n, n < 1024 * 1024 ? 0 : 1);
  return '${f(done)} of ${f(total)}';
}

/// Where a finished download went, in words.
String savedWhereText(core.DownloadResult r, TargetPlatform platform) {
  if (platform == TargetPlatform.iOS) {
    return 'Saved in Files > On My iPhone > Odin';
  }
  if (platform == TargetPlatform.android) {
    return r.path.contains('/Download/')
        ? 'Saved in Downloads'
        : 'Saved inside Odin only. Tap Share to send it to another app.';
  }
  return 'Saved at ${r.path}';
}

/// What the finished screen says: what was saved and where.
String downloadSavedSubtitle(core.DownloadResult r, TargetPlatform platform) {
  final where = savedWhereText(r, platform);
  if (r.extractionFailed) {
    return "Couldn't unpack the folder, so Odin saved the .zip instead.\n"
        '$where';
  }
  final what = !r.extracted
      ? _basename(r.path)
      : r.info.fileCount == 1
      ? '1 file'
      : '${r.info.fileCount} files';
  return '$what\n$where';
}

/// One line about a share, e.g. `3 files · 12.4 MB` or `photo.jpg · 2 MB`.
String fileInfoSummary(core.FileInfo info) {
  final size = formatBytes(info.size, info.size < 1024 ? 0 : 1);
  final what = info.fileCount == 1 && info.files.isNotEmpty
      ? _basename(info.files.first.path)
      : info.fileCount == 1
      ? '1 file'
      : '${info.fileCount} files';
  return '$what · $size';
}

/// The files to share again after a download.
List<share_plus.XFile> downloadedFiles(core.DownloadResult r) {
  if (!r.extracted) return [share_plus.XFile(r.path)];
  final dir = Directory(r.path);
  if (!dir.existsSync()) return const [];
  return dir
      .listSync(recursive: true)
      .whereType<File>()
      .map((f) => share_plus.XFile(f.path))
      .toList();
}

String _basename(String path) => path.split(RegExp(r'[/\\]')).last;

@RoutePage()
class DownloadPage extends StatefulWidget {
  const DownloadPage({super.key, this.initialCode});

  /// A link or code to open right away, e.g. from an App Link.
  final String? initialCode;

  @override
  State<DownloadPage> createState() => _DownloadPageState();
}

class _DownloadPageState extends State<DownloadPage> {
  @override
  Widget build(BuildContext context) {
    oApp.currentContext = context;
    final OColor color = OColor.withContext(context);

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
            child: isMobileLayout(context)
                ? _MobileDownloadBody(
                    key: ValueKey(widget.initialCode),
                    color: color,
                    initialCode: widget.initialCode,
                  )
                : _DesktopDownloadBody(
                    key: ValueKey(widget.initialCode),
                    color: color,
                    initialCode: widget.initialCode,
                  ),
          ),
        ),
      ),
    );
  }
}

// ── Mobile: single stateful body handles all states ─────────────────────────

class _MobileDownloadBody extends StatefulWidget {
  const _MobileDownloadBody({super.key, required this.color, this.initialCode});

  final OColor color;
  final String? initialCode;

  @override
  State<_MobileDownloadBody> createState() => _MobileDownloadBodyState();
}

class _MobileDownloadBodyState extends State<_MobileDownloadBody>
    with _ReceiveLogic {
  OColor get color => widget.color;

  @override
  String? get initialCode => widget.initialCode;

  @override
  void initState() {
    super.initState();
    initReceive();
  }

  @override
  void dispose() {
    disposeReceive();
    super.dispose();
  }

  Future<void> _back(OdinNotifier n) async {
    if (n.apiStatus == ApiStatus.loading &&
        !await stopDownloadAfterConfirm(context, n)) {
      return;
    }
    if (mounted) locator<AppRouter>().pop();
  }

  @override
  Widget build(BuildContext context) {
    final notifier = Provider.of<OdinNotifier>(context);
    final miniStatus = notifier.miniApiStatus;
    final apiStatus = notifier.apiStatus;

    // Download completed — [download] never sets [apiStatus.success] (that
    // would swap desktop into the metadata success layout); use result state.
    if (notifier.downloadResult != null) {
      return _MobileDownloadSuccess(color: color);
    }

    final info = notifier.fileInfo;
    final showCard = miniStatus == ApiStatus.success && info != null;

    return mobileClampedTextScale(
      context,
      child: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: constraints.maxHeight),
              child: IntrinsicHeight(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SizedBox(height: 16),
                    mobileToolbarIconButton(
                      context: context,
                      onPressed: () => _back(notifier),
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
                    const SizedBox(height: 32),
                    Text(
                      'Receive files',
                      style: GoogleFonts.inter(
                        color: color.secondary,
                        fontSize: 36,
                        fontWeight: FontWeight.w900,
                        height: 1.1,
                        letterSpacing: -0.5,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      'Paste the link, or type the 5 words someone sent you. '
                      'The file is decrypted on this device.',
                      style: GoogleFonts.inter(
                        color: color.secondaryOnBackground,
                        fontSize: 14,
                        fontWeight: FontWeight.w400,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 28),
                    if (!hideInput(notifier)) ...[
                      _CodeInput(
                        color: color,
                        controller: controller,
                        focusNode: focusNode,
                        miniStatus: miniStatus,
                        enabled: apiStatus != ApiStatus.loading,
                        onChanged: onInputChanged,
                        onSubmitted: (_) => submit(),
                        onPaste: paste,
                      ),
                      helper(color, notifier),
                    ] else if (miniStatus == ApiStatus.loading)
                      helper(color, notifier),
                    if (showCard) ...[
                      const SizedBox(height: 12),
                      _ReadyCard(color: color, info: info),
                      changeLink(color, notifier),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: ReportButton(color: color),
                      ),
                    ],
                    const Spacer(),
                    if (apiStatus == ApiStatus.loading) ...[
                      _ReceiveProgress(
                        color: color,
                        notifier: notifier,
                        onCancel: () =>
                            stopDownloadAfterConfirm(context, notifier),
                      ),
                      const SizedBox(height: 12),
                    ],
                    _DownloadButton(color: color, notifier: notifier),
                    _DownloadFailureNote(color: color, notifier: notifier),
                    const SizedBox(height: 24),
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

// ── Mobile: Download success ─────────────────────────────────────────────────

class _MobileDownloadSuccess extends StatefulWidget {
  const _MobileDownloadSuccess({required this.color});

  final OColor color;

  @override
  State<_MobileDownloadSuccess> createState() => _MobileDownloadSuccessState();
}

class _MobileDownloadSuccessState extends State<_MobileDownloadSuccess> {
  OColor get color => widget.color;

  String _subtitle(core.DownloadResult r) =>
      downloadSavedSubtitle(r, defaultTargetPlatform);

  Future<void> _openFile(core.DownloadResult success) async {
    try {
      final published = await OdinNotifier.openPublishedDownload(
        success.path,
        extracted: success.extracted,
      );
      if (published != null) {
        if (published.isNotEmpty && mounted) _openFailed(published, success);
        return;
      }
      final result = await OpenFilex.open(success.path);
      if (result.type != ResultType.done && mounted) {
        _openFailed(result.message, success);
      }
    } on Object catch (e) {
      if (mounted) _openFailed('$e', success);
    }
  }

  void _openFailed(String why, core.DownloadResult success) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          "Couldn't open it. ${savedWhereText(success, defaultTargetPlatform)}."
          ' Tap Share to send it to another app.',
        ),
      ),
    );
  }

  Future<void> _share(
    core.DownloadResult success,
    BuildContext btnContext,
  ) async {
    if (await OdinNotifier.sharePublishedDownload(
      success.path,
      extracted: success.extracted,
    )) {
      return;
    }
    if (!btnContext.mounted) return;
    final box = btnContext.findRenderObject() as RenderBox?;
    final sharePositionOrigin = box == null
        ? null
        : box.localToGlobal(Offset.zero) & box.size;

    final xfiles = downloadedFiles(success);
    if (xfiles.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('No files to share.')));
      }
      return;
    }

    final result = await share_plus.Share.shareXFiles(
      xfiles,
      sharePositionOrigin: sharePositionOrigin,
    );

    if (result.status == share_plus.ShareResultStatus.unavailable && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Sharing is not available on this device.'),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final success = Provider.of<OdinNotifier>(context).downloadResult;

    return mobileClampedTextScale(
      context,
      child: SafeArea(
        child: LayoutBuilder(
          // Scrolls when the screen is short (landscape, large text).
          builder: (context, constraints) => SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: constraints.maxHeight),
              child: IntrinsicHeight(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SizedBox(height: 16),
                    mobileToolbarIconButton(
                      context: context,
                      onPressed: () => locator<AppRouter>().popUntilRoot(),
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
                    const Center(child: _SuccessMarkWithDelight()),
                    const SizedBox(height: 24),
                    Center(
                      child: Text(
                        'Download complete',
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
                        success != null
                            ? _subtitle(success)
                            : 'Your files are saved on this device.',
                        textAlign: TextAlign.center,
                        style: GoogleFonts.inter(
                          color: color.secondaryOnBackground,
                          fontSize: 13,
                          fontWeight: FontWeight.w400,
                          height: 1.45,
                        ),
                        maxLines: 4,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const Spacer(),
                    if (success != null) ...[
                      SizedBox(
                        width: double.infinity,
                        height: 52,
                        child: ElevatedButton.icon(
                          onPressed: () => _openFile(success),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: color.primary,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                            elevation: 0,
                          ),
                          icon: const Icon(
                            Icons.folder_open_rounded,
                            color: Colors.white,
                            size: 18,
                          ),
                          label: Text(
                            success.extracted ? 'Open folder' : 'Open file',
                            style: GoogleFonts.inter(
                              color: Colors.white,
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      SizedBox(
                        width: double.infinity,
                        height: 52,
                        child: Builder(
                          builder: (btnContext) => OutlinedButton.icon(
                            onPressed: () => _share(success, btnContext),
                            style: OutlinedButton.styleFrom(
                              side: BorderSide(color: color.primary),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                            icon: Icon(
                              Icons.share_rounded,
                              color: color.primary,
                              size: 18,
                            ),
                            label: Text(
                              'Share',
                              style: GoogleFonts.inter(
                                color: color.primary,
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],
                    Center(child: ReportButton(color: color)),
                    SizedBox(
                      width: double.infinity,
                      height: 52,
                      child: ElevatedButton(
                        onPressed: () => locator<AppRouter>().popUntilRoot(),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: color.primary,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          elevation: 0,
                        ),
                        child: Text(
                          'Back to home',
                          style: GoogleFonts.inter(
                            color: Colors.white,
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
          ),
        ),
      ),
    );
  }
}

// ── Link or code input ───────────────────────────────────────────────────────

class _CodeInput extends StatefulWidget {
  const _CodeInput({
    required this.color,
    required this.controller,
    required this.focusNode,
    required this.miniStatus,
    required this.onChanged,
    required this.onPaste,
    this.onSubmitted,
    this.enabled = true,
    this.fontSize = 16,
  });

  final OColor color;
  final TextEditingController controller;
  final FocusNode focusNode;
  final ApiStatus? miniStatus;
  final ValueChanged<String> onChanged;
  final VoidCallback onPaste;
  final ValueChanged<String>? onSubmitted;
  final bool enabled;
  final double fontSize;

  @override
  State<_CodeInput> createState() => _CodeInputState();
}

class _CodeInputState extends State<_CodeInput>
    with SingleTickerProviderStateMixin {
  late final AnimationController _shakeController;
  late final Animation<double> _shakeAnim;

  @override
  void initState() {
    super.initState();
    _shakeController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 380),
    );
    _shakeAnim =
        TweenSequence<double>([
          TweenSequenceItem(tween: Tween(begin: 0, end: -10), weight: 1),
          TweenSequenceItem(tween: Tween(begin: -10, end: 10), weight: 2),
          TweenSequenceItem(tween: Tween(begin: 10, end: -8), weight: 2),
          TweenSequenceItem(tween: Tween(begin: -8, end: 6), weight: 2),
          TweenSequenceItem(tween: Tween(begin: 6, end: 0), weight: 1),
        ]).animate(
          CurvedAnimation(parent: _shakeController, curve: Curves.easeInOut),
        );
  }

  @override
  void didUpdateWidget(_CodeInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.miniStatus == ApiStatus.failed &&
        oldWidget.miniStatus != ApiStatus.failed &&
        !MediaQuery.disableAnimationsOf(context)) {
      _shakeController.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _shakeController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.color;
    final status = widget.miniStatus;
    final borderColor = switch (status) {
      ApiStatus.success => color.primary,
      ApiStatus.failed => color.error,
      _ => color.borderSubtleOnBackground,
    };
    OutlineInputBorder border(Color c, double w) => OutlineInputBorder(
      borderRadius: BorderRadius.circular(12),
      borderSide: BorderSide(color: c, width: w),
    );

    return AnimatedBuilder(
      animation: _shakeAnim,
      builder: (context, child) => Transform.translate(
        offset: Offset(_shakeAnim.value, 0),
        child: child,
      ),
      child: TextField(
        controller: widget.controller,
        focusNode: widget.focusNode,
        enabled: widget.enabled,
        onChanged: widget.onChanged,
        autocorrect: false,
        enableSuggestions: false,
        keyboardType: TextInputType.text,
        textCapitalization: TextCapitalization.none,
        // Wraps so all 5 words stay visible with large text; Done still
        // submits instead of adding a new line.
        minLines: 1,
        maxLines: 3,
        textInputAction: TextInputAction.done,
        onSubmitted: widget.onSubmitted,
        inputFormatters: [LengthLimitingTextInputFormatter(1024)],
        style: GoogleFonts.jetBrainsMono(
          color: status == ApiStatus.success ? color.primary : color.secondary,
          fontSize: widget.fontSize,
          // Bundled: Regular and Bold only.
          fontWeight: FontWeight.w700,
        ),
        cursorColor: color.primary,
        decoration: InputDecoration(
          labelText: 'Paste the link or type the 5 words',
          labelStyle: GoogleFonts.inter(color: color.secondaryOnBackground),
          floatingLabelStyle: GoogleFonts.inter(color: color.primary),
          hintText: 'Link or 5 words',
          hintStyle: GoogleFonts.inter(
            color: color.secondaryOnBackground.withValues(alpha: 0.5),
            fontSize: widget.fontSize,
          ),
          filled: true,
          fillColor: color.cardOnBackground,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 16,
            vertical: 18,
          ),
          enabledBorder: border(borderColor, 1),
          disabledBorder: border(borderColor.withValues(alpha: 0.5), 1),
          focusedBorder: border(
            status == ApiStatus.failed ? color.error : color.primary,
            1.5,
          ),
          suffixIcon: status == ApiStatus.loading
              ? Padding(
                  padding: const EdgeInsets.all(14),
                  child: SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: color.primary,
                    ),
                  ),
                )
              : IconButton(
                  tooltip: 'Paste from clipboard',
                  constraints: const BoxConstraints(
                    minWidth: 48,
                    minHeight: 48,
                  ),
                  onPressed: widget.enabled ? widget.onPaste : null,
                  icon: Icon(
                    Icons.content_paste_rounded,
                    color: color.secondaryOnBackground,
                    size: 20,
                  ),
                ),
        ),
      ),
    );
  }
}

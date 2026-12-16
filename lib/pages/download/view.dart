import 'dart:io';

import 'package:auto_route/auto_route.dart';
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

/// Plain-language reason a download stopped (mobile + desktop).
String downloadFailureMessage(core.OdinFailure? failure) {
  return switch (failure?.reason) {
    null => '',
    core.OdinFailureReason.cancelled =>
      'Download paused. Tap Download to carry on where it stopped.',
    core.OdinFailureReason.corrupted =>
      'The file failed its integrity check, so nothing was saved.',
    core.OdinFailureReason.notFound =>
      'This file is no longer available. It may have expired.',
    core.OdinFailureReason.rateLimited =>
      'Too many requests from this network. Wait a minute and try again.',
    _ =>
      'The download stopped. Check your connection and tap Download to carry '
          'on.',
  };
}

/// Plain-language reason a link or code could not be opened.
String lookupFailureMessage(core.OdinFailure? failure) {
  return switch (failure?.reason) {
    null => '',
    core.OdinFailureReason.invalidRequest =>
      failure?.message ?? 'That is not a valid link or code.',
    core.OdinFailureReason.wrongCode => "That code doesn't match this file.",
    core.OdinFailureReason.notFound =>
      'No file uses this code. It may have expired, or the code has a typo.',
    core.OdinFailureReason.rateLimited =>
      'Too many tries from this network. Wait a minute and try again.',
    core.OdinFailureReason.corrupted =>
      'This file looks damaged. Ask the sender to share it again.',
    _ => 'Could not reach Odin. Check your connection and try again.',
  };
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

class _MobileDownloadBodyState extends State<_MobileDownloadBody> {
  late final TextEditingController _controller;
  late final FocusNode _focusNode;
  final ODebounce _debounce = ODebounce(const Duration(milliseconds: 400));

  OColor get color => widget.color;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialCode);
    _focusNode = FocusNode();
    // Clear download result immediately so the first frame never shows a stale
    // success UI from a prior session on the same [OdinNotifier].
    locator<OdinNotifier>().resetDownload();
    // Reset stale status from a previous upload/download — deferred to avoid
    // calling notifyListeners() during an ongoing build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final n = locator<OdinNotifier>();
      n.apiStatus = ApiStatus.init;
      n.miniApiStatus = ApiStatus.init;
      if (_controller.text.isNotEmpty) {
        n.lookUp(_controller.text);
      } else {
        _focusNode.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    _debounce.dispose();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    _debounce.call(() => locator<OdinNotifier>().lookUp(value));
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
                      onPressed: () {
                        if (apiStatus == ApiStatus.loading) {
                          notifier.cancelCurrentRequest();
                        }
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
                      'Paste the link or type the code someone sent you. '
                      'The file is decrypted on this device.',
                      style: GoogleFonts.inter(
                        color: color.secondaryOnBackground,
                        fontSize: 14,
                        fontWeight: FontWeight.w400,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 28),
                    _CodeInput(
                      color: color,
                      controller: _controller,
                      focusNode: _focusNode,
                      miniStatus: miniStatus,
                      enabled: apiStatus != ApiStatus.loading,
                      onChanged: _onChanged,
                    ),
                    // Metadata / error hint
                    if (miniStatus == ApiStatus.success) ...[
                      const SizedBox(height: 10),
                      _MobileMetadataHint(color: color),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: ReportButton(color: color),
                      ),
                    ] else if (miniStatus == ApiStatus.failed) ...[
                      const SizedBox(height: 8),
                      Text(
                        lookupFailureMessage(notifier.fileInfoFailure),
                        style: GoogleFonts.inter(
                          color: color.error,
                          fontSize: 12,
                          fontWeight: FontWeight.w400,
                        ),
                      ),
                    ],
                    const Spacer(),
                    // Download progress
                    if (apiStatus == ApiStatus.loading) ...[
                      _MobileDownloadProgress(
                        color: color,
                        progress: notifier.progress,
                        percentage: notifier.progressPercentage,
                        onCancel: notifier.cancelCurrentRequest,
                      ),
                      const SizedBox(height: 12),
                    ],
                    // Download button
                    SizedBox(
                      width: double.infinity,
                      height: 52,
                      child: ElevatedButton(
                        onPressed:
                            miniStatus == ApiStatus.success &&
                                apiStatus != ApiStatus.loading
                            ? notifier.download
                            : null,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: color.primary,
                          disabledBackgroundColor: const Color(0xFF2A2A2A),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          elevation: 0,
                        ),
                        child: apiStatus == ApiStatus.loading
                            ? const SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : Text(
                                'Download files',
                                style: GoogleFonts.inter(
                                  color: miniStatus == ApiStatus.success
                                      ? Colors.white
                                      : color.secondaryOnBackground,
                                  fontSize: 15,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                      ),
                    ),
                    if (notifier.downloadFailure != null) ...[
                      const SizedBox(height: 10),
                      Text(
                        downloadFailureMessage(notifier.downloadFailure),
                        style: GoogleFonts.inter(
                          color: color.error,
                          fontSize: 12,
                          fontWeight: FontWeight.w400,
                        ),
                      ),
                    ],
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

// ── Mobile: Download progress ─────────────────────────────────────────────────

class _MobileDownloadProgress extends StatelessWidget {
  const _MobileDownloadProgress({
    required this.color,
    required this.progress,
    required this.percentage,
    required this.onCancel,
  });

  final OColor color;
  final double progress;
  final int percentage;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final hasProgress = progress > 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              'Downloading',
              style: GoogleFonts.inter(
                color: color.secondaryOnBackground,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
            const Spacer(),
            if (hasProgress)
              Text(
                '$percentage%',
                style: GoogleFonts.inter(
                  color: color.primary,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            TextButton(
              onPressed: onCancel,
              child: Text(
                'Cancel',
                style: GoogleFonts.inter(
                  color: color.secondaryOnBackground,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(
            value: hasProgress ? progress : null,
            minHeight: 4,
            backgroundColor: color.borderSubtleOnBackground,
            valueColor: AlwaysStoppedAnimation(color.primary),
          ),
        ),
      ],
    );
  }
}

// ── Mobile: Metadata hint ─────────────────────────────────────────────────────

class _MobileMetadataHint extends StatelessWidget {
  const _MobileMetadataHint({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    final info = Provider.of<OdinNotifier>(context).fileInfo;
    if (info == null) return const SizedBox.shrink();

    final fileCount = info.fileCount;
    final names = info.fileCount == 1
        ? const <String>[]
        : info.files.map((f) => f.path).take(3).toList(growable: false);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.check_circle_rounded, color: color.primary, size: 14),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '${fileInfoSummary(info)} — ready to download',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: GoogleFonts.inter(
                  color: color.primary,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
        if (names.isNotEmpty) ...[
          const SizedBox(height: 6),
          ...names.map(
            (name) => Text(
              '• $name',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: GoogleFonts.inter(
                color: color.secondaryOnBackground,
                fontSize: 11,
                fontWeight: FontWeight.w400,
              ),
            ),
          ),
          if (fileCount > names.length)
            Text(
              '+${fileCount - names.length} more',
              style: GoogleFonts.inter(
                color: color.secondaryOnBackground,
                fontSize: 11,
                fontWeight: FontWeight.w500,
              ),
            ),
        ],
      ],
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

  String _subtitle(core.DownloadResult r) {
    // Android moves finished downloads into the public Downloads folder.
    final where = r.path.contains('/Download/') ? ' in Downloads' : '';
    if (r.extractionFailed) {
      return "Couldn't unpack the folder, so Odin saved the .zip instead.";
    }
    if (!r.extracted) return 'Saved as ${_basename(r.path)}$where';
    final count = r.info.fileCount;
    return count == 1
        ? 'Extracted 1 file to ${_basename(r.path)}$where'
        : 'Extracted $count files to ${_basename(r.path)}$where';
  }

  Future<void> _openFile(core.DownloadResult success) async {
    final published = await OdinNotifier.openPublishedDownload(
      success.path,
      extracted: success.extracted,
    );
    if (published != null) {
      if (published.isNotEmpty && mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Could not open: $published')));
      }
      return;
    }
    final result = await OpenFilex.open(success.path);
    if (result.type != ResultType.done && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not open: ${result.message}')),
      );
    }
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
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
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
                  maxLines: 2,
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
    this.enabled = true,
    this.fontSize = 16,
  });

  final OColor color;
  final TextEditingController controller;
  final FocusNode focusNode;
  final ApiStatus? miniStatus;
  final ValueChanged<String> onChanged;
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

  Future<void> _paste() async {
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text?.trim();
    if (!mounted || !widget.enabled || text == null || text.isEmpty) return;
    widget.controller.text = text;
    widget.onChanged(text);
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
        keyboardType: TextInputType.url,
        textCapitalization: TextCapitalization.characters,
        inputFormatters: [LengthLimitingTextInputFormatter(1024)],
        style: GoogleFonts.jetBrainsMono(
          color: status == ApiStatus.success ? color.primary : color.secondary,
          fontSize: widget.fontSize,
          fontWeight: FontWeight.w600,
        ),
        cursorColor: color.primary,
        decoration: InputDecoration(
          labelText: 'Link or code',
          labelStyle: GoogleFonts.inter(color: color.secondaryOnBackground),
          floatingLabelStyle: GoogleFonts.inter(color: color.primary),
          hintText: 'Paste a link or type a code',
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
                  tooltip: 'Paste',
                  onPressed: widget.enabled ? _paste : null,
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

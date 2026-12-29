import 'dart:async';
import 'dart:io';

import 'package:auto_route/auto_route.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/svg.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:odin/constants/app.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/constants/images.dart';
import 'package:odin/design/design.dart';
import 'package:odin/design/nearby_parts.dart';
import 'package:odin/design/stickers.dart';
import 'package:odin/design/transfer_pages.dart';
import 'package:odin/pages/download/widgets/report_sheet.dart';
import 'package:odin/pages/home/home_page.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/nearby_host.dart';
import 'package:odin/services/photo_library.dart';
import 'package:odin/services/rating_prompt.dart';
import 'package:odin/services/received_files.dart';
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
import 'package:url_launcher/url_launcher.dart';

part 'widgets/desktop_download_flow.dart';
part 'widgets/mobile_receive.dart';
part 'widgets/nearby_receive.dart';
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

/// The room a download needs, rounded up: "1.2 GB". Rounding down would ask
/// for too little.
String _roomText(int bytes) {
  final big = bytes >= 1 << 30;
  final step = big ? (1 << 30) / 10 : (1 << 20).toDouble();
  return formatBytes(((bytes / step).ceil() * step).round(), big ? 1 : 0);
}

/// Plain-language reason a download stopped (mobile + desktop). [neededBytes]
/// is the free space it needs, for the disk-full text.
String downloadFailureMessage(core.OdinFailure? failure, {int? neededBytes}) {
  if (failure == null) return '';
  if (isDiskFull(failure)) {
    final need = neededBytes == null
        ? 'more space'
        : 'about ${_roomText(neededBytes)} free';
    return 'Not enough space on this device. You need $need. '
        'Free up some space, then resume.';
  }
  return switch (failure.reason) {
    core.OdinFailureReason.cancelled =>
      'Download paused. Your progress is saved.',
    core.OdinFailureReason.corrupted =>
      'The file failed its integrity check, so nothing was saved.',
    core.OdinFailureReason.notFound =>
      'This file is no longer available. It may have expired, or the sender '
          'deleted it.',
    core.OdinFailureReason.linkUsed =>
      'It was for one download, and it has been used. Ask the sender to send '
          'the files again.',
    core.OdinFailureReason.linkInUse =>
      'Someone is already downloading these files. If they stop, you can try '
          'again in about 2 minutes.',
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
    core.OdinFailureReason.linkUsed => 'Use a different link',
    core.OdinFailureReason.linkInUse ||
    core.OdinFailureReason.notFound ||
    core.OdinFailureReason.corrupted => 'Try again',
    _ => 'Resume download',
  };
}

/// Plain-language reason a link or code could not be opened. [isLink] picks
/// the wording for a pasted link over typed words. [words] are the ones that
/// were looked up, which can differ from what was typed: slips are corrected.
String lookupFailureMessage(
  core.OdinFailure? failure, {
  bool isLink = false,
  String? words,
}) {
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
          : 'No file uses ${words == null ? 'this code' : '“$words”'}. Read '
                'it back to the sender first. If it matches, the file has '
                'expired or was deleted, so ask them to send it again.',
    core.OdinFailureReason.linkUsed =>
      'It was for one download, and it has been used. Ask the sender to send '
          'the files again.',
    core.OdinFailureReason.linkInUse =>
      'Someone is already downloading these files. If they stop, you can try '
          'again in about 2 minutes.',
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
        failure.reason == core.OdinFailureReason.rateLimited ||
        failure.reason == core.OdinFailureReason.linkInUse);

/// The helper line under the input: a word counter while typing words,
/// "Unlocking…" during the slow key step, or the lookup error. Null for none.
({String text, bool error})? receiveHelper(
  String input,
  ApiStatus? status,
  core.OdinFailure? failure,
) {
  if (input.trim().isEmpty) return null;
  final typed = core.ShareCode.typedWords(input);
  switch (status) {
    case ApiStatus.loading:
      return (text: 'Unlocking…', error: false);
    case ApiStatus.failed:
      return (
        text: lookupFailureMessage(
          failure,
          isLink: inputIsLink(input),
          words: typed == null ? null : _lookedUpWords(input),
        ),
        error: true,
      );
    case ApiStatus.success:
      return null;
    default:
  }
  final n = typed?.length ?? 0;
  return n >= 1 && n < core.shareWordCount
      ? (text: '$n of ${core.shareWordCount} words', error: false)
      : null;
}

/// The words Odin searched for, slips corrected. Null when [input] is not a
/// whole code.
String? _lookedUpWords(String input) {
  try {
    return core.ShareCode.check(input).secret.replaceAll('-', ' ');
  } on FormatException {
    return null;
  }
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
String savedWhereText(String path, TargetPlatform platform) {
  if (platform == TargetPlatform.iOS) {
    return 'Saved in Files > On My iPhone > Odin';
  }
  if (platform == TargetPlatform.android) {
    return path.contains('/Download/')
        ? 'Saved in Downloads'
        : 'Saved inside Odin only. Tap Share to send it to another app.';
  }
  return 'Saved at $path';
}

/// What the finished screen says: what was saved and where.
String downloadSavedSubtitle(core.DownloadResult r, TargetPlatform platform) {
  final where = savedWhereText(r.path, platform);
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

/// The files of a download: the one at [path], or all in that folder.
List<File> downloadedFiles(String path, {required bool extracted}) {
  if (!extracted) return [File(path)];
  final dir = Directory(path);
  if (!dir.existsSync()) return const [];
  return dir.listSync(recursive: true).whereType<File>().toList();
}

/// Opens a downloaded file or folder, or says why it can't.
Future<void> openDownload(
  BuildContext context,
  String path, {
  required bool extracted,
}) async {
  var opened = false;
  try {
    final published = await OdinNotifier.openPublishedDownload(
      path,
      extracted: extracted,
    );
    opened = published == null
        ? (await OpenFilex.open(path)).type == ResultType.done
        : published.isEmpty;
  } on Object {
    // Said below.
  }
  if (opened || !context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(
        "Couldn't open it. ${savedWhereText(path, defaultTargetPlatform)}."
        ' Tap Share to send it to another app.',
      ),
    ),
  );
}

/// Shares a downloaded file, or every file in its folder. [context] is the
/// button's, for iPad.
Future<void> shareDownload(
  BuildContext context,
  String path, {
  required bool extracted,
}) async {
  if (await OdinNotifier.sharePublishedDownload(path, extracted: extracted) ||
      !context.mounted) {
    return;
  }
  final messenger = ScaffoldMessenger.of(context);
  final files = downloadedFiles(path, extracted: extracted);
  if (files.isEmpty) {
    messenger.showSnackBar(const SnackBar(content: Text('No files to share.')));
    return;
  }
  final box = context.findRenderObject() as RenderBox?;
  final result = await share_plus.Share.shareXFiles(
    [for (final f in files) share_plus.XFile(f.path)],
    sharePositionOrigin: box == null
        ? null
        : box.localToGlobal(Offset.zero) & box.size,
  );
  if (result.status == share_plus.ShareResultStatus.unavailable &&
      messenger.mounted) {
    messenger.showSnackBar(
      const SnackBar(content: Text('Sharing is not available on this device.')),
    );
  }
}

/// "Send something back": the picker from Home, then the send page.
Future<void> sendSomethingBack(BuildContext context) async {
  final pick = await pickFilesToSend(context);
  if (pick == null || !context.mounted) return;
  if (pick.errorMessage case final message?) {
    return showOdinHomeSnackBar(context, message);
  }
  final files = pick.files;
  if (files == null || files.isEmpty) return;
  final router = locator<AppRouter>()..popUntilRoot();
  unawaited(router.push(UploadRoute(uploadFiles: files)));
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
          if (notifier.downloadResult != null) {
            unawaited(RatingPrompt.receiveFinished());
          }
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
                ? _MobileReceive(
                    key: ValueKey(widget.initialCode),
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

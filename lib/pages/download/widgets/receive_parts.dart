part of '../view.dart';

// The stop question, and the pieces of the desktop receive screen.

/// Asks before stopping a running download. True when the user wants to stop.
Future<bool> confirmStopDownload(BuildContext context) async {
  if (isMobileLayout(context)) {
    return confirmSheet(
      context,
      hero: const Sticker(StickerArt.box, 100, angle: -6),
      heroHeight: 100,
      title: 'Stop downloading?',
      body: 'You can resume later with the same link.',
      yes: 'Stop',
      no: 'Keep downloading',
      danger: false,
    );
  }
  final stop = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Stop downloading?'),
      content: const Text('You can resume later with the same link.'),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('Keep downloading'),
        ),
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('Stop'),
        ),
      ],
    ),
  );
  return stop ?? false;
}

/// Back or Cancel while a download runs: confirm first, then stop.
Future<bool> stopDownloadAfterConfirm(
  BuildContext context,
  OdinNotifier notifier,
) async {
  if (!await confirmStopDownload(context)) return false;
  notifier.cancelCurrentRequest();
  return true;
}

/// Plain attribution line under a sender-typed name or note.
String? senderAttribution(core.FileInfo info) {
  final hasFrom = info.from != null;
  final hasNote = info.note != null;
  if (hasFrom && hasNote) return 'The sender typed this name and note.';
  if (hasFrom) return 'The sender typed this name.';
  if (hasNote) return 'The sender typed this note.';
  return null;
}

/// Phone title when the sender typed a name: at most 2 lines, with an ellipsis
/// on the name instead of cutting off "sent you files".
class _SenderTitle extends StatelessWidget {
  const _SenderTitle(this.from);

  final String from;

  @override
  Widget build(BuildContext context) {
    final style = Look.title(28);
    final full = '$from sent you files';
    final scaler = MediaQuery.textScalerOf(context);
    final screenWidth = MediaQuery.sizeOf(context).width;
    final maxWidth = (screenWidth > 480 ? 480.0 : screenWidth) - 44.0;
    final painter = TextPainter(
      text: TextSpan(text: full, style: style),
      textDirection: Directionality.of(context),
      textScaler: scaler,
      maxLines: 2,
    )..layout(maxWidth: maxWidth > 0 ? maxWidth : 0);
    final fits = !painter.didExceedMaxLines;
    painter.dispose();
    return Semantics(
      header: true,
      liveRegion: true,
      label: full,
      excludeSemantics: true,
      child: fits
          ? Text(full, maxLines: 2, textAlign: TextAlign.center, style: style)
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  from,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: style,
                ),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    'sent you files',
                    maxLines: 1,
                    textAlign: TextAlign.center,
                    style: style,
                  ),
                ),
              ],
            ),
    );
  }
}

/// Plain-text note in quotation marks, capped at 5 lines with a "more" toggle.
class _SenderNote extends StatefulWidget {
  const _SenderNote(
    this.note, {
    required this.style,
    required this.actionColor,
    this.maxWidth,
  });

  final String note;
  final TextStyle style;
  final Color actionColor;
  final double? maxWidth;

  @override
  State<_SenderNote> createState() => _SenderNoteState();
}

class _SenderNoteState extends State<_SenderNote> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final quoted = '“${widget.note}”';
    final scaler = MediaQuery.textScalerOf(context);
    final screenWidth = MediaQuery.sizeOf(context).width;
    final maxWidth =
        widget.maxWidth ?? ((screenWidth > 480 ? 480.0 : screenWidth) - 76.0);
    final painter = TextPainter(
      text: TextSpan(text: quoted, style: widget.style),
      textDirection: Directionality.of(context),
      textScaler: scaler,
      maxLines: 5,
    )..layout(maxWidth: maxWidth > 0 ? maxWidth : 0);
    final overflows = painter.didExceedMaxLines;
    painter.dispose();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          quoted,
          maxLines: _expanded ? null : 5,
          overflow: _expanded ? null : TextOverflow.ellipsis,
          style: widget.style,
        ),
        if (overflows)
          TextButton(
            onPressed: () => setState(() => _expanded = !_expanded),
            style: TextButton.styleFrom(
              minimumSize: const Size(44, 36),
              padding: EdgeInsets.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              foregroundColor: widget.actionColor,
            ),
            child: Text(_expanded ? 'Less' : 'More'),
          ),
      ],
    );
  }
}

/// What the link opens: name, size, file count and when it expires.
class _ReadyCard extends StatelessWidget {
  const _ReadyCard({required this.color, required this.info});

  final OColor color;
  final core.FileInfo info;

  @override
  Widget build(BuildContext context) {
    final title = info.fileCount == 1 && info.files.isNotEmpty
        ? _basename(info.files.first.path)
        : info.name;
    final size = formatBytes(info.size, info.size < 1024 ? 0 : 1);
    final count = info.fileCount == 1 ? '1 file' : '${info.fileCount} files';
    final line = '$size · $count · ${expiryText(info.expiresAt)}';
    final names = info.fileCount == 1
        ? const <String>[]
        : (info.supportsSelectiveDownload
              ? info.files.map((f) => f.path).toList()
              : info.files.map((f) => f.path).take(5).toList());
    final attribution = senderAttribution(info);
    final downloading =
        Provider.of<OdinNotifier>(context).apiStatus == ApiStatus.loading;
    return Semantics(
      container: true,
      label: info.note == null && !info.supportsSelectiveDownload
          ? 'Ready to download. '
                '${info.from != null ? 'From ${info.from}. ' : ''}'
                '$title. $line'
          : null,
      excludeSemantics: info.note == null && !info.supportsSelectiveDownload,
      child: Container(
        width: double.infinity,
        padding: EdgeInsets.all(16.toAutoScaledFont),
        decoration: BoxDecoration(
          color: color.cardOnBackground,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: color.primary.withValues(alpha: 0.5)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              Icons.check_circle_rounded,
              color: color.primary,
              size: 20.toAutoScaledFont,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (info.from case final from?) ...[
                    Text(
                      'From $from',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: color.textStyle(
                        color: color.secondary,
                        fontSize: 14.toAutoScaledFont,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                  ],
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: color.textStyle(
                      color: color.secondary,
                      fontSize: 16.toAutoScaledFont,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    line,
                    style: color.textStyle(
                      color: color.secondaryOnBackground,
                      fontSize: 14.toAutoScaledFont,
                    ),
                  ),
                  if (info.note case final note?) ...[
                    const SizedBox(height: 8),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: color.background.withValues(alpha: 0.5),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: _SenderNote(
                        note,
                        style: color.textStyle(
                          color: color.secondary,
                          fontSize: 14.toAutoScaledFont,
                        ),
                        actionColor: color.primaryText,
                        maxWidth: 434.0,
                      ),
                    ),
                  ],
                  if (attribution != null) ...[
                    const SizedBox(height: 4),
                    Text(
                      attribution,
                      style: color.textStyle(
                        color: color.secondaryOnBackground,
                        fontSize: 12.toAutoScaledFont,
                      ),
                    ),
                  ],
                  if (info.supportsSelectiveDownload && names.length > 5)
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 240),
                      child: SingleChildScrollView(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (var i = 0; i < names.length; i++)
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      '• ${names[i]}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: color.textStyle(
                                        color: color.secondaryOnBackground,
                                        fontSize: 13.toAutoScaledFont,
                                      ),
                                    ),
                                  ),
                                  Semantics(
                                    label: 'Save ${names[i]}',
                                    button: true,
                                    child: TextButton(
                                      onPressed: downloading
                                          ? null
                                          : () => Provider.of<OdinNotifier>(
                                              context,
                                              listen: false,
                                            ).downloadSingleFile(i),
                                      style: TextButton.styleFrom(
                                        minimumSize: const Size(44, 32),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                        ),
                                        tapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                      ),
                                      child: Text(
                                        'Save',
                                        style: color.textStyle(
                                          color: color.primaryText,
                                          fontSize: 12.toAutoScaledFont,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                          ],
                        ),
                      ),
                    )
                  else
                    for (var i = 0; i < names.length; i++)
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '• ${names[i]}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: color.textStyle(
                                color: color.secondaryOnBackground,
                                fontSize: 13.toAutoScaledFont,
                              ),
                            ),
                          ),
                          if (info.supportsSelectiveDownload)
                            Semantics(
                              label: 'Save ${names[i]}',
                              button: true,
                              child: TextButton(
                                onPressed: downloading
                                    ? null
                                    : () => Provider.of<OdinNotifier>(
                                        context,
                                        listen: false,
                                      ).downloadSingleFile(i),
                                style: TextButton.styleFrom(
                                  minimumSize: const Size(44, 32),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                ),
                                child: Text(
                                  'Save',
                                  style: color.textStyle(
                                    color: color.primaryText,
                                    fontSize: 12.toAutoScaledFont,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                  if (info.fileCount > names.length && names.isNotEmpty)
                    Text(
                      '+${info.fileCount - names.length} more',
                      style: color.textStyle(
                        color: color.secondaryOnBackground,
                        fontSize: 13.toAutoScaledFont,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Bytes so far, percent, speed and time left, and Cancel.
class _ReceiveProgress extends StatelessWidget {
  const _ReceiveProgress({
    required this.color,
    required this.notifier,
    required this.onCancel,
  });

  final OColor color;
  final OdinNotifier notifier;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final progress = notifier.progress;
    final done = notifier.transferDone;
    final total = notifier.transferTotal;
    final saving = total > 0 && done >= total;
    final text = downloadProgressText(
      done,
      total,
      zipped: notifier.fileInfo?.zipped ?? false,
    );
    final stats = saving ? null : notifier.transferStats;
    final small = 14.toAutoScaledFont;
    final cancel = saving
        ? const SizedBox.shrink()
        : Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: onCancel,
              style: TextButton.styleFrom(minimumSize: const Size(44, 44)),
              child: Text(
                'Cancel',
                style: color.textStyle(
                  color: color.secondaryOnBackground,
                  fontSize: small,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          container: true,
          label: 'Download progress',
          value: saving
              ? text
              : '${notifier.progressPercentage}%. $text'
                    '${stats == null ? '' : '. $stats'}',
          excludeSemantics: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      text,
                      style: color.textStyle(
                        color: color.secondaryOnBackground,
                        fontSize: small,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  if (progress > 0 && !saving)
                    Text(
                      '${notifier.progressPercentage}%',
                      style: color.textStyle(
                        color: color.primary,
                        fontSize: small,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: progress > 0 && !saving ? progress : null,
                  minHeight: 4,
                  backgroundColor: color.borderSubtleOnBackground,
                  valueColor: AlwaysStoppedAnimation(color.primary),
                ),
              ),
              if (stats != null) ...[
                const SizedBox(height: 6),
                Text(
                  stats,
                  style: color.textStyle(
                    color: color.secondaryOnBackground,
                    fontSize: small,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) ...[
          const SizedBox(height: 6),
          Text(
            'Keep Odin open until this finishes.',
            style: color.textStyle(
              color: color.secondaryOnBackground,
              fontSize: small,
            ),
          ),
        ],
        cancel,
      ],
    );
  }
}

/// Why a download stopped, announced to screen readers.
class _DownloadFailureNote extends StatelessWidget {
  const _DownloadFailureNote({required this.color, required this.notifier});

  final OColor color;
  final OdinNotifier notifier;

  @override
  Widget build(BuildContext context) {
    final failure = notifier.downloadFailure;
    if (failure == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Semantics(
        liveRegion: true,
        child: Text(
          downloadFailureMessage(failure, neededBytes: notifier.roomNeeded),
          style: color.textStyle(
            color: color.error,
            fontSize: 14.toAutoScaledFont,
            height: 1.4,
          ),
        ),
      ),
    );
  }
}

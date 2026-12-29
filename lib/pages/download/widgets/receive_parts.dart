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
        : info.files.map((f) => f.path).take(5).toList();
    return Semantics(
      container: true,
      label: 'Ready to download. $title. $line',
      excludeSemantics: true,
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
                  for (final name in names)
                    Text(
                      '• $name',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: color.textStyle(
                        color: color.secondaryOnBackground,
                        fontSize: 13.toAutoScaledFont,
                      ),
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
          downloadFailureMessage(
            failure,
            neededBytes:
                notifier.downloadSpaceNeeded ??
                (notifier.fileInfo == null
                    ? null
                    : OdinNotifier.spaceNeeded(notifier.fileInfo!)),
          ),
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

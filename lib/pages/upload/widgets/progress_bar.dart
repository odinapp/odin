part of '../view.dart';

String uploadPhaseText(UploadPhase phase) => switch (phase) {
  UploadPhase.preparing => 'Getting your files ready…',
  UploadPhase.uploading => 'Uploading…',
  UploadPhase.finishing => 'Finishing up…',
};

/// A bar that moves back and forth until the upload has a size to report.
class _UploadBar extends StatelessWidget {
  const _UploadBar({required this.color, this.waiting = false});

  final OColor color;

  /// Before the upload starts (the size check or paywall is up): standing
  /// still, so nothing animates behind the sheet.
  final bool waiting;

  @override
  Widget build(BuildContext context) {
    final notifier = Provider.of<OdinNotifier>(context);
    final known =
        notifier.uploadPhase == UploadPhase.uploading &&
        notifier.transferTotal > 0;
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: LinearProgressIndicator(
        value: waiting ? 0 : (known ? notifier.progress : null),
        minHeight: 6,
        color: color.primary,
        backgroundColor: color.secondaryOnBackground.withValues(alpha: 0.2),
        // The value is read out as a percentage by default.
        semanticsLabel: 'Upload progress',
      ),
    );
  }
}

/// "180 MB of 480 MB", speed and time left, and the notes that go with them.
class _TransferInfo extends StatelessWidget {
  const _TransferInfo({required this.color, this.padding = EdgeInsets.zero});

  final OColor color;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final notifier = Provider.of<OdinNotifier>(context);
    final uploading =
        notifier.uploadPhase == UploadPhase.uploading &&
        notifier.transferTotal > 0;
    final stats = uploading ? notifier.transferStats : null;
    final lines = <String>[
      if (uploading)
        '${notifier.progressPercentage}%  ·  '
            '${formatBytes(notifier.transferDone, 0)} of '
            '${formatBytes(notifier.transferTotal, 0)}',
      ?stats,
      if (notifier.selectedFiles.length > 1)
        'These will be sent together as one ZIP.',
      if (notifier.uploadPhase == UploadPhase.preparing)
        'Link lasts ${_linkLife()}.',
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS)
        'Keep Odin open until this finishes.',
    ];
    return Padding(
      padding: padding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final line in lines)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                line,
                style: GoogleFonts.inter(
                  color: color.secondaryOnBackground,
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

String _linkLife() {
  final days = locator.isRegistered<BillingService>()
      ? locator<BillingService>().defaultExpiryDays
      : 1;
  return days <= 1 ? '24 hours' : '$days days';
}

class _ProgressBar extends StatelessWidget {
  const _ProgressBar({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(left: 60.0.toAutoScaledWidth),
      child: Stack(
        children: [
          Semantics(
            label: 'Upload progress',
            value:
                '${Provider.of<OdinNotifier>(context).progressPercentage} percent',
            child: _ProgressBarBG(color: color),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.start,
            crossAxisAlignment: CrossAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              _FileIcon(color: color),
              _FileDataText(color: color),
            ],
          ),
        ],
      ),
    );
  }
}

class _FileIcon extends StatelessWidget {
  const _FileIcon({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    final files = Provider.of<OdinNotifier>(context).selectedFiles;
    final baseName = files.isNotEmpty ? _fileBaseName(files.first.path) : '';
    final initial = baseName.isNotEmpty ? baseName[0].toUpperCase() : '\$';
    return Padding(
      padding: EdgeInsets.symmetric(
        vertical: 20.toAutoScaledHeight,
        horizontal: 16.0.toAutoScaledWidth,
      ),
      child: Container(
        width: 56.toAutoScaledWidth,
        height: 56.toAutoScaledHeight,
        decoration: BoxDecoration(
          // Todo:// Add color
          color: const Color(0xFFFFFFFF).withOpacity(0.05),
          borderRadius: BorderRadius.circular(12.toAutoScaledWidth),
        ),
        child: Center(
          child: Text(
            initial,
            style: color.textStyle(
              color: color.secondaryOnBackground,
              fontSize: 28.toAutoScaledFont,
              fontWeight: FontWeight.w900,
              height: 30.toAutoScaledFont / 28.toAutoScaledFont,
            ),
          ),
        ),
      ),
    );
  }
}

class _FileDataText extends StatelessWidget {
  const _FileDataText({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        _FileNameText(color: color),
        6.toAutoScaledHeight.toVerticalSizedBox,
        _FileSizeText(color: color),
      ],
    );
  }
}

class _FileSizeText extends StatelessWidget {
  const _FileSizeText({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    return Text(
      Provider.of<OdinNotifier>(context).selectedFiles.isNotEmpty
          ? formatBytes(Provider.of<OdinNotifier>(context).selectedFilesSize, 0)
          : '0 MB',
      style: color.textStyle(
        color: color.secondaryOnBackground,
        fontSize: 18.toAutoScaledFont,
        fontWeight: FontWeight.w500,
        height: 22.toAutoScaledFont / 18.toAutoScaledFont,
      ),
    );
  }
}

class _FileNameText extends StatelessWidget {
  const _FileNameText({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    final files = Provider.of<OdinNotifier>(context).selectedFiles;
    final label = files.isNotEmpty
        ? files.length == 1
              ? _fileBaseName(files.first.path)
              : '${_fileBaseName(files.first.path)} + ${files.length - 1} more'
        : 'File name does not exists.';
    return Text(
      label,
      style: color.textStyle(
        color: color.secondaryOnBackground,
        fontSize: 18.toAutoScaledFont,
        fontWeight: FontWeight.w500,
        height: 22.toAutoScaledFont / 18.toAutoScaledFont,
      ),
    );
  }
}

class _ProgressBarBG extends StatelessWidget {
  const _ProgressBarBG({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
      child: Container(
        width: 780.toAutoScaledWidth,
        height: 96.toAutoScaledHeight,
        decoration: BoxDecoration(
          // Todo:// Add color
          color: const Color(0xFF242424),
          borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
        ),
        child: Align(
          alignment: Alignment.centerLeft,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 100),
            height: 96.toAutoScaledHeight,
            width: (Provider.of<OdinNotifier>(context).progress * 780)
                .toAutoScaledWidth,
            decoration: BoxDecoration(color: color.primary.withOpacity(0.2)),
          ),
        ),
      ),
    );
  }
}

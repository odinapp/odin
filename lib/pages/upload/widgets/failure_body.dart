part of '../view.dart';

class FailedBody extends StatelessWidget {
  const FailedBody({super.key, required this.color, this.onEdit});

  final OColor color;
  final VoidCallback? onEdit;

  @override
  Widget build(BuildContext context) {
    final notifier = Provider.of<OdinNotifier>(context);
    final failure = notifier.uploadFailure;
    return ClipRRect(
      borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
      child: Container(
        width: 1040.toAutoScaledWidth,
        height: 688.toAutoScaledHeight,
        decoration: BoxDecoration(
          color: color.cardOnBackground,
          borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
        ),
        child: _ScrollFill(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Spacer(),
              Image.asset(
                oImage.faliure,
                width: 160.toAutoScaledWidth,
                height: 160.toAutoScaledHeight,
                excludeFromSemantics: true,
              ),
              const SizedBox(height: 16),
              Semantics(
                liveRegion: true,
                child: Text(
                  uploadFailureTitle(
                    failure,
                    bytes: notifier.selectedFilesSize,
                  ),
                  textAlign: TextAlign.center,
                  style: color.textStyle(
                    color: color.secondary,
                    fontSize: 36.toAutoScaledFont,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
              _InfoText(
                color: color,
                text: uploadFailureMessage(
                  failure,
                  percent: notifier.progressPercentage,
                  bytes: notifier.selectedFilesSize,
                  single: notifier.selectedFiles.length == 1,
                  resumable: notifier.uploadSaved,
                ),
                center: true,
              ),
              const Spacer(),
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: _FailureActions(color: color, onEdit: onEdit),
                ),
              ),
              const Spacer(),
            ],
          ),
        ),
      ),
    );
  }
}

/// Try again (or See Odin Pro) and Back to home, for the failure screens.
class _FailureActions extends StatelessWidget {
  const _FailureActions({required this.color, this.onEdit});

  final OColor color;
  final VoidCallback? onEdit;

  @override
  Widget build(BuildContext context) {
    final notifier = Provider.of<OdinNotifier>(context);
    final failure = notifier.uploadFailure;
    final canRetry = uploadCanRetry(failure);
    final tooBig = failure?.reason == core.OdinFailureReason.tooLarge;
    final limited = failure?.reason == core.OdinFailureReason.dailyLimit;
    final overMax = notifier.selectedFilesSize > SharingPolicy.month.maxBytes;
    final offerPro = ((tooBig && !overMax) || limited) && _canBuyPro();
    final backToReady =
        failure?.reason == core.OdinFailureReason.oneDownloadUnavailable &&
        onEdit != null;
    final primary = canRetry || offerPro || backToReady;

    Widget button(String label, VoidCallback onPressed, {bool main = false}) =>
        SizedBox(
          width: double.infinity,
          height: 52,
          child: ElevatedButton(
            onPressed: onPressed,
            style: ElevatedButton.styleFrom(
              backgroundColor: main ? color.primary : color.cardOnBackground,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              elevation: 0,
            ),
            child: Text(
              label,
              style: GoogleFonts.inter(
                color: main ? Colors.white : color.secondary,
                fontSize: 15,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (offerPro) ...[
          button('See Odin Pro', () async {
            final bought = await showPaywall(
              context,
              neededBytes: failure?.reason == core.OdinFailureReason.tooLarge
                  ? notifier.selectedFilesSize
                  : null,
            );
            if (bought && notifier.apiStatus == ApiStatus.failed) {
              unawaited(notifier.retryUpload());
            }
          }, main: true),
          const SizedBox(height: 12),
        ],
        if (backToReady) ...[
          button('Back to ready', onEdit!, main: true),
          const SizedBox(height: 12),
        ],
        if (canRetry) ...[
          button(limited ? 'I switched, try again' : 'Try again', () {
            // A second tap before the screen changes must not start twice.
            if (notifier.apiStatus != ApiStatus.failed) return;
            unawaited(notifier.retryUpload());
          }, main: !offerPro),
          const SizedBox(height: 12),
        ],
        button('Back to home', () => _leave(context), main: !primary),
      ],
    );
  }
}

bool _canBuyPro() =>
    locator.isRegistered<BillingService>() &&
    locator<BillingService>().isAvailable &&
    !locator<BillingService>().tier.isPaid;

SharingTier _uploadTier() => locator.isRegistered<BillingService>()
    ? locator<BillingService>().tier
    : SharingPolicy.free;

/// Failures that sending the same files again cannot fix.
bool uploadCanRetry(core.OdinFailure? failure) => switch (failure?.reason) {
  core.OdinFailureReason.notFound ||
  core.OdinFailureReason.sourceChanged ||
  core.OdinFailureReason.sourceMissing ||
  core.OdinFailureReason.tooLarge ||
  core.OdinFailureReason.invalidRequest ||
  core.OdinFailureReason.tooManyFiles ||
  core.OdinFailureReason.corrupted ||
  core.OdinFailureReason.updateRequired ||
  core.OdinFailureReason.wrongCode ||
  core.OdinFailureReason.oneDownloadUnavailable => false,
  _ => true,
};

String uploadFailureTitle(core.OdinFailure? failure, {int bytes = 0}) {
  if (failure?.reason == core.OdinFailureReason.tooLarge) {
    return _uploadTier().isPaid || bytes > SharingPolicy.month.maxBytes
        ? 'Too big'
        : 'Too big for free';
  }
  if (failure?.reason == core.OdinFailureReason.dailyLimit) {
    return "This network's free limit is used up";
  }
  return uploadCanRetry(failure) ? 'Upload stopped' : 'Upload failed';
}

final _fileGone = RegExp(
  r'no such file|not found|PathNotFound|errno = 2\b',
  caseSensitive: false,
);
final _diskFull = RegExp(
  r'no space left|ENOSPC|errno = 28\b|disk full',
  caseSensitive: false,
);

/// Plain-language reason an upload stopped. [percent] is how far it got,
/// [bytes] the size of the files, [resumable] whether it is in Your uploads.
String uploadFailureMessage(
  core.OdinFailure? failure, {
  int percent = 0,
  int bytes = 0,
  bool single = false,
  bool resumable = true,
}) {
  final saved = percent > 0 ? ' Your upload is saved at $percent%.' : '';
  final detail = failure?.message ?? '';
  final max = SharingPolicy.month;
  return switch (failure?.reason) {
    core.OdinFailureReason.cancelled when !resumable =>
      'Upload stopped. Try again to start over.',
    core.OdinFailureReason.cancelled =>
      'Upload paused. You can resume it from the home screen.',
    core.OdinFailureReason.tooLarge when single && bytes > max.maxBytes =>
      'Odin can’t send files over ${max.maxLabel} yet.',
    core.OdinFailureReason.tooLarge =>
      _uploadTier().isPaid || bytes <= 0
          ? 'That is over the ${_uploadTier().maxLabel} limit.'
                '${single ? '' : ' Choose fewer files.'}'
          : 'That is ${formatBytes(bytes, 0)}. Free sends up to '
                '${SharingPolicy.free.maxLabel}.'
                '${!single
                    ? ' Choose fewer files'
                          '${_canBuyPro() && bytes <= max.maxBytes ? ' or get Pro' : ''}.'
                    : _canBuyPro()
                    ? ' Get Pro to send it.'
                    : ''}',
    core.OdinFailureReason.billingUnavailable =>
      "Couldn't check your Odin Pro subscription. Try again in a moment.",
    core.OdinFailureReason.dailyLimit =>
      'Everyone on this network shares one free limit. Switch to another '
          'network, like mobile data, then try again. Or wait until tomorrow'
          '${_canBuyPro() ? ', or keep going with Odin Pro.' : '.'}',
    core.OdinFailureReason.rateLimited =>
      'Too many uploads from this network. Wait a minute and try again.',
    core.OdinFailureReason.sourceChanged =>
      'A file changed during the upload. Send it again.',
    core.OdinFailureReason.tooManyFiles => core.tooManyFilesMessage,
    core.OdinFailureReason.notFound =>
      'This upload expired. Send the files again.',
    core.OdinFailureReason.sourceMissing =>
      'The original file is gone. Pick it again.',
    core.OdinFailureReason.oneDownloadUnavailable =>
      "One-download links don't work right now. Turn that off and send again.",
    core.OdinFailureReason.diskFull =>
      'Your device is out of space. Free up some room, then try again.$saved',
    core.OdinFailureReason.invalidRequest =>
      detail == core.emptyFolderMessage
          ? detail
          : _fileGone.hasMatch(detail)
          ? 'The original file is gone. Pick it again.'
          : 'Could not read the selected files.',
    _ when _diskFull.hasMatch(detail) =>
      'Your device is out of space. Free up some room, then try again.$saved',
    _ when (failure?.statusCode ?? 0) >= 500 =>
      'Odin is having trouble right now. Try again in a minute.$saved',
    _ =>
      percent > 0
          ? 'Lost connection.$saved'
          : 'Lost connection. Check your network and try again.',
  };
}

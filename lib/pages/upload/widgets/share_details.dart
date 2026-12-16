part of '../view.dart';

/// The link, its QR code and the typed code of a finished upload.
class ShareDetails extends StatelessWidget {
  const ShareDetails({
    super.key,
    required this.color,
    required this.result,
    required this.linkBase,
    this.wide = false,
  });

  final OColor color;
  final core.UploadResult result;
  final Uri linkBase;

  /// QR beside the link and code instead of above them.
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final link = result.code.link(linkBase).toString();
    final typed = result.code.typed;
    final expires = DateFormat.MMMEd().add_jm().format(
      result.expiresAt.toLocal(),
    );

    final qr = Semantics(
      label: 'QR code of the share link',
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
        ),
        child: QrImageView(
          data: link,
          size: wide ? 196 : 168,
          padding: EdgeInsets.zero,
          semanticsLabel: '',
        ),
      ),
    );

    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _ShareLabel(color: color, text: 'LINK'),
        const SizedBox(height: 8),
        _ShareField(
          color: color,
          text: link,
          style: GoogleFonts.inter(
            color: color.secondary,
            fontSize: 14,
            fontWeight: FontWeight.w500,
          ),
          actions: [
            _CopyButton(color: color, value: link, what: 'Link'),
            Builder(
              builder: (btnContext) => IconButton(
                tooltip: 'Share link',
                onPressed: () => _shareLink(btnContext, link),
                icon: Icon(
                  Icons.ios_share_rounded,
                  size: 20,
                  color: color.secondaryOnBackground,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 20),
        _ShareLabel(color: color, text: 'CODE'),
        const SizedBox(height: 8),
        _ShareField(
          color: color,
          text: typed,
          style: GoogleFonts.jetBrainsMono(
            color: color.secondary,
            fontSize: 18,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.5,
          ),
          actions: [_CopyButton(color: color, value: typed, what: 'Code')],
        ),
        const SizedBox(height: 20),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.info_outline_rounded, color: color.primary, size: 20),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Anyone with the link or code can open these files. They are '
                'end-to-end encrypted and expire $expires.',
                style: GoogleFonts.inter(
                  color: color.secondaryOnBackground,
                  fontSize: 13,
                  height: 1.45,
                ),
              ),
            ),
          ],
        ),
      ],
    );

    if (wide) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          qr,
          const SizedBox(width: 32),
          Expanded(child: details),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Center(child: qr),
        const SizedBox(height: 24),
        details,
      ],
    );
  }

  Future<void> _shareLink(BuildContext btnContext, String link) async {
    final box = btnContext.findRenderObject() as RenderBox?;
    await share_plus.Share.share(
      link,
      sharePositionOrigin: box == null
          ? null
          : box.localToGlobal(Offset.zero) & box.size,
    );
  }
}

class _ShareLabel extends StatelessWidget {
  const _ShareLabel({required this.color, required this.text});

  final OColor color;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: GoogleFonts.inter(
        color: color.primary,
        fontSize: 11,
        fontWeight: FontWeight.w700,
        letterSpacing: 2.5,
      ),
    );
  }
}

class _ShareField extends StatelessWidget {
  const _ShareField({
    required this.color,
    required this.text,
    required this.style,
    required this.actions,
  });

  final OColor color;
  final String text;
  final TextStyle style;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 6, 4, 6),
      decoration: BoxDecoration(
        color: color.cardOnBackground,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.primary.withValues(alpha: 0.25)),
      ),
      child: Row(
        children: [
          Expanded(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: SelectableText(text, style: style, maxLines: 1),
            ),
          ),
          ...actions,
        ],
      ),
    );
  }
}

class _CopyButton extends StatelessWidget {
  const _CopyButton({
    required this.color,
    required this.value,
    required this.what,
  });

  final OColor color;
  final String value;
  final String what;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: 'Copy ${what.toLowerCase()}',
      onPressed: () {
        Clipboard.setData(ClipboardData(text: value));
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '$what copied',
              style: GoogleFonts.inter(
                color: color.secondary,
                fontSize: 14,
                fontWeight: FontWeight.w500,
              ),
            ),
            backgroundColor: color.cardOnBackground,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
            duration: const Duration(seconds: 2),
          ),
        );
      },
      icon: Icon(
        Icons.copy_rounded,
        size: 20,
        color: color.secondaryOnBackground,
      ),
    );
  }
}

SharingTier _uploadTier() => locator.isRegistered<BillingService>()
    ? locator<BillingService>().tier
    : SharingPolicy.free;

/// Plain-language reason an upload stopped.
String uploadFailureMessage(core.OdinFailure? failure) {
  return switch (failure?.reason) {
    core.OdinFailureReason.cancelled =>
      'Upload paused. You can resume it from Your uploads.',
    core.OdinFailureReason.tooLarge =>
      'That is over the ${_uploadTier().maxLabel} limit.',
    core.OdinFailureReason.billingUnavailable =>
      "Couldn't check your Odin Pro subscription. Try again in a moment.",
    core.OdinFailureReason.rateLimited =>
      'Too many uploads from this network. Wait a minute and try again.',
    core.OdinFailureReason.sourceChanged =>
      'A file changed during the upload. Send it again.',
    core.OdinFailureReason.tooManyFiles => core.tooManyFilesMessage,
    core.OdinFailureReason.invalidRequest =>
      'Could not read the selected files.',
    _ =>
      'The upload stopped. Check your connection. If it had started, you can '
          'resume it from Your uploads.',
  };
}

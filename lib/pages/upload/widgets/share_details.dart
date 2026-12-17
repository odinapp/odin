part of '../view.dart';

/// "Thu 3:45 PM", or "Dec 28, 3:45 PM" when it is more than 5 days away.
String _expiryLabel(DateTime expiresAt, [DateTime? now]) {
  final local = expiresAt.toLocal();
  final near = local.difference(now ?? DateTime.now()).inDays < 5;
  return DateFormat(near ? 'E h:mm a' : 'MMM d, h:mm a').format(local);
}

/// What the OS share sheet sends along with the link.
String shareMessage(String link, DateTime expiresAt, [DateTime? now]) =>
    'I sent you files with Odin. Open the link on any phone or computer, no '
    'app needed. It works until ${_expiryLabel(expiresAt, now)}:\n$link';

/// The finished upload: share and copy the link, the words to read out, a QR
/// code, and how long it all works.
class ShareDetails extends StatelessWidget {
  const ShareDetails({
    super.key,
    required this.color,
    required this.result,
    required this.linkBase,
    this.wide = false,
    this.fileCount,
    this.totalBytes,
    this.onSendMore,
  });

  final OColor color;
  final core.UploadResult result;
  final Uri linkBase;

  /// QR beside the link and words instead of under them.
  final bool wide;

  /// For the summary line. Left out when unknown.
  final int? fileCount;
  final int? totalBytes;

  /// Shows a "Send more files" button when set.
  final VoidCallback? onSendMore;

  @override
  Widget build(BuildContext context) {
    final link = result.code.link(linkBase).toString();
    final typed = result.code.typed;
    final words = result.code.isWords;
    final until = 'link works until ${_expiryLabel(result.expiresAt)}';
    final count = fileCount ?? 0;
    final summary = count > 0
        ? '$count ${count == 1 ? 'file' : 'files'}'
              '${(totalBytes ?? 0) > 0 ? ', ${formatBytes(totalBytes!, 0)}' : ''}'
              ' · $until'
        : '${until[0].toUpperCase()}${until.substring(1)}';

    final qr = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        _ShareLabel(color: color, text: 'Other ways'),
        const SizedBox(height: 4),
        Text(
          'Let them scan this with a phone camera.',
          style: GoogleFonts.inter(
            color: color.secondaryOnBackground,
            fontSize: 13,
          ),
        ),
        const SizedBox(height: 12),
        Semantics(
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
        ),
      ],
    );

    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          summary,
          style: GoogleFonts.inter(
            color: color.secondaryOnBackground,
            fontSize: 14,
            height: 1.4,
          ),
        ),
        const SizedBox(height: 16),
        Builder(
          builder: (btnContext) => _BigButton(
            color: color,
            label: 'Share link',
            icon: Icons.ios_share_rounded,
            filled: true,
            onPressed: () =>
                _shareLink(btnContext, shareMessage(link, result.expiresAt)),
          ),
        ),
        const SizedBox(height: 12),
        _BigButton(
          color: color,
          label: 'Copy link',
          icon: Icons.copy_rounded,
          onPressed: () => _copy(context, color, link, 'Link'),
        ),
        const SizedBox(height: 28),
        Text(
          words ? 'Or read out these 5 words' : 'Or read out this code',
          style: GoogleFonts.inter(
            color: color.secondary,
            fontSize: 15,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.fromLTRB(16, 12, 4, 12),
          decoration: BoxDecoration(
            color: color.cardOnBackground,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: color.primary.withValues(alpha: 0.25)),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Semantics(
                  label: words ? 'The 5 words: $typed' : 'The code: $typed',
                  excludeSemantics: true,
                  child: SelectableText(
                    typed,
                    style: words
                        ? GoogleFonts.inter(
                            color: color.secondary,
                            fontSize: 24,
                            fontWeight: FontWeight.w700,
                            height: 1.35,
                          )
                        : GoogleFonts.jetBrainsMono(
                            color: color.secondary,
                            fontSize: 22,
                            fontWeight: FontWeight.w700,
                            height: 1.35,
                          ),
                  ),
                ),
              ),
              IconButton(
                tooltip: words ? 'Copy the words' : 'Copy the code',
                onPressed: () =>
                    _copy(context, color, typed, words ? 'Words' : 'Code'),
                icon: Icon(
                  Icons.copy_rounded,
                  size: 20,
                  color: color.secondaryOnBackground,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Text(
          'Or in the Odin app, tap Receive files and type this.',
          style: GoogleFonts.inter(
            color: color.secondaryOnBackground,
            fontSize: 13,
            height: 1.45,
          ),
        ),
        if (!wide) ...[const SizedBox(height: 28), qr],
        const SizedBox(height: 20),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.lock_outline_rounded, color: color.primary, size: 20),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Only people you send this to can open it. Files are '
                'encrypted before leaving your ${wide ? 'computer' : 'phone'}.',
                style: GoogleFonts.inter(
                  color: color.secondaryOnBackground,
                  fontSize: 13,
                  height: 1.45,
                ),
              ),
            ),
          ],
        ),
        if (onSendMore != null) ...[
          const SizedBox(height: 12),
          TextButton(
            onPressed: onSendMore,
            style: TextButton.styleFrom(minimumSize: const Size(44, 48)),
            child: Text(
              'Send more files',
              style: GoogleFonts.inter(
                color: color.primary,
                fontSize: 15,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ],
    );

    if (wide) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(child: details),
          const SizedBox(width: 32),
          qr,
        ],
      );
    }
    return details;
  }

  Future<void> _shareLink(BuildContext btnContext, String message) async {
    final box = btnContext.findRenderObject() as RenderBox?;
    await share_plus.Share.share(
      message,
      sharePositionOrigin: box == null
          ? null
          : box.localToGlobal(Offset.zero) & box.size,
    );
  }
}

void _copy(BuildContext context, OColor color, String value, String what) {
  Clipboard.setData(ClipboardData(text: value));
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger != null) _snack(messenger, color, '$what copied');
}

class _BigButton extends StatelessWidget {
  const _BigButton({
    required this.color,
    required this.label,
    required this.icon,
    required this.onPressed,
    this.filled = false,
  });

  final OColor color;
  final String label;
  final IconData icon;
  final VoidCallback onPressed;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final style = GoogleFonts.inter(fontSize: 15, fontWeight: FontWeight.w700);
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(12),
    );
    return SizedBox(
      width: double.infinity,
      height: 52,
      child: filled
          ? ElevatedButton.icon(
              onPressed: onPressed,
              icon: Icon(icon, size: 20),
              label: Text(label, style: style),
              style: ElevatedButton.styleFrom(
                backgroundColor: color.primary,
                foregroundColor: Colors.white,
                elevation: 0,
                shape: shape,
              ),
            )
          : OutlinedButton.icon(
              onPressed: onPressed,
              icon: Icon(icon, size: 20),
              label: Text(label, style: style),
              style: OutlinedButton.styleFrom(
                foregroundColor: color.secondary,
                side: BorderSide(color: color.primary.withValues(alpha: 0.5)),
                shape: shape,
              ),
            ),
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
        color: color.secondary,
        fontSize: 15,
        fontWeight: FontWeight.w600,
      ),
    );
  }
}

part of '../view.dart';

/// When a link that still works expires, to put after "expires": "in 40
/// minutes", "in 5 hours", "tomorrow" or "in 7 days", by this device's
/// calendar. The website's endText (send.js) follows the same rules.
String linkExpiryLabel(DateTime expiresAt, [DateTime? now]) {
  final today = (now ?? DateTime.now()).toLocal();
  final end = expiresAt.toLocal();
  String within(int n, String unit) => 'in $n $unit${n == 1 ? '' : 's'}';
  final minutes = math.max(1, (end.difference(today).inSeconds / 60).round());
  if (minutes < 60) return within(minutes, 'minute');
  final hours = (minutes / 60).round();
  // UTC, because a local day is 23 or 25 hours long when the clocks change.
  final days = DateTime.utc(
    end.year,
    end.month,
    end.day,
  ).difference(DateTime.utc(today.year, today.month, today.day)).inDays;
  if (days < 1 || hours < 12) return within(hours, 'hour');
  return days == 1 ? 'tomorrow' : within(days, 'day');
}

/// What the OS share sheet sends along with the link.
String shareMessage(
  String link,
  DateTime expiresAt, [
  DateTime? now,
  bool once = false,
]) {
  final t = now ?? DateTime.now();
  final expiry = expiresAt.isAfter(t)
      ? 'The link expires ${linkExpiryLabel(expiresAt, t)}'
      : 'The link has expired';
  return 'I sent you files with Odin. Open the link on any phone or computer, '
      'no app needed. ${once ? 'It works for one download. ' : ''}$expiry:\n$link';
}

/// Said after copying: the copied text itself has no end time.
String copiedMessage(String what, DateTime expiresAt, [DateTime? now]) {
  final t = now ?? DateTime.now();
  return expiresAt.isAfter(t)
      ? '$what copied. The link expires ${linkExpiryLabel(expiresAt, t)}. '
            'Tell them soon.'
      : '$what copied. This link has expired.';
}

/// Rebuilds [builder] when the app comes back or a minute passes, so relative
/// expiry text like "tomorrow" is never left stale overnight.
class ExpiryClock extends StatefulWidget {
  const ExpiryClock({super.key, required this.builder});

  final WidgetBuilder builder;

  @override
  State<ExpiryClock> createState() => _ExpiryClockState();
}

class _ExpiryClockState extends State<ExpiryClock> {
  static const _tick = Duration(minutes: 1);
  AppLifecycleListener? _lifecycle;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _refresh);
    _timer = Timer.periodic(_tick, (_) => _refresh());
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _timer?.cancel();
    _lifecycle?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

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
  Widget build(BuildContext context) => ExpiryClock(
    builder: (context) {
      final now = DateTime.now();
      final link = result.code.link(linkBase).toString();
      final typed = result.code.typed;
      final words = result.code.isWords;
      final until = !result.expiresAt.isAfter(now)
          ? 'link has expired'
          : '${result.once ? 'link works for one download, ' : 'link '}'
                'expires ${linkExpiryLabel(result.expiresAt, now)}';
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
          _ShareLabel(color: color, text: 'QR code'),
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
                size: wide ? 196 : 260,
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
          const SizedBox(height: 6),
          LinkSeen(
            result.code.id,
            color: color.secondaryOnBackground,
            align: TextAlign.start,
          ),
          const SizedBox(height: 14),
          Builder(
            builder: (btnContext) => _BigButton(
              color: color,
              label: 'Share link',
              icon: Icons.ios_share_rounded,
              filled: true,
              onPressed: () => _shareLink(
                btnContext,
                shareMessage(link, result.expiresAt, null, result.once),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: _BigButton(
                  color: color,
                  label: 'Copy link',
                  icon: Icons.copy_rounded,
                  onPressed: () =>
                      _copy(context, color, link, 'Link', result.expiresAt),
                ),
              ),
              if (!wide) ...[
                const SizedBox(width: 12),
                Expanded(
                  child: _BigButton(
                    color: color,
                    label: 'QR code',
                    icon: Icons.qr_code_rounded,
                    onPressed: () => _showQr(context, qr),
                  ),
                ),
              ],
            ],
          ),
          if (!result.code.isSplitLink) ...[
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
            if (words)
              _WordTiles(
                color: color,
                typed: typed,
                onCopy: () =>
                    _copy(context, color, typed, 'Words', result.expiresAt),
              )
            else
              _CodeBox(
                color: color,
                code: typed,
                onCopy: () =>
                    _copy(context, color, typed, 'Code', result.expiresAt),
              ),
            const SizedBox(height: 8),
            Text(
              'They type them in the Odin app, or at ${linkBase.host}.',
              style: GoogleFonts.inter(
                color: color.secondaryOnBackground,
                fontSize: 13,
                height: 1.45,
              ),
            ),
          ],
          const SizedBox(height: 20),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.lock_outline_rounded, color: color.primary, size: 20),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  result.once
                      ? 'The first person who downloads with the link or the '
                            'words gets the files. Then it stops. Odin can\'t '
                            'open them.'
                      : 'Anyone with the link or the words can open it until it '
                            'expires. Odin can\'t.',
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
    },
  );

  Future<void> _showQr(BuildContext context, Widget qr) =>
      showModalBottomSheet<void>(
        context: context,
        useSafeArea: true,
        isScrollControlled: true,
        showDragHandle: true,
        backgroundColor: color.background,
        builder: (_) => SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            24,
            0,
            24,
            24 + MediaQuery.paddingOf(context).bottom,
          ),
          child: Center(child: qr),
        ),
      );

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

/// The 5 words as numbered tiles: easy to read out, and what people remember
/// Odin by.
class _WordTiles extends StatelessWidget {
  const _WordTiles({
    required this.color,
    required this.typed,
    required this.onCopy,
  });

  final OColor color;
  final String typed;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final words = typed.split(' ');
    Widget tile(int i) => Container(
      constraints: const BoxConstraints(minHeight: 48),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: color.cardOnBackground,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.primary.withValues(alpha: 0.45)),
      ),
      child: Row(
        children: [
          Text(
            '${i + 1}',
            style: GoogleFonts.inter(
              color: color.secondaryOnBackground,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(width: 10),
          Flexible(
            child: Text(
              words[i],
              style: GoogleFonts.inter(
                color: color.secondary,
                fontSize: 22,
                fontWeight: FontWeight.w800,
                height: 1.2,
              ),
            ),
          ),
        ],
      ),
    );
    final copy = OutlinedButton(
      onPressed: onCopy,
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(48, 48),
        foregroundColor: color.primaryText,
        side: BorderSide(color: color.borderSubtleOnBackground),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
      child: Text(
        'Copy words',
        textAlign: TextAlign.center,
        style: GoogleFonts.inter(fontSize: 14, fontWeight: FontWeight.w700),
      ),
    );
    final cells = [
      for (var i = 0; i < words.length; i++)
        Semantics(
          label: i == 0 ? 'The ${words.length} words: $typed' : null,
          excludeSemantics: true,
          child: tile(i),
        ),
      copy,
    ];
    return Column(
      children: [
        for (var i = 0; i < cells.length; i += 2) ...[
          if (i > 0) const SizedBox(height: 8),
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: cells[i]),
                const SizedBox(width: 8),
                Expanded(
                  child: i + 1 < cells.length
                      ? cells[i + 1]
                      : const SizedBox.shrink(),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

/// The typed code of a share made before 5 words existed.
class _CodeBox extends StatelessWidget {
  const _CodeBox({
    required this.color,
    required this.code,
    required this.onCopy,
  });

  final OColor color;
  final String code;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    return Container(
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
              label: 'The code: $code',
              excludeSemantics: true,
              child: SelectableText(
                code,
                style: GoogleFonts.jetBrainsMono(
                  color: color.secondary,
                  fontSize: 22,
                  fontWeight: FontWeight.w700,
                  height: 1.35,
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: 'Copy the code',
            onPressed: onCopy,
            icon: Icon(
              Icons.copy_rounded,
              size: 20,
              color: color.secondaryOnBackground,
            ),
          ),
        ],
      ),
    );
  }
}

void _copy(
  BuildContext context,
  OColor color,
  String value,
  String what,
  DateTime expiresAt,
) {
  Clipboard.setData(ClipboardData(text: value));
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger != null) {
    _snack(messenger, color, copiedMessage(what, expiresAt));
  }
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
                // The theme paints button icons purple: unseen on purple.
                iconColor: Colors.white,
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

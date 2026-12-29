import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/pages/links/link_seen.dart';
import 'package:odin/pages/links/links.dart' show linkEnded, sendAgain;
import 'package:odin/pages/upload/view.dart'
    show ExpiryClock, ShareDetails, copiedMessage, uploadFailureMessage;
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';

/// Reduces awkward line breaks in the middle of file extensions (e.g. `.jp` / `g`).
String pendingUploadFileLabel(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot >= name.length - 1) return name;
  return '${name.substring(0, dot)}.\u2060${name.substring(dot + 1)}';
}

/// The desktop list of links, ended ones last. Phones use `LinksFeed`.
class PendingUploadsHomeSection extends StatefulWidget {
  const PendingUploadsHomeSection({
    super.key,
    required this.color,
    this.maxListHeight = 200,
  });

  final OColor color;
  final double maxListHeight;

  @override
  State<PendingUploadsHomeSection> createState() =>
      _PendingUploadsHomeSectionState();
}

class _PendingUploadsHomeSectionState extends State<PendingUploadsHomeSection> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      context.read<OdinNotifier>().refreshPendingUploads();
    });
  }

  void _showFeedback(BuildContext context, String message) {
    if (!mounted) return;
    final color = widget.color;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          message,
          style: GoogleFonts.inter(
            color: color.secondary,
            fontSize: 14,
            fontWeight: FontWeight.w500,
          ),
        ),
        backgroundColor: color.cardOnBackground,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        duration: const Duration(seconds: 4),
      ),
    );
  }

  Future<void> _resumeUpload(
    BuildContext context,
    core.PendingUpload upload,
  ) async {
    final failure = await context.read<OdinNotifier>().resumeUpload(upload);
    if (failure == null ||
        failure.reason == core.OdinFailureReason.cancelled ||
        !context.mounted) {
      return;
    }
    _showFeedback(context, uploadFailureMessage(failure));
  }

  Future<void> _confirmDelete(
    BuildContext context,
    core.PendingUpload upload,
  ) async {
    final color = widget.color;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: color.cardOnBackground,
        title: Text(
          'Delete ${upload.fileSummary ?? 'this upload'}?',
          style: GoogleFonts.inter(
            color: color.secondary,
            fontSize: 18,
            fontWeight: FontWeight.w800,
          ),
        ),
        content: Text(
          "The link stops working for everyone. Your own files aren't touched.",
          style: GoogleFonts.inter(
            color: color.secondaryOnBackground,
            fontSize: 14,
            height: 1.45,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(
              'Cancel',
              style: GoogleFonts.inter(
                color: color.secondaryOnBackground,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(
              'Delete',
              style: GoogleFonts.inter(
                color: color.error,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;

    final notifier = context.read<OdinNotifier>();
    final success = await notifier.deletePendingUpload(upload);
    if (!context.mounted) return;
    _showFeedback(
      context,
      success
          ? 'Deleted. The link no longer works.'
          : 'Could not delete. Check your connection and try again.',
    );
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.color;
    final titleSize = 15.0;
    final bodySize = 13.0;
    final tokenSize = 12.0;

    return ExpiryClock(
      builder: (context) => Consumer<OdinNotifier>(
        builder: (context, pending, _) {
          final items = pending.yourLinks;
          if (items.isEmpty) return const SizedBox.shrink();
          Widget buildRow(BuildContext context, int index) {
            final u = items[index];
            final title = pendingUploadFileLabel(u.fileSummary ?? u.id);
            final running = pending.isUploading(u);
            final deleting = pending.isDeleting(u);
            final progress = pending.uploadProgressOf(u);
            final percent = ((running ? progress ?? 0 : uploadedShare(u)) * 100)
                .floor();
            final now = DateTime.now();
            final ended = linkEnded(u, now);
            final status = deleting
                ? 'Deleting…'
                : u.isFinished
                ? pendingLinkLeftLabel(u, now)
                : running
                ? 'Sending… $percent%'
                : 'Paused at $percent%';
            final canOpen =
                u.isFinished && u.code != null && !ended && !deleting;
            final closed = u.isFinished && isLinkClosed(u);
            return Semantics(
              container: true,
              label: '$title. $status',
              child: Material(
                color: color.cardOnBackground,
                borderRadius: BorderRadius.circular(12),
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: canOpen && !closed
                      ? () => showUploadDetailsSheet(context, color, u)
                      : null,
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 56),
                    padding: EdgeInsets.fromLTRB(14, 12, 4, 12),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: color.secondaryOnBackground.withValues(
                          alpha: 0.12,
                        ),
                      ),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: GoogleFonts.inter(
                                  color: color.secondary,
                                  fontSize: bodySize,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              SizedBox(height: 4),
                              Text(
                                status,
                                style: GoogleFonts.inter(
                                  color: color.primaryText,
                                  fontSize: tokenSize,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              if (u.isFinished && u.code != null && !ended) ...[
                                const SizedBox(height: 4),
                                Text(
                                  u.code!.typed,
                                  style: GoogleFonts.jetBrainsMono(
                                    color: color.secondaryOnBackground,
                                    fontSize: tokenSize,
                                  ),
                                ),
                              ],
                              if (!u.isFinished && !deleting) ...[
                                const SizedBox(height: 6),
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(4),
                                  child: LinearProgressIndicator(
                                    value: running
                                        ? progress
                                        : uploadedShare(u),
                                    minHeight: 4,
                                    backgroundColor:
                                        color.borderSubtleOnBackground,
                                    valueColor: AlwaysStoppedAnimation(
                                      color.primary,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        if (!u.isFinished && !running && !deleting)
                          _RowButton(
                            color: color,
                            label: 'Resume',
                            size: bodySize,
                            onPressed: () => _resumeUpload(context, u),
                          ),
                        if (!u.isFinished && running && !deleting)
                          _RowButton(
                            color: color,
                            label: 'Pause',
                            size: bodySize,
                            onPressed: () => unawaited(pending.pauseUpload(u)),
                          ),
                        if (canOpen && !closed)
                          _RowButton(
                            color: color,
                            label: 'Share',
                            size: bodySize,
                            onPressed: () =>
                                showUploadDetailsSheet(context, color, u),
                          ),
                        if ((ended || closed) && !deleting)
                          _RowButton(
                            color: color,
                            label: 'Send again',
                            size: bodySize,
                            onPressed: () => unawaited(sendAgain(context, u)),
                          ),
                        if (!deleting)
                          PopupMenuButton<String>(
                            tooltip: 'More for $title',
                            icon: Icon(
                              Icons.more_vert_rounded,
                              color: color.secondaryOnBackground,
                            ),
                            style: IconButton.styleFrom(
                              minimumSize: const Size(44, 44),
                            ),
                            onSelected: (v) {
                              if (v == 'copy' && u.code != null) {
                                Clipboard.setData(
                                  ClipboardData(
                                    text: u.code!
                                        .link(pending.linkBase)
                                        .toString(),
                                  ),
                                );
                                _showFeedback(
                                  context,
                                  copiedMessage('Link', u.expiresAt),
                                );
                              } else if (v == 'again') {
                                unawaited(sendAgain(context, u));
                              } else if (v == 'remove') {
                                unawaited(pending.forgetEndedLink(u));
                              } else if (v == 'delete') {
                                _confirmDelete(context, u);
                              }
                            },
                            itemBuilder: (_) {
                              final endedNow = linkEnded(u);
                              final canOpenNow =
                                  u.isFinished &&
                                  u.code != null &&
                                  !endedNow &&
                                  !deleting;
                              return [
                                if (canOpenNow && !closed)
                                  const PopupMenuItem(
                                    value: 'copy',
                                    child: Text('Copy link'),
                                  ),
                                if (canOpenNow && !closed)
                                  const PopupMenuItem(
                                    value: 'again',
                                    child: Text('Send again'),
                                  ),
                                if (endedNow)
                                  const PopupMenuItem(
                                    value: 'remove',
                                    child: Text('Remove from list'),
                                  )
                                else
                                  PopupMenuItem(
                                    value: 'delete',
                                    child: Text(
                                      'Delete',
                                      style: TextStyle(color: color.error),
                                    ),
                                  ),
                              ];
                            },
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          }

          final list = ConstrainedBox(
            constraints: BoxConstraints(maxHeight: widget.maxListHeight),
            child: ListView.separated(
              shrinkWrap: true,
              physics: const ClampingScrollPhysics(),
              itemCount: items.length,
              separatorBuilder: (_, _) => const SizedBox(height: 10),
              itemBuilder: buildRow,
            ),
          );

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Your links (${items.length})',
                style: GoogleFonts.inter(
                  color: color.secondary,
                  fontSize: titleSize,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.2,
                ),
              ),
              SizedBox(height: 8),
              Text(
                'Share a link again, or delete it early. Ended links stay here '
                'for 2 weeks.',
                style: GoogleFonts.inter(
                  color: color.secondaryOnBackground,
                  fontSize: tokenSize,
                  height: 1.35,
                ),
              ),
              SizedBox(height: 12),
              list,
            ],
          );
        },
      ),
    );
  }
}

/// Share of the parts already sent, for a paused upload.
double uploadedShare(core.PendingUpload u) {
  final job = u.job;
  if (job == null || job.partCount == 0) return 0;
  return job.etags.length / job.partCount;
}

/// "Opened · 23 h left", "Downloaded, link closed" or "Ended" for a finished
/// upload.
String pendingLinkLeftLabel(core.PendingUpload u, [DateTime? now]) =>
    linkStatusLabel(u, now);

class _RowButton extends StatelessWidget {
  const _RowButton({
    required this.color,
    required this.label,
    required this.size,
    required this.onPressed,
  });

  final OColor color;
  final String label;
  final double size;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return TextButton(
      style: TextButton.styleFrom(
        minimumSize: const Size(44, 44),
        padding: const EdgeInsets.symmetric(horizontal: 10),
      ),
      onPressed: onPressed,
      child: Text(
        label,
        style: GoogleFonts.inter(
          color: color.primary,
          fontSize: size,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

/// The link, QR and 5 words of a finished upload, read-only.
Future<void> showUploadDetailsSheet(
  BuildContext context,
  OColor color,
  core.PendingUpload u,
) {
  final code = u.code;
  if (code == null) return Future.value();
  final linkBase = context.read<OdinNotifier>().linkBase;
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: color.background,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    clipBehavior: Clip.antiAlias,
    builder: (ctx) => SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  u.fileSummary ?? 'Your files',
                  style: GoogleFonts.inter(
                    color: color.secondary,
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Close',
                onPressed: () => Navigator.of(ctx).pop(),
                style: IconButton.styleFrom(minimumSize: const Size(48, 48)),
                icon: Icon(
                  Icons.close_rounded,
                  color: color.secondaryOnBackground,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          ShareDetails(
            color: color,
            result: core.UploadResult(
              code: code,
              ownerSecret: u.ownerSecret ?? '',
              expiresAt: u.expiresAt,
              once: u.once,
            ),
            linkBase: linkBase,
          ),
        ],
      ),
    ),
  );
}

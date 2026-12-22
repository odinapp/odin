import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/pages/upload/view.dart'
    show ShareDetails, uploadFailureMessage;
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';

/// Reduces awkward line breaks in the middle of file extensions (e.g. `.jp` / `g`).
String pendingUploadFileLabel(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot >= name.length - 1) return name;
  return '${name.substring(0, dot)}.\u2060${name.substring(dot + 1)}';
}

/// Lists uploads stored locally that can still be deleted on the server.
class PendingUploadsHomeSection extends StatefulWidget {
  const PendingUploadsHomeSection({
    super.key,
    required this.color,
    this.compact = true,
    this.maxListHeight = 200,
    this.showHeader = true,
    this.limit,
    this.hideWhenEmpty = false,
  });

  final OColor color;
  final bool compact;
  final double maxListHeight;

  /// When false (e.g. bottom sheet), only the list or empty state is shown;
  /// the parent supplies the title row.
  final bool showHeader;

  /// Show only the newest [limit] rows (Home cards). Null: all, with the full
  /// words of each link.
  final int? limit;

  /// Draw nothing when there are no uploads (Home), not the empty message.
  final bool hideWhenEmpty;

  @override
  State<PendingUploadsHomeSection> createState() =>
      _PendingUploadsHomeSectionState();
}

class _PendingUploadsHomeSectionState extends State<PendingUploadsHomeSection> {
  String? _noticeMessage;
  bool _noticeIsError = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      context.read<OdinNotifier>().refreshPendingUploads();
    });
  }

  void _showFeedback(
    BuildContext context,
    String message, {
    bool isError = false,
  }) {
    if (!mounted) return;
    if (!widget.showHeader) {
      setState(() {
        _noticeMessage = message;
        _noticeIsError = isError;
      });
      return;
    }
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
        duration: const Duration(seconds: 3),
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
    _showFeedback(context, uploadFailureMessage(failure), isError: true);
  }

  Widget? _buildNotice(OColor color) {
    final message = _noticeMessage;
    if (widget.showHeader || message == null) return null;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
        decoration: BoxDecoration(
          color: color.cardOnBackground,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: (_noticeIsError ? color.error : color.primary).withValues(
              alpha: 0.4,
            ),
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                message,
                style: GoogleFonts.inter(
                  color: _noticeIsError ? color.error : color.secondary,
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  height: 1.35,
                ),
              ),
            ),
            IconButton(
              tooltip: 'Dismiss',
              visualDensity: VisualDensity.compact,
              onPressed: () => setState(() => _noticeMessage = null),
              icon: Icon(
                Icons.close_rounded,
                size: 18,
                color: color.secondaryOnBackground,
              ),
            ),
          ],
        ),
      ),
    );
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
      isError: !success,
    );
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.color;
    final titleSize = widget.compact ? 13.0 : 15.0;
    final bodySize = widget.compact ? 12.0 : 13.0;
    final tokenSize = widget.compact ? 11.0 : 12.0;

    return Consumer<OdinNotifier>(
      builder: (context, pending, _) {
        final notice = _buildNotice(color);
        if (pending.pendingItems.isEmpty) {
          if (widget.hideWhenEmpty) return notice ?? const SizedBox.shrink();
          if (!widget.showHeader) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ?notice,
                _PendingUploadsSheetEmpty(color: color),
              ],
            );
          }
          return const SizedBox.shrink();
        }

        final items = widget.limit == null
            ? pending.pendingItems
            : pending.pendingItems.take(widget.limit!).toList();
        Widget buildRow(BuildContext context, int index) {
          final u = items[index];
          final title = pendingUploadFileLabel(u.fileSummary ?? u.id);
          final running = pending.isUploading(u);
          final deleting = pending.isDeleting(u);
          final progress = pending.uploadProgressOf(u);
          final percent = ((running ? progress ?? 0 : _doneShare(u)) * 100)
              .floor();
          final status = deleting
              ? 'Deleting…'
              : u.isFinished
              ? pendingLinkLeftLabel(u)
              : running
              ? 'Sending… $percent%'
              : 'Paused at $percent%';
          final canOpen = u.isFinished && u.code != null && !deleting;
          return Semantics(
            container: true,
            label: '$title. $status',
            child: Material(
              color: color.cardOnBackground,
              borderRadius: BorderRadius.circular(12),
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: canOpen
                    ? () => showUploadDetailsSheet(context, color, u)
                    : null,
                child: Container(
                  constraints: const BoxConstraints(minHeight: 56),
                  padding: EdgeInsets.fromLTRB(
                    widget.compact ? 12 : 14,
                    widget.compact ? 10 : 12,
                    4,
                    widget.compact ? 10 : 12,
                  ),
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
                            SizedBox(height: widget.compact ? 2 : 4),
                            Text(
                              status,
                              style: GoogleFonts.inter(
                                color: color.primaryText,
                                fontSize: tokenSize,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            if (widget.limit == null &&
                                u.isFinished &&
                                u.code != null) ...[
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
                                  value: running ? progress : _doneShare(u),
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
                      if (canOpen)
                        _RowButton(
                          color: color,
                          label: 'Share',
                          size: bodySize,
                          onPressed: () =>
                              showUploadDetailsSheet(context, color, u),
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
                              _showFeedback(context, 'Link copied');
                            } else if (v == 'delete') {
                              _confirmDelete(context, u);
                            }
                          },
                          itemBuilder: (_) => [
                            if (u.isFinished && u.code != null)
                              const PopupMenuItem(
                                value: 'copy',
                                child: Text('Copy link'),
                              ),
                            PopupMenuItem(
                              value: 'delete',
                              child: Text(
                                'Delete',
                                style: TextStyle(color: color.error),
                              ),
                            ),
                          ],
                        ),
                    ],
                  ),
                ),
              ),
            ),
          );
        }

        final gap = SizedBox(height: widget.compact ? 8 : 10);
        // A short Home list is a plain Column (the Home body measures its
        // height); the long ones scroll.
        final list = widget.limit != null
            ? Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < items.length; i++) ...[
                    if (i > 0) gap,
                    buildRow(context, i),
                  ],
                ],
              )
            : ConstrainedBox(
                constraints: BoxConstraints(maxHeight: widget.maxListHeight),
                child: ListView.separated(
                  shrinkWrap: true,
                  physics: const ClampingScrollPhysics(),
                  itemCount: items.length,
                  separatorBuilder: (context, index) => gap,
                  itemBuilder: buildRow,
                ),
              );

        if (!widget.showHeader) {
          if (notice == null) return list;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [notice, list],
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Your links (${pending.pendingItems.length})',
              style: GoogleFonts.inter(
                color: color.secondary,
                fontSize: titleSize,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.2,
              ),
            ),
            SizedBox(height: widget.compact ? 6 : 8),
            Text(
              'Share a link again, or delete it before it expires.',
              style: GoogleFonts.inter(
                color: color.secondaryOnBackground,
                fontSize: tokenSize,
                height: 1.35,
              ),
            ),
            SizedBox(height: widget.compact ? 10 : 12),
            list,
          ],
        );
      },
    );
  }
}

class _PendingUploadsSheetEmpty extends StatelessWidget {
  const _PendingUploadsSheetEmpty({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 28),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.inventory_2_outlined,
            size: 44,
            color: color.secondaryOnBackground.withValues(alpha: 0.55),
          ),
          const SizedBox(height: 16),
          Text(
            'Nothing here yet',
            textAlign: TextAlign.center,
            style: GoogleFonts.inter(
              color: color.secondary,
              fontSize: 16,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            'Files you send show up here, so you can share the link again or delete it early.',
            textAlign: TextAlign.center,
            style: GoogleFonts.inter(
              color: color.secondaryOnBackground,
              fontSize: 13,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }
}

/// Share of the parts already sent, for a paused upload.
double _doneShare(core.PendingUpload u) {
  final job = u.job;
  if (job == null || job.partCount == 0) return 0;
  return job.etags.length / job.partCount;
}

/// "Link works 23 h more" for a finished upload.
String pendingLinkLeftLabel(core.PendingUpload u) {
  final d = u.expiresAt.difference(DateTime.now());
  if (d.isNegative) return 'Link expired';
  if (d.inDays > 0) return 'Link works ${d.inDays} d more';
  if (d.inHours > 0) return 'Link works ${d.inHours} h more';
  if (d.inMinutes > 0) return 'Link works ${d.inMinutes} min more';
  return 'Link ends soon';
}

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
            ),
            linkBase: linkBase,
          ),
        ],
      ),
    ),
  );
}

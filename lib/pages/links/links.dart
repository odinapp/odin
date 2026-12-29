import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:odin/design/design.dart';
import 'package:odin/design/stickers.dart';
import 'package:odin/pages/links/link_seen.dart';
import 'package:odin/pages/upload/view.dart'
    show linkExpiryLabel, shareMessage, uploadFailureMessage;
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/utilities/byte_formatter.dart';
import 'package:odin/widgets/pending_uploads_home_section.dart'
    show uploadedShare;
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart' as share_plus;

String _name(core.PendingUpload u) => u.fileSummary ?? 'Your files';

/// "23 h left" for a finished upload.
String linkTimeLeft(core.PendingUpload u, [DateTime? now]) {
  final d = u.expiresAt.difference(now ?? DateTime.now());
  if (d.isNegative) return 'Expired';
  if (d.inDays > 1) return '${d.inDays} days left';
  if (d.inHours > 0) return '${d.inHours} h left';
  if (d.inMinutes > 0) return '${d.inMinutes} min left';
  return 'Ends soon';
}

void _say(ScaffoldMessengerState messenger, String text) => messenger
  ..hideCurrentSnackBar()
  ..showSnackBar(SnackBar(content: Text(text)));

void _copy(BuildContext context, String value, String done) {
  unawaited(Clipboard.setData(ClipboardData(text: value)));
  _say(ScaffoldMessenger.of(context), done);
}

/// Opens the phone's share sheet. [context] is the button's, for iPad.
Future<void> _share(
  BuildContext context,
  String link,
  DateTime expiresAt, {
  bool once = false,
}) {
  final box = context.findRenderObject() as RenderBox?;
  return share_plus.Share.share(
    shareMessage(link, expiresAt, null, once),
    sharePositionOrigin: box == null
        ? null
        : box.localToGlobal(Offset.zero) & box.size,
  );
}

Future<void> _open(BuildContext context, Widget page) =>
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));

/// Asks, then deletes [u] on the server. True when it is gone.
Future<bool> _delete(BuildContext context, core.PendingUpload u) async {
  final notifier = context.read<OdinNotifier>();
  // Not [context] later: a card drops its menu while it is being deleted.
  final messenger = ScaffoldMessenger.of(context);
  final name = _name(u);
  final sure = await confirmSheet(
    context,
    hero: ParcelCard(
      ParcelKind.of(u.fileSummary),
      size: 132,
      stickers: const [
        (
          art: StickerArt.ghost,
          size: 60,
          angle: 12,
          left: null,
          top: null,
          right: -26,
          bottom: -10,
        ),
      ],
    ),
    heroHeight: 132,
    title: 'Delete $name?',
    keep: name,
    body: "The link stops working for everyone. Your own files aren't touched.",
    yes: 'Delete the link',
    no: 'Keep it',
    yesFirst: true,
  );
  if (!sure) return false;
  final gone = await notifier.deletePendingUpload(u);
  if (messenger.mounted) {
    _say(
      messenger,
      gone
          ? 'Deleted. The link no longer works.'
          : 'Could not delete. Check your connection and try again.',
    );
  }
  return gone;
}

Future<void> _resume(BuildContext context, core.PendingUpload u) async {
  // Not [context] later: an upload that can't go on drops its card.
  final messenger = ScaffoldMessenger.of(context);
  final failure = await context.read<OdinNotifier>().resumeUpload(u);
  if (failure == null ||
      failure.reason == core.OdinFailureReason.cancelled ||
      !messenger.mounted) {
    return;
  }
  _say(messenger, uploadFailureMessage(failure));
}

/// What the cards need to know about one upload.
class _Status {
  /// Rebuilds the card only when something it shows changed, not on every
  /// progress tick of another transfer.
  static _Status of(BuildContext context, core.PendingUpload u) =>
      context.select<OdinNotifier, _Status>((n) => _Status(n, u));

  _Status(OdinNotifier n, core.PendingUpload u)
    : running = n.isUploading(u),
      deleting = n.isDeleting(u),
      closed = u.isFinished && isLinkClosed(u),
      canOpen = u.isFinished && u.code != null && !n.isDeleting(u),
      share = u.isFinished
          ? null
          : n.isUploading(u)
          ? n.uploadProgressOf(u) ?? 0
          : uploadedShare(u) {
    final percent = ((share ?? 0) * 100).floor();
    label = deleting
        ? 'Deleting…'
        : u.isFinished
        ? linkStatusLabel(u)
        : running
        ? 'Sending, $percent%'
        : 'Paused at $percent%';
    final bytes = u.size ?? u.job?.sourceSize;
    final size = bytes == null ? null : formatBytes(bytes, 0);
    detail = [
      ?size,
      if (u.isFinished && !closed)
        u.once
            ? 'works for one download, until ${linkExpiryLabel(u.expiresAt)}'
            : 'works until ${linkExpiryLabel(u.expiresAt)}',
    ].join(', ');
  }

  final bool running;
  final bool deleting;
  final bool closed;
  final bool canOpen;

  /// 0..1 sent so far. Null once finished.
  final double? share;
  late final String label;
  late final String detail;

  (bool, bool, bool, bool, double?, String, String) get _all =>
      (running, deleting, closed, canOpen, share, label, detail);

  @override
  bool operator ==(Object other) => other is _Status && other._all == _all;

  @override
  int get hashCode => _all.hashCode;
}

/// The swipeable cards on Home, newest first.
class LinksFeed extends StatelessWidget {
  const LinksFeed({super.key});

  static const _width = 280.0, _gap = 14.0, _most = 8;

  @override
  Widget build(BuildContext context) {
    final items = context.select<OdinNotifier, List<core.PendingUpload>>(
      (n) => n.pendingItems,
    );
    final shown = items.take(_most).toList();
    // Centres the first card. The page adds a margin of 22 around this.
    final side = math.max(
      0.0,
      (math.min(MediaQuery.sizeOf(context).width, 480) - 44 - _width) / 2,
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          clipBehavior: Clip.none,
          physics: const _SnapPhysics(_width + _gap),
          padding: EdgeInsets.symmetric(horizontal: side),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final (i, u) in shown.indexed) ...[
                if (i > 0) const SizedBox(width: _gap),
                SizedBox(
                  width: _width,
                  child: _FeedCard(u, first: i == 0),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 10),
        PillButton(
          items.length > 1 ? 'See all ${items.length}' : 'See all',
          onPressed: () {
            // Drops links that expired while Home was open.
            unawaited(context.read<OdinNotifier>().refreshPendingUploads());
            _open(context, const LinksPage());
          },
        ),
      ],
    );
  }
}

/// Stops with a card in the middle.
class _SnapPhysics extends ScrollPhysics {
  const _SnapPhysics(this.extent, {super.parent});

  final double extent;

  @override
  _SnapPhysics applyTo(ScrollPhysics? ancestor) =>
      _SnapPhysics(extent, parent: buildParent(ancestor));

  @override
  Simulation? createBallisticSimulation(ScrollMetrics p, double velocity) {
    if (p.outOfRange) return super.createBallisticSimulation(p, velocity);
    final page = p.pixels / extent;
    final to =
        (velocity.abs() < 50
            ? page.round()
            : velocity > 0
            ? page.ceil()
            : page.floor()) *
        extent;
    final target = to.clamp(p.minScrollExtent, p.maxScrollExtent);
    if ((target - p.pixels).abs() < toleranceFor(p).distance) return null;
    return ScrollSpringSimulation(
      spring,
      p.pixels,
      target,
      velocity,
      tolerance: toleranceFor(p),
    );
  }

  @override
  bool get allowImplicitScrolling => false;
}

class _FeedCard extends StatelessWidget {
  const _FeedCard(this.upload, {required this.first});

  final core.PendingUpload upload;
  final bool first;

  @override
  Widget build(BuildContext context) {
    final u = upload;
    final status = _Status.of(context, u);
    final name = _name(u);
    final kind = ParcelKind.of(u.fileSummary);
    final size = Look.fit(context, 238);
    void open() => _open(context, LinkPage(u));
    return Semantics(
      container: true,
      label: '$name. ${status.label}',
      explicitChildNodes: true,
      child: Column(
        children: [
          GestureDetector(
            onTap: status.canOpen ? open : null,
            excludeFromSemantics: true,
            child: Stack(
              alignment: Alignment.topCenter,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 22),
                  child: ParcelCard(
                    kind,
                    size: size,
                    progress: status.share,
                    off: status.deleting,
                    stickers: [
                      if (first)
                        const (
                          art: StickerArt.heart,
                          size: 54,
                          angle: -14,
                          left: -24,
                          top: null,
                          right: null,
                          bottom: 26,
                        ),
                      (
                        art: status.running ? StickerArt.star : kind.sticker,
                        size: status.running ? 44 : 72,
                        angle: 11,
                        left: null,
                        top: status.running ? 14 : null,
                        right: -24,
                        bottom: status.running ? null : -14,
                      ),
                    ],
                  ),
                ),
                ExcludeSemantics(child: NameTag(name)),
              ],
            ),
          ),
          const SizedBox(height: 16),
          ExcludeSemantics(
            child: Text(
              status.label,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: Look.text(18, weight: FontWeight.w700, height: 1.2),
            ),
          ),
          Body(status.detail, size: 13),
          const SizedBox(height: 12),
          if (!status.deleting) _actions(context, status, open),
        ],
      ),
    );
  }

  Widget _actions(BuildContext context, _Status status, VoidCallback open) {
    final u = upload;
    final link = u.code?.link(context.read<OdinNotifier>().linkBase).toString();
    return Wrap(
      alignment: WrapAlignment.center,
      spacing: 9,
      runSpacing: 8,
      children: [
        if (status.canOpen && !status.closed) ...[
          Builder(
            builder: (button) => _Action(
              'Share',
              Icons.ios_share_rounded,
              () => unawaited(_share(button, link!, u.expiresAt, once: u.once)),
            ),
          ),
          IconTile(
            Icons.copy_rounded,
            tooltip: 'Copy link',
            onPressed: () => _copy(context, link!, 'Link copied'),
          ),
          IconTile(
            Icons.qr_code_rounded,
            tooltip: 'QR code and words',
            onPressed: open,
          ),
        ] else if (!u.isFinished)
          status.running
              ? _Action(
                  'Pause',
                  Icons.pause_rounded,
                  () => unawaited(context.read<OdinNotifier>().pauseUpload(u)),
                )
              : _Action(
                  'Resume',
                  Icons.play_arrow_rounded,
                  () => unawaited(_resume(context, u)),
                ),
        _More(u),
      ],
    );
  }
}

/// The purple button under a card.
class _Action extends StatelessWidget {
  const _Action(this.label, this.icon, this.onPressed);

  final String label;
  final IconData icon;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => Press(
    child: TextButton.icon(
      onPressed: onPressed,
      icon: Icon(icon, size: 20),
      label: Text(label),
      style: TextButton.styleFrom(
        minimumSize: const Size(48, 48),
        padding: const EdgeInsets.symmetric(horizontal: 18),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        backgroundColor: Look.mainButton,
        foregroundColor: Colors.white,
        iconColor: Colors.white,
        textStyle: Look.text(15, weight: FontWeight.w700, height: 1.2),
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(18),
        ),
      ),
    ),
  );
}

/// Copy link and Delete.
class _More extends StatelessWidget {
  const _More(this.upload);

  final core.PendingUpload upload;

  @override
  Widget build(BuildContext context) {
    final u = upload;
    PopupMenuItem<VoidCallback> item(
      String label,
      IconData icon,
      Color color,
      VoidCallback run,
    ) => PopupMenuItem(
      value: run,
      height: 50,
      child: Row(
        children: [
          Icon(icon, size: 20, color: color),
          const SizedBox(width: 11),
          Text(
            label,
            style: Look.text(15, color: color, weight: FontWeight.w600),
          ),
        ],
      ),
    );
    return PopupMenuButton<VoidCallback>(
      tooltip: 'More for ${_name(u)}',
      color: const Color(0xFF302D38),
      surfaceTintColor: Colors.transparent,
      constraints: const BoxConstraints(minWidth: 200),
      shape: RoundedSuperellipseBorder(borderRadius: BorderRadius.circular(24)),
      icon: const Icon(Icons.more_horiz_rounded, size: 21, color: Colors.white),
      style: IconButton.styleFrom(
        fixedSize: const Size.square(48),
        padding: EdgeInsets.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        backgroundColor: const Color(0x1CFFFFFF),
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(17),
        ),
      ),
      onSelected: (run) => run(),
      itemBuilder: (_) => [
        if (u.isFinished && u.code != null && !isLinkClosed(u))
          item(
            'Copy link',
            Icons.copy_rounded,
            Colors.white,
            () => _copy(
              context,
              u.code!.link(context.read<OdinNotifier>().linkBase).toString(),
              'Link copied',
            ),
          ),
        item(
          'Delete',
          Icons.delete_outline_rounded,
          Look.badText,
          () => unawaited(_delete(context, u)),
        ),
      ],
    );
  }
}

/// Every link, two to a row.
class LinksPage extends StatelessWidget {
  const LinksPage({super.key});

  @override
  Widget build(BuildContext context) {
    final items = context.select<OdinNotifier, List<core.PendingUpload>>(
      (n) => n.pendingItems,
    );
    return Scaffold(
      backgroundColor: Colors.black,
      body: Glow(
        child: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: ListView.builder(
                padding: const EdgeInsets.fromLTRB(22, 4, 22, 24),
                // The header, then rows of two.
                itemCount: 1 + math.max(1, (items.length + 1) ~/ 2),
                itemBuilder: (context, i) {
                  if (i == 0) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        TopBar(
                          leading: IconTile.back(
                            onPressed: () => Navigator.pop(context),
                          ),
                        ),
                        const SizedBox(height: 10),
                        const BigTitle(
                          'Your links',
                          size: 40,
                          align: TextAlign.start,
                        ),
                        const SizedBox(height: 6),
                        const Body(
                          'Share a link again, or delete it early.',
                          align: TextAlign.start,
                        ),
                        const SizedBox(height: 16),
                      ],
                    );
                  }
                  if (items.isEmpty) return const _NoLinks();
                  final at = (i - 1) * 2;
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 22),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final j in [at, at + 1]) ...[
                          if (j > at) const SizedBox(width: 14),
                          Expanded(
                            child: j < items.length
                                ? _GridCard(items[j])
                                : const SizedBox.shrink(),
                          ),
                        ],
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _NoLinks extends StatelessWidget {
  const _NoLinks();

  @override
  Widget build(BuildContext context) => const Padding(
    padding: EdgeInsets.symmetric(vertical: 60),
    child: Column(
      children: [
        Sticker(StickerArt.box, 120, angle: -6, float: true),
        SizedBox(height: 26),
        BigTitle('Nothing here yet', size: 25),
        SizedBox(height: 8),
        Body(
          'Files you send show up here, so you can share the link again or '
          'delete it early.',
        ),
      ],
    ),
  );
}

class _GridCard extends StatelessWidget {
  const _GridCard(this.upload);

  final core.PendingUpload upload;

  @override
  Widget build(BuildContext context) {
    final u = upload;
    final status = _Status.of(context, u);
    final name = _name(u);
    void open() => _open(context, LinkPage(u));
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: '$name. ${status.label}',
      child: LayoutBuilder(
        builder: (context, box) => Column(
          children: [
            GestureDetector(
              onTap: status.canOpen ? open : null,
              excludeFromSemantics: true,
              child: Stack(
                alignment: Alignment.topCenter,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 13),
                    child: ParcelCard(
                      ParcelKind.of(u.fileSummary),
                      size: math.min(146, box.maxWidth),
                      progress: status.share,
                      off: status.deleting,
                    ),
                  ),
                  ExcludeSemantics(child: NameTag(name, small: true)),
                ],
              ),
            ),
            const SizedBox(height: 9),
            ExcludeSemantics(
              child: Text(
                status.label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: Look.text(14, weight: FontWeight.w700, height: 1.2),
              ),
            ),
            const SizedBox(height: 7),
            if (!status.deleting)
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  if (status.canOpen && !status.closed)
                    IconTile(
                      Icons.ios_share_rounded,
                      tooltip: 'Share $name',
                      onPressed: open,
                    )
                  else if (!u.isFinished)
                    IconTile(
                      status.running
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                      tooltip: '${status.running ? 'Pause' : 'Resume'} $name',
                      onPressed: () => unawaited(
                        status.running
                            ? context.read<OdinNotifier>().pauseUpload(u)
                            : _resume(context, u),
                      ),
                    ),
                  _More(u),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

/// One finished link: the ticket again.
class LinkPage extends StatelessWidget {
  const LinkPage(this.upload, {super.key});

  final core.PendingUpload upload;

  @override
  Widget build(BuildContext context) {
    final u = context.select<OdinNotifier, core.PendingUpload>((n) {
      for (final item in n.pendingItems) {
        if (item.id == upload.id) return item;
      }
      return upload;
    });
    final closed = isLinkClosed(u);
    final result = core.UploadResult(
      code: u.code!,
      ownerSecret: u.ownerSecret ?? '',
      expiresAt: u.expiresAt,
      once: u.once,
    );
    return Scaffold(
      backgroundColor: Colors.black,
      body: LookPage(
        full: true,
        leading: IconTile.close(onPressed: () => Navigator.pop(context)),
        trailing: IconTile(
          Icons.delete_outline_rounded,
          tooltip: 'Delete this link',
          onPressed: () async {
            if (await _delete(context, u) && context.mounted) {
              Navigator.pop(context);
            }
          },
        ),
        children: [
          const Spacer(),
          const SizedBox(height: 30),
          LinkTicket(result: result, name: _name(u), bytes: u.size),
          const SizedBox(height: 14),
          LinkSeen(u.id),
          const SizedBox(height: 16),
          const Spacer(),
          if (!closed) LinkButtons(result),
        ],
      ),
    );
  }
}

/// The white ticket: name, end date, QR and the 5 words.
class LinkTicket extends StatelessWidget {
  const LinkTicket({
    super.key,
    required this.result,
    required this.name,
    this.bytes,
    this.stickers = const [],
  });

  final core.UploadResult result;
  final String name;
  final int? bytes;

  /// Extra stickers slapped on, as [Positioned] children.
  final List<Widget> stickers;

  @override
  Widget build(BuildContext context) {
    const grey = Color(0xFF5C5768);
    final base = context.read<OdinNotifier>().linkBase;
    final code = result.code;
    final until = linkExpiryLabel(result.expiresAt);
    final size = (bytes ?? 0) > 0 ? '${formatBytes(bytes!, 0)} · ' : '';
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Container(
          margin: const EdgeInsets.symmetric(horizontal: 6),
          decoration: ShapeDecoration(
            color: Colors.white,
            shape: RoundedSuperellipseBorder(
              borderRadius: BorderRadius.circular(41),
              side: const BorderSide(
                color: Color(0x3AFFFFFF),
                width: 9,
                strokeAlign: BorderSide.strokeAlignOutside,
              ),
            ),
          ),
          child: Column(
            children: [
              const SizedBox(height: 22),
              NameTag(name),
              const SizedBox(height: 10),
              Body(
                result.once
                    ? '${size}works for one download, until $until'
                    : '${size}works until $until',
                strong: null,
                size: 13,
                color: grey,
              ),
              const SizedBox(height: 10),
              Semantics(
                button: true,
                label: 'QR code of the share link. Show it large',
                // excludeSemantics drops the InkWell's action.
                onTap: () => _open(context, QrPage(result)),
                excludeSemantics: true,
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () => _open(context, QrPage(result)),
                  child: _Qr(code.link(base).toString(), 144),
                ),
              ),
              const SizedBox(height: 12),
              const SizedBox(
                height: 3,
                width: double.infinity,
                child: CustomPaint(painter: _DashPainter()),
              ),
              const SizedBox(height: 12),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Column(
                  children: [
                    Body(
                      code.isWords
                          ? 'or read out these 5 words'
                          : 'or read out this code',
                      size: 13,
                      color: grey,
                    ),
                    const SizedBox(height: 10),
                    if (code.isWords)
                      Semantics(
                        label: 'The 5 words: ${code.typed}',
                        excludeSemantics: true,
                        child: Wrap(
                          alignment: WrapAlignment.center,
                          spacing: 7,
                          runSpacing: 7,
                          children: [
                            for (final (i, w) in code.typed.split(' ').indexed)
                              WordSticker(w, i),
                          ],
                        ),
                      )
                    else
                      Semantics(
                        label: 'The code: ${code.typed}',
                        excludeSemantics: true,
                        child: Text(
                          code.typed,
                          textAlign: TextAlign.center,
                          style: Look.text(
                            18,
                            color: Look.ink,
                            weight: FontWeight.w800,
                          ),
                        ),
                      ),
                    const SizedBox(height: 11),
                    Body(
                      'Type them in the app or at ${base.host}',
                      size: 12,
                      color: grey,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        ...stickers,
      ],
    );
  }
}

class _Qr extends StatelessWidget {
  const _Qr(this.link, this.size);

  final String link;
  final double size;

  @override
  // The fixed box also answers for the QR widget's size, which it can't
  // report itself inside a page that measures its content.
  Widget build(BuildContext context) => SizedBox.square(
    dimension: size,
    child: QrImageView(
      data: link,
      size: size,
      padding: EdgeInsets.zero,
      semanticsLabel: '',
      eyeStyle: const QrEyeStyle(eyeShape: QrEyeShape.square, color: Look.ink),
      dataModuleStyle: const QrDataModuleStyle(
        dataModuleShape: QrDataModuleShape.square,
        color: Look.ink,
      ),
    ),
  );
}

class _DashPainter extends CustomPainter {
  const _DashPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = const Color(0xFFD8D3E2)
      ..strokeWidth = 2.5;
    for (var x = 0.0; x < size.width; x += 12) {
      canvas.drawLine(
        Offset(x, size.height / 2),
        Offset(math.min(x + 7, size.width), size.height / 2),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_DashPainter old) => false;
}

/// Share link, Copy link and Copy words.
class LinkButtons extends StatelessWidget {
  const LinkButtons(this.result, {super.key});

  final core.UploadResult result;

  @override
  Widget build(BuildContext context) {
    final code = result.code;
    final link = code.link(context.read<OdinNotifier>().linkBase).toString();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Builder(
          builder: (button) => BigButton(
            'Share link',
            icon: Icons.ios_share_rounded,
            onPressed: () => unawaited(
              _share(button, link, result.expiresAt, once: result.once),
            ),
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: BigButton(
                'Copy link',
                kind: ButtonKind.soft,
                onPressed: () => _copy(context, link, 'Link copied'),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: BigButton(
                code.isWords ? 'Copy words' : 'Copy code',
                kind: ButtonKind.soft,
                onPressed: () => _copy(
                  context,
                  code.typed,
                  code.isWords ? 'Words copied' : 'Code copied',
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// The QR code as large as the phone allows.
class QrPage extends StatelessWidget {
  const QrPage(this.result, {super.key});

  final core.UploadResult result;

  @override
  Widget build(BuildContext context) {
    final link = result.code
        .link(context.read<OdinNotifier>().linkBase)
        .toString();
    final screen = MediaQuery.sizeOf(context);
    final size = math.min(300.0, math.min(screen.width, screen.height) - 96);
    return Scaffold(
      backgroundColor: Colors.black,
      body: LookPage(
        full: true,
        leading: IconTile.close(onPressed: () => Navigator.pop(context)),
        children: [
          const SizedBox(height: 20),
          const Spacer(),
          Center(
            child: Semantics(
              label: 'QR code of the share link',
              image: true,
              excludeSemantics: true,
              child: Container(
                padding: const EdgeInsets.all(22),
                decoration: ShapeDecoration(
                  color: Colors.white,
                  shape: RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(38),
                  ),
                ),
                child: _Qr(link, size),
              ),
            ),
          ),
          const Spacer(),
          const SizedBox(height: 24),
          const BigTitle('Point a camera here'),
          const SizedBox(height: 8),
          const Body('Any phone camera opens it. No app needed.'),
          const SizedBox(height: 22),
          Builder(
            builder: (button) => BigButton(
              'Share link',
              icon: Icons.ios_share_rounded,
              onPressed: () => unawaited(
                _share(button, link, result.expiresAt, once: result.once),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

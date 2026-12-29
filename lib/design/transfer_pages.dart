import 'package:flutter/material.dart';
import 'package:odin/design/design.dart';
import 'package:odin/design/stickers.dart';
import 'package:odin/widgets/support_link.dart';

/// Something went wrong: a picture, what happened, and the ways on.
class OopsPage extends StatelessWidget {
  const OopsPage({
    super.key,
    required this.art,
    required this.title,
    required this.body,
    required this.actions,
    required this.onBack,
    this.trailing,
    this.strong,
  });

  final Widget art;
  final String title;
  final String body;
  final String? strong;
  final List<Widget> actions;
  final VoidCallback onBack;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => LookPage(
    leading: IconTile.back(onPressed: onBack),
    trailing: trailing,
    children: [
      const Spacer(),
      const SizedBox(height: 20),
      Center(child: Enter(slap: .8, child: art)),
      const SizedBox(height: 30),
      const Spacer(),
      Enter(
        order: 1,
        child: BigTitle(title, size: Look.fit(context, 42), live: true),
      ),
      const SizedBox(height: 11),
      Enter(order: 2, child: Body(body, strong: strong, live: true)),
      const SizedBox(height: 26),
      for (final (i, action) in actions.indexed) ...[
        if (i > 0) const SizedBox(height: 10),
        action,
      ],
      const SupportLink(),
    ],
  );
}

/// A running upload or download: the card fills up, the percent is the hero.
class TransferPage extends StatelessWidget {
  const TransferPage({
    super.key,
    required this.name,
    required this.kind,
    required this.progress,
    required this.percent,
    required this.headline,
    required this.detail,
    required this.label,
    required this.onBack,
    this.image,
    this.phase,
    this.warning,
    this.onCancel,
    this.trailing,
  });

  final String name;
  final ParcelKind kind;
  final ImageProvider? image;

  /// 0..1.
  final double progress;
  final int percent;

  /// "about 10 s left", or what is happening.
  final String? headline;

  /// "190 MB of 414 MB · 27.7 MB/s".
  final String? detail;

  /// "Upload progress", for screen readers.
  final String label;

  /// "Uploading…", announced to screen readers when it changes.
  final String? phase;
  final String? warning;
  final VoidCallback onBack;
  final VoidCallback? onCancel;

  /// At most 48 wide.
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => LookPage(
    leading: IconTile.back(onPressed: onBack),
    middle: Semantics(
      container: true,
      liveRegion: phase != null,
      label: phase,
      child: NameTag(name, small: true),
    ),
    trailing: trailing,
    children: [
      const Spacer(),
      const SizedBox(height: 26),
      Center(
        child: ParcelCard(
          kind,
          image: image,
          size: Look.fit(context, 216),
          progress: progress,
          stickers: const [
            (
              art: StickerArt.star,
              size: 42,
              angle: 8,
              left: null,
              top: -16,
              right: -22,
              bottom: null,
            ),
            (
              art: StickerArt.heart,
              size: 52,
              angle: -13,
              left: -30,
              top: null,
              right: null,
              bottom: 22,
            ),
          ],
        ),
      ),
      const SizedBox(height: 26),
      const Spacer(),
      Semantics(
        container: true,
        label: label,
        value: ['$percent%', ?headline, ?detail].join('. '),
        excludeSemantics: true,
        child: Column(
          children: [
            Text.rich(
              TextSpan(
                children: [
                  TextSpan(text: '$percent'),
                  const TextSpan(text: '%', style: TextStyle(fontSize: 38)),
                ],
              ),
              style: Look.title(76).copyWith(
                height: .98,
                letterSpacing: -3,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(height: 6),
            Body(headline ?? ' ', strong: headline),
            if (detail case final d?) Body(d, size: 13),
          ],
        ),
      ),
      const SizedBox(height: 16),
      if (warning case final w?) ...[
        Center(
          child: Transform.rotate(
            angle: -.026,
            child: Container(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 9),
              decoration: ShapeDecoration(
                color: Look.warn,
                shape: RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(15),
                ),
              ),
              child: Text(
                w,
                textAlign: TextAlign.center,
                style: Look.text(
                  13.5,
                  color: const Color(0xFF241B00),
                  weight: FontWeight.w700,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 22),
      ],
      if (onCancel != null)
        BigButton('Cancel', kind: ButtonKind.soft, onPressed: onCancel),
    ],
  );
}

/// "27.3 MB/s · about 10 s left" as (time left, speed). A message without a
/// speed ("Waiting for the network…") is the first part alone.
(String? left, String? speed) splitStats(String? stats) {
  if (stats == null) return (null, null);
  final at = stats.indexOf(' · ');
  if (at >= 0) return (stats.substring(at + 3), stats.substring(0, at));
  return stats.endsWith('/s') ? (null, stats) : (stats, null);
}

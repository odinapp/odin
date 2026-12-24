import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:odin/design/design.dart';

part 'sticker_art.dart';

/// What a parcel holds, which picks its picture and stickers.
enum ParcelKind {
  photo(StickerArt.photo),
  film(StickerArt.film),
  doc(StickerArt.doc),
  many(StickerArt.box);

  const ParcelKind(this.sticker);

  final StickerArt sticker;

  static final _image = RegExp(
    r'\.(jpe?g|png|gif|webp|bmp|heic|heif)$',
    caseSensitive: false,
  );
  static final _video = RegExp(
    r'\.(mov|mp4|m4v|mkv|webm|avi|3gp)$',
    caseSensitive: false,
  );
  static final _several = RegExp(r'^\d+ files$|\.zip$', caseSensitive: false);

  static bool isImage(String name) => _image.hasMatch(name);

  /// From a file name, or a summary like "3 files".
  static ParcelKind of(String? name) => switch (name) {
    null => many,
    _ when _image.hasMatch(name) => photo,
    _ when _video.hasMatch(name) => film,
    // A folder has no extension.
    _ when _several.hasMatch(name) || !name.contains('.') => many,
    _ => doc,
  };
}

/// A die-cut sticker. It is decoration: screen readers skip it. Tapping it
/// throws a few copies in the air.
class Sticker extends StatelessWidget {
  const Sticker(
    this.art,
    this.size, {
    super.key,
    this.angle = 0,
    this.float = false,
    this.phase = 0,
  });

  final StickerArt art;
  final double size;

  /// Degrees.
  final double angle;

  /// Bobs slowly, starting at [phase].
  final bool float;
  final double phase;

  static final _svgs = <StickerArt, String>{};

  static String _svg(StickerArt a) => _svgs[a] ??=
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="-10 -10 120 124">'
      '<path d="${a.silhouette}" transform="translate(0 5)" fill="none" '
      'stroke="#000" stroke-opacity=".3" stroke-width="10" '
      'stroke-linejoin="round"/>'
      '<path d="${a.silhouette}" fill="#fff" stroke="#fff" stroke-width="9" '
      'stroke-linejoin="round"/>${a.art}</svg>';

  @override
  Widget build(BuildContext context) {
    // The white edge hangs outside [size], as it does around a real sticker.
    Widget child = SizedBox.square(
      dimension: size,
      child: OverflowBox(
        maxWidth: size * 1.2,
        maxHeight: size * 1.24,
        child: Transform.translate(
          offset: Offset(0, size * .02),
          child: SvgPicture.string(
            _svg(art),
            width: size * 1.2,
            height: size * 1.24,
          ),
        ),
      ),
    );
    child = Transform.rotate(angle: angle * math.pi / 180, child: child);
    if (float) {
      child = Loop(
        phase: phase,
        child: RepaintBoundary(child: child),
        builder: (_, t, child) => Transform.translate(
          offset: Offset(0, -5 + 12 * t),
          child: Transform.rotate(angle: -.05 + .12 * t, child: child),
        ),
      );
    }
    return ExcludeSemantics(
      child: GestureDetector(
        onTap: () => _toss(context),
        excludeFromSemantics: true,
        child: child,
      ),
    );
  }

  void _toss(BuildContext context) {
    final overlay = Overlay.maybeOf(context);
    final box = context.findRenderObject() as RenderBox?;
    if (overlay == null || box == null || Look.calm(context)) return;
    final at = (overlay.context.findRenderObject()! as RenderBox).globalToLocal(
      box.localToGlobal(box.size.center(Offset.zero)),
    );
    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => _Shower(
        art: [art],
        count: 7,
        from: at,
        falls: false,
        onDone: () => entry
          ..remove()
          ..dispose(),
      ),
    );
    overlay.insert(entry);
  }
}

/// Stickers thrown across the whole screen, once.
class Confetti extends StatelessWidget {
  const Confetti({super.key});

  @override
  Widget build(BuildContext context) {
    if (Look.calm(context)) return const SizedBox.shrink();
    final size = MediaQuery.sizeOf(context);
    return _Shower(
      art: const [
        StickerArt.star,
        StickerArt.heart,
        StickerArt.photo,
        StickerArt.film,
        StickerArt.doc,
      ],
      count: 22,
      from: Offset(size.width / 2, size.height * .32),
      falls: true,
    );
  }
}

class _Shower extends StatefulWidget {
  const _Shower({
    required this.art,
    required this.count,
    required this.from,
    required this.falls,
    this.onDone,
  });

  final List<StickerArt> art;
  final int count;
  final Offset from;

  /// Bursts out and drops off the screen; otherwise floats up and fades.
  final bool falls;
  final VoidCallback? onDone;

  @override
  State<_Shower> createState() => _ShowerState();
}

class _ShowerState extends State<_Shower> with SingleTickerProviderStateMixin {
  static final _random = math.Random();
  bool _over = false;
  late final _c = AnimationController(
    vsync: this,
    duration: Duration(milliseconds: widget.falls ? 2500 : 1200),
  );
  late final _bits = [
    for (var i = 0; i < widget.count; i++)
      (
        art: widget.art[i % widget.art.length],
        size: 22 + _random.nextDouble() * 26,
        angle: _random.nextDouble() * 2 * math.pi,
        reach: 130 + _random.nextDouble() * 190,
        spin: (_random.nextDouble() - .5) * 6,
      ),
  ];

  @override
  void initState() {
    super.initState();
    _c.forward().whenComplete(() {
      if (!mounted) return;
      setState(() => _over = true);
      widget.onDone?.call();
    });
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_over) return const SizedBox.shrink();
    return IgnorePointer(
      child: ExcludeSemantics(
        child: AnimatedBuilder(
          animation: _c,
          builder: (context, _) {
            final t = _c.value;
            final out = Look.easeOut.transform((t / .4).clamp(0, 1));
            final drop = Curves.easeIn.transform(((t - .3) / .7).clamp(0, 1));
            return Stack(
              children: [
                for (final b in _bits)
                  Positioned(
                    left:
                        widget.from.dx -
                        b.size / 2 +
                        (widget.falls
                            ? math.cos(b.angle) * b.reach * out
                            : math.cos(b.angle) *
                                  95 *
                                  Look.easeOut.transform(t)),
                    top:
                        widget.from.dy -
                        b.size / 2 +
                        (widget.falls
                            ? (math.sin(b.angle) * b.reach - 90) * out +
                                  820 * drop
                            : -(b.reach + 40) * Look.easeOut.transform(t)),
                    child: Opacity(
                      opacity: widget.falls ? 1 : 1 - t,
                      child: Transform.rotate(
                        angle: b.spin * t,
                        child: Sticker(b.art, b.size),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// A sticker stuck on a [ParcelCard], placed from its edges.
typedef Stuck = ({
  StickerArt art,
  double size,
  double angle,
  double? left,
  double? top,
  double? right,
  double? bottom,
});

/// One transfer as a thick-bordered card. While it runs the card fills up.
class ParcelCard extends StatelessWidget {
  const ParcelCard(
    this.kind, {
    super.key,
    required this.size,
    this.image,
    this.progress,
    this.off = false,
    this.stickers = const [],
  });

  final ParcelKind kind;
  final double size;

  /// Shown instead of the drawn picture, e.g. the photo being sent.
  final ImageProvider? image;

  /// 0..1 fills the card. Null: no liquid.
  final double? progress;

  /// Grey, for a stopped transfer.
  final bool off;
  final List<Stuck> stickers;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(math.min(46, size * .3));
    final border = (size / 40).clamp(2.5, 5.0);
    final scene = SvgPicture.string(
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 200">'
      '${_scenes[kind]}</svg>',
      fit: BoxFit.cover,
    );
    Widget face = DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment(-.6, -1),
          end: Alignment(.6, 1),
          colors: [Look.main, Color(0xFF382B66)],
        ),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (image case final image?)
            Image(
              image: image,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => scene,
            )
          else
            scene,
          if (progress case final p?)
            TweenAnimationBuilder<double>(
              tween: Tween(end: p.clamp(0.0, 1.0)),
              duration: const Duration(milliseconds: 300),
              builder: (_, level, _) => Loop(
                period: const Duration(milliseconds: 2600),
                reverse: false,
                builder: (_, t, _) =>
                    CustomPaint(painter: _LiquidPainter(level, t)),
              ),
            ),
        ],
      ),
    );
    if (off) {
      face = ColorFiltered(
        colorFilter: const ColorFilter.matrix([
          .13, .44, .05, 0, 0, //
          .13, .44, .05, 0, 0, //
          .13, .44, .05, 0, 0, //
          0, 0, 0, 1, 0,
        ]),
        child: face,
      );
    }
    return ExcludeSemantics(
      child: SizedBox.square(
        dimension: size,
        child: Stack(
          clipBehavior: Clip.none,
          fit: StackFit.expand,
          children: [
            RepaintBoundary(
              child: DecoratedBox(
                position: DecorationPosition.foreground,
                decoration: ShapeDecoration(
                  shape: RoundedSuperellipseBorder(
                    borderRadius: radius,
                    side: BorderSide(
                      color: off ? const Color(0xFFA09CAD) : Colors.white,
                      width: border,
                    ),
                  ),
                ),
                child: ClipRSuperellipse(borderRadius: radius, child: face),
              ),
            ),
            for (final (i, s) in stickers.indexed)
              Positioned(
                left: s.left,
                top: s.top,
                right: s.right,
                bottom: s.bottom,
                child: Sticker(
                  s.art,
                  s.size,
                  angle: s.angle,
                  float: true,
                  phase: (i * .37) % 1,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _LiquidPainter extends CustomPainter {
  const _LiquidPainter(this.level, this.t);

  final double level;
  final double t;

  @override
  void paint(Canvas canvas, Size size) {
    if (level <= 0) return;
    final top = size.height * (1 - level);
    final wave = level >= 1 ? 0.0 : size.height * .024;
    final path = Path()..moveTo(0, size.height);
    for (var x = 0.0; x <= size.width; x += 4) {
      path.lineTo(
        x,
        top + math.sin((x / size.width * 2 - t) * 2 * math.pi) * wave,
      );
    }
    path
      ..lineTo(size.width, size.height)
      ..close();
    canvas.drawPath(path, Paint()..color = Look.main.withValues(alpha: .78));
  }

  @override
  bool shouldRepaint(_LiquidPainter old) => old.level != level || old.t != t;
}

/// Colours and tilts of the five word stickers, the same for the sender and
/// the receiver.
const wordColours = [
  Color(0xFFFFD84D),
  Color(0xFF7BE8FF),
  Color(0xFFFF9CCB),
  Color(0xFF9DFFB0),
  Color(0xFFC9B5FF),
];
const wordAngles = [-4.0, 3.0, -2.0, 4.0, -3.0];

/// One of the 5 words, as a sticker.
class WordSticker extends StatelessWidget {
  const WordSticker(
    this.word,
    this.index, {
    super.key,
    this.edge = false,
    this.bad = false,
  });

  final String word;
  final int index;

  /// A white border, for dark backgrounds.
  final bool edge;

  /// Not one of the code words.
  final bool bad;

  @override
  Widget build(BuildContext context) => Transform.rotate(
    angle: bad ? 0 : wordAngles[index % 5] * math.pi / 180,
    child: Container(
      padding: edge
          ? const EdgeInsets.fromLTRB(13, 10, 13, 12)
          : const EdgeInsets.fromLTRB(11, 7, 11, 9),
      decoration: ShapeDecoration(
        color: bad ? Look.bad : wordColours[index % 5],
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(edge ? 16 : 13),
          side: edge
              ? const BorderSide(color: Colors.white, width: 3)
              : BorderSide.none,
        ),
      ),
      child: Text(
        word,
        style: Look.title(
          edge ? 17 : 20,
          color: bad ? Look.onBad : const Color(0xFF131016),
        ),
      ),
    ),
  );
}

/// Two halves of a pulled plug, for lost connections.
class Unplugged extends StatelessWidget {
  const Unplugged({super.key, this.width = 250});

  final double width;

  static const _open =
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 250 110">';
  static const _bodyL =
      'M30 28h48a8 8 0 0 1 8 8v44a8 8 0 0 1-8 8H30a14 14 0 0 1-14-14V42a14 14 '
      '0 0 1 14-14z';
  static const _bodyR =
      'M160 28h48a14 14 0 0 1 14 14v32a14 14 0 0 1-14 14h-48a8 8 0 0 1-8-8V36a'
      '8 8 0 0 1 8-8z';
  static const _left =
      '$_open<path d="M0 58h20" stroke="#fff" stroke-width="22"/>'
      '<path d="M0 58h30" stroke="#4a7dff" stroke-width="11"/>'
      '<path d="$_bodyL" fill="#4a7dff" stroke="#fff" stroke-width="9" '
      'stroke-linejoin="round"/><path d="$_bodyL" fill="#4a7dff"/>'
      '<path d="M86 44h20M86 72h20" stroke="#fff" stroke-width="15" '
      'stroke-linecap="round"/><path d="M86 44h20M86 72h20" stroke="#a9b4c9" '
      'stroke-width="8" stroke-linecap="round"/></svg>';
  static const _right =
      '$_open<path d="M225 58h25" stroke="#fff" stroke-width="22"/>'
      '<path d="$_bodyR" fill="#ff5fa8" stroke="#fff" stroke-width="9" '
      'stroke-linejoin="round"/><path d="M215 58h35" stroke="#ff5fa8" '
      'stroke-width="11"/><path d="$_bodyR" fill="#ff5fa8"/>'
      '<path d="M160 44h14M160 72h14" stroke="#7c1f4c" stroke-width="8" '
      'stroke-linecap="round"/></svg>';
  static const _sparks =
      '$_open<path d="M124 14l5 15M140 10l-3 15M112 100l7-13M136 104l-4-14" '
      'stroke="#ffd84d" stroke-width="6" stroke-linecap="round"/></svg>';

  @override
  Widget build(BuildContext context) {
    final height = width * 110 / 250;
    Widget part(String svg) =>
        SvgPicture.string(svg, width: width, height: height);
    return ExcludeSemantics(
      child: SizedBox(
        width: width,
        height: height,
        child: Loop(
          period: const Duration(milliseconds: 1900),
          builder: (_, t, _) => Stack(
            clipBehavior: Clip.none,
            children: [
              Transform.translate(
                offset: Offset(-12 * t, 0),
                child: part(_left),
              ),
              Transform.translate(
                offset: Offset(12 * t, 0),
                child: part(_right),
              ),
              part(_sparks),
            ],
          ),
        ),
      ),
    );
  }
}

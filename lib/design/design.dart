import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:odin/utilities/mobile_a11y.dart';

/// The phone design: colours, type and motion. Values come from the approved
/// redesign settings, so change them here and every phone screen follows.
abstract final class Look {
  static const main = Color(0xFF8B6CFF);
  static const second = Color(0xFF2FE6A0);
  static const third = Color(0xFFFF5FA8);

  /// [main], dark enough for white text on it (4.5:1).
  static const mainButton = Color(0xFF7B5FE1);

  /// The same three colours for full-colour pages, dark enough for white text.
  static const _full = [
    Color(0xFF785DDC),
    Color(0xFF1B865D),
    Color(0xFF785DDC),
    Color(0xFFBF477E),
  ];

  static const ink = Color(0xFF141118);
  static const dim = Color(0xFFB5B1C0);
  static const soft = Color(0x1FFFFFFF);
  static const good = Color(0xFF3DDC84);
  static const warn = Color(0xFFFFD84D);
  static const bad = Color(0xFFFF6B81);

  /// [bad] for text on dark surfaces.
  static const badText = Color(0xFFFF94A5);
  static const onBad = Color(0xFF2A0009);
  static const gradient = LinearGradient(colors: [main, third, second]);

  static const spring = Cubic(.34, 1.5, .64, 1);
  static const easeOut = Cubic(.23, 1, .32, 1);

  /// False in tests: a loop never settles.
  @visibleForTesting
  static bool loops = true;

  /// No movement: the system asks for less motion.
  static bool calm(BuildContext context) =>
      MediaQuery.disableAnimationsOf(context);

  static TextStyle title(double size, {Color color = Colors.white}) =>
      TextStyle(
        fontFamily: 'ArchivoExpanded',
        fontSize: size,
        height: 1.04,
        letterSpacing: size * -.02,
        color: color,
        decoration: TextDecoration.none,
      );

  static TextStyle text(
    double size, {
    Color color = Colors.white,
    FontWeight weight = FontWeight.w500,
    double height = 1.4,
  }) => TextStyle(
    fontFamily: 'Onest',
    fontSize: size,
    fontWeight: weight,
    height: height,
    letterSpacing: 0,
    color: color,
    decoration: TextDecoration.none,
  );

  /// [size] on a tall phone, smaller on a short one.
  static double fit(BuildContext context, double size) =>
      size * (MediaQuery.sizeOf(context).height / 844).clamp(.62, 1.0);
}

/// Calls [builder] with 0..1..0 forever (or 0..1 when [reverse] is false).
/// Stays at rest when the system asks for less motion. Its own layer, so the
/// page around it isn't painted again on every frame.
class Loop extends StatefulWidget {
  const Loop({
    super.key,
    required this.builder,
    this.period = const Duration(milliseconds: 4200),
    this.reverse = true,
    this.phase = 0,
    this.child,
  });

  final Widget Function(BuildContext context, double t, Widget? child) builder;
  final Duration period;
  final bool reverse;

  /// Where it starts, 0..1, so neighbours don't move together.
  final double phase;
  final Widget? child;

  @override
  State<Loop> createState() => _LoopState();
}

class _LoopState extends State<Loop> with SingleTickerProviderStateMixin {
  late final _c = AnimationController(
    vsync: this,
    duration: widget.period,
    value: widget.phase,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Look.calm(context) || !Look.loops) {
      _c.stop();
    } else if (!_c.isAnimating) {
      _c.repeat(reverse: widget.reverse);
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: AnimatedBuilder(
      animation: _c,
      child: widget.child,
      builder: (context, child) => widget.builder(
        context,
        widget.reverse ? Curves.easeInOut.transform(_c.value) : _c.value,
        child,
      ),
    ),
  );
}

/// Slides and springs in once. A higher [order] starts a little later.
class Enter extends StatefulWidget {
  const Enter({super.key, required this.child, this.order = 0, this.slap});

  final Widget child;
  final int order;

  /// Lands from this scale (a sticker being slapped on) instead of rising.
  final double? slap;

  @override
  State<Enter> createState() => _EnterState();
}

class _EnterState extends State<Enter> with SingleTickerProviderStateMixin {
  static const _run = 500, _step = 55;
  late final _total = _run + widget.order * _step;
  late final _c = AnimationController(
    vsync: this,
    duration: Duration(milliseconds: _total),
  );
  late final _a = CurvedAnimation(
    parent: _c,
    curve: Interval(widget.order * _step / _total, 1),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Look.calm(context)) {
      _c.value = 1;
    } else if (_c.isDismissed) {
      _c.forward();
    }
  }

  @override
  void dispose() {
    _a.dispose();
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _a,
    child: widget.child,
    builder: (context, child) {
      final s = Look.spring.transform(_a.value);
      final slap = widget.slap;
      return Opacity(
        opacity: (_a.value * 2.5).clamp(0, 1),
        child: slap == null
            ? Transform.translate(offset: Offset(0, 20 * (1 - s)), child: child)
            : Transform.scale(scale: slap + (1 - slap) * s, child: child),
      );
    },
  );
}

/// Shrinks a little while pressed.
class Press extends StatefulWidget {
  const Press({super.key, required this.child, this.enabled = true});

  final Widget child;
  final bool enabled;

  @override
  State<Press> createState() => _PressState();
}

class _PressState extends State<Press> {
  bool _down = false;

  void _set(bool v) {
    if (v != _down && (widget.enabled || !v)) setState(() => _down = v);
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: (_) => _set(true),
    onPointerUp: (_) => _set(false),
    onPointerCancel: (_) => _set(false),
    child: AnimatedScale(
      scale: _down && !Look.calm(context) ? .96 : 1,
      duration: const Duration(milliseconds: 160),
      curve: Look.easeOut,
      child: widget.child,
    ),
  );
}

// ── Backgrounds and pages ────────────────────────────────────────────────────

class _FullColour extends InheritedWidget {
  const _FullColour({required this.on, required super.child});

  final bool on;

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_FullColour>()?.on ?? false;

  @override
  bool updateShouldNotify(_FullColour old) => old.on != on;
}

/// Quieter text: grey on black, near white on a full-colour page.
Color dimOf(BuildContext context) =>
    _FullColour.of(context) ? const Color(0xE6FFFFFF) : Look.dim;

/// Black with a slow coloured glow, or the full gradient when [full].
class Glow extends StatelessWidget {
  const Glow({super.key, required this.child, this.full = false});

  final Widget child;
  final bool full;

  @override
  Widget build(BuildContext context) {
    return _FullColour(
      on: full,
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: full
              ? LinearGradient(
                  begin: const Alignment(-.3, -1),
                  end: const Alignment(.3, 1),
                  stops: const [0, .42, .74, 1],
                  colors: [
                    for (final c in Look._full)
                      Color.lerp(Colors.black, c, .72)!,
                  ],
                )
              : const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0xFF0C0B0F), Colors.black],
                ),
        ),
        child: full
            ? child
            : Stack(
                fit: StackFit.expand,
                children: [
                  ExcludeSemantics(
                    child: Loop(
                      period: const Duration(seconds: 17),
                      builder: (_, t, _) =>
                          CustomPaint(painter: _GlowPainter(t)),
                    ),
                  ),
                  child,
                ],
              ),
      ),
    );
  }
}

class _GlowPainter extends CustomPainter {
  const _GlowPainter(this.t);

  final double t;

  @override
  void paint(Canvas canvas, Size size) {
    void blob(Offset c, Color color, double alpha) {
      final r = 260 * (1 + .14 * t);
      canvas.drawCircle(
        c,
        r,
        Paint()
          ..shader = RadialGradient(
            colors: [
              color.withValues(alpha: alpha),
              color.withValues(alpha: 0),
            ],
          ).createShader(Rect.fromCircle(center: c, radius: r)),
      );
    }

    blob(Offset(20 + 70 * t, 70 + 60 * t), Look.main, .31);
    blob(Offset(size.width + 20 - 80 * t, 350 + 50 * t), Look.second, .18);
    blob(Offset(170 - 60 * t, size.height + 70 - 50 * t), Look.third, .21);
  }

  @override
  bool shouldRepaint(_GlowPainter old) => old.t != t;
}

/// A phone page: a bar on top, [children] filling the height (Spacers work),
/// and scrolling when the screen is short or the text is large.
class LookPage extends StatelessWidget {
  const LookPage({
    super.key,
    required this.children,
    this.leading,
    this.middle,
    this.trailing,
    this.full = false,
    this.overlay,
  });

  final List<Widget> children;
  final Widget? leading;
  final Widget? middle;
  final Widget? trailing;

  /// The full-colour background instead of black.
  final bool full;

  /// Drawn over everything, e.g. confetti.
  final Widget? overlay;

  @override
  Widget build(BuildContext context) => Glow(
    full: full,
    child: mobileClampedTextScale(
      context,
      child: Stack(
        fit: StackFit.expand,
        children: [
          SafeArea(
            child: LayoutBuilder(
              builder: (context, box) => SingleChildScrollView(
                child: Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minHeight: box.maxHeight,
                      maxWidth: 480,
                    ),
                    child: IntrinsicHeight(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(22, 4, 22, 14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (leading != null ||
                                middle != null ||
                                trailing != null)
                              TopBar(
                                leading: leading,
                                middle: middle,
                                trailing: trailing,
                              ),
                            ...children,
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          ?overlay,
        ],
      ),
    ),
  );
}

class TopBar extends StatelessWidget {
  const TopBar({super.key, this.leading, this.middle, this.trailing});

  final Widget? leading;
  final Widget? middle;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: const BoxConstraints(minHeight: 48),
    child: Row(
      children: [
        if (middle == null) ...[
          ?leading,
          const SizedBox(width: 8),
          // Shares the row, so large text wraps instead of overflowing.
          Expanded(
            child: Align(
              alignment: AlignmentDirectional.centerEnd,
              child: trailing,
            ),
          ),
        ] else ...[
          SizedBox(width: 48, child: leading),
          Expanded(child: Center(child: middle)),
          SizedBox(width: 48, child: trailing),
        ],
      ],
    ),
  );
}

// ── Text ─────────────────────────────────────────────────────────────────────

/// A headline, always lowercase. [keep] (a file name) stays as it is.
class BigTitle extends StatelessWidget {
  const BigTitle(
    this.text, {
    super.key,
    this.size = 32,
    this.align = TextAlign.center,
    this.keep,
    this.live = false,
  });

  final String text;
  final double size;
  final TextAlign align;
  final String? keep;

  /// Screen readers announce it when it changes.
  final bool live;

  @override
  Widget build(BuildContext context) {
    var shown = text.toLowerCase();
    if (keep case final k?) shown = shown.replaceFirst(k.toLowerCase(), k);
    return Semantics(
      header: true,
      liveRegion: live,
      child: _Balanced(
        start: align == TextAlign.start,
        child: Text(
          shown,
          semanticsLabel: text,
          textAlign: align,
          style: Look.title(size),
        ),
      ),
    );
  }
}

/// Lays text out as narrow as it goes without adding a line, so its lines are
/// about equally long ("too big / for free", not "too big for / free").
class _Balanced extends SingleChildRenderObjectWidget {
  const _Balanced({required this.start, required super.child});

  /// Left aligned instead of centred.
  final bool start;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderBalanced(start);

  @override
  void updateRenderObject(BuildContext context, _RenderBalanced object) =>
      object.start = start;
}

class _RenderBalanced extends RenderShiftedBox {
  _RenderBalanced(this._start) : super(null);

  bool _start;
  set start(bool value) {
    if (value == _start) return;
    _start = value;
    markNeedsLayout();
  }

  BoxConstraints _narrow(BoxConstraints box) {
    if (!box.hasBoundedWidth) return box.loosen();
    final height = child!.getMaxIntrinsicHeight(box.maxWidth);
    var low = 0.0, high = box.maxWidth;
    while (high - low > 2) {
      final mid = (low + high) / 2;
      if (child!.getMaxIntrinsicHeight(mid) > height) {
        low = mid;
      } else {
        high = mid;
      }
    }
    // Never narrower than the longest word, which would then break.
    final width = math.min(
      box.maxWidth,
      math.max(high, child!.getMinIntrinsicWidth(double.infinity)),
    );
    return BoxConstraints(maxWidth: width, maxHeight: box.maxHeight);
  }

  Size _sizeFor(BoxConstraints box, Size child) => box.constrain(
    Size(box.hasBoundedWidth ? box.maxWidth : child.width, child.height),
  );

  @override
  Size computeDryLayout(BoxConstraints constraints) =>
      _sizeFor(constraints, child!.getDryLayout(_narrow(constraints)));

  @override
  void performLayout() {
    child!.layout(_narrow(constraints), parentUsesSize: true);
    size = _sizeFor(constraints, child!.size);
    (child!.parentData! as BoxParentData).offset = Offset(
      _start ? 0 : (size.width - child!.size.width) / 2,
      0,
    );
  }
}

class Body extends StatelessWidget {
  const Body(
    this.text, {
    super.key,
    this.size = 15.5,
    this.align = TextAlign.center,
    this.color,
    this.strong,
    this.live = false,
  });

  final String text;
  final double size;
  final TextAlign align;
  final Color? color;

  /// The part of [text] shown brighter.
  final String? strong;
  final bool live;

  @override
  Widget build(BuildContext context) {
    final base = Look.text(size, color: color ?? dimOf(context));
    final at = strong == null ? -1 : text.indexOf(strong!);
    return Semantics(
      liveRegion: live,
      child: at < 0
          ? Text(text, textAlign: align, style: base)
          : Text.rich(
              TextSpan(
                children: [
                  TextSpan(text: text.substring(0, at)),
                  TextSpan(
                    text: strong,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  TextSpan(text: text.substring(at + strong!.length)),
                ],
              ),
              textAlign: align,
              style: base,
            ),
    );
  }
}

/// The tilted black tag with a file name.
class NameTag extends StatelessWidget {
  const NameTag(this.name, {super.key, this.small = false});

  final String name;
  final bool small;

  @override
  Widget build(BuildContext context) => Transform.rotate(
    angle: -3 * math.pi / 180,
    child: Container(
      constraints: BoxConstraints(maxWidth: small ? 150 : 290),
      padding: small
          ? const EdgeInsets.fromLTRB(9, 5, 9, 6)
          : const EdgeInsets.fromLTRB(15, 8, 15, 9),
      decoration: ShapeDecoration(
        color: const Color(0xFF09080C),
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(small ? 11 : 16),
        ),
        shadows: const [
          BoxShadow(
            color: Color(0x66000000),
            blurRadius: 16,
            offset: Offset(0, 5),
          ),
        ],
      ),
      child: Text(
        name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Look.title(small ? 12.5 : 19).copyWith(height: 1.15),
      ),
    ),
  );
}

// ── Buttons ──────────────────────────────────────────────────────────────────

enum ButtonKind { primary, soft, danger, quiet, quietDanger }

class BigButton extends StatelessWidget {
  const BigButton(
    this.label, {
    super.key,
    required this.onPressed,
    this.icon,
    this.kind = ButtonKind.primary,
    this.busy = false,
  });

  final String label;
  final IconData? icon;

  /// Null: disabled.
  final VoidCallback? onPressed;
  final ButtonKind kind;

  /// Shows a spinner in place of the label. Pass a null [onPressed] too.
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final quiet = kind == ButtonKind.quiet || kind == ButtonKind.quietDanger;
    final (bg, fg) = switch (kind) {
      ButtonKind.primary => (Colors.white, Look.ink),
      ButtonKind.danger => (Look.bad, Look.onBad),
      ButtonKind.soft => (
        _FullColour.of(context) ? const Color(0x3D000000) : Look.soft,
        Colors.white,
      ),
      ButtonKind.quiet => (Colors.transparent, dimOf(context)),
      ButtonKind.quietDanger => (Colors.transparent, Look.badText),
    };
    final style = ButtonStyle(
      minimumSize: WidgetStatePropertyAll(Size.fromHeight(quiet ? 48 : 56)),
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: 18, vertical: 10),
      ),
      elevation: const WidgetStatePropertyAll(0),
      shape: const WidgetStatePropertyAll(StadiumBorder()),
      backgroundColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.disabled) && !busy
            ? bg.withValues(alpha: bg.a * .42)
            : bg,
      ),
      foregroundColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.disabled) && !busy
            ? fg.withValues(alpha: .6)
            : fg,
      ),
      iconColor: WidgetStatePropertyAll(fg),
      overlayColor: WidgetStatePropertyAll(fg.withValues(alpha: .08)),
      textStyle: WidgetStatePropertyAll(
        Look.text(
          quiet ? 15 : 17,
          weight: quiet ? FontWeight.w600 : FontWeight.w700,
          height: 1.2,
        ),
      ),
    );
    final child = busy
        ? SizedBox.square(
            dimension: 22,
            child: CircularProgressIndicator(
              strokeWidth: 2.5,
              color: fg,
              semanticsLabel: 'Working',
            ),
          )
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 21),
                const SizedBox(width: 9),
              ],
              Flexible(child: Text(label, textAlign: TextAlign.center)),
            ],
          );
    return Press(
      enabled: onPressed != null,
      child: quiet
          ? TextButton(onPressed: onPressed, style: style, child: child)
          : ElevatedButton(onPressed: onPressed, style: style, child: child),
    );
  }
}

/// A 48 px rounded square with an icon.
class IconTile extends StatelessWidget {
  const IconTile(
    this.icon, {
    super.key,
    required this.tooltip,
    required this.onPressed,
    this.bare = false,
  });

  const IconTile.back({super.key, required this.onPressed})
    : icon = Icons.arrow_back_ios_new_rounded,
      tooltip = 'Back',
      bare = false;

  const IconTile.close({super.key, required this.onPressed})
    : icon = Icons.close_rounded,
      tooltip = 'Close',
      bare = false;

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;

  /// No background, for use inside a row.
  final bool bare;

  @override
  Widget build(BuildContext context) => Press(
    child: IconButton(
      onPressed: onPressed,
      tooltip: tooltip,
      icon: Icon(icon, size: 21),
      style: IconButton.styleFrom(
        fixedSize: const Size.square(48),
        padding: EdgeInsets.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        foregroundColor: Colors.white,
        disabledForegroundColor: Colors.white38,
        backgroundColor: bare ? null : const Color(0x1CFFFFFF),
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(17),
        ),
      ),
    ),
  );
}

/// A small pill button.
class PillButton extends StatelessWidget {
  const PillButton(
    this.label, {
    super.key,
    required this.onPressed,
    this.icon,
    this.lit = false,
  });

  final String label;
  final IconData? icon;
  final VoidCallback? onPressed;

  /// Filled with the brand gradient.
  final bool lit;

  @override
  Widget build(BuildContext context) => Press(
    child: TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        // 36 high to look at, 48 to touch.
        minimumSize: const Size(48, 36),
        tapTargetSize: MaterialTapTargetSize.padded,
        padding: EdgeInsets.zero,
        foregroundColor: Colors.white,
        iconColor: Colors.white,
        backgroundColor: lit ? null : const Color(0x1CFFFFFF),
        shape: const StadiumBorder(),
        textStyle: Look.text(14, weight: FontWeight.w700, height: 1.2),
      ),
      child: Ink(
        decoration: ShapeDecoration(
          shape: const StadiumBorder(),
          gradient: lit
              ? const LinearGradient(
                  colors: [Look.mainButton, Color(0xFFBF477E)],
                )
              : null,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 17),
              const SizedBox(width: 6),
            ],
            Flexible(child: Text(label)),
          ],
        ),
      ),
    ),
  );
}

// ── Surfaces ─────────────────────────────────────────────────────────────────

/// A rounded, slightly lighter panel.
class Panel extends StatelessWidget {
  const Panel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
    this.selected,
  });

  final Widget child;
  final EdgeInsets padding;

  /// Non-null: an option, with a white border when true.
  final bool? selected;

  @override
  Widget build(BuildContext context) {
    final full = _FullColour.of(context);
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: full
            ? Color(selected == true ? 0x6B000000 : 0x3B000000)
            : Color(selected == true ? 0x26FFFFFF : 0x14FFFFFF),
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(26),
          side: selected == true
              ? const BorderSide(color: Colors.white, width: 2.5)
              : BorderSide.none,
        ),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Padding(padding: padding, child: child),
      ),
    );
  }
}

/// A floating bottom sheet. [hero] (a sticker, [heroHeight] tall) sits half
/// out of its top edge.
Future<T?> showLookSheet<T>(
  BuildContext context, {
  required List<Widget> Function(BuildContext context) children,
  Widget? hero,
  double heroHeight = 0,
}) => showModalBottomSheet<T>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  backgroundColor: Colors.transparent,
  elevation: 0,
  barrierColor: const Color(0xCC08070B),
  constraints: const BoxConstraints(maxWidth: 520),
  builder: (context) => mobileClampedTextScale(
    context,
    child: SheetBody(
      hero: hero,
      heroHeight: heroHeight,
      child: Builder(
        builder: (context) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children(context),
        ),
      ),
    ),
  ),
);

class SheetBody extends StatelessWidget {
  const SheetBody({
    super.key,
    required this.child,
    this.hero,
    this.heroHeight = 0,
  });

  final Widget child;
  final Widget? hero;
  final double heroHeight;

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(8, 0, 8, 8 + mq.viewInsets.bottom),
      child: SingleChildScrollView(
        child: Stack(
          alignment: Alignment.topCenter,
          children: [
            Padding(
              padding: EdgeInsets.only(top: heroHeight * .58),
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  gradient: const LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color(0xFF2C2934), Color(0xFF1C1A21)],
                  ),
                  shape: RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(44),
                    side: const BorderSide(color: Color(0x1AFFFFFF)),
                  ),
                ),
                child: Material(
                  type: MaterialType.transparency,
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      20,
                      hero == null ? 24 : heroHeight * .42 + 16,
                      20,
                      14 + math.max(0, mq.viewPadding.bottom - 14),
                    ),
                    child: child,
                  ),
                ),
              ),
            ),
            ?hero,
          ],
        ),
      ),
    );
  }
}

/// Asks before something that can't be undone. True when the user agrees.
/// The safe answer ([no]) is the easy one, unless [yesFirst].
Future<bool> confirmSheet(
  BuildContext context, {
  required String title,
  required String body,
  required String yes,
  required String no,
  Widget? hero,
  double heroHeight = 0,
  String? keep,
  bool yesFirst = false,
  bool danger = true,
}) async {
  final answer = await showLookSheet<bool>(
    context,
    hero: hero,
    heroHeight: heroHeight,
    children: (context) {
      final yesButton = BigButton(
        yes,
        kind: yesFirst
            ? (danger ? ButtonKind.danger : ButtonKind.primary)
            : (danger ? ButtonKind.quietDanger : ButtonKind.quiet),
        onPressed: () => Navigator.pop(context, true),
      );
      final noButton = BigButton(
        no,
        kind: !yesFirst
            ? ButtonKind.primary
            : danger
            ? ButtonKind.soft
            : ButtonKind.quiet,
        onPressed: () => Navigator.pop(context, false),
      );
      return [
        BigTitle(title, size: 27, keep: keep),
        const SizedBox(height: 8),
        Body(body),
        const SizedBox(height: 18),
        if (yesFirst) yesButton else noButton,
        const SizedBox(height: 8),
        if (yesFirst) noButton else yesButton,
      ];
    },
  );
  return answer ?? false;
}

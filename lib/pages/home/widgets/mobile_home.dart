part of '../home_page.dart';

/// The bird from the app icon.
const _mark =
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="-112 -36 224 186">'
    '<path fill="#A58CF7" d="M-105-28L-50-13L-18 18L0 0L18 18L50-13L105-28A109 '
    '109 0 0 1 49 97L68 116A99 99 0 0 1-68 116L-49 97A109 109 0 0 1-105-28z"/>'
    '</svg>';

class _MobileBody extends StatefulWidget {
  const _MobileBody({required this.onSend});

  final VoidCallback onSend;

  @override
  State<_MobileBody> createState() => _MobileBodyState();
}

class _MobileBodyState extends State<_MobileBody> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) context.read<OdinNotifier>().refreshPendingUploads();
    });
  }

  @override
  Widget build(BuildContext context) {
    final (items, sending) = context.select<OdinNotifier, (int, bool)>(
      (n) => (n.yourLinks.length, n.pendingItems.any(n.isUploading)),
    );
    final send = BigButton(
      'Send files',
      onPressed: () {
        HapticFeedback.lightImpact();
        widget.onSend();
      },
    );
    final receive = BigButton(
      'Receive',
      kind: ButtonKind.soft,
      onPressed: () {
        HapticFeedback.selectionClick();
        locator<AppRouter>().push(DownloadRoute());
      },
    );
    return LookPage(
      leading: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SvgPicture.string(_mark, width: 27, excludeFromSemantics: true),
          const SizedBox(width: 7),
          Text('odin', maxLines: 1, style: Look.title(22)),
        ],
      ),
      trailing: switch (_billing) {
        final billing? when billing.isAvailable => _ProButton(billing: billing),
        _ => null,
      },
      children: [
        if (sending) const _StillSending(),
        if (items == 0)
          ..._hello(context)
        else ...[
          const Spacer(),
          const SizedBox(height: 14),
          const LinksFeed(),
          const SizedBox(height: 14),
          const Spacer(),
        ],
        const ReceivedPill(),
        // Side by side, until large text needs the room.
        if (MediaQuery.textScalerOf(context).scale(10) > 13) ...[
          send,
          const SizedBox(height: 10),
          receive,
        ] else
          Row(
            children: [
              Expanded(flex: 19, child: send),
              const SizedBox(width: 10),
              Expanded(flex: 12, child: receive),
            ],
          ),
        const Padding(
          padding: EdgeInsets.only(top: 4),
          child: Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _Limits(),
              SupportLink(label: 'Help'),
            ],
          ),
        ),
      ],
    );
  }

  List<Widget> _hello(BuildContext context) {
    final height = Look.fit(context, 320);
    return [
      const Spacer(),
      SizedBox(
        height: height,
        child: Stack(
          alignment: Alignment.center,
          clipBehavior: Clip.none,
          children: [
            Enter(
              slap: .7,
              child: Sticker(
                StickerArt.box,
                Look.fit(context, 184),
                angle: -6,
                float: true,
              ),
            ),
            for (final (i, (art, size, angle, x, y)) in const [
              (StickerArt.photo, 74.0, -15.0, -.96, -.8),
              (StickerArt.film, 68.0, 13.0, .96, -.9),
              (StickerArt.doc, 64.0, -9.0, .84, .8),
              (StickerArt.heart, 48.0, -12.0, -.86, .86),
              (StickerArt.star, 36.0, 0.0, -.5, .62),
            ].indexed)
              Align(
                alignment: Alignment(x, y),
                child: Enter(
                  order: i + 2,
                  slap: 1.6,
                  child: Sticker(
                    art,
                    size,
                    angle: angle,
                    float: true,
                    phase: (i * .31) % 1,
                  ),
                ),
              ),
          ],
        ),
      ),
      const Spacer(),
      const SizedBox(height: 10),
      Semantics(
        header: true,
        child: Text.rich(
          TextSpan(
            children: [
              const TextSpan(text: 'send '),
              TextSpan(
                text: 'big files',
                style: TextStyle(
                  foreground: Paint()
                    ..shader = const LinearGradient(
                      colors: [
                        Color(0xFFA58CFF),
                        Color(0xFF4BF0B5),
                        Color(0xFFFF7DB9),
                      ],
                      stops: [.3, .62, .95],
                    ).createShader(const Rect.fromLTWH(0, 0, 350, 50)),
                ),
              ),
              const TextSpan(text: ' to anyone'),
            ],
          ),
          semanticsLabel: 'Send big files to anyone',
          textAlign: TextAlign.center,
          style: Look.title(43).copyWith(color: null, height: 1.02),
        ),
      ),
      const SizedBox(height: 12),
      const Body(
        'Encrypted on your phone. No account. They open it in a browser.',
      ),
      const SizedBox(height: 26),
    ];
  }
}

class _StillSending extends StatelessWidget {
  const _StillSending();

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: Semantics(
      liveRegion: true,
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 9, 16, 9),
        decoration: ShapeDecoration(
          color: Colors.white,
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(21),
          ),
        ),
        child: Row(
          children: [
            const Sticker(StickerArt.box, 28),
            const SizedBox(width: 11),
            Expanded(
              child: Text(
                'Still sending. You can keep using Odin.',
                style: Look.text(
                  14.5,
                  color: Look.ink,
                  weight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

/// "Get Pro" on free, "Pro" for a subscriber.
class _ProButton extends StatelessWidget {
  const _ProButton({required this.billing});

  final BillingService billing;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: billing.currentTier,
    builder: (context, tier, _) => Tooltip(
      message: 'Odin Pro',
      child: PillButton(
        tier.isPaid ? 'Pro' : 'Get Pro',
        lit: tier.isPaid,
        onPressed: () => ProPage.open(context),
      ),
    ),
  );
}

/// This user's limits, in one quiet line.
class _Limits extends StatelessWidget {
  const _Limits();

  @override
  Widget build(BuildContext context) {
    // Rebuilds when the server moves the free limit.
    context.select<OdinNotifier, int>((_) => SharingPolicy.free.maxBytes);
    Widget line(BillingService? billing) {
      final copy = mobilePolicyCopy(billing);
      return Semantics(
        label: copy.label,
        excludeSemantics: true,
        child: Body(copy.text, size: 13),
      );
    }

    final billing = _billing;
    if (billing == null) return line(null);
    return ValueListenableBuilder(
      valueListenable: billing.currentTier,
      builder: (_, _, _) => line(billing),
    );
  }
}

/// "What are we sending?": stickers fanned out over the page.
class _SourcePicker extends StatelessWidget {
  const _SourcePicker({required this.onPick});

  /// Null: cancelled.
  final void Function(BuildContext context, _Source? source) onPick;

  @override
  Widget build(BuildContext context) {
    final room = MediaQuery.sizeOf(context).width.clamp(0.0, 480.0) - 44;
    final col = room / 3;
    final side = col.clamp(0.0, 92.0);
    final mid = col.clamp(0.0, 112.0);
    final lower = ((room - 24) / 2).clamp(0.0, 84.0);
    final top = [
      (_Source.media, side, false),
      (_Source.files, mid, true),
      (_Source.folder, side, false),
    ];
    final bottom = [(_Source.camera, lower), (_Source.video, lower)];
    return Material(
      color: Colors.black,
      child: GestureDetector(
        // Anywhere else: never mind.
        onTap: () => onPick(context, null),
        excludeFromSemantics: true,
        child: LookPage(
          children: [
            const Spacer(flex: 3),
            const BigTitle('What are we sending?', size: 42),
            const SizedBox(height: 26),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final (i, (source, size, lit)) in top.indexed)
                  Expanded(
                    child: Padding(
                      padding: EdgeInsets.only(top: i == 1 ? 0 : 46),
                      child: Enter(
                        order: i,
                        slap: .6,
                        child: _Orb(
                          art: source.sticker,
                          label: source.label,
                          size: size,
                          lit: lit,
                          onTap: () => onPick(context, source),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 18),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final (i, (source, size)) in bottom.indexed) ...[
                  if (i > 0) const SizedBox(width: 24),
                  Flexible(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 132),
                      child: Enter(
                        order: i + 3,
                        slap: .6,
                        child: _Orb(
                          art: source.sticker,
                          label: source.label,
                          size: size,
                          lit: false,
                          onTap: () => onPick(context, source),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 36),
            const Spacer(flex: 2),
            BigButton(
              'Cancel',
              kind: ButtonKind.soft,
              onPressed: () => onPick(context, null),
            ),
          ],
        ),
      ),
    );
  }
}

/// Shown while the phone copies the chosen files, with progress and Cancel.
class _Getting extends StatelessWidget {
  const _Getting({
    required this.source,
    required this.progress,
    required this.onCancel,
  });

  final _Source source;
  final ValueListenable<double?> progress;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.black,
    child: LookPage(
      children: [
        const Spacer(),
        SizedBox(
          height: Look.fit(context, 220),
          child: Center(
            child: Enter(
              slap: .8,
              child: Sticker(
                source.sticker,
                Look.fit(context, 148),
                angle: -6,
                float: true,
              ),
            ),
          ),
        ),
        const Spacer(),
        const SizedBox(height: 20),
        BigTitle(source.gettingTitle, size: Look.fit(context, 42), live: true),
        const SizedBox(height: 10),
        Body(source.gettingBody),
        ValueListenableBuilder<double?>(
          valueListenable: progress,
          builder: (context, value, _) {
            final clamped = value?.clamp(0.0, 1.0);
            final pct = clamped == null ? null : (clamped * 100).round();
            return Column(
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    60,
                    20,
                    60,
                    pct == null ? 28 : 8,
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: LinearProgressIndicator(
                      value: clamped,
                      minHeight: 8,
                      color: Look.main,
                      backgroundColor: const Color(0x33FFFFFF),
                      semanticsLabel: 'Getting your files',
                      semanticsValue: pct == null ? null : '$pct%',
                    ),
                  ),
                ),
                if (pct != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 20),
                    child: ExcludeSemantics(
                      child: Text(
                        '$pct%',
                        textAlign: TextAlign.center,
                        style: Look.text(13, color: dimOf(context)).copyWith(
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
        BigButton('Cancel', kind: ButtonKind.soft, onPressed: onCancel),
      ],
    ),
  );
}

enum _Source {
  media(
    StickerArt.photo,
    'Photos and videos',
    'Getting it from Photos',
    'Long videos take a while, and ones in the cloud download first.',
  ),
  files(
    StickerArt.doc,
    'Files',
    'Getting your files',
    'Big files take a while, and ones in the cloud download first.',
  ),
  folder(
    StickerArt.folder,
    'Folder',
    'Getting your folder',
    'Big folders take a while, and files in the cloud download first.',
  ),
  camera(
    StickerArt.camera,
    'Take a photo',
    'Getting it from the camera',
    'This takes a moment.',
  ),
  video(
    StickerArt.film,
    'Record a video',
    'Getting it from the camera',
    'Long videos take a while.',
  );

  const _Source(this.sticker, this.label, this.gettingTitle, this.gettingBody);

  final StickerArt sticker;
  final String label;
  final String gettingTitle;
  final String gettingBody;
}

class _Orb extends StatelessWidget {
  const _Orb({
    required this.art,
    required this.label,
    required this.size,
    required this.lit,
    required this.onTap,
  });

  final StickerArt art;
  final String label;
  final double size;
  final bool lit;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Press(
    child: Semantics(
      button: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Column(
          children: [
            Container(
              width: size,
              height: size,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: const Color(0xFF38353F),
                gradient: lit
                    ? const LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [Look.main, Look.third, Look.second],
                        stops: [0, .6, 1],
                      )
                    : null,
                border: Border.all(color: const Color(0x1FFFFFFF)),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x77000000),
                    blurRadius: 26,
                    offset: Offset(0, 10),
                  ),
                ],
              ),
              child: IgnorePointer(child: Sticker(art, size * .62, angle: -4)),
            ),
            const SizedBox(height: 10),
            Text(
              label,
              textAlign: TextAlign.center,
              style: Look.text(14, weight: FontWeight.w700, height: 1.2),
            ),
          ],
        ),
      ),
    ),
  );
}

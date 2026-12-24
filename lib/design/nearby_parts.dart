import 'package:flutter/material.dart';
import 'package:odin/design/design.dart';
import 'package:odin/design/stickers.dart';
import 'package:odin/design/transfer_pages.dart';
import 'package:url_launcher/url_launcher.dart';

/// The box, with rings going out from it: looking for the other phone.
class NearbyArt extends StatelessWidget {
  const NearbyArt({super.key});

  @override
  Widget build(BuildContext context) {
    final size = Look.fit(context, 280);
    return ExcludeSemantics(
      child: SizedBox.square(
        dimension: size,
        child: Stack(
          alignment: Alignment.center,
          children: [
            for (final phase in const [0.0, .33, .66])
              Loop(
                period: const Duration(milliseconds: 3600),
                reverse: false,
                phase: phase,
                builder: (_, t, _) => Container(
                  width: size * (.4 + .6 * t),
                  height: size * (.4 + .6 * t),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      width: 3,
                      color: Look.main.withValues(alpha: .7 * (1 - t)),
                    ),
                  ),
                ),
              ),
            Sticker(StickerArt.box, size * .45, angle: -6, float: true),
          ],
        ),
      ),
    );
  }
}

/// The two words both phones show.
class NearbyWords extends StatelessWidget {
  const NearbyWords(this.words, {super.key});

  final List<String> words;

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    label: 'The words are ${words.join(', ')}',
    excludeSemantics: true,
    child: Wrap(
      alignment: WrapAlignment.center,
      spacing: 14,
      runSpacing: 14,
      children: [
        for (final (i, word) in words.indexed)
          Enter(
            order: i,
            slap: 1.6,
            child: Transform.scale(
              scale: 1.25,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: WordSticker(word, i, edge: true),
              ),
            ),
          ),
      ],
    ),
  );
}

/// Local Network is off for Odin.
class NearbyDenied extends StatelessWidget {
  const NearbyDenied({super.key, required this.onBack});

  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) => OopsPage(
    art: const Unplugged(),
    title: 'Odin can’t look around',
    body:
        'To find the other iPhone, turn on Local Network for Odin in '
        'Settings.',
    onBack: onBack,
    actions: [
      BigButton(
        'Open Settings',
        onPressed: () => launchUrl(Uri.parse('app-settings:')),
      ),
      BigButton('Back', kind: ButtonKind.soft, onPressed: onBack),
    ],
  );
}

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:odin/design/design.dart';
import 'package:odin/design/stickers.dart';
import 'package:url_launcher/url_launcher.dart';

const _playUrl = 'https://play.google.com/store/apps/details?id=com.odin.odin';
const _appStoreUrl = 'https://apps.apple.com/app/id6761715226';
const _releasesUrl = 'https://github.com/odinapp/odin/releases/latest';

/// Where "Update" goes on this platform, first choice first.
List<String> updateUrls({bool? android, bool? ios}) {
  android ??= !kIsWeb && Platform.isAndroid;
  ios ??= !kIsWeb && Platform.isIOS;
  if (android) return ['market://details?id=com.odin.odin', _playUrl];
  if (ios) return [_appStoreUrl];
  return [_releasesUrl];
}

Future<bool> openUpdateStore() async {
  for (final url in updateUrls()) {
    try {
      if (await launchUrl(
        Uri.parse(url),
        mode: LaunchMode.externalApplication,
      )) {
        return true;
      }
    } on Object {
      // Try the next one (no Play Store app, for example).
    }
  }
  return false;
}

/// Shown over the send screen only (see `MyApp`), so receiving still works.
/// [onDismiss] leaves the send screen.
class UpdateRequiredPage extends StatelessWidget {
  const UpdateRequiredPage({
    super.key,
    this.onUpdate = openUpdateStore,
    this.onDismiss,
  });

  final Future<bool> Function() onUpdate;
  final VoidCallback? onDismiss;

  Future<void> _update(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    if (await onUpdate()) return;
    messenger.showSnackBar(
      const SnackBar(
        content: Text(
          "Couldn't open the store. Search for Odin in your app store.",
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<dynamic>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) onDismiss?.call();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: LookPage(
          children: [
            const Spacer(),
            const SizedBox(height: 30),
            Center(
              child: SizedBox(
                width: 260,
                height: Look.fit(context, 210),
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Sticker(
                      StickerArt.box,
                      Look.fit(context, 170),
                      angle: -6,
                      float: true,
                    ),
                    const Align(
                      alignment: Alignment(-.95, -.8),
                      child: Sticker(StickerArt.star, 50, float: true),
                    ),
                    const Align(
                      alignment: Alignment(.9, .6),
                      child: Sticker(
                        StickerArt.star,
                        34,
                        float: true,
                        phase: .5,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 26),
            const Spacer(),
            BigTitle('Time to update', size: Look.fit(context, 42)),
            const SizedBox(height: 11),
            const Body(
              'This version of Odin is too old to send files. Update to send '
              'again. You can still receive files.',
            ),
            const SizedBox(height: 26),
            BigButton('Update Odin', onPressed: () => _update(context)),
            if (onDismiss != null)
              BigButton(
                'Not now',
                kind: ButtonKind.quiet,
                onPressed: onDismiss,
              ),
          ],
        ),
      ),
    );
  }
}

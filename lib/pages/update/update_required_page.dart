import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:odin/constants/colors.dart';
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
    final color = OColor.withContext(context);
    return PopScope<dynamic>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) onDismiss?.call();
      },
      child: Scaffold(
        backgroundColor: color.background,
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.system_update_rounded,
                        size: 56,
                        color: color.primary,
                      ),
                      const SizedBox(height: 24),
                      Text(
                        'Update Odin',
                        textAlign: TextAlign.center,
                        style: GoogleFonts.inter(
                          color: color.secondary,
                          fontSize: 32,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        'This version of Odin is too old to send files. '
                        'Update to send. You can still receive files.',
                        textAlign: TextAlign.center,
                        style: GoogleFonts.inter(
                          color: color.secondaryOnBackground,
                          fontSize: 15,
                          height: 1.5,
                        ),
                      ),
                      const SizedBox(height: 32),
                      SizedBox(
                        width: double.infinity,
                        height: 52,
                        child: ElevatedButton(
                          onPressed: () => _update(context),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: color.primary,
                            foregroundColor: Colors.white,
                            elevation: 0,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          child: Text(
                            'Update',
                            style: GoogleFonts.inter(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                      if (onDismiss != null) ...[
                        const SizedBox(height: 8),
                        SizedBox(
                          width: double.infinity,
                          height: 48,
                          child: TextButton(
                            onPressed: onDismiss,
                            child: Text(
                              'Not now',
                              style: GoogleFonts.inter(
                                color: color.secondaryOnBackground,
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

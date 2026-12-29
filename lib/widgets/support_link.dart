import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:odin/design/design.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/locator.dart';
import 'package:url_launcher/url_launcher.dart';

const supportEmail = 'hash.studios.inc@gmail.com';

/// The help mail. The app user id lets support find a purchase.
Uri supportUri(String? appUserId) => Uri(
  scheme: 'mailto',
  path: supportEmail,
  // Not queryParameters: it writes spaces as "+", and mail apps show the "+".
  query: [
    'subject=${Uri.encodeComponent('Odin help')}',
    if (appUserId != null)
      'body=${Uri.encodeComponent('\n\nApp user id: $appUserId')}',
  ].join('&'),
);

/// Opens a mail to support, or shows the address when no mail app can.
Future<void> openSupport(
  BuildContext context, {
  Future<bool> Function(Uri)? launch,
}) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final appUserId = locator.isRegistered<BillingService>()
      ? locator<BillingService>().appUserId
      : null;
  final uri = supportUri(appUserId);
  try {
    final opened = launch != null
        ? await launch(uri)
        : await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (opened) return;
  } on Object {
    // No mail app: show the address below.
  }
  if (messenger == null || !context.mounted || !messenger.mounted) return;
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: const Text('Write to $supportEmail'),
        duration: const Duration(seconds: 10),
        persist: false,
        action: SnackBarAction(
          label: 'Copy',
          onPressed: () =>
              Clipboard.setData(const ClipboardData(text: supportEmail)),
        ),
      ),
    );
}

class SupportLink extends StatelessWidget {
  const SupportLink({super.key, this.label = 'Get help'});

  final String label;

  @override
  Widget build(BuildContext context) =>
      SmallLink(label, onPressed: () => openSupport(context));
}

/// A quiet text link, 48 high.
class SmallLink extends StatelessWidget {
  const SmallLink(this.label, {super.key, required this.onPressed});

  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => TextButton(
    onPressed: onPressed,
    style: TextButton.styleFrom(
      minimumSize: const Size(48, 48),
      padding: const EdgeInsets.symmetric(horizontal: 6),
      foregroundColor: dimOf(context),
      textStyle: Look.text(13, weight: FontWeight.w600),
    ),
    child: Text(label),
  );
}

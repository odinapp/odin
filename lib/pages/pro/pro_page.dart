import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/pages/pro/paywall_sheet.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/utilities/mobile_a11y.dart';
import 'package:url_launcher/url_launcher.dart';

/// The "Odin Pro" screen: current plan, default link duration, restore and
/// manage. Mobile only; desktop and web have no billing UI.
class ProPage extends StatefulWidget {
  const ProPage({super.key, this.billing});

  final BillingService? billing;

  static Future<void> open(BuildContext context) => Navigator.of(
    context,
  ).push(MaterialPageRoute<void>(builder: (_) => const ProPage()));

  @override
  State<ProPage> createState() => _ProPageState();
}

class _ProPageState extends State<ProPage> {
  late final BillingService _billing =
      widget.billing ?? locator<BillingService>();
  bool _restoring = false;

  Future<void> _pickExpiry(int days) async {
    if (!_billing.tier.expiryDays.contains(days)) {
      if (!await showPaywall(context, billing: _billing, days: days)) return;
      if (!_billing.tier.expiryDays.contains(days)) return; // Weekly and 30.
    }
    await _billing.setDefaultExpiryDays(days);
  }

  Future<void> _restore() async {
    setState(() => _restoring = true);
    final result = await _billing.restore();
    if (!mounted) return;
    setState(() => _restoring = false);
    final message = switch (result.status) {
      BillingStatus.done => 'Odin Pro restored.',
      BillingStatus.failed => result.message,
      BillingStatus.cancelled => null,
    };
    if (message == null) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(behavior: SnackBarBehavior.floating, content: Text(message)),
      );
  }

  @override
  Widget build(BuildContext context) {
    final color = OColor.withContext(context);
    return Scaffold(
      backgroundColor: color.background,
      body: mobileClampedTextScale(
        context,
        child: SafeArea(
          child: ListenableBuilder(
            listenable: Listenable.merge([
              _billing.currentTier,
              _billing.preferredExpiryDays,
            ]),
            builder: (context, _) => _content(context, color),
          ),
        ),
      ),
    );
  }

  Widget _content(BuildContext context, OColor color) {
    final tier = _billing.tier;
    final selectedDays = _billing.defaultExpiryDays;
    final planName = switch (tier.name) {
      'month' when _billing.activeProductId?.contains('yearly') ?? false =>
        'Odin Pro, yearly',
      'month' => 'Odin Pro, monthly',
      'week' => 'Odin Pro, weekly',
      _ => 'Free',
    };
    final manageUrl = _billing.managementUrl;
    final sectionStyle = GoogleFonts.inter(
      color: color.secondaryOnBackground,
      fontSize: 13,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.2,
    );

    return ListView(
      padding: const EdgeInsets.symmetric(horizontal: 24),
      children: [
        const SizedBox(height: 16),
        Align(
          alignment: Alignment.centerLeft,
          child: mobileToolbarIconButton(
            context: context,
            onPressed: () => Navigator.of(context).pop(),
            tooltip: 'Back',
            icon: Icon(
              Icons.arrow_back_rounded,
              color: color.secondaryOnBackground,
            ),
          ),
        ),
        const SizedBox(height: 12),
        Semantics(
          header: true,
          child: Text(
            'Odin Pro',
            style: GoogleFonts.inter(
              color: color.secondary,
              fontSize: 36,
              fontWeight: FontWeight.w900,
              height: 1.1,
              letterSpacing: -0.5,
            ),
          ),
        ),
        const SizedBox(height: 24),
        Text('YOUR PLAN', style: sectionStyle),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: color.cardOnBackground,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                planName,
                style: GoogleFonts.inter(
                  color: color.secondary,
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'Files up to ${tier.maxLabel}, links up to '
                '${SharingPolicy.expiryLabel(tier.expiryDays.last)}.',
                style: GoogleFonts.inter(
                  color: color.secondaryOnBackground,
                  fontSize: 14,
                  height: 1.4,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 28),
        Text('HOW LONG NEW LINKS LAST', style: sectionStyle),
        const SizedBox(height: 8),
        for (final days in SharingPolicy.allExpiryDays)
          _ExpiryOption(
            color: color,
            label: SharingPolicy.expiryLabel(days),
            selected: days == selectedDays,
            locked: !tier.expiryDays.contains(days),
            onTap: () => _pickExpiry(days),
          ),
        const SizedBox(height: 24),
        if (!tier.isPaid)
          _PrimaryButton(
            color: color,
            label: 'See plans',
            onPressed: () => showPaywall(context, billing: _billing),
          )
        else if (manageUrl != null)
          _PrimaryButton(
            color: color,
            label: 'Manage subscription',
            onPressed: () => launchUrl(
              Uri.parse(manageUrl),
              mode: LaunchMode.externalApplication,
            ),
          ),
        const SizedBox(height: 4),
        TextButton(
          onPressed: _restoring ? null : _restore,
          style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
          child: Text(
            _restoring ? 'Restoring...' : 'Restore purchases',
            style: GoogleFonts.inter(
              color: color.secondaryOnBackground,
              fontSize: 14,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        SupportLink(appUserId: _billing.appUserId),
        const SizedBox(height: 24),
      ],
    );
  }
}

class _ExpiryOption extends StatelessWidget {
  const _ExpiryOption({
    required this.color,
    required this.label,
    required this.selected,
    required this.locked,
    required this.onTap,
  });

  final OColor color;
  final String label;
  final bool selected;
  final bool locked;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      selected: selected,
      inMutuallyExclusiveGroup: true,
      button: true,
      label: locked ? '$label, needs Odin Pro' : label,
      // excludeSemantics drops the InkWell's action, so give it back here.
      onTap: onTap,
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 52),
          child: Row(
            children: [
              Icon(
                selected
                    ? Icons.radio_button_checked_rounded
                    : Icons.radio_button_unchecked_rounded,
                color: selected ? color.primary : color.secondaryOnBackground,
                size: 22,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  label,
                  style: GoogleFonts.inter(
                    color: locked
                        ? color.secondaryOnBackground
                        : color.secondary,
                    fontSize: 16,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              if (locked)
                Icon(
                  Icons.lock_outline_rounded,
                  size: 18,
                  color: color.secondaryOnBackground,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PrimaryButton extends StatelessWidget {
  const _PrimaryButton({
    required this.color,
    required this.label,
    required this.onPressed,
  });

  final OColor color;
  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 52,
      child: ElevatedButton(
        onPressed: onPressed,
        style: ElevatedButton.styleFrom(
          backgroundColor: color.primary,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          elevation: 0,
        ),
        child: Text(
          label,
          style: GoogleFonts.inter(
            color: Colors.white,
            fontSize: 15,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }
}

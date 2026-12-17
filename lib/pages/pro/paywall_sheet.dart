import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/utilities/mobile_a11y.dart';
import 'package:url_launcher/url_launcher.dart';

final termsUrl = Uri.parse(
  'https://www.apple.com/legal/internet-services/itunes/dev/stdeula/',
);
final privacyUrl = Uri.parse('https://odin.prismwalls.com/privacy');

/// Shows the Odin Pro paywall. True when the user has Pro afterwards.
/// [neededBytes]: the size the user tried to send, to explain why it opened.
Future<bool> showPaywall(
  BuildContext context, {
  BillingService? billing,
  int? neededBytes,
}) async {
  final service = billing ?? locator<BillingService>();
  final color = OColor.withContext(context);
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: color.background,
    barrierColor: Colors.black.withValues(alpha: 0.5),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    clipBehavior: Clip.antiAlias,
    builder: (_) => PaywallSheet(billing: service),
  );
  return service.tier.isPaid;
}

class PaywallSheet extends StatefulWidget {
  const PaywallSheet({super.key, required this.billing});

  final BillingService billing;

  @override
  State<PaywallSheet> createState() => _PaywallSheetState();
}

class _PaywallSheetState extends State<PaywallSheet> {
  List<ProPlan>? _plans;
  bool _loadFailed = false;
  ProPlan? _selected;
  bool _busy = false;
  bool _success = false;
  String? _message;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _plans = null;
      _loadFailed = false;
    });
    List<ProPlan> plans;
    try {
      plans = await widget.billing.offerings();
    } on Object {
      plans = const [];
    }
    if (!mounted) return;
    setState(() {
      _plans = plans;
      _loadFailed = plans.isEmpty;
      _selected =
          plans.where((p) => p.isMonthly).firstOrNull ?? plans.firstOrNull;
    });
  }

  Future<void> _run(Future<BillingResult> Function() action) async {
    if (_busy) return; // A second tap before the button rebuilds as disabled.
    setState(() {
      _busy = true;
      _message = null;
    });
    final result = await action();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _success = result.status == BillingStatus.done;
      _message = result.status == BillingStatus.failed ? result.message : null;
    });
  }

  /// Monthly is "Best value" only when a week of it costs less than weekly.
  bool _monthlyIsBestValue(List<ProPlan> plans) {
    final week = plans.where((p) => !p.isMonthly).firstOrNull;
    final month = plans.where((p) => p.isMonthly).firstOrNull;
    return week != null &&
        month != null &&
        month.pricePerWeek < week.pricePerWeek;
  }

  @override
  Widget build(BuildContext context) {
    final color = OColor.withContext(context);
    final plans = _plans;
    final Widget body;
    if (_success) {
      body = _SuccessBody(color: color);
    } else if (plans == null) {
      body = const Padding(
        padding: EdgeInsets.symmetric(vertical: 48),
        child: Center(child: CircularProgressIndicator()),
      );
    } else if (_loadFailed) {
      body = _Unavailable(color: color, onRetry: _load);
    } else {
      final bestValue = _monthlyIsBestValue(plans);
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final plan in plans) ...[
            _PlanTile(
              color: color,
              plan: plan,
              selected: identical(plan, _selected),
              badge: plan.isMonthly && bestValue ? 'Best value' : null,
              onTap: _busy ? null : () => setState(() => _selected = plan),
            ),
            const SizedBox(height: 10),
          ],
          if (_message != null) ...[
            Text(
              _message!,
              textAlign: TextAlign.center,
              style: GoogleFonts.inter(color: color.error, fontSize: 13),
            ),
            const SizedBox(height: 10),
          ],
          const SizedBox(height: 4),
          SizedBox(
            height: 52,
            child: ElevatedButton(
              onPressed: _busy || _selected == null
                  ? null
                  : () => _run(() => widget.billing.purchase(_selected!)),
              style: ElevatedButton.styleFrom(
                backgroundColor: color.primary,
                disabledBackgroundColor: color.primary.withValues(alpha: 0.5),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
                elevation: 0,
              ),
              child: _busy
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                        semanticsLabel: 'Working',
                      ),
                    )
                  : Text(
                      'Subscribe',
                      style: GoogleFonts.inter(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
            ),
          ),
          const SizedBox(height: 4),
          TextButton(
            onPressed: _busy ? null : () => _run(widget.billing.restore),
            style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
            child: Text(
              'Restore purchases',
              style: GoogleFonts.inter(
                color: color.secondaryOnBackground,
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(height: 8),
          _LegalText(color: color),
        ],
      );
    }

    return mobileClampedTextScale(
      context,
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          24,
          10,
          24,
          20 + MediaQuery.paddingOf(context).bottom,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: color.secondaryOnBackground.withValues(alpha: 0.25),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 20),
            Semantics(
              header: true,
              child: Text(
                'Odin Pro',
                style: GoogleFonts.inter(
                  color: color.secondary,
                  fontSize: 28,
                  fontWeight: FontWeight.w900,
                  letterSpacing: -0.3,
                ),
              ),
            ),
            const SizedBox(height: 16),
            for (final benefit in const [
              'Send files up to 5 GB',
              'Links that last up to 30 days',
              'End-to-end encrypted, like always',
            ])
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Row(
                  children: [
                    Icon(Icons.check_rounded, size: 20, color: color.primary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        benefit,
                        style: GoogleFonts.inter(
                          color: color.secondary,
                          fontSize: 15,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 14),
            body,
          ],
        ),
      ),
    );
  }
}

class _PlanTile extends StatelessWidget {
  const _PlanTile({
    required this.color,
    required this.plan,
    required this.selected,
    required this.onTap,
    this.badge,
  });

  final OColor color;
  final ProPlan plan;
  final bool selected;
  final VoidCallback? onTap;
  final String? badge;

  @override
  Widget build(BuildContext context) {
    final name = plan.isMonthly ? 'Monthly' : 'Weekly';
    return Semantics(
      selected: selected,
      inMutuallyExclusiveGroup: true,
      label:
          '$name, ${plan.priceString} ${plan.periodLabel}'
          '${badge == null ? '' : ', $badge'}',
      onTap: onTap,
      excludeSemantics: true,
      button: true,
      child: Material(
        color: color.cardOnBackground,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(
            color: selected ? color.primary : color.borderSubtleOnBackground,
            width: selected ? 2 : 1,
          ),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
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
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            name,
                            style: GoogleFonts.inter(
                              color: color.secondary,
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          if (badge != null)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: color.primary,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                badge!,
                                style: GoogleFonts.inter(
                                  color: Colors.white,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        plan.isMonthly
                            ? 'Links up to 30 days'
                            : 'Links up to 7 days',
                        style: GoogleFonts.inter(
                          color: color.secondaryOnBackground,
                          fontSize: 13,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      plan.priceString,
                      style: GoogleFonts.inter(
                        color: color.secondary,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      plan.periodLabel,
                      style: GoogleFonts.inter(
                        color: color.secondaryOnBackground,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Unavailable extends StatelessWidget {
  const _Unavailable({required this.color, required this.onRetry});

  final OColor color;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: Column(
        children: [
          Text(
            "Couldn't load plans from the store. Check your connection.",
            textAlign: TextAlign.center,
            style: GoogleFonts.inter(
              color: color.secondaryOnBackground,
              fontSize: 14,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: onRetry,
            style: OutlinedButton.styleFrom(
              minimumSize: const Size(120, 48),
              foregroundColor: color.secondary,
              side: BorderSide(color: color.borderSubtleOnBackground),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
            child: const Text('Try again'),
          ),
        ],
      ),
    );
  }
}

class _SuccessBody extends StatelessWidget {
  const _SuccessBody({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 8),
        Icon(Icons.check_circle_rounded, size: 48, color: color.primary),
        const SizedBox(height: 12),
        Text(
          "You're on Odin Pro.",
          textAlign: TextAlign.center,
          style: GoogleFonts.inter(
            color: color.secondary,
            fontSize: 18,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 20),
        SizedBox(
          height: 52,
          child: ElevatedButton(
            onPressed: () => Navigator.of(context).pop(),
            style: ElevatedButton.styleFrom(
              backgroundColor: color.primary,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              elevation: 0,
            ),
            child: Text(
              'Continue',
              style: GoogleFonts.inter(
                color: Colors.white,
                fontSize: 15,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _LegalText extends StatelessWidget {
  const _LegalText({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    final isIOS = defaultTargetPlatform == TargetPlatform.iOS;
    final account = isIOS ? 'Apple ID' : 'Google Play account';
    final style = GoogleFonts.inter(
      color: color.secondaryOnBackground,
      fontSize: 11,
      height: 1.45,
    );
    return Column(
      children: [
        Text(
          'Payment is charged to your $account. The subscription renews '
          'automatically unless cancelled at least 24 hours before the end of '
          'the period. Manage or cancel in your account settings.',
          textAlign: TextAlign.center,
          style: style,
        ),
        Wrap(
          alignment: WrapAlignment.center,
          children: [
            // Apple's standard EULA applies only to App Store purchases.
            for (final (label, url) in [
              if (isIOS) ('Terms of Use', termsUrl),
              ('Privacy', privacyUrl),
            ])
              TextButton(
                onPressed: () =>
                    launchUrl(url, mode: LaunchMode.externalApplication),
                style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                child: Text(
                  label,
                  style: style.copyWith(
                    decoration: TextDecoration.underline,
                    decorationColor: color.secondaryOnBackground,
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/utilities/byte_formatter.dart';
import 'package:odin/utilities/mobile_a11y.dart';
import 'package:url_launcher/url_launcher.dart';

final termsUrl = Uri.parse(
  'https://www.apple.com/legal/internet-services/itunes/dev/stdeula/',
);
final privacyUrl = Uri.parse('https://odin.prismwalls.com/privacy');

/// "Need help?" mail link. The app user id lets support find the purchase.
Uri supportUri(String? appUserId) => Uri(
  scheme: 'mailto',
  path: 'hash.studios.inc@gmail.com',
  queryParameters: {
    'subject': 'Odin help',
    if (appUserId != null) 'body': '\n\nApp user id: $appUserId',
  },
);

class SupportLink extends StatelessWidget {
  const SupportLink({super.key, required this.appUserId});

  final String? appUserId;

  @override
  Widget build(BuildContext context) {
    final color = OColor.withContext(context);
    return TextButton(
      onPressed: () => launchUrl(
        supportUri(appUserId),
        mode: LaunchMode.externalApplication,
      ),
      style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
      child: Text(
        'Need help? Contact support',
        style: GoogleFonts.inter(
          color: color.secondaryOnBackground,
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

/// Total byte size already measured for a [List<File>], so UploadPage and
/// OdinNotifier do not stat the same files twice.
final knownUploadBytes = Expando<int>();

/// Shows the Odin Pro paywall. True when the user has Pro afterwards, or when
/// plans can't load and the user chose to send anyway (the server decides).
///
/// The sheet opens with what the user was doing: [neededBytes] is the size of
/// files that need Pro (it also turns on "Send anyway" when plans can't load),
/// [days] a link duration that does.
Future<bool> showPaywall(
  BuildContext context, {
  BillingService? billing,
  int? neededBytes,
  int? days,
}) async {
  final service = billing ?? locator<BillingService>();
  final color = OColor.withContext(context);
  final sendAnyway = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    // Dragging pops without asking PopScope, so it can't be blocked mid
    // purchase. The Close button and Back do the same job.
    enableDrag: false,
    backgroundColor: color.background,
    barrierColor: Colors.black.withValues(alpha: 0.5),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    clipBehavior: Clip.antiAlias,
    builder: (_) =>
        PaywallSheet(billing: service, neededBytes: neededBytes, days: days),
  );
  return service.tier.isPaid || sendAnyway == true;
}

class PaywallSheet extends StatefulWidget {
  const PaywallSheet({
    super.key,
    required this.billing,
    this.neededBytes,
    this.days,
  });

  final BillingService billing;
  final int? neededBytes;
  final int? days;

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
      _selected = plans.firstOrNull;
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

  /// A trial only for someone who pays for nothing yet.
  int? _trialDays(ProPlan plan) =>
      widget.billing.tier.isPaid ? null : plan.trialDays;

  String _subscribeLabel(ProPlan plan) {
    if (widget.billing.isCurrentPlan(plan)) return 'Your plan';
    if (widget.billing.tier.isPaid) {
      return 'Switch to ${plan.name.toLowerCase()} · ${plan.priceString} '
          '${plan.periodLabel}';
    }
    final trial = _trialDays(plan);
    if (trial != null) return 'Try $trial days free';
    return 'Subscribe · ${plan.priceString} ${plan.periodLabel}';
  }

  /// What happens to the user's money, next to the button.
  String _terms(ProPlan? plan) {
    final trial = plan == null ? null : _trialDays(plan);
    if (trial != null) {
      return 'Free for $trial days, then ${plan!.priceString} '
          '${plan.periodLabel}. Cancel before the trial ends and pay nothing.';
    }
    return "Cancel any time. Links you've already sent keep working until "
        'they expire.';
  }

  String get _reason {
    final needed = widget.neededBytes;
    if (needed != null) {
      final size = formatBytes(needed, needed >= 1024 * 1024 * 1024 ? 1 : 0);
      return 'Your files are $size. Free sends up to '
          '${SharingPolicy.free.maxLabel}. Odin Pro sends up to '
          '${SharingPolicy.month.maxLabel}.';
    }
    final days = widget.days;
    if (days != null) return 'Keep this link for $days days.';
    return 'Send bigger files and keep links longer.';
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
      body = _Unavailable(
        color: color,
        onRetry: _load,
        onSendAnyway: widget.neededBytes == null
            ? null
            : () => Navigator.of(context).pop(true),
      );
    } else {
      final saving = yearlySavingPercent(
        plans.where((p) => p.isYearly).firstOrNull,
        plans.where((p) => p.isMonthly).firstOrNull,
      );
      final selected = _selected;
      final isCurrent =
          selected != null && widget.billing.isCurrentPlan(selected);
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final plan in plans) ...[
            _PlanTile(
              color: color,
              plan: plan,
              selected: identical(plan, selected),
              trialDays: _trialDays(plan),
              badge: widget.billing.isCurrentPlan(plan)
                  ? 'Your plan'
                  : plan.isYearly && saving != null
                  ? 'Save $saving%'
                  : null,
              onTap: _busy ? null : () => setState(() => _selected = plan),
            ),
            const SizedBox(height: 10),
          ],
          const SizedBox(height: 4),
          SizedBox(
            height: 52,
            child: ElevatedButton(
              onPressed: _busy || selected == null || isCurrent
                  ? null
                  : () => _run(() => widget.billing.purchase(selected)),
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
                      selected == null
                          ? 'Subscribe'
                          : _subscribeLabel(selected),
                      style: GoogleFonts.inter(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
            ),
          ),
          const SizedBox(height: 10),
          Text(
            _terms(selected),
            textAlign: TextAlign.center,
            style: GoogleFonts.inter(
              color: color.secondaryOnBackground,
              fontSize: 13,
              height: 1.4,
            ),
          ),
        ],
      );
    }

    return PopScope(
      canPop: !_busy,
      child: mobileClampedTextScale(
        context,
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            24,
            10,
            24,
            12 + MediaQuery.paddingOf(context).bottom,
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
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: Semantics(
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
                  ),
                  IconButton(
                    onPressed: _busy ? null : () => Navigator.of(context).pop(),
                    tooltip: 'Close',
                    style: IconButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    icon: Icon(
                      Icons.close_rounded,
                      color: color.secondaryOnBackground,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (!_success) ...[
                Text(
                  _reason,
                  style: GoogleFonts.inter(
                    color: color.secondary,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 16),
                for (final benefit in [
                  'Links that last 7 or 30 days',
                  'Files up to ${SharingPolicy.month.maxLabel}',
                  'Keeps an open-source app free of ads',
                ])
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Row(
                      children: [
                        Icon(
                          Icons.check_rounded,
                          size: 20,
                          color: color.primary,
                        ),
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
              ],
              body,
              if (!_success) ...[
                if (_message != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    _message!,
                    textAlign: TextAlign.center,
                    style: GoogleFonts.inter(color: color.error, fontSize: 13),
                  ),
                ],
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
                _LegalText(color: color),
                SupportLink(appUserId: widget.billing.appUserId),
              ],
            ],
          ),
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
    this.trialDays,
  });

  final OColor color;
  final ProPlan plan;
  final bool selected;
  final VoidCallback? onTap;
  final String? badge;
  final int? trialDays;

  /// "7 days free, then billed yearly. $2.50 a month".
  String get _detail {
    final trial = trialDays;
    final month = plan.perMonthString;
    return [
      if (trial != null) '$trial days free, then billed yearly.',
      if (trial == null && plan.isYearly) 'Billed once a year.',
      if (month != null) 'Works out at $month a month.',
      if (!plan.isYearly) 'Billed every ${plan.isMonthly ? 'month' : 'week'}.',
    ].join(' ');
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      selected: selected,
      inMutuallyExclusiveGroup: true,
      label:
          '${plan.name}, ${plan.priceString} ${plan.periodLabel}'
          '${badge == null ? '' : ', $badge'}. $_detail',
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
                            plan.name,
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
                        _detail,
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
  const _Unavailable({
    required this.color,
    required this.onRetry,
    this.onSendAnyway,
  });

  final OColor color;
  final VoidCallback onRetry;

  /// Set when the files are over the free limit: the server then decides.
  final VoidCallback? onSendAnyway;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: Column(
        children: [
          Text(
            "Couldn't load plans. Check your connection.",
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
          if (onSendAnyway != null) ...[
            const SizedBox(height: 8),
            TextButton(
              onPressed: onSendAnyway,
              style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
              child: Text(
                'Send anyway',
                style: GoogleFonts.inter(
                  color: color.secondary,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            Text(
              'Odin checks your plan when it sends.',
              textAlign: TextAlign.center,
              style: GoogleFonts.inter(
                color: color.secondaryOnBackground,
                fontSize: 12,
              ),
            ),
          ],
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

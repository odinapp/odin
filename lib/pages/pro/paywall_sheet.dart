import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:odin/design/design.dart';
import 'package:odin/design/stickers.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/utilities/byte_formatter.dart';
import 'package:odin/widgets/support_link.dart';
import 'package:url_launcher/url_launcher.dart';

final termsUrl = Uri.parse(
  'https://www.apple.com/legal/internet-services/itunes/dev/stdeula/',
);
final privacyUrl = Uri.parse('https://odin.prismwalls.com/privacy');

/// The parcel wearing Pro's crown.
class CrownedParcel extends StatelessWidget {
  const CrownedParcel({super.key, required this.size});

  final double size;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: size * 1.3,
    height: size * 1.32,
    child: Stack(
      alignment: Alignment.topCenter,
      clipBehavior: Clip.none,
      children: [
        Positioned(
          bottom: 0,
          child: Sticker(StickerArt.box, size, angle: -6, float: true),
        ),
        Enter(
          order: 5,
          slap: 1.8,
          child: Sticker(StickerArt.crown, size * .5, angle: -4, float: true),
        ),
      ],
    ),
  );
}

/// Total byte size already measured for a [List<File>], so UploadPage and
/// OdinNotifier do not stat the same files twice.
final knownUploadBytes = Expando<int>();

/// Shows the Odin Pro paywall. True when the user has Pro afterwards, or when
/// plans can't load and the user chose to send anyway (the server decides).
///
/// The page opens with what the user was doing: [neededBytes] is the size of
/// files that need Pro (it also turns on "Send anyway" when plans can't load),
/// [days] a link duration that does.
Future<bool> showPaywall(
  BuildContext context, {
  BillingService? billing,
  int? neededBytes,
  int? days,
}) async {
  final service = billing ?? locator<BillingService>();
  // A page, not a sheet: it can't be dragged away mid purchase.
  final sendAnyway = await Navigator.of(context).push(
    MaterialPageRoute<bool>(
      fullscreenDialog: true,
      builder: (_) =>
          PaywallSheet(billing: service, neededBytes: neededBytes, days: days),
    ),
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

  String get _reason {
    final needed = widget.neededBytes;
    if (needed != null) {
      final size = formatBytes(needed, needed >= 1024 * 1024 * 1024 ? 1 : 0);
      return 'You’re sending $size. Free sends up to '
          '${SharingPolicy.free.maxLabel}. Odin Pro sends up to '
          '${SharingPolicy.month.maxLabel}.';
    }
    final days = widget.days;
    if (days != null) return 'Keep this link for $days days.';
    return 'Send bigger files and keep links longer.';
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: Scaffold(
      backgroundColor: Colors.black,
      body: _success ? _done(context) : _offer(context),
    ),
  );

  Widget _done(BuildContext context) => LookPage(
    full: true,
    overlay: const Confetti(),
    children: [
      const Spacer(),
      const SizedBox(height: 40),
      Center(child: CrownedParcel(size: Look.fit(context, 180))),
      const SizedBox(height: 30),
      const Spacer(),
      const BigTitle('You’re on Odin Pro', size: 42, live: true),
      const SizedBox(height: 9),
      Body(
        'Files up to ${SharingPolicy.month.maxLabel}. Links up to '
        '${SharingPolicy.expiryLabel(SharingPolicy.month.expiryDays.last)}.',
      ),
      const SizedBox(height: 28),
      BigButton('Let’s go', onPressed: () => Navigator.of(context).pop()),
    ],
  );

  Widget _offer(BuildContext context) {
    final plans = _plans;
    final needed = widget.neededBytes;
    final legal = [
      if (_message case final m?) ...[
        const SizedBox(height: 10),
        Center(
          child: Panel(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Body(m, size: 14, color: Colors.white, live: true),
          ),
        ),
      ],
      Wrap(
        alignment: WrapAlignment.center,
        children: [
          SmallLink(
            'Restore purchases',
            onPressed: _busy ? null : () => _run(widget.billing.restore),
          ),
          // Apple's standard EULA applies only to App Store purchases.
          if (defaultTargetPlatform == TargetPlatform.iOS)
            SmallLink(
              'Terms of Use',
              onPressed: () =>
                  launchUrl(termsUrl, mode: LaunchMode.externalApplication),
            ),
          SmallLink(
            'Privacy',
            onPressed: () =>
                launchUrl(privacyUrl, mode: LaunchMode.externalApplication),
          ),
          const SupportLink(),
        ],
      ),
      const _LegalText(),
    ];

    if (_loadFailed) {
      return LookPage(
        full: true,
        trailing: IconTile.close(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
        ),
        children: [
          const Spacer(),
          const SizedBox(height: 10),
          Center(child: Unplugged(width: Look.fit(context, 250))),
          const SizedBox(height: 26),
          BigTitle(
            'Couldn’t load plans',
            size: Look.fit(context, 40),
            live: true,
          ),
          const SizedBox(height: 9),
          const Body('Check your connection and try again.'),
          const SizedBox(height: 6),
          Body(_reason, color: Colors.white),
          const SizedBox(height: 20),
          const _FreeAndPro(),
          const SizedBox(height: 10),
          const ProReach(),
          const SizedBox(height: 20),
          const Spacer(),
          BigButton('Try again', onPressed: _busy ? null : _load),
          // The files are over the free limit: the server then decides.
          if (needed != null) ...[
            const SizedBox(height: 10),
            BigButton(
              'Send anyway',
              kind: ButtonKind.soft,
              onPressed: _busy ? null : () => Navigator.of(context).pop(true),
            ),
            const SizedBox(height: 6),
            const Body('Odin checks your plan when it sends.', size: 13),
          ],
          ...legal,
        ],
      );
    }

    final saving = plans == null
        ? null
        : yearlySavingPercent(
            plans.where((p) => p.isYearly).firstOrNull,
            plans.where((p) => p.isMonthly).firstOrNull,
          );
    final selected = _selected;
    final isCurrent =
        selected != null && widget.billing.isCurrentPlan(selected);
    return LookPage(
      full: true,
      children: [
        Stack(
          alignment: Alignment.topCenter,
          children: [
            CrownedParcel(size: Look.fit(context, 82)),
            Align(
              alignment: AlignmentDirectional.topEnd,
              child: IconTile.close(
                onPressed: _busy ? null : () => Navigator.of(context).pop(),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        const BigTitle('Go bigger'),
        const SizedBox(height: 6),
        Body(_reason),
        const SizedBox(height: 14),
        const _FreeAndPro(),
        const SizedBox(height: 10),
        const ProReach(),
        const SizedBox(height: 20),
        if (plans == null)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 48),
            child: Center(
              child: CircularProgressIndicator(color: Colors.white),
            ),
          )
        else ...[
          for (final (i, plan) in plans.indexed) ...[
            if (i > 0) const SizedBox(height: 12),
            _PlanTile(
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
          ],
          const SizedBox(height: 14),
          _Terms(
            plan: selected,
            trialDays: selected == null ? null : _trialDays(selected),
            once:
                needed != null &&
                needed <= SharingPolicy.month.maxBytes &&
                !widget.billing.tier.isPaid,
            hasMonthly: plans.any((p) => p.isMonthly),
          ),
          const SizedBox(height: 14),
          const Spacer(),
          BigButton(
            selected == null ? 'Subscribe' : _subscribeLabel(selected),
            busy: _busy,
            onPressed: _busy || selected == null || isCurrent
                ? null
                : () => _run(() => widget.billing.purchase(selected)),
          ),
        ],
        ...legal,
      ],
    );
  }
}

/// Free and Pro side by side.
class _FreeAndPro extends StatelessWidget {
  const _FreeAndPro();

  @override
  Widget build(BuildContext context) {
    const free = SharingPolicy.free, pro = SharingPolicy.month;
    TableRow row(String what, String a, String b, {bool head = false}) {
      Widget cell(String text, {bool strong = false, TextAlign? align}) =>
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              text,
              textAlign: align ?? TextAlign.center,
              style: Look.text(
                head ? 12.5 : 14.5,
                color: strong ? Colors.white : dimOf(context),
                weight: strong ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          );
      return TableRow(
        children: [
          cell(what, align: TextAlign.start, strong: !head),
          cell(a),
          cell(b, strong: true),
        ],
      );
    }

    return Panel(
      child: Table(
        columnWidths: const {
          0: FlexColumnWidth(5),
          1: FlexColumnWidth(3),
          2: FlexColumnWidth(3),
        },
        defaultVerticalAlignment: TableCellVerticalAlignment.middle,
        border: const TableBorder(
          horizontalInside: BorderSide(color: Color(0x24FFFFFF)),
        ),
        children: [
          row('', 'Free', 'Pro', head: true),
          row('Biggest send', free.maxLabel, pro.maxLabel),
          row(
            'Links last',
            SharingPolicy.expiryLabel(free.expiryDays.last),
            SharingPolicy.expiryLabel(pro.expiryDays.last),
          ),
        ],
      ),
    );
  }
}

/// Where Pro works and where it doesn't, said before anyone pays.
class ProReach extends StatelessWidget {
  const ProReach({super.key});

  @override
  Widget build(BuildContext context) => Body(
    // App Review rejects iOS apps that name other phone platforms.
    defaultTargetPlatform == TargetPlatform.iOS
        ? 'Pro works on iPhone and iPad only, not on the website or a computer.'
        : 'Pro works on Android only, not on iPhone, the website or a computer.',
    size: 13,
  );
}

/// What happens to the user's money, right above the button.
class _Terms extends StatelessWidget {
  const _Terms({
    required this.plan,
    required this.trialDays,
    required this.once,
    required this.hasMonthly,
  });

  final ProPlan? plan;
  final int? trialDays;

  /// Files over the free limit brought the user here, maybe only this time.
  final bool once;
  final bool hasMonthly;

  static const _once = 'Only need this once?';

  Widget _onceBody(String how) => Body(
    '$_once $how Your link stays up until it expires.',
    strong: _once,
    size: 13,
  );

  @override
  Widget build(BuildContext context) {
    final days = trialDays, plan = this.plan;
    if (days == null || plan == null) {
      if (!once || plan == null) {
        return const Body(
          "Cancel any time. Links you've already sent keep working until they "
          'expire.',
          size: 13,
        );
      }
      return _onceBody(
        plan.isYearly && hasMonthly
            ? 'Pick monthly, and cancel after sending.'
            : 'Cancel after sending.',
      );
    }
    final charged = DateFormat(
      'MMM d',
    ).format(DateTime.now().add(Duration(days: days)));
    Widget step(Color dot, String when, String what) => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          margin: const EdgeInsets.only(top: 4, right: 11, left: 4),
          width: 11,
          height: 11,
          decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
        ),
        Expanded(
          child: Body(
            '$when $what',
            strong: when,
            size: 13,
            align: TextAlign.start,
          ),
        ),
      ],
    );
    return Column(
      children: [
        step(Look.second, 'Today', 'Pro is free for $days days'),
        const SizedBox(height: 4),
        step(
          const Color(0x80FFFFFF),
          charged,
          '${plan.priceString} ${plan.periodLabel}. Cancel before the trial '
          'ends and pay nothing.',
        ),
        if (once) ...[
          const SizedBox(height: 10),
          _onceBody('Cancel after sending.'),
        ],
      ],
    );
  }
}

class _PlanTile extends StatelessWidget {
  const _PlanTile({
    required this.plan,
    required this.selected,
    required this.onTap,
    this.badge,
    this.trialDays,
  });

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
  Widget build(BuildContext context) => Semantics(
    selected: selected,
    inMutuallyExclusiveGroup: true,
    label:
        '${plan.name}, ${plan.priceString} ${plan.periodLabel}'
        '${badge == null ? '' : ', $badge'}. $_detail',
    onTap: onTap,
    excludeSemantics: true,
    button: true,
    child: Press(
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Panel(
            padding: EdgeInsets.zero,
            selected: selected,
            child: InkWell(
              borderRadius: BorderRadius.circular(26),
              onTap: onTap,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 17,
                  vertical: 13,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            plan.name,
                            style: Look.text(17, weight: FontWeight.w700),
                          ),
                          Body(_detail, size: 13, align: TextAlign.start),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          plan.priceString,
                          style: Look.text(17, weight: FontWeight.w700),
                        ),
                        Body(plan.periodLabel, size: 12),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (badge case final b?)
            Positioned(
              right: 18,
              top: -11,
              child: Transform.rotate(
                angle: .052,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: Look.warn,
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Text(
                    b,
                    style: Look.text(
                      12,
                      color: const Color(0xFF221A00),
                      weight: FontWeight.w800,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    ),
  );
}

class _LegalText extends StatelessWidget {
  const _LegalText();

  @override
  Widget build(BuildContext context) {
    final account = defaultTargetPlatform == TargetPlatform.iOS
        ? 'Apple ID'
        : 'Google Play account';
    return Body(
      'Payment is charged to your $account. The subscription renews '
      'automatically unless cancelled at least 24 hours before the end of '
      'the period. Manage or cancel in your account settings.',
      size: 11,
    );
  }
}

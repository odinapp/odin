import 'package:flutter/material.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/design/design.dart';
import 'package:odin/pages/pro/paywall_sheet.dart';
import 'package:odin/services/app_icon.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/widgets/support_link.dart';
import 'package:url_launcher/url_launcher.dart';

/// The "Odin Pro" screen: current plan, default link duration, app icon,
/// restore and manage. Mobile only; desktop and web have no billing UI.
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
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.black,
    body: ListenableBuilder(
      listenable: Listenable.merge([
        _billing.currentTier,
        _billing.preferredExpiryDays,
      ]),
      builder: (context, _) => _content(context),
    ),
  );

  Widget _content(BuildContext context) {
    final tier = _billing.tier;
    final selectedDays = _billing.defaultExpiryDays;
    final plan = switch (tier.name) {
      'month' when _billing.activeProductId?.contains('yearly') ?? false =>
        'Yearly plan',
      'month' => 'Monthly plan',
      'week' => 'Weekly plan',
      _ => 'Free plan',
    };
    final manageUrl = _billing.managementUrl;

    return LookPage(
      leading: IconTile.back(onPressed: () => Navigator.of(context).pop()),
      children: [
        const Center(child: CrownedParcel(size: 116)),
        const SizedBox(height: 18),
        BigTitle(tier.isPaid ? 'You’re Pro' : 'Odin Pro', size: 42),
        const SizedBox(height: 7),
        Body(
          '$plan. Files up to ${tier.maxLabel}, links up to '
          '${SharingPolicy.expiryLabel(tier.expiryDays.last)}.',
          strong: '$plan.',
        ),
        const SizedBox(height: 10),
        const ProReach(),
        const SizedBox(height: 24),
        const Padding(
          padding: EdgeInsets.only(left: 6, bottom: 8),
          child: Body(
            'How long new links last',
            size: 13.5,
            align: TextAlign.start,
          ),
        ),
        Panel(
          padding: EdgeInsets.zero,
          child: Column(
            children: [
              for (final (i, days) in SharingPolicy.allExpiryDays.indexed) ...[
                if (i > 0)
                  const Divider(
                    height: 1,
                    indent: 16,
                    endIndent: 16,
                    color: Color(0x1AFFFFFF),
                  ),
                _ExpiryOption(
                  label: SharingPolicy.expiryLabel(days),
                  selected: days == selectedDays,
                  locked: !tier.expiryDays.contains(days),
                  onTap: () => _pickExpiry(days),
                ),
              ],
            ],
          ),
        ),
        const AppIconPicker(),
        const SizedBox(height: 24),
        const Spacer(),
        if (!tier.isPaid)
          BigButton(
            'See plans',
            onPressed: () => showPaywall(context, billing: _billing),
          )
        else if (manageUrl != null)
          BigButton(
            'Manage subscription',
            onPressed: () => launchUrl(
              Uri.parse(manageUrl),
              mode: LaunchMode.externalApplication,
            ),
          ),
        Wrap(
          alignment: WrapAlignment.center,
          children: [
            SmallLink(
              _restoring ? 'Restoring…' : 'Restore purchases',
              onPressed: _restoring ? null : _restore,
            ),
            const SupportLink(label: 'Contact support'),
          ],
        ),
      ],
    );
  }
}

class _ExpiryOption extends StatelessWidget {
  const _ExpiryOption({
    required this.label,
    required this.selected,
    required this.locked,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final bool locked;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    selected: selected,
    inMutuallyExclusiveGroup: true,
    button: true,
    label: locked ? '$label, needs Odin Pro' : label,
    // excludeSemantics drops the InkWell's action, so give it back here.
    onTap: onTap,
    excludeSemantics: true,
    child: InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(24),
      child: Container(
        constraints: const BoxConstraints(minHeight: 56),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 160),
              width: 24,
              height: 24,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: selected ? Colors.white : const Color(0x99FFFFFF),
                  width: selected ? 7 : 2,
                ),
              ),
            ),
            const SizedBox(width: 13),
            Expanded(
              child: Text(
                label,
                style: Look.text(
                  16,
                  weight: FontWeight.w600,
                  color: locked ? Look.dim : Colors.white,
                ),
              ),
            ),
            if (locked)
              const Icon(Icons.lock_outline_rounded, size: 20, color: Look.dim),
          ],
        ),
      ),
    ),
  );
}

/// The three app icons side by side. Shows nothing where the icon can't change.
class AppIconPicker extends StatefulWidget {
  const AppIconPicker({super.key});

  @override
  State<AppIconPicker> createState() => _AppIconPickerState();
}

class _AppIconPickerState extends State<AppIconPicker> {
  AppIcon? _current;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    AppIcon.current().then((icon) {
      if (mounted) setState(() => _current = icon);
    });
  }

  Future<void> _pick(AppIcon icon) async {
    if (_busy || icon == _current) return;
    _busy = true;
    final worked = await icon.use();
    _busy = false;
    if (!mounted) return;
    if (worked) setState(() => _current = icon);
    final message = !worked
        ? 'Couldn’t change the icon. Try again.'
        : Theme.of(context).platform == TargetPlatform.android
        ? 'You’ll see the new icon after you leave Odin.'
        : null;
    if (message == null) return; // iOS says it itself.
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final current = _current;
    if (current == null) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 22),
        const Padding(
          padding: EdgeInsets.only(left: 6, bottom: 8),
          child: Body('App icon', size: 13.5, align: TextAlign.start),
        ),
        Panel(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final icon in AppIcon.values)
                Expanded(
                  child: _IconOption(
                    icon: icon,
                    selected: icon == current,
                    onTap: () => _pick(icon),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _IconOption extends StatelessWidget {
  const _IconOption({
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final AppIcon icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    selected: selected,
    inMutuallyExclusiveGroup: true,
    button: true,
    label: '${icon.label} app icon',
    onTap: onTap,
    excludeSemantics: true,
    child: Press(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Column(
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 160),
              padding: const EdgeInsets.all(5),
              decoration: ShapeDecoration(
                shape: RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(24),
                  side: BorderSide(
                    color: selected ? Colors.white : Colors.transparent,
                    width: 3,
                  ),
                ),
              ),
              child: Image.asset(icon.asset, width: 72, height: 72),
            ),
            const SizedBox(height: 6),
            // Large text shrinks to the column instead of breaking the word.
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                icon.label,
                style: Look.text(
                  14,
                  weight: FontWeight.w600,
                  color: selected ? Colors.white : Look.dim,
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

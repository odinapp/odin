import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/services/logger.dart';
import 'package:purchases_flutter/purchases_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// One subscription the paywall offers.
final class ProPlan {
  const ProPlan({
    required this.tier,
    required this.priceString,
    required this.price,
    this.isYearly = false,
    this.perMonthString,
    this.trialDays,
    this.productId,
    this.package,
  });

  /// [SharingPolicy.week] or [SharingPolicy.month]. The yearly plan gives the
  /// same limits as the monthly one.
  final SharingTier tier;

  /// Billed once a year instead of once a month.
  final bool isYearly;

  /// A yearly price spread over 12 months, like "$2.50". Null when unknown.
  final String? perMonthString;

  /// Length of the free trial this user can still get. Null: none.
  final int? trialDays;

  /// The store's product id, like "odin_pro_monthly" (Google adds ":p1m").
  final String? productId;

  /// The store's localized price, like "$4.99".
  final String priceString;
  final double price;

  /// The RevenueCat `Package` behind this plan. Null in tests.
  final Object? package;

  bool get isMonthly => tier == SharingPolicy.month && !isYearly;
  String get name => isYearly
      ? 'Yearly'
      : isMonthly
      ? 'Monthly'
      : 'Weekly';
  String get periodLabel => isYearly
      ? 'per year'
      : isMonthly
      ? 'per month'
      : 'per week';
}

/// Whole percent a year on [yearly] saves over 12 months of [monthly]. Null
/// when it saves nothing worth saying.
int? yearlySavingPercent(ProPlan? yearly, ProPlan? monthly) {
  if (yearly == null || monthly == null || monthly.price <= 0) return null;
  final saving = ((1 - yearly.price / (monthly.price * 12)) * 100).floor();
  return saving >= 5 ? saving : null;
}

/// Google adds the base plan ("odin_pro_monthly:p1m") in some places and
/// leaves it out in others.
String _baseProductId(String id) => id.split(':').first;

enum BillingStatus { done, cancelled, failed }

final class BillingResult {
  const BillingResult(this.status, [this.message]);

  static const done = BillingResult(BillingStatus.done);
  static const cancelled = BillingResult(BillingStatus.cancelled);

  final BillingStatus status;

  /// A short sentence to show when [status] is failed.
  final String? message;
}

/// Odin Pro subscriptions. [RevenueCatBillingService] on iOS and Android,
/// [NoBillingService] (always free, no billing UI) on desktop and web.
abstract class BillingService {
  final _tier = ValueNotifier<SharingTier>(SharingPolicy.free);
  final _preferredExpiry = ValueNotifier<int?>(null);

  static const defaultExpiryKey = 'default_expiry_days';

  /// The tier the store says this user has right now.
  ValueListenable<SharingTier> get currentTier => _tier;

  SharingTier get tier => _tier.value;

  @protected
  set tier(SharingTier value) => _tier.value = value;

  /// The default link duration the user picked, before clamping. Null: none.
  ValueListenable<int?> get preferredExpiryDays => _preferredExpiry;

  /// Days a new upload lasts: the user's default, clamped to their tier. With
  /// no choice yet it is 24 hours on free and 7 days on Pro.
  int get defaultExpiryDays => SharingPolicy.clampExpiry(
    _preferredExpiry.value ?? (tier.isPaid ? 7 : 1),
    tier,
  );

  /// False: no paywall, no Pro screen (desktop and web).
  bool get isAvailable;

  /// The RevenueCat app user id (anonymous). Null until configured.
  String? get appUserId;

  /// The store product behind [tier]. Null for free or when unknown.
  String? get activeProductId => null;

  /// Whether [plan] is what the user pays for now. Monthly and yearly share a
  /// tier, so the product id decides when it is known.
  bool isCurrentPlan(ProPlan plan) {
    if (plan.tier != tier) return false;
    final active = activeProductId;
    final id = plan.productId;
    if (active == null || id == null) return !plan.isYearly;
    return _baseProductId(active) == _baseProductId(id);
  }

  /// False while the store hasn't confirmed [tier] (offline at launch). Then
  /// uploads send [appUserId] so the server can check the plan itself.
  bool get tierConfirmed => true;

  /// Where a subscriber manages or cancels. Null for free users.
  String? get managementUrl;

  /// Starts the SDK and loads the saved default link duration. Safe to call
  /// more than once; it never throws.
  Future<void> configure();

  /// The `default` offering's yearly and monthly plans, best value first.
  /// Throws or returns an empty list when the store can't be reached.
  Future<List<ProPlan>> offerings();

  /// A cancelled purchase comes back as [BillingResult.cancelled], quietly.
  Future<BillingResult> purchase(ProPlan plan);

  Future<BillingResult> restore();

  Future<void> loadPreferences() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _preferredExpiry.value = prefs.getInt(defaultExpiryKey);
    } on Object catch (e) {
      logger.d('[billing] could not read preferences: $e');
    }
  }

  Future<void> setDefaultExpiryDays(int days) async {
    _preferredExpiry.value = days;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(defaultExpiryKey, days);
  }

  /// RevenueCat entitlement lookup keys to a tier. Monthly wins.
  static SharingTier tierFor(Iterable<String> activeEntitlements) {
    final active = activeEntitlements.toSet();
    if (active.contains('monthly')) return SharingPolicy.month;
    if (active.contains('weekly')) return SharingPolicy.week;
    return SharingPolicy.free;
  }
}

/// Desktop and web: always free, no store.
class NoBillingService extends BillingService {
  @override
  bool get isAvailable => false;

  @override
  String? get appUserId => null;

  @override
  String? get managementUrl => null;

  @override
  Future<void> configure() => loadPreferences();

  @override
  Future<List<ProPlan>> offerings() async => const [];

  @override
  Future<BillingResult> purchase(ProPlan plan) async => _unsupported;

  @override
  Future<BillingResult> restore() async => _unsupported;

  static const _unsupported = BillingResult(
    BillingStatus.failed,
    'Odin Pro is only in the iOS and Android apps.',
  );
}

/// iOS and Android through RevenueCat, with anonymous app user ids.
class RevenueCatBillingService extends BillingService {
  // Public SDK keys: they ship in the app.
  static const _iosKey = 'appl_uGWGmmjXKlcKbBTkNgqEfTueWlV';
  static const _androidKey = 'goog_FOlaTRvgIernPdIWPOrsoLXHdMN';

  Future<void>? _configured;
  bool _sdkReady = false;
  String? _appUserId;
  String? _managementUrl;
  String? _activeProductId;
  bool _tierConfirmed = false;

  @override
  bool get tierConfirmed => _tierConfirmed;

  @override
  String? get activeProductId => _activeProductId;

  @override
  bool get isAvailable => true;

  @override
  String? get appUserId => _appUserId;

  @override
  String? get managementUrl => tier.isPaid ? _managementUrl : null;

  @override
  Future<void> configure() => _configured ??= _configure();

  Future<void> _configure() async {
    await loadPreferences();
    try {
      if (!_sdkReady) {
        await Purchases.configure(
          PurchasesConfiguration(Platform.isIOS ? _iosKey : _androidKey),
        );
        Purchases.addCustomerInfoUpdateListener(_apply);
        _sdkReady = true;
      }
      _appUserId = await Purchases.appUserID;
      _apply(await Purchases.getCustomerInfo());
    } on Object catch (e) {
      logger.d('[billing] configure failed: $e');
      _configured = null; // The next call tries again.
    }
  }

  void _apply(CustomerInfo info) {
    _tierConfirmed = true;
    _managementUrl = info.managementURL;
    final active = info.entitlements.active;
    _activeProductId =
        (active['monthly'] ?? active['weekly'])?.productIdentifier;
    tier = BillingService.tierFor(active.keys);
  }

  Future<void> _ready() async {
    await configure();
    if (!_sdkReady) {
      throw StateError('The store is not available.');
    }
  }

  @override
  Future<List<ProPlan>> offerings() async {
    await _ready();
    final offerings = await Purchases.getOfferings();
    final offering = offerings.getOffering('default') ?? offerings.current;
    if (offering == null) return const [];
    final annual = offering.annual;
    final trialDays = annual == null
        ? null
        : await _trialDays(annual.storeProduct);
    return [
      for (final package in [annual, offering.monthly])
        if (package != null)
          ProPlan(
            tier: SharingPolicy.month,
            isYearly: package == annual,
            priceString: package.storeProduct.priceString,
            price: package.storeProduct.price,
            perMonthString: package == annual
                ? package.storeProduct.pricePerMonthString
                : null,
            trialDays: package == annual ? trialDays : null,
            productId: package.storeProduct.identifier,
            package: package,
          ),
    ];
  }

  /// The free trial this user can still get, in days. Null when there is none
  /// or the store can't say: never promise a trial that isn't given.
  static Future<int?> _trialDays(StoreProduct product) async {
    // Google only returns the offers this user can get.
    final phase = product.defaultOption?.freePhase?.billingPeriod;
    if (phase != null) return periodDays(phase.unit, phase.value);
    final intro = product.introductoryPrice;
    if (!Platform.isIOS || intro == null || intro.price != 0) return null;
    try {
      final id = product.identifier;
      final status = (await Purchases.checkTrialOrIntroductoryPriceEligibility([
        id,
      ]))[id]?.status;
      if (status != IntroEligibilityStatus.introEligibilityStatusEligible) {
        return null;
      }
      return periodDays(
        intro.periodUnit,
        intro.periodNumberOfUnits * intro.cycles,
      );
    } on Object catch (e) {
      logger.d('[billing] trial check failed: $e');
      return null;
    }
  }

  @visibleForTesting
  static int? periodDays(PeriodUnit unit, int count) => switch (unit) {
    PeriodUnit.day => count,
    PeriodUnit.week => count * 7,
    PeriodUnit.month => count * 30,
    PeriodUnit.year => count * 365,
    _ => null,
  };

  @override
  Future<BillingResult> purchase(ProPlan plan) async {
    try {
      await _ready();
      // Google Play only replaces a subscription the purchase names; without
      // this, the old plan keeps billing next to the new one. iOS ignores it:
      // the subscription group does the same job.
      final replaces = isCurrentPlan(plan) ? null : _activeProductId;
      final result = await Purchases.purchase(
        PurchaseParams.package(
          plan.package! as Package,
          productChangeInfo: replaces == null
              ? null
              : StoreProductChangeInfo(replaces),
        ),
      );
      _apply(result.customerInfo);
      if (tier.isPaid) return BillingResult.done;
      return const BillingResult(
        BillingStatus.failed,
        'The purchase went through, but Odin Pro is not on yet. Try Restore '
        'purchases.',
      );
    } on PlatformException catch (e) {
      final code = PurchasesErrorHelper.getErrorCode(e);
      if (code == PurchasesErrorCode.purchaseCancelledError) {
        return BillingResult.cancelled;
      }
      return BillingResult(BillingStatus.failed, _message(code));
    } on Object catch (e) {
      logger.d('[billing] purchase failed: $e');
      return const BillingResult(BillingStatus.failed, _genericError);
    }
  }

  @override
  Future<BillingResult> restore() async {
    try {
      await _ready();
      _apply(await Purchases.restorePurchases());
      if (tier.isPaid) return BillingResult.done;
      return const BillingResult(
        BillingStatus.failed,
        'No Odin Pro subscription found to restore.',
      );
    } on PlatformException catch (e) {
      return BillingResult(
        BillingStatus.failed,
        _message(PurchasesErrorHelper.getErrorCode(e)),
      );
    } on Object catch (e) {
      logger.d('[billing] restore failed: $e');
      return const BillingResult(BillingStatus.failed, _genericError);
    }
  }

  static const _genericError = "Couldn't reach the store. Try again.";

  static String _message(PurchasesErrorCode code) => switch (code) {
    PurchasesErrorCode.networkError ||
    PurchasesErrorCode.offlineConnectionError => 'No connection. Try again.',
    PurchasesErrorCode.paymentPendingError =>
      'Your payment is pending. Odin Pro turns on once it goes through.',
    PurchasesErrorCode.purchaseNotAllowedError =>
      'Purchases are not allowed on this device.',
    PurchasesErrorCode.productAlreadyPurchasedError =>
      'You already have this plan. Try Restore purchases.',
    PurchasesErrorCode.storeProblemError =>
      'The store had a problem. Try again later.',
    _ => _genericError,
  };
}

/// True where [RevenueCatBillingService] runs: the iOS and Android apps.
bool get platformSupportsBilling =>
    !kIsWeb && (Platform.isIOS || Platform.isAndroid);

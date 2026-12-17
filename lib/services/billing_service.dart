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
    this.package,
  });

  /// [SharingPolicy.week] or [SharingPolicy.month].
  final SharingTier tier;

  /// The store's localized price, like "$4.99".
  final String priceString;
  final double price;

  /// The RevenueCat `Package` behind this plan. Null in tests.
  final Object? package;

  bool get isMonthly => tier == SharingPolicy.month;
  String get periodLabel => isMonthly ? 'per month' : 'per week';

  /// What one week of access costs, to compare plans.
  double get pricePerWeek => isMonthly ? price * 12 / 52 : price;
}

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
  /// no choice yet it is 24 hours for everyone, Pro included.
  int get defaultExpiryDays =>
      SharingPolicy.clampExpiry(_preferredExpiry.value ?? 1, _tier.value);

  /// False: no paywall, no Pro screen (desktop and web).
  bool get isAvailable;

  /// The RevenueCat app user id (anonymous). Null until configured.
  String? get appUserId;

  /// False while the store hasn't confirmed [tier] (offline at launch). Then
  /// uploads send [appUserId] so the server can check the plan itself.
  bool get tierConfirmed => true;

  /// Where a subscriber manages or cancels. Null for free users.
  String? get managementUrl;

  /// Starts the SDK and loads the saved default link duration. Safe to call
  /// more than once; it never throws.
  Future<void> configure();

  /// The `default` offering's weekly and monthly plans. Throws or returns an
  /// empty list when the store can't be reached.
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
    return [
      for (final (package, tier) in [
        (offering.weekly, SharingPolicy.week),
        (offering.monthly, SharingPolicy.month),
      ])
        if (package != null)
          ProPlan(
            tier: tier,
            priceString: package.storeProduct.priceString,
            price: package.storeProduct.price,
            package: package,
          ),
    ];
  }

  @override
  Future<BillingResult> purchase(ProPlan plan) async {
    try {
      await _ready();
      // Google Play only replaces a subscription the purchase names; without
      // this, weekly keeps billing next to the new monthly. iOS ignores it:
      // the subscription group does the same job.
      final replaces = plan.tier != tier ? _activeProductId : null;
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

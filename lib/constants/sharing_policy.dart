/// Size and expiry limits for a single Odin sharing tier, matching
/// `odin-worker/src/lib/tier.ts`.
final class SharingTier {
  const SharingTier({
    required this.name,
    required this.maxBytes,
    required this.expiryDays,
    required this.maxLabel,
  });

  final String name;
  final int maxBytes;
  final List<int> expiryDays;

  /// [maxBytes] for people, like "100 MB".
  final String maxLabel;

  bool get isPaid => name != 'free';
}

/// Upload lifetime and size limits enforced by the Odin API (`odin-worker`).
abstract final class SharingPolicy {
  SharingPolicy._();

  static const int _mib = 1024 * 1024;
  static const int _gib = 1024 * _mib;

  static const SharingTier free = SharingTier(
    name: 'free',
    maxBytes: 100 * _mib,
    expiryDays: [1],
    maxLabel: '100 MB',
  );

  static const SharingTier week = SharingTier(
    name: 'week',
    maxBytes: 5 * _gib,
    expiryDays: [1, 7],
    maxLabel: '5 GB',
  );

  static const SharingTier month = SharingTier(
    name: 'month',
    maxBytes: 5 * _gib,
    expiryDays: [1, 7, 30],
    maxLabel: '5 GB',
  );

  static const Map<String, SharingTier> tiers = {
    'free': free,
    'week': week,
    'month': month,
  };

  /// Every link duration any tier offers, shortest first.
  static const List<int> allExpiryDays = [1, 7, 30];

  static const int fileLifetimeHours = 24;
  static const int maxUploadBytes = 100 * _mib;

  static const String maxUploadShortLabel = '100 MB';

  /// "24 hours", "7 days", "30 days".
  static String expiryLabel(int days) => days == 1 ? '24 hours' : '$days days';

  /// The user's [preferred] link duration in days, clamped to what [tier]
  /// allows: the longest allowed option not above it. Null: the longest.
  static int clampExpiry(int? preferred, SharingTier tier) {
    final options = tier.expiryDays;
    if (preferred == null) return options.last;
    return options.lastWhere(
      (d) => d <= preferred,
      orElse: () => options.first,
    );
  }
}

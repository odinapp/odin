/// Size and expiry limits for a single Odin sharing tier, matching
/// `odin-worker/src/lib/tier.ts`.
final class SharingTier {
  const SharingTier({
    required this.name,
    required this.maxBytes,
    required this.expiryDays,
  });

  final String name;
  final int maxBytes;
  final List<int> expiryDays;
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
  );

  static const SharingTier week = SharingTier(
    name: 'week',
    maxBytes: 5 * _gib,
    expiryDays: [1, 7],
  );

  static const SharingTier month = SharingTier(
    name: 'month',
    maxBytes: 5 * _gib,
    expiryDays: [1, 7, 30],
  );

  static const Map<String, SharingTier> tiers = {
    'free': free,
    'week': week,
    'month': month,
  };

  static const int fileLifetimeHours = 24;
  static const int maxUploadBytes = 100 * _mib;

  static const String maxUploadShortLabel = '100 MB';
}

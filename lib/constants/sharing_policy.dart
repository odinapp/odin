/// Size and expiry limits for a single Odin sharing tier, matching
/// `odin-worker/src/lib/tier.ts`.
final class SharingTier {
  const SharingTier._(this.name, this._maxBytes, this.expiryDays);

  final String name;
  final int _maxBytes;
  final List<int> expiryDays;

  bool get isPaid => name != 'free';

  /// The largest share. For free it is what the server last said
  /// ([SharingPolicy.useServerFreeLimit]).
  int get maxBytes =>
      isPaid ? _maxBytes : SharingPolicy._serverFreeLimit ?? _maxBytes;

  /// [maxBytes] for people, like "1 GB" or "500 MB".
  String get maxLabel {
    if (maxBytes < SharingPolicy._gib) {
      return '${maxBytes ~/ SharingPolicy._mib} MB';
    }
    final gb = (maxBytes / SharingPolicy._gib).toStringAsFixed(1);
    return '${gb.endsWith('.0') ? gb.substring(0, gb.length - 2) : gb} GB';
  }
}

/// Upload lifetime and size limits enforced by the Odin API (`odin-worker`).
abstract final class SharingPolicy {
  static const int _mib = 1024 * 1024;
  static const int _gib = 1024 * _mib;

  static const SharingTier free = SharingTier._('free', _gib, [1]);
  static const SharingTier week = SharingTier._('week', 5 * _gib, [1, 7]);
  static const SharingTier month = SharingTier._('month', 5 * _gib, [1, 7, 30]);

  static int? _serverFreeLimit;

  /// Takes the free limit from `/api/v3/config`, so it can change without an
  /// app release. Null or out of range: the built-in limit. True when the
  /// limit changed.
  static bool useServerFreeLimit(int? bytes) {
    final before = free.maxBytes;
    _serverFreeLimit = bytes != null && bytes >= _mib && bytes <= week.maxBytes
        ? bytes
        : null;
    return free.maxBytes != before;
  }

  /// Every link duration any tier offers, shortest first.
  static const List<int> allExpiryDays = [1, 7, 30];

  /// "24 hours", "7 days", "30 days".
  static String expiryLabel(int days) => days == 1 ? '24 hours' : '$days days';

  /// The user's [preferred] link duration in days, clamped to what [tier]
  /// allows: the longest allowed option not above it.
  static int clampExpiry(int preferred, SharingTier tier) => tier.expiryDays
      .lastWhere((d) => d <= preferred, orElse: () => tier.expiryDays.first);
}

import 'byte_formatter.dart';

/// Speed and time left for an upload or download, from its progress callbacks.
///
/// Feed every progress update to [add]; read [describe]. Speed is an
/// exponential moving average over about [window], so one slow or fast part
/// doesn't swing the estimate. Shared by the app and the CLI.
final class TransferRate {
  TransferRate({
    this.window = const Duration(seconds: 5),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final Duration window;
  final DateTime Function() _clock;

  DateTime? _lastAt;
  int _lastBytes = 0;
  double? _bytesPerSecond;
  DateTime? _startedAt;

  /// Bytes per second, or null until there is enough data (about 1 second).
  double? get bytesPerSecond => _bytesPerSecond;

  /// Records that [done] bytes are finished in total.
  void add(int done) {
    final now = _clock();
    final lastAt = _lastAt;
    _startedAt ??= now;
    if (lastAt == null || done < _lastBytes) {
      // First sample, or a restart from zero: start over.
      _lastAt = now;
      _lastBytes = done;
      if (lastAt != null) _bytesPerSecond = null;
      return;
    }
    final ms = now.difference(lastAt).inMilliseconds;
    if (ms < 250) return; // Too close together to measure.
    final sample = (done - _lastBytes) * 1000 / ms;
    final weight = (ms / window.inMilliseconds).clamp(0.0, 1.0);
    final previous = _bytesPerSecond;
    _bytesPerSecond = previous == null
        ? sample
        : previous + (sample - previous) * weight;
    _lastAt = now;
    _lastBytes = done;
  }

  /// Time left at the current speed, or null when unknown.
  Duration? timeLeft(int total) {
    final speed = _bytesPerSecond;
    if (speed == null || speed <= 0 || total <= 0) return null;
    final left = (total - _lastBytes).clamp(0, total);
    return Duration(milliseconds: (left * 1000 / speed).round());
  }

  /// "12.3 MB/s · about 2 min left", or null until the speed is known.
  /// After 10 seconds without progress, says it is waiting for the network.
  String? describe(int total) {
    final lastAt = _lastAt;
    if (lastAt != null &&
        _lastBytes < total &&
        _clock().difference(lastAt) > const Duration(seconds: 10)) {
      return 'Waiting for the network…';
    }
    final speed = _bytesPerSecond;
    if (speed == null) return null;
    final left = timeLeft(total);
    final rate = '${formatBytes(speed.round(), 1)}/s';
    return left == null ? rate : '$rate · ${formatTimeLeft(left)}';
  }
}

/// "about 40 s left", "about 3 min left", "about 1 h 20 min left".
String formatTimeLeft(Duration d) {
  final s = d.inSeconds;
  if (s < 5) return 'almost done';
  if (s < 60) return 'about ${(s / 5).ceil() * 5} s left';
  if (s < 3600) return 'about ${(s / 60).ceil()} min left';
  final h = s ~/ 3600;
  final m = ((s % 3600) / 60).ceil();
  return m == 0 || m == 60
      ? 'about ${m == 60 ? h + 1 : h} h left'
      : 'about $h h $m min left';
}

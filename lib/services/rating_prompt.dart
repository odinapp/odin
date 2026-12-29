import 'package:in_app_review/in_app_review.dart';
import 'package:odin/services/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Asks for a store rating once, after the second finished send or
/// receive. The system draws the prompt and may decide not to show it.
abstract final class RatingPrompt {
  static const sendsKey = 'finished_sends';
  static const _askAfter = 2;
  static Future<bool>? _counting;

  /// Call when the user leaves a finished share, never while they still need
  /// the link. [ask] is for tests.
  static Future<void> sendFinished({Future<void> Function()? ask}) async {
    try {
      final prev = _counting;
      late final Future<bool> count;
      count =
          (prev == null
                  ? _increment()
                  : prev.then(
                      (_) => _increment(),
                      onError: (_) => _increment(),
                    ))
              .whenComplete(() {
                if (identical(_counting, count)) _counting = null;
              });
      _counting = count;
      if (await count) await (ask ?? _ask)();
    } on Object catch (e) {
      logger.d('[rating] skipped: $e');
    }
  }

  static Future<bool> _increment() async {
    final prefs = await SharedPreferences.getInstance();
    final sends = (prefs.getInt(sendsKey) ?? 0) + 1;
    if (sends > _askAfter) return false;
    await prefs.setInt(sendsKey, sends);
    return sends == _askAfter;
  }

  /// The same for a finished download: it counts like a send.
  static Future<void> receiveFinished({Future<void> Function()? ask}) =>
      sendFinished(ask: ask);

  static Future<void> _ask() async {
    final review = InAppReview.instance;
    if (await review.isAvailable()) await review.requestReview();
  }
}

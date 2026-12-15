import 'package:flutter_test/flutter_test.dart';
import 'package:odin/utilities/byte_formatter.dart';

void main() {
  group('formatBytes', () {
    test('returns "0 B" for zero and negative values', () {
      expect(formatBytes(0, 2), '0 B');
      expect(formatBytes(-5, 2), '0 B');
    });

    test('picks the right unit and honors decimals', () {
      expect(formatBytes(1, 2), '1.00 B');
      expect(formatBytes(1023, 0), '1023 B');
      expect(formatBytes(1024, 1), '1.0 KB');
      expect(formatBytes(1536, 1), '1.5 KB');
      expect(formatBytes(100 * 1024 * 1024, 0), '100 MB');
    });
  });
}

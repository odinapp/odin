import 'package:odin_core/odin_core.dart';
import 'package:test/test.dart';

void main() {
  late DateTime now;
  late TransferRate rate;
  setUp(() {
    now = DateTime(2026);
    rate = TransferRate(clock: () => now);
  });
  void at(int ms, int bytes) {
    now = DateTime(2026).add(Duration(milliseconds: ms));
    rate.add(bytes);
  }

  test('unknown until a second sample', () {
    at(0, 0);
    expect(rate.describe(100), isNull);
    at(1000, 1 << 20);
    expect(rate.bytesPerSecond, 1 << 20);
    expect(rate.describe(11 << 20), '1.0 MB/s · about 10 s left');
  });

  test('smooths a spike instead of jumping to it', () {
    at(0, 0);
    at(1000, 1 << 20);
    at(2000, 11 << 20); // One fast second: 10 MB/s.
    expect(rate.bytesPerSecond, lessThan(5 << 20));
    expect(rate.bytesPerSecond, greaterThan(1 << 20));
  });

  test('a restart from zero forgets the old speed', () {
    at(0, 0);
    at(1000, 5 << 20);
    at(1500, 0);
    expect(rate.describe(100), isNull);
  });

  test('says it is waiting after 10 s without progress', () {
    at(0, 0);
    at(1000, 1 << 20);
    now = now.add(const Duration(seconds: 11));
    expect(rate.describe(10 << 20), 'Waiting for the network…');
    expect(rate.describe(1 << 20), isNot('Waiting for the network…'));
  });

  test('formatTimeLeft', () {
    expect(formatTimeLeft(const Duration(seconds: 3)), 'almost done');
    expect(formatTimeLeft(const Duration(seconds: 41)), 'about 45 s left');
    expect(formatTimeLeft(const Duration(seconds: 150)), 'about 3 min left');
    expect(
      formatTimeLeft(const Duration(minutes: 80)),
      'about 1 h 20 min left',
    );
    expect(formatTimeLeft(const Duration(minutes: 120)), 'about 2 h left');
    expect(formatTimeLeft(const Duration(seconds: 7199)), 'about 2 h left');
  });
}

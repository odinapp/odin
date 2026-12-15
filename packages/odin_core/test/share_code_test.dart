import 'package:odin_core/odin_core.dart';
import 'package:test/test.dart';

void main() {
  final code = ShareCode('K7QM3XPA', '7XK2QF9MPR4TW8ZDH3NV');

  test('newSecret makes 20 valid symbols that differ each call', () {
    final a = ShareCode.newSecret();
    expect(ShareCode('K7QM3XPA', a).secret, a);
    expect(a, hasLength(20));
    expect(ShareCode.newSecret(), isNot(a));
  });

  test('typed form round-trips', () {
    expect(code.typed, 'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NV');
    expect(ShareCode.parse(code.typed), code);
  });

  test('link form round-trips', () {
    final link = code.link(Uri.parse('https://odin.prismwalls.com/'));
    expect(
      link.toString(),
      'https://odin.prismwalls.com/d/K7QM3XPA#7XK2QF9MPR4TW8ZDH3NV',
    );
    expect(ShareCode.parse(link.toString()), code);
  });

  test('typing slips are forgiven', () {
    expect(ShareCode.parse(' k7qm3xpa 7xk2 qf9m pr4t w8zd h3nv '), code);
    expect(
      ShareCode.parse('K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NV'.replaceAll('1', 'l')),
      code,
    );
    expect(
      ShareCode.parse('0000000O-IIIILLLL1111000O0000').typed,
      '00000000-1111-1111-1111-0000-0000',
    );
  });

  test('non-ASCII letters are dropped, never uppercased into symbols', () {
    expect(ShareCode.parse('ß${code.typed}ıſ'), code);
    for (final bad in [
      'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3Nı',
      'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3Nſ',
      'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3ß',
    ]) {
      expect(() => ShareCode.parse(bad), throwsFormatException, reason: bad);
    }
  });

  test('invalid input is rejected', () {
    for (final bad in [
      '',
      'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3N',
      'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NVV',
      'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NU',
      'https://odin.prismwalls.com/d/K7QM3XPA',
      'https://odin.prismwalls.com/d/K7QM3XP#7XK2QF9MPR4TW8ZDH3NV',
    ]) {
      expect(() => ShareCode.parse(bad), throwsFormatException, reason: bad);
    }
    expect(() => ShareCode('k7qm3xpa', code.secret), throwsFormatException);
  });

  test('toString does not leak the secret', () {
    expect(code.toString(), isNot(contains(code.secret)));
  });
}

import 'package:odin_core/odin_core.dart';
import 'package:test/test.dart';

void main() {
  final code = ShareCode('K7QM3XPA', '7XK2QF9MPR4TW8ZDH3NV');

  test('newWords makes 5 list words that differ each call', () {
    final a = ShareCode.newWords();
    expect(a.split('-'), hasLength(5));
    expect(a.split('-').every(shareWords.contains), isTrue);
    expect(ShareCode.newWords(), isNot(a));
  });

  group('words codes', () {
    const words = 'acid-acorn-acre-acts-afar';
    late ShareCode wcode;
    setUpAll(() async => wcode = await ShareCode.parse(words));

    test('id is 16 symbols derived from the words alone', () async {
      expect(wcode.id, hasLength(16));
      expect(wcode.isWords, isTrue);
      expect(await ShareCode.wordsIdFor(words), wcode.id);
      expect(
        await ShareCode.wordsIdFor('acid-acorn-acre-acts-agent'),
        isNot(wcode.id),
      );
    });

    test('typed and link forms round-trip', () async {
      expect(wcode.typed, 'acid acorn acre acts afar');
      final link = wcode.link(Uri.parse('https://odin.prismwalls.com/'));
      expect(link.toString(), 'https://odin.prismwalls.com/d/#$words');
      expect(await ShareCode.parse(link.toString()), wcode);
      expect(await ShareCode.parse(wcode.typed), wcode);
      expect(ShareCode.restore(wcode.id, wcode.typed), wcode);
    });

    test('check reads without the slow step and explains mistakes', () {
      expect(ShareCode.check('ACID acorn, acre. acts afar').secret, words);
      expect(ShareCode.check('acid acorrn acre acts afra').secret, words);
      expect(ShareCode.check('acid acorn acre acts afar').id, isNull);
      String message(String input) {
        try {
          ShareCode.check(input);
          return '';
        } on FormatException catch (e) {
          return e.message;
        }
      }

      expect(message('acid acorn acre acts'), contains('This has 4'));
      expect(message('acid acorn acre acts qqqqq'), contains('"qqqqq"'));
      expect(message(''), contains('5 words'));
      expect(message('acid acron acre acts afar'), contains('acorn or apron'));
    });

    test('a pasted chat message keeps only the link', () async {
      expect(
        await ShareCode.parse(
          'here: https://odin.prismwalls.com/d/#$words thanks!',
        ),
        wcode,
      );
    });
  });

  test('typed form round-trips', () async {
    expect(code.typed, 'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NV');
    expect(await ShareCode.parse(code.typed), code);
  });

  test('link form round-trips', () async {
    final link = code.link(Uri.parse('https://odin.prismwalls.com/'));
    expect(
      link.toString(),
      'https://odin.prismwalls.com/d/K7QM3XPA#7XK2QF9MPR4TW8ZDH3NV',
    );
    expect(await ShareCode.parse(link.toString()), code);
  });

  test('a link that ends a sentence still reads', () {
    const split = 'AAAAAAAAAAAAAAAAAAAAAA';
    for (final tail in ['.', ',', ')', '!', '?).']) {
      final v3 = ShareCode.check(
        'see https://odin.prismwalls.com/d/K7QM3XPA#7XK2QF9MPR4TW8ZDH3NV$tail',
      );
      expect((v3.id, v3.secret), ('K7QM3XPA', '7XK2QF9MPR4TW8ZDH3NV'));
      final v4 = ShareCode.check(
        '(https://odin.prismwalls.com/d/K7QM3XPA#$split$tail',
      );
      expect((v4.id, v4.secret), ('K7QM3XPA', split));
    }
  });

  test('typing slips are forgiven', () async {
    expect(await ShareCode.parse(' k7qm3xpa 7xk2 qf9m pr4t w8zd h3nv '), code);
    expect(
      await ShareCode.parse(
        'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NV'.replaceAll('1', 'l'),
      ),
      code,
    );
    expect(
      (await ShareCode.parse('0000000O-IIIILLLL1111000O0000')).typed,
      '00000000-1111-1111-1111-0000-0000',
    );
  });

  test(
    'non-ASCII letters are dropped, never uppercased into symbols',
    () async {
      expect(await ShareCode.parse('ß${code.typed}ıſ'), code);
      for (final bad in [
        'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3Nı',
        'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3Nſ',
        'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3ß',
      ]) {
        expect(() => ShareCode.check(bad), throwsFormatException, reason: bad);
      }
    },
  );

  test('invalid input is rejected', () {
    for (final bad in [
      '',
      'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3N',
      'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NVV',
      'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NU',
      'https://odin.prismwalls.com/d/K7QM3XPA',
      'https://odin.prismwalls.com/d/K7QM3XP#7XK2QF9MPR4TW8ZDH3NV',
    ]) {
      expect(() => ShareCode.check(bad), throwsFormatException, reason: bad);
    }
    expect(() => ShareCode('k7qm3xpa', code.secret), throwsFormatException);
  });

  test('toString does not leak the secret', () {
    expect(code.toString(), isNot(contains(code.secret)));
  });
}

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:odin/services/rating_prompt.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('asks for a rating once, after the second finished send', () async {
    SharedPreferences.setMockInitialValues({});
    var asked = 0;
    Future<void> send() => RatingPrompt.sendFinished(ask: () async => asked++);
    await send();
    expect(asked, 0);
    await send();
    expect(asked, 1);
    await send();
    await send();
    expect(asked, 1);
  });

  test('a finished receive counts like a send', () async {
    SharedPreferences.setMockInitialValues({});
    var asked = 0;
    Future<void> ask() async => asked++;
    await RatingPrompt.receiveFinished(ask: ask);
    expect(asked, 0);
    await RatingPrompt.receiveFinished(ask: ask);
    expect(asked, 1);
    await RatingPrompt.sendFinished(ask: ask);
    await RatingPrompt.receiveFinished(ask: ask);
    expect(asked, 1);
  });

  test('a rating prompt that fails is quiet', () async {
    SharedPreferences.setMockInitialValues({RatingPrompt.sendsKey: 1});
    await RatingPrompt.sendFinished(ask: () async => throw StateError('no'));
  });

  test('overlapping rating calls only ask once', () async {
    SharedPreferences.setMockInitialValues({RatingPrompt.sendsKey: 1});
    var asked = 0;
    Future<void> ask() async => asked++;
    await Future.wait([
      RatingPrompt.sendFinished(ask: ask),
      RatingPrompt.receiveFinished(ask: ask),
    ]);
    expect(asked, 1);
  });

  test('every font weight the app uses ships with it', () {
    // Runtime fetching is off, so a missing file means the wrong font.
    const files = {
      'w400': 'Regular',
      'w500': 'Medium',
      'w600': 'SemiBold',
      'w700': 'Bold',
      'w800': 'ExtraBold',
      'w900': 'Black',
    };
    final source = Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))
        .map((f) => f.readAsStringSync())
        .join();
    final families = {
      for (final m in RegExp(r'GoogleFonts\.(\w+)\(').allMatches(source)) m[1],
    };
    expect(families, {'inter', 'jetBrainsMono'});
    for (final m in RegExp(r'FontWeight\.(w\d00)').allMatches(source)) {
      final name = files[m[1]];
      expect(name, isNotNull, reason: '${m[1]} has no bundled Inter file');
      expect(
        File('assets/google_fonts/Inter-$name.ttf').existsSync(),
        isTrue,
        reason: name,
      );
    }
    // JetBrains Mono ships in two weights only.
    for (final m in RegExp(
      r'GoogleFonts\.jetBrainsMono\([^;]*?FontWeight\.(w\d00)',
    ).allMatches(source)) {
      expect(
        ['w400', 'w700'],
        contains(m[1]),
        reason: 'JetBrains Mono ${m[1]}',
      );
    }
    expect(source, isNot(contains('FontWeight.bold')));
  });
}
